import Foundation
import XCTest
import Synchronization
import WalletDomain
@testable import WalletAuthority
#if os(macOS)
import SwiftUI
@testable import Big_Wallet
@testable import WalletNetworking

@MainActor
final class TransactionApprovalCoordinatorTests: XCTestCase {
    func testSigningAuthenticationRetryPreservesReviewAndRequiresFreshAuthenticationBeforePreflight() async throws {
        let transaction = Self.makeReadyTransaction()
        let network = Self.makeNetwork()
        let account = WalletAccountDescriptor(walletID: "authentication-retry", coin: .ethereum,
            normalizedAddress: transaction.from, derivationPath: "m/44'/60'/0'/0/0")
        let fixture = try ApprovedExecutionTestFixture()
        try fixture.establishGrant(account, network: network)
        let snapshot = try fixture.enqueue(id: 81, name: "signTransaction", provider: .ethereum, body: [
            "address": transaction.from, "chainId": network.chainIdHexString,
            "object": ["to": transaction.to, "value": "0x0", "data": "0x", "nonce": "0x0", "gas": "0x5208", "gasPrice": "0xa"],
        ])
        let action = SendTransactionAction(transaction: transaction,
            resolvedNetwork: .init(network: network, source: .custom), walletId: account.walletID, account: account.account)
        let review = NativeApprovalReview(intent: try reviewIntentForTesting(binding: XCTUnwrap(snapshot.requestBinding),
            action: .approveTransaction(action)))
        defer { review.invalidate() }
        let stub = ApprovalOperationsStub()
        var approvals = 0
        let failures: [WalletAuthenticationResult] = [.failed, .interactionUnavailable, .cancelled]
        var challenges = [WalletAuthenticationChallenge]()
        let controller = ApproveTransactionViewController(action: action, review: review,
            access: NativeWalletAccess(try unlockedWalletAccessForTesting()), names: .unnamed,
            services: .testing(operations: stub.operations), authenticate: { window, challenge, currentReview in
                XCTAssertTrue(currentReview === review)
                let source = window?.contentViewController as? ApproveTransactionViewController
                XCTAssertEqual(source?.presentation.title, Strings.sendTransaction)
                let attempt = challenges.count
                challenges.append(challenge)
                if attempt < failures.count { return failures[attempt] }
                guard let grant = challenge.issueGrant(for: challenge.authorityID, credentialIdentity: .init(status: { .current })) else {
                    XCTFail("A fresh signing challenge must accept authentication")
                    return .failed
                }
                return .granted(grant)
            }) { result in
                XCTAssertNotNil(result)
                approvals += 1
            }
        let window = accountSelectionWindow(controller: controller)
        defer { controller.retire(); window.close() }
        let preparation = try XCTUnwrap(stub.preparationCalls.last)
        preparation.ready()
        guard await expectEventually({ controller.presentation.canSubmit }) else { return }

        let screen = try XCTUnwrap(controller.view.descendant(of: NSHostingView<ApprovalScreen>.self)).rootView
        for failure in failures {
            let calls = challenges.count
            let presentedAction = screen.submitButton.action
            presentedAction()
            guard await expectEventually({ challenges.count == calls + 1 && controller.presentation.canSubmit }) else { return }
            let cancelled = if case .cancelled = failure { true } else { false }
            XCTAssertEqual(controller.presentation.title, cancelled ? Strings.sendTransaction : Strings.failedToVerify)
            XCTAssertEqual(controller.presentation.submitTitle, cancelled ? Strings.ok : Strings.tryAgain)
            XCTAssertTrue(stub.preflightCalls.isEmpty)
            XCTAssertEqual(approvals, 0)
            let challenge = try XCTUnwrap(challenges.last)
            XCTAssertFalse(challenge.isPending(for: challenge.authorityID))
            presentedAction()
            guard controller.presentation.canSubmit else { return XCTFail("An earlier button started a new approval attempt") }
        }

        screen.submitButton.action()
        await waitForCalls(stub, .preflight, count: 1)
        XCTAssertEqual(challenges.count, 4)
        XCTAssertEqual(Set(challenges.map(ObjectIdentifier.init)).count, 4)
        XCTAssertEqual(stub.preparationCalls.count, 1)
        XCTAssertEqual(approvals, 0)
        let preflight = try XCTUnwrap(stub.preflightCalls.first)
        preflight.completion(.safe(Self.makeLegacyEstimate()))
        await expectEventually { approvals == 1 }
    }

