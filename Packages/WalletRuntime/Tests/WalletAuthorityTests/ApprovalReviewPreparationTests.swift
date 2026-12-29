import Foundation
import WalletDomain
import XCTest
@testable import WalletAuthority

@MainActor
final class ApprovalReviewPreparationTests: XCTestCase {
    func testCatalogResolutionRechecksOwnershipInSourceOrder() async throws {
        let snapshot = try request()
        let binding = try XCTUnwrap(snapshot.requestBinding)
        let catalog = WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()), orderedAccounts: [])
        for published in [true, false] {
            var events = [String]()
            let review = ApprovalReviewPreparation(
                load: { .found(snapshot) }, isCurrent: { true },
                checkOwnership: { _ in events.append("owner"); return nil }
            )
            let source: ApprovalReviewPreparation.CatalogSource = published
                ? .published(reload: { events.append("reload"); return true }, current: { events.append("read"); return catalog })
                : .vault(read: { events.append("read"); return catalog })
            let prepared = try await review.prepare(binding, using: { _, initial in
                XCTAssertNil(initial)
                events.append("prepare")
                return .needsCatalog { _ in
                    events.append("resolve")
                    return .immediate(.failure(.userRejected))
                }
            }, catalog: source)
            guard case .prepared(.immediate, let reviewed) = prepared.result else {
                return XCTFail("Expected one resolved review")
            }
            XCTAssertEqual(reviewed, catalog)
            XCTAssertEqual(events, published
                ? ["prepare", "reload", "owner", "read", "resolve", "owner", "read"]
                : ["prepare", "read", "resolve", "read", "owner"])
        }
    }

    func testBothCatalogSourcesDiscardReplacementDuringResolution() async throws {
        let snapshot = try request()
        let replacement = try request()
        let binding = try XCTUnwrap(snapshot.requestBinding)
        let catalog = WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()), orderedAccounts: [])
        let sources: [ApprovalReviewPreparation.CatalogSource] = [
            .published(reload: { true }, current: { catalog }), .vault(read: { catalog }),
        ]
        for source in sources {
            var current = snapshot
            let review = ApprovalReviewPreparation(load: { .found(current) }, isCurrent: { true }, checkOwnership: { _ in nil })
            do {
                _ = try await review.prepare(binding, using: { _, _ in
                    .needsCatalog { _ in
                        current = replacement
                        return .immediate(.failure(.userRejected))
                    }
                }, catalog: source)
                XCTFail("The resolution belongs to the original request")
            } catch {
                guard case .changed = error else { return XCTFail("Expected a changed request") }
            }
        }
    }

    func testCatalogFreshnessDistinguishesAvailableAndKnownAccounts() async throws {
        let snapshot = try request()
        let binding = try XCTUnwrap(snapshot.requestBinding)
        let review = ApprovalReviewPreparation(load: { .found(snapshot) }, isCurrent: { true }, checkOwnership: { _ in nil })
        let account = WalletAccountDescriptor(walletID: "wallet", coin: .ethereum,
            normalizedAddress: "0x" + String(repeating: "1", count: 40), derivationPath: "m/44'/60'/0'/0/0")
        let identity = WalletCatalogIdentity(generation: UUID(), catalogData: Data())
        let original = WalletReviewCatalog(identity: identity, orderedAccounts: [])
        let unavailable = WalletReviewCatalog(identity: identity, orderedAccounts: [], knownAccounts: [account])
        let available = WalletReviewCatalog(identity: identity, orderedAccounts: [account.specificAccount])

        func prepare(
            published: Bool, replacingWith latest: WalletReviewCatalog
        ) async throws(ApprovalReviewPreparation.Failure) -> DappRequestPreparationResult {
            var current = original
            let source: ApprovalReviewPreparation.CatalogSource = published
                ? .published(reload: { true }, current: { current })
                : .vault(read: { current })
            let output = try await review.prepare(binding, using: { _, _ in
                .needsCatalog { _ in
                    current = latest
                    return .immediate(.failure(.userRejected))
                }
            }, catalog: source)
            return output.result
        }

        do {
            _ = try await prepare(published: true, replacingWith: unavailable)
            XCTFail("A change to known accounts must invalidate the published catalog")
        } catch {
            guard case .retry = error else { return XCTFail("Expected a retry") }
        }
        guard case .prepared(.immediate, _) = try await prepare(published: false, replacingWith: unavailable) else {
            return XCTFail("The available vault accounts are unchanged")
        }
        guard case .prepared(.unavailable, _) = try await prepare(published: false, replacingWith: available) else {
            return XCTFail("The available vault accounts changed")
        }
    }

    private func request() throws -> ExtensionBridge.Snapshot {
        try ApprovedExecutionTestFixture().enqueue(id: 1, name: "requestAccounts", provider: .ethereum,
                                                  body: ["address": "", "chainId": "0x1"])
    }
}