    func testPreparationSnapshotChecksAccessBeforeEnablingApproval() async throws {
        let access = WalletAccessTestFixture()
        try access.unlock()
        let transaction = Self.makeReadyTransaction()
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(transaction: transaction, stub: stub)
        let review = try nativeReviewForTesting()
        defer { review.invalidate() }
        let account = WalletAccount(address: transaction.from, coin: .ethereum, derivation: .default,
            derivationPath: "m/44'/60'/0'/0/0", publicKey: "", extendedPublicKey: "")
        let action = SendTransactionAction(transaction: transaction, resolvedNetwork: .init(network: Self.makeNetwork(), source: .fallback),
            walletId: "expired-review", account: account)
        let controller = ApproveTransactionViewController(action: action,
            review: review, access: NativeWalletAccess(access.access), names: .unnamed,
            services: .testing(), authenticate: { _, _, _ in .failed }) { _ in XCTFail("Unexpected approval") }
        _ = controller.view
        controller.invalidateNativeApprovalReview()
        coordinator.onSnapshot = { controller.render($0) }
        coordinator.startPreparation(forceGasCheck: false)
        let call = try XCTUnwrap(stub.preparationCalls.last)
        XCTAssertFalse(controller.presentation.canSubmit)
        access.advance(by: .seconds(900))
        call.ready()
        await waitForSnapshot(coordinator) { $0.phase == .ready }
        XCTAssertTrue(access.access.isLocked)
        XCTAssertFalse(controller.presentation.canSubmit)
    }

    func testFullTransactionOriginIsInspectableUntilTheWalletLocks() throws {
        let transaction = Self.makeReadyTransaction()
        let account = WalletAccount(address: transaction.from, coin: .ethereum, derivation: .default,
            derivationPath: "m/44'/60'/0'/0/0", publicKey: "", extendedPublicKey: "")
        let access = NativeWalletAccess(try unlockedWalletAccessForTesting())
        let review = try nativeReviewForTesting()
        let action = SendTransactionAction(transaction: transaction, resolvedNetwork: .init(network: Self.makeNetwork(), source: .fallback),
            walletId: "transaction-origin", account: account)
        let controller = ApproveTransactionViewController(action: action, review: review, access: access,
            names: .unnamed, services: .testing(), authenticate: { _, _, _ in .failed }) { _ in XCTFail("Unexpected approval") }
        let window = accountSelectionWindow(controller: controller)
        defer { review.invalidate(); window.close() }
        let origin = "https://long-subdomain-with-a-shared-prefix.wallet.example:8443"
        let owner = try XCTUnwrap(window.windowController as? WalletWindowController)
        owner.approvalPeer = PeerMeta(title: origin)
        controller.viewDidAppear()
        let label = try XCTUnwrap(controller.presentation.origin)
        XCTAssertEqual(label.stringValue, origin)
        XCTAssertEqual(label.toolTip, origin)
        XCTAssertEqual(label.lineBreakMode, .byTruncatingMiddle)
        XCTAssertTrue(label.isSelectable)

        access.controller.lock(reason: .containingAppTerminated)
        XCTAssertTrue(label.stringValue.isEmpty)
        XCTAssertNil(label.toolTip)
        XCTAssertNil(owner.approvalPeer)
    }

    func testOpenSigningReviewsRefreshRecoveredAccountNames() async throws {
        let suite = "SigningReviewLabels.\(UUID().uuidString)"
        let preferences = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let metadata = WalletsMetadataService(storage: preferences)
        let transaction = Self.makeReadyTransaction()
        let walletID = "signing-review"
        let account = WalletAccount(address: transaction.from, coin: .ethereum, derivation: .default,
            derivationPath: "m/44'/60'/0'/0/0", publicKey: "", extendedPublicKey: "")
        let access = NativeWalletAccess(try unlockedWalletAccessForTesting())
        let review = try nativeReviewForTesting()
        defer { review.invalidate() }
        let message = "Message for review"
        let names = AccountNames(wallet: metadata.getWalletName, account: metadata.getAccountName)
        let signing = ApproveViewController(subject: .signMessage, meta: message, account: account,
            walletId: walletID, review: review, access: access, names: names) { _, _ in XCTFail("Unexpected approval") }
        let action = SendTransactionAction(transaction: transaction, resolvedNetwork: .init(network: Self.makeNetwork(), source: .fallback),
            walletId: walletID, account: account)
        let sending = ApproveTransactionViewController(action: action, review: review, access: access,
            names: names, services: .testing(), authenticate: { _, _, _ in .failed }) { _ in XCTFail("Unexpected approval") }
        let windows = [accountSelectionWindow(controller: signing), accountSelectionWindow(controller: sending)]
        defer { signing.retire(); sending.retire(); windows.forEach { $0.close() } }
        let details = [(try XCTUnwrap(signing.presentation.text), message), (try XCTUnwrap(sending.presentation.text), transaction.to)]
        for (view, detail) in details {
            XCTAssertTrue(view.string.contains(account.croppedAddress))
            XCTAssertTrue(view.string.contains(account.address))
            XCTAssertTrue(view.string.contains(detail))
        }

        let name = "Savings 🪙"
        preferences.set(["\(walletID)-\(account.coin.rawValue)-\(account.derivationPath)": name], forKey: "walletsAndAccountsNames")
        await metadata.reload()
        NotificationCenter.default.post(name: .walletDisplayNamesChanged, object: nil)
        for (view, detail) in details {
            XCTAssertTrue(view.string.contains(name))
            XCTAssertTrue(view.string.contains(account.address))
            XCTAssertTrue(view.string.contains(detail))
        }
    }

    func testTransactionReviewUsesInjectedBalanceForTheReviewedNetworkAndSigner() async throws {
        let transaction = Self.makeReadyTransaction()
        let network = Self.makeNetwork()
        let account = WalletAccount(address: transaction.from, coin: .ethereum, derivation: .default,
            derivationPath: "m/44'/60'/0'/0/0", publicKey: "", extendedPublicKey: "")
        let action = SendTransactionAction(transaction: transaction, resolvedNetwork: .init(network: network, source: .custom),
            walletId: "injected-balance", account: account)
        let review = try nativeReviewForTesting()
        defer { review.invalidate() }
        let stub = ApprovalOperationsStub()
        let balance: BigUInt = 7_000_000_000_000_000_000
        let reads = Mutex(0)
        let services = ApproveTransactionViewController.Services.testing(operations: stub.operations, getBalance: { requested, address in
            XCTAssertTrue(requested.hasSameRoute(as: network))
            XCTAssertEqual(address, account.address)
            reads.withLock { $0 += 1 }
            return balance
        })
        let controller = ApproveTransactionViewController(action: action, review: review,
            access: NativeWalletAccess(try unlockedWalletAccessForTesting()), names: .unnamed, services: services,
            authenticate: { _, _, _ in .failed }) { _ in XCTFail("Reading a balance approved a transaction") }
        let window = accountSelectionWindow(controller: controller)
        defer { controller.retire(); window.close() }
        try XCTUnwrap(stub.preparationCalls.last).ready()
        await expectEventually { controller.presentation.text.string.contains(network.amountWithSymbol(balance)) }
        XCTAssertEqual(reads.withLock { $0 }, 1)
        XCTAssertEqual(stub.preparationCalls.count, 1)
        XCTAssertTrue(stub.preflightCalls.isEmpty)
    }

    func testCachedPriceExpiresInOpenReviewWithoutRefetching() async throws {
        let transaction = Self.makeReadyTransaction()
        let network = EthereumNetwork(chainId: 10, name: "Test", symbol: "ETH", nativeCurrencyDecimals: 18,
            rpcEndpoint: Self.makeNetwork().rpcEndpoint, isTestnet: false, mightShowPrice: true, explorer: nil)
        let account = WalletAccount(address: transaction.from, coin: .ethereum, derivation: .default,
            derivationPath: "m/44'/60'/0'/0/0", publicKey: "", extendedPublicKey: "")
        let clock = TestClock()
        let start = clock.instant
        let uptime = clock.uptimeNanoseconds
        let fetches = Mutex(0)
        let prices = PriceService(fetchPrices: {
            fetches.withLock { $0 += 1 }
            return ["ETH": 2_000]
        }, now: { clock.instant })
        await prices.updateIfNeeded(for: network)
        clock.advance(by: 299_000_000_000)

        let review = try nativeReviewForTesting()
        defer { review.invalidate() }
        let stub = ApprovalOperationsStub()
        let action = SendTransactionAction(transaction: transaction, resolvedNetwork: .init(network: network, source: .fallback),
            walletId: "price-expiry", account: account)
        let controller = ApproveTransactionViewController(action: action, review: review,
            access: NativeWalletAccess(try unlockedWalletAccessForTesting()), names: .unnamed,
            services: .testing(operations: stub.operations, prices: prices), authenticate: { _, _, _ in .failed }
        ) { _ in XCTFail("Price expiry must not approve the transaction") }
        controller.sleepUntilPriceExpiry = { deadline in
            let duration = start.duration(to: deadline).components
            let nanoseconds = UInt64(duration.seconds) * 1_000_000_000 + UInt64(duration.attoseconds / 1_000_000_000)
            try await clock.sleep(until: uptime + nanoseconds)
        }
        let window = accountSelectionWindow(controller: controller)
        defer { window.close() }
        try XCTUnwrap(stub.preparationCalls.last).ready()
        let text = try XCTUnwrap(controller.presentation.text)
        guard await expectEventually({ controller.presentation.canSubmit && clock.pendingSleeps.count == 1 }) else { return }
        XCTAssertTrue(text.string.contains("$"))
        XCTAssertEqual(clock.registrations.count, 1)
        XCTAssertEqual(clock.pendingSleeps.first?.durationNanoseconds, 1_000_000_000)

        clock.advance(by: 1_000_000_000)
        await expectEventually { !text.string.contains("$") }
        XCTAssertTrue(text.string.contains(transaction.to))
        XCTAssertTrue(text.string.contains("ETH"))
        XCTAssertTrue(controller.presentation.canSubmit)
        XCTAssertEqual(fetches.withLock { $0 }, 1)
        XCTAssertTrue(clock.pendingSleeps.isEmpty)

        await prices.updateIfNeeded(for: network)
        NotificationCenter.default.post(name: .walletDisplayNamesChanged, object: nil)
        await expectEventually { text.string.contains("$") && clock.pendingSleeps.count == 1 }
        controller.retire()
        await expectEventually { clock.activeSleepCount == 0 }
    }

    func testStandardTransferShowsSignerAmountAndFeeBeforeScrolling() async throws {
        let network = EthereumNetwork(chainId: 1, name: "Ethereum", symbol: "ETH", nativeCurrencyDecimals: 18,
            rpcEndpoint: Self.makeNetwork().rpcEndpoint, isTestnet: false, mightShowPrice: true, explorer: nil)
        let transaction = TransactionDraft(from: "0x1234567890abcdef1234567890abcdef12345678",
            to: "0x456789abcdef456789abcdef456789abcdef1234", nonce: "0x3", gas: "0x5208",
            value: "0xde0b6b3a7640001", data: "0x", preparedFee: .legacy(gasPrice: 1_500_000_000))
        let account = WalletAccount(address: transaction.from, coin: .ethereum, derivation: .default,
            derivationPath: "m/44'/60'/0'/0/0", publicKey: "", extendedPublicKey: "")
        let review = try nativeReviewForTesting()
        let action = SendTransactionAction(transaction: transaction,
            resolvedNetwork: .init(network: network, source: .fallback), walletId: "layout", account: account)
        let stub = ApprovalOperationsStub()
        let access = NativeWalletAccess(try unlockedWalletAccessForTesting())
        let controller = ApproveTransactionViewController(action: action, review: review, access: access,
            names: .unnamed, services: .testing(operations: stub.operations),
            authenticate: { _, _, _ in .failed }) { _ in XCTFail("Inspecting a transaction must not approve it") }
        let owner = Window.makeController()
        let window = try XCTUnwrap(owner.window)
        defer { review.invalidate(); owner.close() }
        owner.bindAccess(access.controller, unlock: {})
        owner.installProtectedContent(controller, access: access)
        owner.showWindow(nil)
        try XCTUnwrap(stub.preparationCalls.last).ready()
        let text = controller.presentation.text
        guard await expectEventually({ text.string.contains(Strings.gwei) && text.window === window }) else { return }
        controller.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size, CGSize(width: 250, height: 407))
        let layout = try XCTUnwrap(text.layoutManager)
        let container = try XCTUnwrap(text.textContainer)
        layout.ensureLayout(for: container)
        let amount = try XCTUnwrap(transaction.valueWithSymbol(network: action.resolvedNetwork, price: nil, withLabel: false))
        let fees = transaction.feeSummaryLines(network: action.resolvedNetwork, price: nil)
        for field in [account.address, transaction.to, amount] + fees {
            let range = (text.string as NSString).range(of: field)
            guard range.location != NSNotFound else { return XCTFail("Missing review field \(field)") }
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let bounds = layout.boundingRect(forGlyphRange: glyphs, in: container)
                .offsetBy(dx: text.textContainerOrigin.x, dy: text.textContainerOrigin.y)
            XCTAssertGreaterThan(bounds.height, 0)
            XCTAssertGreaterThanOrEqual(bounds.minY, text.visibleRect.minY - 1)
            XCTAssertLessThanOrEqual(bounds.maxY, text.visibleRect.maxY + 1, field)
        }
    }

    func testNewFeeNoticeIsVisibleAfterScrollingTransactionDetails() async throws {
        var transaction = Self.makeReadyTransaction()
        transaction.interpretation = (1...100).map { "Transaction detail line \($0)" }.joined(separator: "\n")
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(transaction: transaction, stub: stub)
        await prepareToReady(coordinator, stub: stub)
        let review = try nativeReviewForTesting()
        let account = WalletAccount(
            address: transaction.from, coin: .ethereum, derivation: .default,
            derivationPath: "m/44'/60'/0'/0/0", publicKey: "", extendedPublicKey: ""
        )
        let action = SendTransactionAction(transaction: transaction, resolvedNetwork: .init(network: Self.makeNetwork(), source: .fallback),
            walletId: "notice-scroll-test", account: account)
        let controller = ApproveTransactionViewController(action: action, review: review,
            access: NativeWalletAccess(try unlockedWalletAccessForTesting()), names: .unnamed,
            services: .testing(), authenticate: { _, _, _ in .failed }
        ) { _ in XCTFail("Displaying a notice must not approve") }
        _ = controller.view
        controller.invalidateNativeApprovalReview()
        defer { review.invalidate() }
        coordinator.onSnapshot = { [weak controller] in controller?.render($0) }
        controller.render(coordinator.snapshot)
        let textView = try XCTUnwrap(controller.presentation.text)
        let scrollView = try XCTUnwrap(textView.enclosingScrollView)
        let layout = try XCTUnwrap(textView.layoutManager)
        let container = try XCTUnwrap(textView.textContainer)

        func scrollDown() {
            controller.view.layoutSubtreeIfNeeded()
            layout.ensureLayout(for: container)
            textView.sizeToFit()
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: 800))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }

        for index in 0..<2 {
            scrollDown()
            XCTAssertGreaterThan(textView.visibleRect.minY, 500)
            let position = scrollView.contentView.bounds.origin
            controller.render(coordinator.snapshot)
            XCTAssertEqual(scrollView.contentView.bounds.origin, position)

            let task = startPreflight(coordinator)
            await waitForCalls(stub, .preflight, count: index + 1)
            let call = stub.preflightCalls[index]
            var updated = call.transaction
            updated.replacePreparedFee(.legacy(gasPrice: BigUInt(UInt64(200 + index))), provenance: .init(gasPrice: .automatic))
            call.completion(.walletManagedUpdated(.init(preparedFee: updated.preparedFee!, provenance: updated.feeProvenance), Self.makeEstimate()))
            guard case .reviewRequired = await task.value else { return XCTFail("Expected a fee notice") }
            layout.ensureLayout(for: container)
            let range = (textView.string as NSString).range(of: Strings.feesUpdated)
            XCTAssertNotEqual(range.location, NSNotFound)
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let noticeRect = layout.boundingRect(forGlyphRange: glyphs, in: container)
                .offsetBy(dx: textView.textContainerOrigin.x, dy: textView.textContainerOrigin.y)
            XCTAssertTrue(noticeRect.intersects(textView.visibleRect))
            XCTAssertTrue(controller.presentation.canSubmit)
        }
    }


    func testNativePrimaryActionAndDescriptionFollowInlineRecovery() async throws {
        let cases: [(
            TransactionReviewNotice,
            ApproveTransactionViewController.PrimaryAction,
            (TransactionDraft, GasEstimate) -> TransactionFeePreflightResult
        )] = [
            (.feesUpdated, .approve, { transaction, estimate in
                var updated = transaction
                updated.replacePreparedFee(.legacy(gasPrice: 200), provenance: .init(gasPrice: .automatic))
                return .walletManagedUpdated(.init(preparedFee: updated.preparedFee!, provenance: updated.feeProvenance), estimate)
            }),
            (.unsafeFees, .edit, { .userControlledUnsafe($1) }),
            (.feesUnavailable, .retry, { .unavailable($1) }),
        ]
        for (notice, primaryAction, result) in cases {
            let stub = ApprovalOperationsStub()
            let coordinator = makeCoordinator(stub: stub)
            await prepareToReady(coordinator, stub: stub)
            XCTAssertEqual(ApproveTransactionViewController.primaryAction(for: coordinator.snapshot), .approve)
            let reservation = try XCTUnwrap(coordinator.reserveForPreflight())
            XCTAssertEqual(ApproveTransactionViewController.primaryAction(for: coordinator.snapshot), .unavailable)
            let task = Task { await coordinator.preflight(reservation) }
            await waitForCalls(stub, .preflight, count: 1)
            XCTAssertTrue(stub.preflightCalls.count == 1)
            let call = stub.preflightCalls[0]
            call.completion(result(call.transaction, Self.makeEstimate()))
            guard case .reviewRequired = await task.value else { return XCTFail("Expected inline recovery") }

            XCTAssertEqual(coordinator.snapshot.notice, notice)
            XCTAssertEqual(ApproveTransactionViewController.primaryAction(for: coordinator.snapshot), primaryAction)
            let description = ApproveTransactionViewController.approvalDescription(
                transaction: coordinator.snapshot.transaction,
                network: .init(network: Self.makeNetwork(), source: .fallback),
                price: nil,
                notice: coordinator.snapshot.notice
            )
            XCTAssertTrue(description.hasPrefix(notice.title))
            if let message = notice.message { XCTAssertTrue(description.contains(message)) }
            XCTAssertTrue(description.contains(Self.makeNetwork().name))
        }
        XCTAssertEqual(ApproveTransactionViewController.PrimaryAction.retry.title, Strings.tryAgain)
        XCTAssertEqual(ApproveTransactionViewController.PrimaryAction.edit.title, Strings.editFees)
    }
}
#endif
