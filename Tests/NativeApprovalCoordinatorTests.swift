import Foundation
import XCTest
import WalletDomain
@testable import WalletAuthority
@testable import WalletFlows
import AppKit
import SwiftUI
@testable import Big_Wallet

@MainActor
final class NativeApprovalCoordinatorTests: XCTestCase {
    func testLateToolbarIntentPreservesTerminalRequestsAndOnlyShowsLockedWallet() async throws {
        for responded in [false, true] {
            for locked in [false, true] {
                let clock = TestClock(uptimeNanoseconds: 0)
                var preparations = 0
                var decisions = 0
                let fixture = try makeFixture(clock: clock, environment: nativeApprovalEnvironmentForTesting(
                    now: { clock.date }, authorityID: NativeApprovalTestAuthorization.authorityID,
                    uptime: { Double(clock.uptimeNanoseconds) / 1_000_000_000 },
                    wait: { _ in try? await TestDeferred<Void>().value() },
                    prepare: { _, _ in preparations += 1; return .unavailable },
                    attemptNativeDecision: { _ in decisions += 1; return .responseReady }
                ))
                fixture.store.snapshot = responded ? try ownedSnapshot(fixture, phase: .responded) : nil
                var writes = 0
                fixture.store.onWrite = { writes += 1 }
                let credentials = authenticationCredentials()
                let access = WalletAccessController(credentials: credentials)
                let attempt = access.beginAuthentication(onCancelled: { _ in })
                let grant = try XCTUnwrap(credentials.verify(password: "test-password", challenge: credentials.makeWalletAccessChallenge()))
                let session = try XCTUnwrap(credentials.accessSession(authorization: grant))
                XCTAssertTrue(attempt.complete(session))
                if locked { access.lock(reason: .idle) }
                var authenticationAttempts = 0
                let agent = Agent(approvalInbox: ApprovalInbox(), credentialDependencies: .init(
                    credentials: credentials,
                    attemptBiometrics: { _, _ in authenticationAttempts += 1; return nil }, access: access
                ), makeApprovalCoordinator: { _, _ in fixture.coordinator })
                let originalWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
                defer {
                    fixture.coordinator.onEvent = nil
                    fixture.coordinator.reject()
                    NSApp.windows.filter { !originalWindows.contains(ObjectIdentifier($0)) }.forEach { $0.close() }
                }
                agent.start(openOnLaunch: false, runtimeIdentity: .init(
                    instanceIdentifier: fixture.runtime, processIdentifier: 42,
                    bundlePath: "/tmp/Big Wallet.app", version: .init(marketing: "1.0.99", build: "148"),
                    workflowVersion: ExtensionBridge.workflowVersion,
                    launchedAt: Date(timeIntervalSince1970: 1_800_000_000)
                ))

                agent.process(route: .toolbarApproval(workflowVersion: ExtensionBridge.workflowVersion,
                    handle: fixture.key.handle, nativeDeliveryNonce: fixture.key.nativeDeliveryNonce))
                await waitForState(fixture.coordinator, .finished)

                let visible = NSApp.windows.filter { !originalWindows.contains(ObjectIdentifier($0)) && $0.isVisible }
                XCTAssertEqual(visible.count, locked ? 1 : 0)
                XCTAssertTrue(visible.allSatisfy { $0.contentViewController is WalletLockedViewController })
                XCTAssertEqual(authenticationAttempts, 0)
                XCTAssertEqual(preparations, 0)
                XCTAssertEqual(decisions, 0)
                XCTAssertEqual(writes, 0)
                XCTAssertEqual(fixture.store.recordCount, 0)
                XCTAssertEqual(fixture.store.snapshot?.phase, responded ? .responded : nil)
                XCTAssertEqual(access.isLocked, locked)
            }
        }
    }

    func testToolbarApprovalRevealsLockedWalletWithoutAuthenticatingAndRejectsTheOldRequest() async throws {
        let fixture = try makeFixture()
        let nextFixture = try makeFixture(key: approvalKey(id: 101))
        let credentials = authenticationCredentials()
        let access = WalletAccessController(credentials: credentials)
        let attempt = access.beginAuthentication(onCancelled: { _ in })
        let grant = try XCTUnwrap(credentials.verify(password: "test-password", challenge: credentials.makeWalletAccessChallenge()))
        let session = try XCTUnwrap(credentials.accessSession(authorization: grant))
        XCTAssertTrue(attempt.complete(session))
        access.lock(reason: .idle)
        var authenticationAttempts = 0
        var rejections = 0
        fixture.store.unownedRejectHandler = { _ in rejections += 1; return .persisted }
        fixture.store.rejectHandler = { _, _, _ in rejections += 1; return .persisted }
        let agent = Agent(approvalInbox: ApprovalInbox(), credentialDependencies: .init(
            credentials: credentials,
            attemptBiometrics: { _, _ in authenticationAttempts += 1; return nil }, access: access
        ), makeApprovalCoordinator: { handle, _ in
            handle == fixture.key.handle ? fixture.coordinator : nextFixture.coordinator
        })
        let originalWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer {
            fixture.coordinator.onEvent = nil
            fixture.coordinator.reject()
            nextFixture.coordinator.onEvent = nil
            nextFixture.store.rejectHandler = { _, _, _ in .persisted }
            nextFixture.coordinator.reject()
            NSApp.windows.filter { !originalWindows.contains(ObjectIdentifier($0)) }.forEach { $0.close() }
        }
        agent.start(openOnLaunch: false, runtimeIdentity: .init(
            instanceIdentifier: fixture.runtime, processIdentifier: 42,
            bundlePath: "/tmp/Big Wallet.app", version: .init(marketing: "1.0.99", build: "148"),
            workflowVersion: ExtensionBridge.workflowVersion,
            launchedAt: Date(timeIntervalSince1970: 1_800_000_000)
        ))
        XCTAssertTrue(NSApp.windows.allSatisfy { originalWindows.contains(ObjectIdentifier($0)) })

        agent.process(route: .toolbarApproval(workflowVersion: ExtensionBridge.workflowVersion,
            handle: fixture.key.handle, nativeDeliveryNonce: fixture.key.nativeDeliveryNonce))
        await waitForState(fixture.coordinator, .finished)

        let lockedWindow = try XCTUnwrap(NSApp.windows.first {
            !originalWindows.contains(ObjectIdentifier($0)) && $0.isVisible && $0.contentViewController is WalletLockedViewController
        })
        XCTAssertEqual(authenticationAttempts, 0)
        XCTAssertEqual(rejections, 1)
        XCTAssertTrue(access.isLocked)
        XCTAssertFalse(NSApp.windows.contains {
            !originalWindows.contains(ObjectIdentifier($0)) && $0.contentViewController is NativeAccountSelectionViewController
        })
        let locked = try XCTUnwrap(lockedWindow.contentViewController as? WalletLockedViewController)
        locked.unlockWallet()
        await expectEventually {
            NSApp.windows.contains { !originalWindows.contains(ObjectIdentifier($0)) && $0.contentViewController is PasswordViewController }
        }
        let password = try XCTUnwrap(NSApp.windows.filter { !originalWindows.contains(ObjectIdentifier($0)) }
            .compactMap { $0.contentViewController as? PasswordViewController }.first)
        password.passwordTextField.stringValue = "test-password"
        password.actionButtonTapped(password.okButton as Any)
        XCTAssertTrue(access.validateCurrentAccess())
        XCTAssertEqual(authenticationAttempts, 1)
        XCTAssertTrue(lockedWindow.contentViewController is AccountsListViewController)

        agent.process(route: .toolbarApproval(workflowVersion: ExtensionBridge.workflowVersion,
            handle: nextFixture.key.handle, nativeDeliveryNonce: nextFixture.key.nativeDeliveryNonce))
        await waitForState(nextFixture.coordinator, .reviewing)
        let visible = NSApp.windows.filter { !originalWindows.contains(ObjectIdentifier($0)) && $0.isVisible }
        XCTAssertEqual(visible.filter { $0.contentViewController is AccountsListViewController }.count, 1)
        XCTAssertEqual(visible.filter { $0.contentViewController is NativeAccountSelectionViewController }.count, 1)
        XCTAssertEqual(authenticationAttempts, 1)
    }

    func testToolbarApprovalWhileUnlockedShowsOnlyItsApprovalWindow() async throws {
        let fixture = try makeFixture()
        let credentials = authenticationCredentials()
        let access = WalletAccessController(credentials: credentials)
        let attempt = access.beginAuthentication(onCancelled: { _ in })
        let grant = try XCTUnwrap(credentials.verify(password: "test-password", challenge: credentials.makeWalletAccessChallenge()))
        let session = try XCTUnwrap(credentials.accessSession(authorization: grant))
        XCTAssertTrue(attempt.complete(session))
        var authenticationAttempts = 0
        let agent = Agent(approvalInbox: ApprovalInbox(), credentialDependencies: .init(
            credentials: credentials,
            attemptBiometrics: { _, _ in authenticationAttempts += 1; return nil }, access: access
        ), makeApprovalCoordinator: { _, _ in fixture.coordinator })
        let originalWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer {
            fixture.coordinator.onEvent = nil
            fixture.store.rejectHandler = { _, _, _ in .persisted }
            fixture.coordinator.reject()
            NSApp.windows.filter { !originalWindows.contains(ObjectIdentifier($0)) }.forEach { $0.close() }
        }
        agent.start(openOnLaunch: false, runtimeIdentity: .init(
            instanceIdentifier: fixture.runtime, processIdentifier: 42,
            bundlePath: "/tmp/Big Wallet.app", version: .init(marketing: "1.0.99", build: "148"),
            workflowVersion: ExtensionBridge.workflowVersion,
            launchedAt: Date(timeIntervalSince1970: 1_800_000_000)
        ))

        agent.process(route: .toolbarApproval(workflowVersion: ExtensionBridge.workflowVersion,
            handle: fixture.key.handle, nativeDeliveryNonce: fixture.key.nativeDeliveryNonce))
        await waitForState(fixture.coordinator, .reviewing)

        let visible = NSApp.windows.filter { !originalWindows.contains(ObjectIdentifier($0)) && $0.isVisible }
        XCTAssertEqual(visible.filter { $0.contentViewController is NativeAccountSelectionViewController }.count, 1)
        XCTAssertFalse(visible.contains { $0.contentViewController is AccountsListViewController || $0.contentViewController is WalletLockedViewController })
        XCTAssertEqual(authenticationAttempts, 0)
    }

    func testOrdinaryApprovalAuthenticationDoesNotOpenWalletManagement() async throws {
        let fixture = try makeFixture()
        let credentials = authenticationCredentials()
        let access = WalletAccessController(credentials: credentials)
        let agent = Agent(approvalInbox: ApprovalInbox(), credentialDependencies: .init(
            credentials: credentials, attemptBiometrics: { _, _ in nil }, access: access
        ), makeApprovalCoordinator: { _, _ in fixture.coordinator })
        let originalWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer {
            fixture.coordinator.onEvent = nil
            fixture.store.rejectHandler = { _, _, _ in .persisted }
            fixture.coordinator.reject()
            NSApp.windows.filter { !originalWindows.contains(ObjectIdentifier($0)) }.forEach { $0.close() }
        }
        agent.start(openOnLaunch: false, runtimeIdentity: .init(
            instanceIdentifier: fixture.runtime, processIdentifier: 42,
            bundlePath: "/tmp/Big Wallet.app", version: .init(marketing: "1.0.99", build: "148"),
            workflowVersion: ExtensionBridge.workflowVersion,
            launchedAt: Date(timeIntervalSince1970: 1_800_000_000)
        ))
        agent.process(route: .approval(workflowVersion: ExtensionBridge.workflowVersion,
            handle: fixture.key.handle, nativeDeliveryNonce: fixture.key.nativeDeliveryNonce))
        await expectEventually {
            NSApp.windows.contains { !originalWindows.contains(ObjectIdentifier($0)) && $0.contentViewController is PasswordViewController }
        }
        let authenticationWindow = try XCTUnwrap(NSApp.windows.first {
            !originalWindows.contains(ObjectIdentifier($0)) && $0.contentViewController is PasswordViewController
        })
        let password = try XCTUnwrap(authenticationWindow.contentViewController as? PasswordViewController)
        password.passwordTextField.stringValue = "test-password"
        password.actionButtonTapped(password.okButton as Any)
        await waitForState(fixture.coordinator, .reviewing)

        let visible = NSApp.windows.filter { !originalWindows.contains(ObjectIdentifier($0)) && $0.isVisible }
        XCTAssertEqual(visible.filter { $0.contentViewController is NativeAccountSelectionViewController }.count, 1)
        XCTAssertFalse(visible.contains { $0.contentViewController is AccountsListViewController })
        XCTAssertFalse(authenticationWindow.isVisible)
    }

    func testRequestsArrivingWhileLockedRejectWithoutPresentationOrRestartingWrites() async throws {
        for receiptAlreadyOwned in [false, true] {
            let accessFixture = WalletAccessTestFixture()
            try accessFixture.unlock()
            accessFixture.access.lock(reason: .idle)
            let clock = TestClock(uptimeNanoseconds: 0)
            let waits = ScheduledWaits()
            let fixture = try makeFixture(clock: clock, environment: nativeApprovalEnvironmentForTesting(
                now: { clock.date }, authorityID: NativeApprovalTestAuthorization.authorityID,
                uptime: { Double(clock.uptimeNanoseconds) / 1_000_000_000 },
                wait: { await waits.wait($0) },
                prepare: { _, _ in XCTFail("Locked requests must not prepare a review"); return .unavailable }
            ))
            if receiptAlreadyOwned { fixture.store.snapshot = try ownedSnapshot(fixture) }
            let firstWrite = TestGate<ExtensionBridge.StoreMutationResult>()
            let writeStarted = expectation(description: "locked rejection started")
            var rejectionCount = 0
            let reject: @MainActor () async -> ExtensionBridge.StoreMutationResult = {
                rejectionCount += 1
                if rejectionCount == 1 {
                    writeStarted.fulfill()
                    return await firstWrite.wait()
                }
                return .persisted
            }
            fixture.store.unownedRejectHandler = { handle in
                XCTAssertFalse(receiptAlreadyOwned)
                XCTAssertEqual(handle, fixture.key.handle)
                return await reject()
            }
            fixture.store.rejectHandler = { handle, nonce, runtime in
                XCTAssertTrue(receiptAlreadyOwned)
                XCTAssertEqual(handle, fixture.key.handle)
                XCTAssertEqual(nonce, fixture.key.nativeDeliveryNonce)
                XCTAssertEqual(runtime, fixture.runtime)
                return await reject()
            }
            var authenticationAttempts = 0
            var creations = 0
            let agent = Agent(approvalInbox: ApprovalInbox(), credentialDependencies: .init(
                credentials: accessFixture.credentials,
                attemptBiometrics: { _, _ in authenticationAttempts += 1; return nil },
                access: accessFixture.access
            ), makeApprovalCoordinator: { handle, nonce in
                creations += 1
                XCTAssertEqual(handle, fixture.key.handle)
                XCTAssertEqual(nonce, fixture.key.nativeDeliveryNonce)
                return fixture.coordinator
            })
            let route = NativeAgentRoute.approval(workflowVersion: ExtensionBridge.workflowVersion,
                handle: fixture.key.handle, nativeDeliveryNonce: fixture.key.nativeDeliveryNonce)
            let priorWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
            let priorKeyWindow = NSApp.keyWindow
            defer {
                fixture.coordinator.onEvent = nil
                fixture.store.unownedRejectHandler = { _ in .ownershipLost }
                fixture.store.rejectHandler = { _, _, _ in .ownershipLost }
                firstWrite.resolve(.persisted)
                waits.resumeAll()
            }

            agent.process(route: route)
            XCTAssertEqual(fixture.coordinator.phase, .registered)
            XCTAssertEqual(rejectionCount, 0)
            agent.start(openOnLaunch: false, runtimeIdentity: .init(
                instanceIdentifier: fixture.runtime, processIdentifier: 42,
                bundlePath: "/tmp/Big Wallet.app", version: .init(marketing: "1.0.99", build: "148"),
                workflowVersion: ExtensionBridge.workflowVersion,
                launchedAt: Date(timeIntervalSince1970: 1_800_000_000)
            ))
            await fulfillment(of: [writeStarted], timeout: 2)
            for _ in 0..<3 { agent.process(route: route) }
            XCTAssertEqual(rejectionCount, 1)
            XCTAssertEqual(fixture.store.outstandingWrites, 1)
            XCTAssertEqual(fixture.store.maximumOutstandingWrites, 1)

            firstWrite.resolve(.retryablePersistenceFailure)
            await waitForScheduledWait(waits, count: 1)
            for _ in 0..<3 { agent.process(route: route) }
            XCTAssertEqual(rejectionCount, 1)
            waits.resume(0)
            await waitForState(fixture.coordinator, .finished)

            XCTAssertEqual(rejectionCount, 2)
            XCTAssertEqual(creations, 1)
            XCTAssertEqual(authenticationAttempts, 0)
            XCTAssertEqual(fixture.store.recordCount, 0)
            XCTAssertTrue(NSApp.windows.allSatisfy { priorWindows.contains(ObjectIdentifier($0)) })
            XCTAssertTrue(NSApp.keyWindow === priorKeyWindow)
            XCTAssertTrue(accessFixture.access.isLocked)
        }
    }

    func testReopeningClosedWalletAfterLockCreatesAWorkingLockedPresentation() throws {
        let fixture = WalletAccessTestFixture()
        try fixture.unlock()
        var authenticationAttempts = 0
        let agent = Agent(approvalInbox: ApprovalInbox(), credentialDependencies: .init(
            credentials: fixture.credentials,
            attemptBiometrics: { _, _ in authenticationAttempts += 1; return nil },
            access: fixture.access
        ))
        let priorWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer {
            NSApp.windows.filter { !priorWindows.contains(ObjectIdentifier($0)) }.forEach { $0.close() }
        }
        agent.process(route: .showWallet(workflowVersion: ExtensionBridge.workflowVersion))
        let original = try XCTUnwrap(NSApp.windows.first {
            !priorWindows.contains(ObjectIdentifier($0)) && $0.contentViewController is AccountsListViewController
        })
        original.close()
        fixture.access.lock(reason: .idle)

        agent.process(route: .showWallet(workflowVersion: ExtensionBridge.workflowVersion))

        let reopened = try XCTUnwrap(NSApp.windows.first {
            !priorWindows.contains(ObjectIdentifier($0)) && $0.isVisible && $0.contentViewController is WalletLockedViewController
        })
        XCTAssertFalse(reopened === original)
        XCTAssertTrue(fixture.access.isLocked)
        XCTAssertEqual(authenticationAttempts, 0)
        reopened.close()
        agent.process(route: .showWallet(workflowVersion: ExtensionBridge.workflowVersion))
        XCTAssertTrue(NSApp.windows.contains {
            $0 !== reopened && !priorWindows.contains(ObjectIdentifier($0)) && $0.isVisible && $0.contentViewController is WalletLockedViewController
        })
    }

    func testUnlockReusesLockedApprovalAndClosesExtrasAfterPrimaryWindowCloses() async throws {
        try await checkUnlockWindowAfterPrimaryCloses(reopen: false)
    }

    func testUnlockUsesInitiatingApprovalAfterReopeningLockedWallet() async throws {
        try await checkUnlockWindowAfterPrimaryCloses(reopen: true)
    }

    private func checkUnlockWindowAfterPrimaryCloses(reopen: Bool) async throws {
        let access = WalletAccessTestFixture(authorityID: NativeApprovalTestAuthorization.authorityID)
        try access.unlock()
        let first = try makeFixture()
        let second = try makeFixture(key: approvalKey(id: 101))
        let agent = Agent(approvalInbox: ApprovalInbox(), credentialDependencies: .init(
            credentials: access.credentials,
            attemptBiometrics: { _, challenge in .granted(NativeApprovalTestAuthorization.grant(challenge)) },
            access: access.access
        ), makeApprovalCoordinator: { handle, _ in
            handle == first.key.handle ? first.coordinator : second.coordinator
        })
        let priorWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer {
            for fixture in [first, second] {
                fixture.coordinator.onEvent = nil
                fixture.coordinator.reject()
            }
            NSApp.windows.filter { !priorWindows.contains(ObjectIdentifier($0)) }.forEach { $0.close() }
        }
        agent.start(openOnLaunch: true, runtimeIdentity: .init(
            instanceIdentifier: first.runtime, processIdentifier: 42,
            bundlePath: "/tmp/Big Wallet.app", version: .init(marketing: "1.0.99", build: "148"),
            workflowVersion: ExtensionBridge.workflowVersion,
            launchedAt: Date(timeIntervalSince1970: 1_800_000_000)
        ))
        let primary = try XCTUnwrap(NSApp.windows.first {
            !priorWindows.contains(ObjectIdentifier($0)) && $0.contentViewController is AccountsListViewController
        })
        var approvals = [NSWindow]()
        for fixture in [first, second] {
            fixture.store.rejectHandler = { _, _, _ in .persisted }
            agent.process(route: .approval(workflowVersion: ExtensionBridge.workflowVersion,
                handle: fixture.key.handle, nativeDeliveryNonce: fixture.key.nativeDeliveryNonce))
            await waitForState(fixture.coordinator, .reviewing)
            let window = try XCTUnwrap(NSApp.windows.first {
                !priorWindows.contains(ObjectIdentifier($0)) && !approvals.contains($0) &&
                    $0.isVisible && $0.contentViewController is NativeAccountSelectionViewController
            })
            approvals.append(window)
        }
        access.access.lock(reason: .systemSleep)
        XCTAssertTrue(primary.contentViewController is WalletLockedViewController)
        XCTAssertTrue(approvals.allSatisfy { $0.contentViewController is WalletLockedViewController })
        primary.close()
        if reopen {
            agent.process(route: .showWallet(workflowVersion: ExtensionBridge.workflowVersion))
            let fallback = try XCTUnwrap(approvals.last)
            await expectEventually { fallback.isKeyWindow }
            XCTAssertTrue(access.access.isLocked)
        }
        let initiator = try XCTUnwrap(approvals.first)
        Window.activateWindow(initiator)
        await expectEventually { initiator.isKeyWindow }
        let locked = try XCTUnwrap(initiator.contentViewController as? WalletLockedViewController)
        locked.unlockWallet()

        await expectEventually { access.access.validateCurrentAccess() }
        let visible = NSApp.windows.filter { !priorWindows.contains(ObjectIdentifier($0)) && $0.isVisible }
        XCTAssertEqual(visible.count, 1)
        let wallet = try XCTUnwrap(visible.first)
        XCTAssertTrue(wallet === initiator)
        XCTAssertTrue(wallet.contentViewController is AccountsListViewController)
    }

    func testExplicitWalletRouteShowsLockedSurfaceWithoutStartingAuthentication() throws {
        let fixture = WalletAccessTestFixture()
        try fixture.unlock()
        fixture.access.lock(reason: .idle)
        var authenticationAttempts = 0
        let agent = Agent(approvalInbox: ApprovalInbox(), credentialDependencies: .init(
            credentials: fixture.credentials,
            attemptBiometrics: { _, _ in authenticationAttempts += 1; return nil },
            access: fixture.access
        ))
        let priorWindows = Set(NSApp.windows.map(ObjectIdentifier.init))

        agent.process(route: .showWallet(workflowVersion: ExtensionBridge.workflowVersion))

        let window = try XCTUnwrap(NSApp.windows.first {
            !priorWindows.contains(ObjectIdentifier($0)) && $0.contentViewController is WalletLockedViewController
        })
        defer { window.close() }
        let locked = window.contentViewController
        XCTAssertTrue(window.isVisible)
        for _ in 0..<3 { agent.applicationDidBecomeActive() }
        XCTAssertTrue(window.contentViewController === locked)
        XCTAssertEqual(authenticationAttempts, 0)
        XCTAssertTrue(fixture.access.isLocked)
    }

    func testWalletLockPreservesAcceptedFinalizationWithoutReactivatingItsWindow() async throws {
        for outcome in [NativeApprovalOperation.Result.responseReady, .reviewRequired] {
            let finalizer = TestGate<NativeApprovalOperation.Result>()
            let started = expectation(description: "accepted finalization suspended")
            var decisions = 0
            let fixture = try makeFixture(attemptNativeDecision: { _ in
                decisions += 1
                started.fulfill()
                return await finalizer.wait()
            })
            let credentials = authenticationCredentials()
            let access = WalletAccessController(credentials: credentials)
            let attempt = access.beginAuthentication(onCancelled: { _ in })
            let grant = try XCTUnwrap(credentials.verify(password: "test-password", challenge: credentials.makeWalletAccessChallenge()))
            let session = try XCTUnwrap(credentials.accessSession(authorization: grant))
            XCTAssertTrue(attempt.complete(session))
            start(fixture)
            await waitForState(fixture.coordinator, .awaitingAuthentication)
            let (agent, approval, window) = try attachApprovalWindow(to: fixture, access: access, credentials: credentials)
            defer {
                fixture.coordinator.onEvent = nil
                finalizer.resolve(.responseReady)
                window.close()
            }
            fixture.coordinator.resumeAfterAuthentication(authorization: session)
            await waitForState(fixture.coordinator, .reviewing)
            fixture.coordinator.approveAccounts([], ethereumNetwork: nil, review: try presentedReview(fixture.coordinator))
            await fulfillment(of: [started], timeout: 1)
            window.resetActivationCount()
            var rejections = 0
            fixture.store.rejectHandler = { _, _, _ in
                rejections += 1
                return .persisted
            }

            access.lock(reason: outcome == .responseReady ? .containingAppTerminated : .idle)

            XCTAssertNil(approval.windowController)
            let locked = try XCTUnwrap(window.contentViewController as? WalletLockedViewController)
            XCTAssertEqual(fixture.coordinator.phase, .waiting)
            XCTAssertEqual(window.activationCount, 0)
            finalizer.resolve(outcome)
            await waitForState(fixture.coordinator, .finished)
            agent.applicationDidBecomeActive()
            agent.restoreOldestRecoverableApproval()
            XCTAssertEqual(decisions, 1)
            XCTAssertEqual(rejections, outcome == .reviewRequired ? 1 : 0)
            XCTAssertEqual(window.activationCount, 0)
            XCTAssertTrue(window.contentViewController === locked)
            XCTAssertTrue(window.isVisible)
        }
    }

    func testFreshReviewKeepsOldSelectionAndPasswordCallbacksInactive() async throws {
        let fixture = try makeFixture(attemptNativeDecision: { _ in .reviewRequired })
        start(fixture)
        await waitForState(fixture.coordinator, .awaitingAuthentication)
        let (agent, approval, window) = try attachApprovalWindow(to: fixture)
        defer { fixture.coordinator.onEvent = nil; window.close() }
        fixture.coordinator.resumeAfterAuthentication(authorization: NativeApprovalTestAuthorization.accessSession())
        await waitForState(fixture.coordinator, .reviewing)
        agent.renderCurrentPresentation(for: fixture.key.handle, coordinator: fixture.coordinator)
        let accounts = try XCTUnwrap(window.contentViewController as? NativeAccountSelectionViewController)
        let selection = try XCTUnwrap(accounts.accountSelection)
        let oldReview = try presentedReview(fixture.coordinator)
        XCTAssertTrue(selection.review === oldReview)
        let windowController = try XCTUnwrap(approval.windowController)
        let credentials = authenticationCredentials()
        let authentication = Task {
            await windowController.authenticate(
                reason: .approveTransaction, challenge: credentials.makeWalletAccessChallenge(), review: oldReview,
                dependencies: .init(credentials: credentials, attemptBiometrics: { _, _ in nil })
            ).grant
        }
        defer { authentication.cancel() }
        await waitForCondition { windowController.currentAuthenticationSession?.sheet?.sheetParent === window }
        let password = try XCTUnwrap(windowController.currentAuthenticationSession?.sheet?.contentViewController as? PasswordViewController)
        XCTAssertTrue(window.contentViewController === accounts)

        fixture.coordinator.approveAccounts([], ethereumNetwork: nil, review: oldReview)
        await waitForState(fixture.coordinator, .paused)
        fixture.coordinator.retryRecovery()
        await waitForState(fixture.coordinator, .reviewing)
        let freshReview = try presentedReview(fixture.coordinator)
        let freshController = window.contentViewController
        XCTAssertFalse(oldReview === freshReview)
        XCTAssertFalse(oldReview.isActive)
        XCTAssertTrue(freshReview.isActive)
        fixture.coordinator.approveAccounts([], ethereumNetwork: nil, review: oldReview)
        fixture.coordinator.reject(review: oldReview)
        selection.complete(accounts: [])
        password.cancelButtonTapped(password.cancelButton)
        XCTAssertFalse(accounts.responds(to: NSSelectorFromString("didClickImportAccount")))

        let authenticated = await authentication.value
        XCTAssertNil(authenticated)
        XCTAssertNil(windowController.currentAuthenticationSession)
        XCTAssertNil(window.attachedSheet)
        XCTAssertFalse(password.passwordTextField.isEnabled)
        XCTAssertTrue(window.contentViewController === freshController)
        XCTAssertEqual(fixture.coordinator.phase, .reviewing)
        XCTAssertTrue(try presentedReview(fixture.coordinator) === freshReview)
    }


    func testClosingApprovalPasswordTearsDownReviewWithoutAuthenticating() async throws {
        let fixture = try makeFixture()
        start(fixture)
        await waitForState(fixture.coordinator, .awaitingAuthentication)
        let (agent, approval, window) = try attachApprovalWindow(to: fixture)
        defer { fixture.coordinator.onEvent = nil; window.close() }
        fixture.coordinator.resumeAfterAuthentication(authorization: NativeApprovalTestAuthorization.accessSession())
        await waitForState(fixture.coordinator, .reviewing)
        agent.renderCurrentPresentation(for: fixture.key.handle, coordinator: fixture.coordinator)
        let accounts = try XCTUnwrap(window.contentViewController as? NativeAccountSelectionViewController)
        let selection = try XCTUnwrap(accounts.accountSelection)
        let lifetime = try presentedReview(fixture.coordinator)
        let originalController = ReviewTeardownParticipant()
        var cleanupCount = 0
        originalController.onInvalidate = {
            XCTAssertFalse(lifetime.isActive)
            XCTAssertEqual(fixture.coordinator.phase, .rejecting)
            cleanupCount += 1
        }
        lifetime.register(originalController)
        var rejections = 0
        fixture.store.rejectHandler = { _, _, _ in
            rejections += 1
            return .persisted
        }
        let windowController = try XCTUnwrap(approval.windowController)
        var completions = [Bool]()
        let credentials = authenticationCredentials()
        let authentication = Task {
            let result = await windowController.authenticate(
                reason: .approveTransaction, challenge: credentials.makeWalletAccessChallenge(), review: lifetime,
                dependencies: .init(credentials: credentials, attemptBiometrics: { _, _ in nil })
            ).grant
            completions.append(result != nil)
            return result
        }
        defer { authentication.cancel() }
        await waitForCondition { windowController.currentAuthenticationSession?.sheet?.sheetParent === window }
        let password = try XCTUnwrap(windowController.currentAuthenticationSession?.sheet?.contentViewController as? PasswordViewController)

        window.close()
        window.close()
        password.cancelButtonTapped(password.cancelButton)
        selection.complete(accounts: [])
        XCTAssertFalse(accounts.responds(to: NSSelectorFromString("didClickImportAccount")))
        await waitForState(fixture.coordinator, .finished)
        let authenticated = await authentication.value

        XCTAssertFalse(lifetime.isActive)
        XCTAssertEqual(cleanupCount, 1)
        XCTAssertNil(authenticated)
        XCTAssertEqual(completions, [false])
        XCTAssertNil(windowController.currentAuthenticationSession)
        XCTAssertFalse(password.passwordTextField.isEnabled)
        XCTAssertEqual(rejections, 1)
    }


    func testClosingOrdinaryPasswordCancelsAuthenticationOnce() async throws {
        var completions = [Bool]()
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 320, height: 320),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let originalController = NSViewController()
        window.contentViewController = originalController
        let windowController = WalletWindowController(window: window)
        windowController.bindAccess(try unlockedWalletAccessForTesting(), unlock: {})
        window.orderFront(nil)
        let credentials = authenticationCredentials()
        let authentication = Task {
            let result = await windowController.authenticate(
                reason: .approveTransaction, challenge: credentials.makeWalletAccessChallenge(),
                dependencies: .init(credentials: credentials, attemptBiometrics: { _, _ in nil })
            ).grant
            completions.append(result != nil)
            return result
        }
        defer { authentication.cancel(); window.close() }
        await waitForCondition { windowController.currentAuthenticationSession?.sheet?.sheetParent === window }
        let password = try XCTUnwrap(windowController.currentAuthenticationSession?.sheet?.contentViewController as? PasswordViewController)
        XCTAssertTrue(window.contentViewController === originalController)
        window.close()
        window.close()
        password.cancelButtonTapped(password.cancelButton)
        let authenticated = await authentication.value
        XCTAssertNil(authenticated)
        XCTAssertEqual(completions, [false])
        XCTAssertNil(windowController.currentAuthenticationSession)
    }


    func testInitialAuthenticationFailureFallsBackOnlyOnStart() async throws {
        let credentials = authenticationCredentials()
        var events = [StartupCredentialCoordinator.Event]()
        let startup = StartupCredentialCoordinator(
            dependencies: .init(credentials: credentials, attemptBiometrics: { _, _ in .failed }),
            onEvent: { events.append($0) }
        )
        defer { startup.cancel() }
        startup.requestAccess()
        await waitForCondition { startup.windowController?.contentViewController is PasswordViewController }
        XCTAssertTrue(events.isEmpty)
        let password = try XCTUnwrap(startup.windowController?.contentViewController as? PasswordViewController)
        XCTAssertEqual(password.titleLabel.stringValue, Strings.enterPassword)
        startup.cancel()
        XCTAssertEqual(events, [.cancelled])

        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 320, height: 320),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let originalController = NSViewController()
        window.contentViewController = originalController
        let windowController = WalletWindowController(window: window)
        windowController.bindAccess(try unlockedWalletAccessForTesting(), unlock: {})
        window.orderFront(nil)
        defer { window.close() }
        for outcome in [WalletAuthenticationOutcome.failed, .succeeded] {
            let authenticated = await windowController.authenticate(
                reason: .approveTransaction, challenge: credentials.makeWalletAccessChallenge(),
                dependencies: .init(credentials: credentials, attemptBiometrics: { _, challenge in
                    outcome == .succeeded ? .granted(NativeApprovalTestAuthorization.grant(challenge)) : .failed
                })
            ).grant
            XCTAssertEqual(authenticated != nil, outcome == .succeeded)
            authenticated?.invalidate()
            XCTAssertNil(window.attachedSheet)
            XCTAssertNil(windowController.currentAuthenticationSession)
            XCTAssertTrue(window.contentViewController === originalController)
        }
    }


    func testStartupPasswordCanAuthenticateAfterChallengeLifetime() async throws {
        let clock = TestClock()
        let credentials = authenticationCredentials(accessClock: { clock.instant })
        var events = [StartupCredentialCoordinator.Event]()
        let startup = StartupCredentialCoordinator(
            dependencies: .init(credentials: credentials, attemptBiometrics: { _, _ in nil }),
            onEvent: { events.append($0) }
        )
        defer { startup.cancel() }
        startup.requestAccess()
        await waitForCondition { startup.windowController?.contentViewController is PasswordViewController }
        let windowController = try XCTUnwrap(startup.windowController)
        let password = try XCTUnwrap(windowController.contentViewController as? PasswordViewController)

        clock.advance(to: clock.date.addingTimeInterval(151))
        password.passwordTextField.stringValue = "wrong-password"
        password.actionButtonTapped(password.okButton as Any)

        XCTAssertTrue(events.isEmpty)
        XCTAssertNil(startup.accessSession)
        XCTAssertTrue(startup.windowController === windowController)
        XCTAssertTrue(password.passwordTextField.isEnabled)

        clock.advance(to: clock.date.addingTimeInterval(151))
        password.passwordTextField.stringValue = "test-password"
        password.actionButtonTapped(password.okButton as Any)

        XCTAssertEqual(events, [.authenticated])
        XCTAssertTrue(credentials.validateAccess(try XCTUnwrap(startup.accessSession)))
        XCTAssertNil(startup.windowController)
    }


    func testPendingWalletOpenIntentIsConsumedOnce() async {
        var intent = PendingWalletOpenIntent()
        intent.record()
        intent.record()

        XCTAssertTrue(intent.consume())
        XCTAssertFalse(intent.consume())

        var fallback = PendingWalletOpenIntent()
        XCTAssertFalse(fallback.consume())
        fallback.record()
        fallback.cancel()
        XCTAssertFalse(fallback.consume())
    }


    func testDockOnboardingResolvesAppContainingSafariExtensionHelper() async {
        let appURL = URL(
            fileURLWithPath: "/Users/test/Build/Products/Debug/Renamed Wallet.app",
            isDirectory: true
        )
        let helperURL = appURL.appendingPathComponent(
            "Contents/PlugIns/Safari macOS.appex/Contents/Helpers/Big Wallet.app",
            isDirectory: true
        )

        XCTAssertEqual(
            DockAppLauncher.enclosingAppURL(forHelperAt: helperURL),
            appURL
        )
    }


    func testDockOnboardingRejectsHelpersOutsideExpectedBundleStructure() async {
        let paths = [
            "/Applications/Big Wallet.app",
            "/Applications/Wallet.app/Contents/Helpers/Big Wallet.app",
            "/Applications/Wallet.app/Contents/PlugIns/Safari.appex/Contents/Resources/Big Wallet.app",
            "/Applications/Wallet.app/Contents/PlugIns/Safari.app/Contents/Helpers/Big Wallet.app",
            "/Applications/Wallet.app/Contents/Resources/Safari.appex/Contents/Helpers/Big Wallet.app",
            "/Applications/Wallet.app/Resources/PlugIns/Safari.appex/Contents/Helpers/Big Wallet.app",
            "/Applications/Wallet/Contents/PlugIns/Safari.appex/Contents/Helpers/Big Wallet.app",
            "/Applications/Wallet.app/Contents/PlugIns/Safari.appex/Contents/Helpers/Other.app",
        ]

        for path in paths {
            XCTAssertNil(
                DockAppLauncher.enclosingAppURL(
                    forHelperAt: URL(fileURLWithPath: path, isDirectory: true)
                ),
                path
            )
        }
        XCTAssertNil(DockAppLauncher.enclosingAppURL(
            forHelperAt: URL(string:
                "https://example.com/Wallet.app/Contents/PlugIns/Safari.appex/Contents/Helpers/Big%20Wallet.app"
            )!
        ))
    }


    func testApprovalInboxBoundsOnlyUnverifiedRoutesAndKeepsWalletIntentSeparate() async throws {
        var inbox = ApprovalInbox<String>(maximumUnverifiedCount: 2)
        let first = try makeFixture()
        let second = try makeFixture()
        let third = try makeFixture()
        var intent = PendingWalletOpenIntent()
        intent.record()
        XCTAssertTrue(inbox.register(first.coordinator))
        XCTAssertTrue(inbox.register(second.coordinator))
        XCTAssertFalse(inbox.register(third.coordinator))
        let gate = TestGate<ExtensionBridge.StoreMutationResult>()
        first.store.recordHandler = { _, _, _ in await gate.wait() }
        start(first)
        await waitForState(first.coordinator, .acquiringReceipt)
        XCTAssertFalse(inbox.register(third.coordinator))
        first.store.snapshot = try ownedSnapshot(first)
        gate.resolve(.persisted)
        await waitForState(first.coordinator, .awaitingAuthentication)
        XCTAssertTrue(inbox.register(third.coordinator))
        XCTAssertTrue(inbox.activate("first", for: first.key))
        XCTAssertFalse(inbox.activate("again", for: first.key))
        XCTAssertFalse(inbox.register(first.coordinator))
        XCTAssertEqual(inbox.active(for: first.key), "first")
        XCTAssertTrue(intent.consume())
    }


    private func startupApproval(id: Int = 100, expiry: ScheduledWaits, observation: ScheduledWaits? = nil) throws -> Fixture {
        let clock = TestClock(uptimeNanoseconds: 0)
        return try makeFixture(key: approvalKey(id: id), clock: clock, environment: nativeApprovalEnvironmentForTesting(
            now: { clock.date }, monotonicClock: { clock.instant }, authorityID: NativeApprovalTestAuthorization.authorityID,
            uptime: { Double(clock.uptimeNanoseconds) / 1_000_000_000 },
            wait: { _ in try? await TestDeferred<Void>().value() },
            waitForPendingObservation: { delay in
                if let observation { await observation.wait(delay) }
                else { try? await TestDeferred<Void>().value() }
            },
            waitForAuthenticationExpiry: { await expiry.wait(UInt64($0 * 1_000_000_000)) },
            prepare: { binding, _ in self.approvalPreparation(binding) }
        ))
    }

    private func startApproval(_ fixture: Fixture, in agent: Agent) {
        agent.start(openOnLaunch: false, runtimeIdentity: .init(
            instanceIdentifier: fixture.runtime, processIdentifier: 42,
            bundlePath: "/tmp/Big Wallet.app", version: .init(marketing: "1.0.99", build: "148"),
            workflowVersion: ExtensionBridge.workflowVersion,
            launchedAt: Date(timeIntervalSince1970: 1_800_000_000)
        ))
        agent.process(route: .approval(workflowVersion: ExtensionBridge.workflowVersion,
            handle: fixture.key.handle, nativeDeliveryNonce: fixture.key.nativeDeliveryNonce))
    }

    func testExpiredRequestCannotStartAuthenticationBeforeExpiryCallbackRuns() async throws {
        let expiry = ScheduledWaits()
        defer { expiry.resumeAll() }
        let fixture = try startupApproval(expiry: expiry)
        start(fixture)
        await waitForScheduledWait(expiry, count: 1)
        fixture.clock.advanceUptime(by: 300_000_000_000)
        XCTAssertTrue(fixture.coordinator.isAwaitingAuthentication)
        XCTAssertFalse(fixture.coordinator.canResumeAuthentication)
        var inbox = ApprovalInbox<Agent.ActiveApproval>()
        XCTAssertTrue(inbox.register(fixture.coordinator))
        let credentials = authenticationCredentials()
        let access = WalletAccessController(credentials: credentials)
        let agent = Agent(approvalInbox: inbox, credentialDependencies: .init(
            credentials: credentials, attemptBiometrics: { _, _ in XCTFail("Expired request authenticated"); return nil },
            access: access
        ))

        agent.start(openOnLaunch: false)
        agent.applicationDidBecomeActive()
        expiry.resume(0)
        await waitForState(fixture.coordinator, .finished)
        XCTAssertEqual(access.generation, 0)
        XCTAssertNil(access.session)
        withExtendedLifetime(agent) {}
    }

    func testEarlyExpiryRetriesOwnedRejectionAfterPromptClosesAndClockRollsBack() async throws {
        let clock = TestClock(uptimeNanoseconds: 0)
        let initialDate = clock.date
        let retries = ScheduledWaits()
        defer { retries.resumeAll() }
        let fixture = try makeFixture(clock: clock, environment: nativeApprovalEnvironmentForTesting(
            now: { clock.date }, monotonicClock: { clock.instant },
            uptime: { Double(clock.uptimeNanoseconds) / 1_000_000_000 },
            wait: retries.wait,
            waitForAuthenticationExpiry: { clock.setDate(initialDate.addingTimeInterval($0)) }
        ))
        let key = fixture.key
        let owner = fixture.runtime
        var attempts = 0
        fixture.store.unownedRejectHandler = { _ in XCTFail("Expiry requires the original receipt"); return .ownershipLost }
        fixture.store.rejectHandler = { handle, nonce, runtime in
            XCTAssertEqual(handle, key.handle)
            XCTAssertEqual(nonce, key.nativeDeliveryNonce)
            XCTAssertEqual(runtime, owner)
            attempts += 1
            return attempts == 1 ? .retryablePersistenceFailure : .persisted
        }

        start(fixture)
        await waitForScheduledWait(retries, count: 1)
        XCTAssertTrue(fixture.coordinator.expiredWhileWaiting)
        XCTAssertEqual(fixture.events.presentations.count, 1)
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(retries.delays, [NativeApprovalTiming.recoveryRetryNanoseconds])

        clock.setDate(initialDate)
        clock.advance(by: NativeApprovalTiming.recoveryRetryNanoseconds)
        retries.resume(0)
        await waitForCondition { attempts == 2 }
        XCTAssertEqual(retries.delays.count, 1)
        XCTAssertEqual(fixture.events.authenticationCount, 1)
        XCTAssertEqual(fixture.events.presentations.count, 1)
        XCTAssertEqual(fixture.store.maximumOutstandingWrites, 1)
    }

    func testApprovalExpiryRetiresPasswordOnlyAfterLastRequestUnlessWalletOpenIsPending() async throws {
        try await verifySharedPromptExpiry(stored: false)
    }

    func testStoredExpiryRetiresOnlyTheLastPendingPasswordPrompt() async throws {
        try await verifySharedPromptExpiry(stored: true)
    }

    private func verifySharedPromptExpiry(stored: Bool) async throws {
        enum Remaining: CaseIterable { case none, approval, wallet }
        for remaining in Remaining.allCases {
            let expiry = ScheduledWaits()
            let observation = ScheduledWaits()
            defer { expiry.resumeAll(); observation.resumeAll() }
            let first = try startupApproval(expiry: expiry, observation: observation)
            let second = try startupApproval(id: 101, expiry: expiry)
            let credentials = authenticationCredentials()
            let access = WalletAccessController(credentials: credentials)
            let agent = Agent(approvalInbox: ApprovalInbox(), credentialDependencies: .init(
                credentials: credentials, attemptBiometrics: { _, _ in nil }, access: access
            ), makeApprovalCoordinator: { handle, _ in
                handle == first.key.handle ? first.coordinator : second.coordinator
            })
            let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
            defer {
                first.coordinator.onEvent = nil
                second.coordinator.onEvent = nil
                NSApp.windows.filter { !prior.contains(ObjectIdentifier($0)) }.forEach { $0.close() }
            }
            startApproval(first, in: agent)
            await waitForScheduledWait(expiry, count: 1)
            await expectEventually {
                NSApp.windows.contains { !prior.contains(ObjectIdentifier($0)) && $0.contentViewController is PasswordViewController }
            }
            let window = try XCTUnwrap(NSApp.windows.first {
                !prior.contains(ObjectIdentifier($0)) && $0.contentViewController is PasswordViewController
            })
            let password = try XCTUnwrap(window.contentViewController as? PasswordViewController)
            password.passwordTextField.stringValue = "test-password"
            switch remaining {
            case .none: break
            case .wallet: agent.open()
            case .approval:
                agent.process(route: .approval(workflowVersion: ExtensionBridge.workflowVersion,
                    handle: second.key.handle, nativeDeliveryNonce: second.key.nativeDeliveryNonce))
                await waitForScheduledWait(expiry, count: 2)
            }

            if stored {
                await waitForScheduledWait(observation, count: 1)
                first.store.snapshot = try ownedSnapshot(first, phase: .responded)
                observation.resume(0)
            } else {
                first.clock.advanceUptime(by: 300_000_000_000)
                expiry.resume(0)
            }
            await waitForState(first.coordinator, .finished)
            XCTAssertTrue(first.coordinator.expiredWhileWaiting)
            agent.applicationDidBecomeActive()
            XCTAssertEqual(window.isVisible, remaining != .none)
            XCTAssertEqual(password.passwordTextField.stringValue, remaining == .none ? "" : "test-password")
            password.actionButtonTapped(password.okButton as Any)
            switch remaining {
            case .none:
                XCTAssertNil(access.session)
                XCTAssertFalse(access.hasLocked)
                XCTAssertFalse(password.okButton.isEnabled)
            case .approval:
                await waitForState(second.coordinator, .reviewing)
                XCTAssertTrue(access.validateCurrentAccess())
                second.store.rejectHandler = { _, _, _ in .persisted }
                second.coordinator.reject()
                await waitForState(second.coordinator, .finished)
            case .wallet:
                XCTAssertTrue(access.validateCurrentAccess())
                XCTAssertTrue(NSApp.windows.contains {
                    !prior.contains(ObjectIdentifier($0)) && $0.isVisible && $0.contentViewController is AccountsListViewController
                })
            }
            withExtendedLifetime(agent) {}
        }
    }

    func testExpiredApprovalDiscardsBiometricSuccessBeforeAndAfterExpiryCallbackAndDuringFinalRead() async throws {
        enum Expiration: CaseIterable { case timerFirst, callbackFirst, finalRead }
        for expiration in Expiration.allCases {
            let expiry = ScheduledWaits()
            defer { expiry.resumeAll() }
            let fixture = try startupApproval(expiry: expiry)
            let clock = fixture.clock
            let credentials = authenticationCredentials()
            let access = WalletAccessController(credentials: credentials)
            let gate = TestGate<Void>()
            defer { gate.resolve(()) }
            let entered = expectation(description: "Authentication started")
            let returned = expectation(description: "Late authentication returned")
            let cancelled = expiration == .timerFirst ? expectation(description: "Authentication cancelled") : nil
            let reads = LockedTestValue(0)
            let expiresDuringRead = expiration == .finalRead
            let agent = Agent(approvalInbox: ApprovalInbox(), credentialDependencies: .init(
                credentials: credentials, attemptBiometrics: { _, challenge in
                    let grant = challenge.issueGrant(for: challenge.authorityID, credentialIdentity: .init(status: {
                        if reads.increment() == 3, expiresDuringRead { clock.advanceUptime(by: 300_000_000_000) }
                        return .current
                    }))
                    return await withTaskCancellationHandler {
                        entered.fulfill()
                        await gate.wait()
                        returned.fulfill()
                        return grant.map { WalletAuthenticationResult.granted($0) }
                    } onCancel: { cancelled?.fulfill() }
                }, access: access
            ), makeApprovalCoordinator: { _, _ in fixture.coordinator })
            startApproval(fixture, in: agent)
            await waitForScheduledWait(expiry, count: 1)
            await fulfillment(of: [entered], timeout: 2)
            let generation = access.generation
            if !expiresDuringRead { clock.advanceUptime(by: 300_000_000_000) }
            if let cancelled {
                expiry.resume(0)
                await waitForState(fixture.coordinator, .finished)
                await fulfillment(of: [cancelled], timeout: 2)
            }
            gate.resolve(())
            await fulfillment(of: [returned], timeout: 2)
            await expectEventually { access.generation != generation || access.session != nil }
            XCTAssertEqual(access.generation, generation + 1)
            XCTAssertNil(access.session)
            XCTAssertTrue(access.isLocked)
            XCTAssertFalse(access.hasLocked)
            XCTAssertEqual(reads.value, expiresDuringRead ? 3 : 1)
            expiry.resume(0)
            await waitForState(fixture.coordinator, .finished)
            XCTAssertNil(access.session)
            withExtendedLifetime(agent) {}
        }
    }

    func testFailedApprovalHandoffOffersRetryOrCancellationWithoutAnotherRoute() async throws {
        enum Outcome: CaseIterable { case retry, cancel, expire, expireWithWalletOpen }
        for outcome in Outcome.allCases {
            let clock = TestClock(uptimeNanoseconds: 0)
            let expiryWaits = ScheduledWaits()
            defer { expiryWaits.resumeAll() }
            let authorityID = NativeApprovalTestAuthorization.authorityID
            let fixture = try makeFixture(clock: clock, environment: nativeApprovalEnvironmentForTesting(
                now: { clock.date }, monotonicClock: { clock.instant }, authorityID: authorityID,
                uptime: { Double(clock.uptimeNanoseconds) / 1_000_000_000 },
                wait: { _ in try? await TestDeferred<Void>().value() },
                waitForAuthenticationExpiry: { await expiryWaits.wait(UInt64($0 * 1_000_000_000)) },
                prepare: { binding, _ in self.approvalPreparation(binding) }
            ))
            let credentials = authenticationCredentials()
            let access = WalletAccessController(credentials: credentials)
            let challenge = WalletAuthenticationChallenge(authorityID: authorityID,
                purpose: .walletAccess(UUID()), deadline: .now + .seconds(150))
            let remainingSuccessfulReads = LockedTestValue<Int?>(nil)
            let grant = try XCTUnwrap(challenge.issueGrant(for: authorityID, credentialIdentity: .init(status: {
                remainingSuccessfulReads.withValue { remaining in
                    guard let count = remaining else { return .current }
                    guard count > 0 else { return .unavailable }
                    remaining = count - 1
                    return .current
                }
            })))
            let session = try XCTUnwrap(credentials.accessSession(authorization: grant))
            XCTAssertTrue(access.beginAuthentication(onCancelled: { _ in }).complete(session))
            let agent = Agent(approvalInbox: ApprovalInbox(), credentialDependencies: .init(
                credentials: credentials, attemptBiometrics: { _, _ in XCTFail("Access is already unlocked"); return nil },
                access: access
            ), makeApprovalCoordinator: { _, _ in fixture.coordinator })
            let originalWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
            var rejections = 0
            fixture.store.rejectHandler = { _, _, _ in rejections += 1; return .persisted }
            defer {
                fixture.coordinator.onEvent = nil
                fixture.coordinator.reject()
                NSApp.windows.filter { !originalWindows.contains(ObjectIdentifier($0)) }.forEach { $0.close() }
            }
            agent.start(openOnLaunch: false, runtimeIdentity: .init(
                instanceIdentifier: fixture.runtime, processIdentifier: 42,
                bundlePath: "/tmp/Big Wallet.app", version: .init(marketing: "1.0.99", build: "148"),
                workflowVersion: ExtensionBridge.workflowVersion,
                launchedAt: Date(timeIntervalSince1970: 1_800_000_000)
            ))
            remainingSuccessfulReads.value = 1
            agent.process(route: .approval(workflowVersion: ExtensionBridge.workflowVersion,
                handle: fixture.key.handle, nativeDeliveryNonce: fixture.key.nativeDeliveryNonce))
            await waitForState(fixture.coordinator, .awaitingAuthentication)
            let window = try XCTUnwrap(NSApp.windows.first {
                !originalWindows.contains(ObjectIdentifier($0)) && $0.isVisible && $0.contentViewController is WaitingViewController
            })
            let unavailable = try XCTUnwrap(window.contentViewController as? WaitingViewController)
            XCTAssertEqual(unavailable.okButton.title, Strings.tryAgain)
            XCTAssertTrue(access.session === session)
            XCTAssertEqual(rejections, 0)
            if outcome == .expire || outcome == .expireWithWalletOpen {
                await waitForScheduledWait(expiryWaits, count: 1)
                if outcome == .expireWithWalletOpen { agent.open() }
                clock.advance(to: clock.date.addingTimeInterval(301))
                expiryWaits.resume(0)
                await waitForState(fixture.coordinator, .finished)
                let retries = NSApp.windows.filter {
                    !originalWindows.contains(ObjectIdentifier($0)) && $0.isVisible &&
                        $0.contentViewController is WaitingViewController
                }
                XCTAssertEqual(retries.count, outcome == .expireWithWalletOpen ? 1 : 0)
                XCTAssertEqual(rejections, 0)
                remainingSuccessfulReads.value = nil
                if outcome == .expireWithWalletOpen {
                    let retry = try XCTUnwrap(retries.first?.contentViewController as? WaitingViewController)
                    retry.actionButtonTapped(retry.okButton as Any)
                    XCTAssertTrue(NSApp.windows.contains {
                        !originalWindows.contains(ObjectIdentifier($0)) && $0.isVisible &&
                            $0.contentViewController is AccountsListViewController
                    })
                } else {
                    XCTAssertFalse(unavailable.okButton.isEnabled)
                    unavailable.actionButtonTapped(unavailable.okButton as Any)
                    XCTAssertFalse(window.isVisible)
                }
                withExtendedLifetime(agent) {}
                continue
            }
            remainingSuccessfulReads.value = nil
            if outcome == .retry {
                unavailable.actionButtonTapped(unavailable.okButton as Any)
                await waitForState(fixture.coordinator, .reviewing)
                XCTAssertFalse(window.isVisible)
                XCTAssertTrue(NSApp.windows.contains {
                    !originalWindows.contains(ObjectIdentifier($0)) && $0.isVisible &&
                        $0.contentViewController is NativeAccountSelectionViewController
                })
                fixture.coordinator.reject()
            } else {
                window.close()
            }
            await waitForState(fixture.coordinator, .finished)
            XCTAssertEqual(rejections, 1)
            XCTAssertEqual(fixture.store.recordCount, 1)
            XCTAssertTrue(access.session === session)
            withExtendedLifetime(agent) {}
        }
    }

    func testFailedAuthenticationHandoffReusesActiveApprovalOnRetry() async throws {
        let fixture = try makeFixture()
        start(fixture)
        await waitForState(fixture.coordinator, .awaitingAuthentication)
        let approval = Agent.ActiveApproval(coordinator: fixture.coordinator, access: try unlockedWalletAccessForTesting())
        var inbox = ApprovalInbox<Agent.ActiveApproval>()
        XCTAssertTrue(inbox.register(fixture.coordinator))
        XCTAssertTrue(inbox.activate(approval, for: fixture.key))
        let status = LockedTestValue(WalletCredentialIdentity.Status.current)
        let authorityID = NativeApprovalTestAuthorization.authorityID
        let challenge = WalletAuthenticationChallenge(authorityID: authorityID,
            purpose: .walletAccess(UUID()), deadline: .now + .seconds(150))
        let grant = try XCTUnwrap(challenge.issueGrant(for: authorityID,
            credentialIdentity: .init(status: { status.value })))
        let access = try XCTUnwrap(grant.accessSession(authorityID: authorityID))

        status.value = .unavailable
        fixture.coordinator.resumeAfterAuthentication(authorization: access)
        XCTAssertTrue(fixture.coordinator.isAwaitingAuthentication)
        XCTAssertNil(approval.windowController)

        var authenticationAttempts = 0
        let agent = Agent(approvalInbox: inbox, credentialDependencies: .init(
            credentials: authenticationCredentials(),
            attemptBiometrics: { _, challenge in
                authenticationAttempts += 1
                return .granted(NativeApprovalTestAuthorization.grant(challenge))
            }
        ))
        fixture.coordinator.onEvent = { [weak agent, weak coordinator = fixture.coordinator] event in
            if case .presentationChanged = event, let coordinator {
                agent?.renderCurrentPresentation(for: coordinator.handle, coordinator: coordinator)
            }
        }
        defer { fixture.coordinator.onEvent = nil; approval.windowController?.close() }

        agent.start(openOnLaunch: false)
        await waitForState(fixture.coordinator, .reviewing)
        let window = try XCTUnwrap(approval.windowController)
        let review = try presentedReview(fixture.coordinator)
        XCTAssertTrue(window.contentViewController is NativeAccountSelectionViewController)
        agent.process(route: .approval(workflowVersion: ExtensionBridge.workflowVersion,
            handle: fixture.key.handle, nativeDeliveryNonce: fixture.key.nativeDeliveryNonce))
        XCTAssertTrue(approval.windowController === window)
        XCTAssertTrue(try presentedReview(fixture.coordinator) === review)
        XCTAssertEqual(authenticationAttempts, 1)

        fixture.store.rejectHandler = { _, _, _ in .persisted }
        fixture.coordinator.reject(review: review)
        await waitForState(fixture.coordinator, .finished)
    }


    func testOldestApprovalWindowCanBeFrontmostWithoutClosingNewer() async throws {
        var inbox = ApprovalInbox<WalletWindowController>()
        let olderKey = approvalKey(id: 340)
        let newerKey = approvalKey(id: 341)
        let olderWindow = TrackingWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 320, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let newerWindow = TrackingWindow(
            contentRect: NSRect(x: -9_700, y: -10_000, width: 320, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        olderWindow.contentViewController = NSViewController()
        newerWindow.contentViewController = NSViewController()
        let older = WalletWindowController(window: olderWindow)
        let newer = WalletWindowController(window: newerWindow)
        older.showWindow(nil)
        newer.showWindow(nil)
        defer {
            olderWindow.close()
            newerWindow.close()
        }
        olderWindow.resetActivationCount()
        newerWindow.resetActivationCount()

        for (key, id, controller) in [
            (newerKey, 341, newer),
            (olderKey, 340, older),
        ] {
            let fixture = try makeFixture(key: key, createdAt: TimeInterval(id))
            XCTAssertTrue(inbox.register(fixture.coordinator))
            start(fixture)
            await waitForState(fixture.coordinator, .awaitingAuthentication)
            XCTAssertTrue(inbox.activate(controller, for: key))
        }
        let selected = try XCTUnwrap(inbox.oldestActive { approval in
            guard let window = approval.window else { return false }
            return Window.isVisibleContentWindow(window)
        })

        Window.reactivateWindow(selected.value)

        XCTAssertEqual(selected.key, olderKey)
        XCTAssertGreaterThan(olderWindow.activationCount, 0)
        XCTAssertEqual(newerWindow.activationCount, 0)
        XCTAssertTrue(newerWindow.isVisible)
    }


    func testFailedDockHandoffCanRetryOrCancelAfterApprovalWasRejected() async throws {
        var needsAccess = true
        var launches = 0
        var events = [StartupCredentialCoordinator.Event]()
        let flow = StartupCredentialCoordinator(dependencies: .init(
            credentials: authenticationCredentials(password: nil), canCreatePassword: false,
            openDock: { launches += 1; return false }
        ), needsAccess: { needsAccess }) { event in
            events.append(event)
            if event == .setupRequiredInDockApp { needsAccess = false }
        }
        defer { flow.cancel() }
        flow.requestAccess()
        for attempt in 1...2 {
            await expectEventually {
                launches == attempt && (flow.windowController?.contentViewController as? WaitingViewController)?.okButton.title == Strings.tryAgain
            }
            let retry = try XCTUnwrap(flow.windowController?.contentViewController as? WaitingViewController)
            XCTAssertFalse(flow.dismissUnneededAuthentication())
            XCTAssertTrue(retry.okButton.isEnabled)
            if attempt == 1 { retry.actionButtonTapped(retry.okButton as Any) }
            else { flow.windowController?.close() }
        }
        XCTAssertEqual(launches, 2)
        XCTAssertEqual(events, [.setupRequiredInDockApp, .setupRequiredInDockApp, .cancelled])
        XCTAssertNil(flow.windowController)
    }

    func testAmbientMissingPasswordRejectsApprovalBeforeOnboarding() async throws {
        let fixture = try makeFixture()
        start(fixture)
        await waitForState(fixture.coordinator, .awaitingAuthentication)
        var inbox = ApprovalInbox<Agent.ActiveApproval>()
        XCTAssertTrue(inbox.register(fixture.coordinator))
        var rejections = 0
        fixture.store.rejectHandler = { _, _, _ in
            rejections += 1
            return .persisted
        }
        var dockLaunches = 0
        let agent = Agent(approvalInbox: inbox, credentialDependencies: .init(
            credentials: authenticationCredentials(password: nil), canCreatePassword: false,
            attemptBiometrics: { _, _ in XCTFail("A missing credential must not authenticate"); return nil },
            openDock: {
                XCTAssertFalse(fixture.coordinator.isAwaitingAuthentication)
                dockLaunches += 1
                return true
            }
        ))
        agent.start(openOnLaunch: false)
        await waitForState(fixture.coordinator, .finished)
        await waitForCondition { dockLaunches == 1 }
        XCTAssertEqual(rejections, 1)

        var events = [StartupCredentialCoordinator.Event]()
        let startup = StartupCredentialCoordinator(
            dependencies: .init(credentials: authenticationCredentials(password: nil), canCreatePassword: true,
                attemptBiometrics: { _, _ in XCTFail("Setup must not authenticate"); return nil },
                openDock: { XCTFail("The dock app owns setup"); return false }),
            onEvent: { events.append($0) }
        )
        defer { startup.cancel() }
        startup.requestAccess()
        XCTAssertTrue(startup.windowController?.contentViewController is WelcomeViewController)
        XCTAssertTrue(events.isEmpty)
    }


    func testBackgroundRetryExpiresWithoutActivatingAnotherApproval() async throws {
        try await assertBackgroundExpiryPreservesFocus(during: .paused)
    }

    func testBackgroundReviewExpiresWithoutActivatingAnotherApproval() async throws {
        try await assertBackgroundExpiryPreservesFocus(during: .reviewing)
    }

    func testBackgroundReviewPreparationExpiresWithoutActivatingAnotherApproval() async throws {
        try await assertBackgroundExpiryPreservesFocus(during: .loading)
    }

    func testStoredExpiryPreservesFocusDuringReviewAndPreparation() async throws {
        try await assertBackgroundExpiryPreservesFocus(during: .loading, stored: true)
        try await assertBackgroundExpiryPreservesFocus(during: .reviewing, stored: true)
    }

    func testBackgroundAccessHandoffExpiresWithoutActivatingAnotherApproval() async throws {
        try await assertBackgroundExpiryPreservesFocus(during: .awaitingAuthentication)
    }

    private func assertBackgroundExpiryPreservesFocus(during phase: NativeApprovalCoordinator.Phase, stored: Bool = false) async throws {
        let access = try unlockedWalletAccessForTesting()
        let other = try makeFixture(key: approvalKey(id: 101))
        start(other)
        await waitForState(other.coordinator, .awaitingAuthentication)
        let otherApproval = Agent.ActiveApproval(coordinator: other.coordinator, access: access)
        let otherWindow = TrackingWindow(contentRect: NSRect(x: -9_700, y: -10_000, width: 320, height: 320),
                                         styleMask: [.titled], backing: .buffered, defer: false)
        otherWindow.contentViewController = NSViewController()
        otherApproval.windowController = WalletWindowController(window: otherWindow)
        var inbox = ApprovalInbox<Agent.ActiveApproval>()
        XCTAssertTrue(inbox.register(other.coordinator))
        XCTAssertTrue(inbox.activate(otherApproval, for: other.key))

        let clock = TestClock(uptimeNanoseconds: 0)
        let waits = ScheduledWaits()
        defer { waits.resumeAll() }
        let fixture = try makeFixture(clock: clock, environment: nativeApprovalEnvironmentForTesting(
            now: { clock.date }, monotonicClock: { clock.instant }, authorityID: NativeApprovalTestAuthorization.authorityID,
            wait: waits.wait, prepare: { binding, _ in
                if phase == .loading { await waits.wait(0) }
                return self.approvalPreparation(binding)
            },
            attemptNativeDecision: { consent in
                consent.invalidateAuthorization()
                return .reviewRequired
            }
        ))
        start(fixture)
        await waitForState(fixture.coordinator, .awaitingAuthentication)
        let (agent, _, window) = try attachApprovalWindow(to: fixture, access: access, inbox: inbox)
        defer { fixture.coordinator.onEvent = nil; window.close(); otherWindow.close() }
        if phase != .awaitingAuthentication {
            fixture.coordinator.resumeAfterAuthentication(authorization: NativeApprovalTestAuthorization.accessSession())
            await waitForScheduledWait(waits, count: 1)
        }
        if phase == .paused {
            fixture.coordinator.approveAccounts([], ethereumNetwork: nil, review: try presentedReview(fixture.coordinator))
            await waitForState(fixture.coordinator, .paused)
        }
        XCTAssertEqual(fixture.coordinator.phase, phase)
        otherWindow.makeKeyAndOrderFront(nil)
        otherWindow.resetActivationCount()
        XCTAssertFalse(window.isKeyWindow)
        XCTAssertTrue(Window.isVisibleContentWindow(otherWindow))
        if phase == .awaitingAuthentication {
            let authorityID = NativeApprovalTestAuthorization.authorityID
            let challenge = WalletAuthenticationChallenge(authorityID: authorityID, purpose: .walletAccess(UUID()),
                                                          deadline: .now + .seconds(150))
            let checkingAccess = LockedTestValue(false)
            let grant = try XCTUnwrap(challenge.issueGrant(for: authorityID, credentialIdentity: .init(status: {
                if checkingAccess.value { clock.advanceUptime(by: 300_000_000_000) }
                return .current
            })))
            let session = try XCTUnwrap(grant.accessSession(authorityID: authorityID))
            checkingAccess.value = true
            fixture.coordinator.resumeAfterAuthentication(authorization: session)
        } else if phase == .paused {
            clock.setDate(clock.date.addingTimeInterval(300))
            NotificationCenter.default.post(name: .NSSystemClockDidChange, object: nil)
        } else {
            if stored { fixture.store.snapshot = try ownedSnapshot(fixture, phase: .responded) }
            else { clock.setDate(clock.date.addingTimeInterval(300)) }
            waits.resume(0)
        }
        await waitForState(fixture.coordinator, .finished)
        XCTAssertTrue(fixture.coordinator.expiredWhileWaiting)
        XCTAssertFalse(window.isVisible)
        XCTAssertTrue(otherWindow.isVisible)
        XCTAssertEqual(otherWindow.activationCount, 0)
        withExtendedLifetime(agent) {}
    }

    func testFinishedApprovalAlwaysClosesExistingWindow() async {
        XCTAssertEqual(Agent.ActiveApproval.finishedApprovalWindowAction(
            windowNumber: nil,
            isVisible: true,
            isMiniaturized: false
        ), .none)
        XCTAssertEqual(Agent.ActiveApproval.finishedApprovalWindowAction(
            windowNumber: 42,
            isVisible: false,
            isMiniaturized: false
        ), .close)
        XCTAssertEqual(Agent.ActiveApproval.finishedApprovalWindowAction(
            windowNumber: 42,
            isVisible: true,
            isMiniaturized: false
        ), .closeAndActivate)
        XCTAssertEqual(Agent.ActiveApproval.finishedApprovalWindowAction(
            windowNumber: 42,
            isVisible: false,
            isMiniaturized: true
        ), .closeAndActivate)
    }


    func testTransactionApprovalDescriptionShowsFullRecipient() async throws {
        let destination = "0x1234567890abcdef1234567890abcdef12345678"
        let chain = try XCTUnwrap(AuthorityTestNetworks.ethereum)
        let transaction = WalletDomain.TransactionDraft(
            from: "0x0000000000000000000000000000000000000001",
            to: destination,
            value: "0xde0b6b3a7640000",
            data: "0x"
        )

        let description = ApproveTransactionViewController.approvalDescription(
            transaction: transaction,
            network: .init(network: chain, source: .fallback),
            price: nil
        )

        XCTAssertTrue(description.hasPrefix("🌐 0x1 · \(chain.name)\n\n\(Strings.to): \(destination)\n\n1 ETH"))
        XCTAssertTrue(description.contains("\(Strings.fee):"))
        XCTAssertTrue(description.contains("\(Strings.gasPrice):"))
    }


    func testTransactionApprovalDescriptionPreservesContractData() async throws {
        let chain = try XCTUnwrap(AuthorityTestNetworks.ethereum)
        let transaction = WalletDomain.TransactionDraft(
            from: "0x0000000000000000000000000000000000000001",
            to: "",
            value: "0x0",
            data: "0x6000"
        )

        let description = ApproveTransactionViewController.approvalDescription(
            transaction: transaction,
            network: .init(network: chain, source: .fallback),
            price: nil
        )

        XCTAssertTrue(description.contains("\(Strings.data): 0x6000"))
        XCTAssertTrue(description.contains("\(Strings.to): \(Strings.contractCreation)"))
    }

    func testAddNetworkApprovalDisclosesCurrencyScaleAndChainIdentity() {
        let network = EthereumNetworkFromDapp(chainId: "0x1234", rpcUrls: ["https://rpc.example"], blockExplorerUrls: [],
            nativeCurrency: .init(decimals: 24, name: "Ether", symbol: "ETH"), chainName: "Custom")
        let origin = "https://wallet.example:8443"
        let description = Agent.ActiveApproval.chainApprovalDescription(network, origin: origin)
        XCTAssertTrue(description.hasPrefix(origin + "\n\nCustom\n\n"))
        XCTAssertTrue(description.contains("\(Strings.chainID): 0x1234"))
        XCTAssertTrue(description.contains("\(Strings.currencySymbol): ETH"))
        XCTAssertTrue(description.contains("\(Strings.currencyDecimals): 24"))
        XCTAssertTrue(description.contains("https://rpc.example"))
    }

    func testAddNetworkApprovalKeepsUntrustedTextWithinItsFields() {
        let network = EthereumNetworkFromDapp(chainId: "0x1234", rpcUrls: ["https://rpc.example"], blockExplorerUrls: [],
            nativeCurrency: .init(decimals: 24, name: "Ether", symbol: "ETH\r\n\(Strings.rpc): https://fake.example\u{202e}"),
            chainName: "Custom\u{2028}\(Strings.chainID): 0x1\u{2066}")

        let fields = Agent.ActiveApproval.chainApprovalDescription(network, origin: "https://wallet.example")
            .components(separatedBy: "\n\n")

        XCTAssertEqual(fields, [
            "https://wallet.example",
            "Custom\\n\(Strings.chainID): 0x1",
            "\(Strings.chainID): 0x1234",
            "\(Strings.currencySymbol): ETH\(Strings.rpc): https://fake.example",
            "\(Strings.currencyDecimals): 24",
            "\(Strings.rpc): https://rpc.example",
        ])
        XCTAssertTrue(fields.allSatisfy { !$0.contains("\n") && !$0.contains("\r") })
    }


    func testApprovalWindowContextSurvivesContentReplacement() async throws {
        let windowController = try XCTUnwrap(
            NSStoryboard.main.instantiateController(
                withIdentifier: "initial"
            ) as? WalletWindowController
        )
        XCTAssertNil(windowController.approvalPeer)

        windowController.approvalPeer = PeerMeta(title: "wallet.example")
        windowController.contentViewController = NSViewController()
        windowController.contentViewController = NSViewController()

        XCTAssertEqual(windowController.approvalPeer?.name, "wallet.example")
    }


    func testWalletImportPreservesMainLayout() async throws {
        let windowController = try XCTUnwrap(
            NSStoryboard.main.instantiateController(
                withIdentifier: "initial"
            ) as? WalletWindowController
        )
        let controller = ImportViewController.with(access: NativeWalletAccess(try unlockedWalletAccessForTesting()))
        windowController.contentViewController = controller
        controller.viewWillAppear()
        controller.view.layoutSubtreeIfNeeded()

        XCTAssertEqual(controller.view.frame.size, NSSize(width: 250, height: 350))
        XCTAssertEqual(
            try titleTopSpacing(controller.titleTextField, in: controller.view),
            24
        )
        XCTAssertEqual(controller.textField.frame.size, NSSize(width: 190, height: 150))
        XCTAssertFalse(controller.view.subviews.contains {
            ($0 as? NSTextField)?.stringValue == "wallet.example"
        })
    }


    func testApprovalPasswordPreservesMainLayout() async throws {
        let windowController = try XCTUnwrap(
            NSStoryboard.main.instantiateController(
                withIdentifier: "initial"
            ) as? WalletWindowController
        )
        windowController.approvalPeer = PeerMeta(title: "wallet.example")
        let controller = PasswordViewController.with(
            configuration: .init(mode: .enter, reason: .approveTransaction), beginAction: { true }
        ) { _ in }
        windowController.contentViewController = controller
        controller.viewWillAppear()
        controller.view.layoutSubtreeIfNeeded()

        XCTAssertEqual(controller.view.frame.size, NSSize(width: 250, height: 350))
        XCTAssertEqual(
            try titleTopSpacing(controller.titleLabel, in: controller.view),
            24
        )
        XCTAssertEqual(
            controller.reasonLabel.stringValue,
            "\(Strings.to) " + AuthenticationReason.approveTransaction.title.lowercased()
        )
        XCTAssertTrue(controller.passwordTextField.stringValue.isEmpty)
        XCTAssertFalse(controller.okButton.isEnabled)
    }


    func testMessageApprovalRestoresRequesterNameWhenReplacingVisibleContent() async throws {
        let windowController = try XCTUnwrap(
            NSStoryboard.main.instantiateController(
                withIdentifier: "initial"
            ) as? WalletWindowController
        )
        let origin = "https://long-subdomain-with-a-shared-prefix.wallet.example:8443"
        windowController.approvalPeer = PeerMeta(title: origin)
        let window = try XCTUnwrap(windowController.window)
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        windowController.showWindow(nil)
        defer { window.close() }
        XCTAssertTrue(window.isVisible)
        let account = WalletAccount(
            address: "0x0000000000000000000000000000000000000001",
            coin: .ethereum,
            derivation: .default,
            derivationPath: "m/44'/60'/0'/0/0",
            publicKey: "",
            extendedPublicKey: ""
        )
        var outgoingCloses = 0
        let outgoing = WaitingViewController.with(reason: "Waiting", closeCompletion: { outgoingCloses += 1 })
        windowController.contentViewController = outgoing
        outgoing.viewDidAppear()
        let controller = ApproveViewController.with(
            subject: .signMessage,
            meta: "Review this message",
            account: account,
            walletId: "appearance-test",
            review: try nativeReviewForTesting(),
            access: NativeWalletAccess(try unlockedWalletAccessForTesting()),
            completion: { _, _ in XCTFail("Appearance does not approve a request") }
        )
        windowController.contentViewController = controller
        let requesterAppeared = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "stringValue == %@", origin),
            object: controller.peerNameLabel
        )
        await fulfillment(of: [requesterAppeared], timeout: 2)
        controller.view.layoutSubtreeIfNeeded()

        XCTAssertTrue(controller.view.window === window)
        XCTAssertEqual(controller.view.frame.size, NSSize(width: 250, height: 372))
        XCTAssertEqual(controller.peerNameLabel.stringValue, origin)
        XCTAssertEqual(controller.peerNameLabel.toolTip, origin)
        XCTAssertEqual(controller.peerNameLabel.lineBreakMode, .byTruncatingMiddle)
        XCTAssertTrue(controller.peerNameLabel.isSelectable)
        let requesterRow = try XCTUnwrap(controller.peerNameLabel.superview as? NSStackView)
        XCTAssertFalse(requesterRow.isHidden)
        XCTAssertEqual(requesterRow.arrangedSubviews.count, 1)
        XCTAssertTrue(requesterRow.arrangedSubviews.first === controller.peerNameLabel)
        XCTAssertEqual(
            try titleTopSpacing(controller.titleLabel, in: controller.view),
            46
        )
        XCTAssertTrue(controller.metaTextView.string.hasSuffix("Review this message"))
        controller.invalidateNativeApprovalReview()
        withExtendedLifetime(outgoing) { window.close() }
        XCTAssertEqual(outgoingCloses, 0)
    }

    func testCancelledSigningAuthenticationRestoresTheSameReviewAndRequiresANewChallenge() async throws {
        var finalizations = 0
        var rejections = 0
        let fixture = try messageApprovalFixture { _ in finalizations += 1; return .responseReady }
        fixture.store.rejectHandler = { _, _, _ in rejections += 1; return .persisted }
        let first = TestGate<Void>()
        defer { first.resolve(()) }
        let entered = expectation(description: "First signing authentication entered")
        var challenges = [WalletAuthenticationChallenge]()
        start(fixture)
        await waitForState(fixture.coordinator, .awaitingAuthentication)
        let (agent, _, window) = try attachApprovalWindow(to: fixture, authenticate: { _, _, challenge, _ in
            challenges.append(challenge)
            if challenges.count == 1 {
                entered.fulfill()
                await first.wait()
                return .cancelled
            }
            if challenges.count == 2 { return .interactionUnavailable }
            guard let grant = challenge.issueGrant(for: challenge.authorityID, credentialIdentity: .init(status: { .current })) else { return .failed }
            return .granted(grant)
        })
        defer { withExtendedLifetime(agent) {}; fixture.coordinator.onEvent = nil; window.close() }
        fixture.coordinator.resumeAfterAuthentication(authorization: NativeApprovalTestAuthorization.accessSession())
        await waitForState(fixture.coordinator, .reviewing)
        let review = try presentedReview(fixture.coordinator)
        let controller = try XCTUnwrap(window.contentViewController as? ApproveViewController)
        controller.actionButtonTapped(controller.okButton as Any)
        controller.actionButtonTapped(controller.okButton as Any)
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertFalse(controller.okButton.isEnabled)
        XCTAssertFalse(controller.cancelButton.isEnabled)
        XCTAssertEqual(challenges.count, 1)
        first.resolve(())
        await expectEventually { controller.okButton.isEnabled }
        XCTAssertTrue(window.contentViewController === controller)
        XCTAssertTrue(try presentedReview(fixture.coordinator) === review)
        XCTAssertTrue(controller.cancelButton.isEnabled)
        XCTAssertEqual(finalizations, 0)
        XCTAssertEqual(rejections, 0)
        XCTAssertFalse(challenges[0].isPending(for: challenges[0].authorityID))
        XCTAssertEqual(controller.okButton.title, Strings.ok)
        controller.actionButtonTapped(controller.okButton as Any)
        await expectEventually { controller.okButton.isEnabled && controller.okButton.title == Strings.tryAgain }
        XCTAssertEqual(controller.titleLabel.stringValue, Strings.failedToVerify)
        XCTAssertTrue(try presentedReview(fixture.coordinator) === review)
        XCTAssertEqual(finalizations, 0)
        XCTAssertEqual(rejections, 0)
        controller.actionButtonTapped(controller.okButton as Any)
        await expectEventually { finalizations == 1 }
        XCTAssertEqual(Set(challenges.map(ObjectIdentifier.init)).count, 3)
        XCTAssertEqual(rejections, 0)
    }

    func testLateAuthenticationCannotRestoreAClosedReplacedLockedOrExpiredReview() async throws {
        for retirement in ["close", "replace", "lock", "expire"] {
            for returnsGrant in [false, true] {
                let clock = TestClock(uptimeNanoseconds: 0)
                var finalizations = 0
                let fixture = try messageApprovalFixture(clock: clock) { _ in finalizations += 1; return .responseReady }
                fixture.store.rejectHandler = { _, _, _ in .persisted }
                let accessFixture = WalletAccessTestFixture(authorityID: NativeApprovalTestAuthorization.authorityID)
                let access = try accessFixture.unlock()
                let gate = TestGate<Void>()
                let entered = expectation(description: "Authentication entered before \(retirement)")
                let returned = expectation(description: "Authentication returned after \(retirement)")
                defer { gate.resolve(()) }
                start(fixture)
                await waitForState(fixture.coordinator, .awaitingAuthentication)
                let (agent, _, window) = try attachApprovalWindow(to: fixture, access: accessFixture.access, authenticate: { _, _, challenge, _ in
                    let grant = returnsGrant ? challenge.issueGrant(for: challenge.authorityID, credentialIdentity: .init(status: { .current })) : nil
                    entered.fulfill()
                    await gate.wait()
                    returned.fulfill()
                    return grant.map(WalletAuthenticationResult.granted) ?? .cancelled
                })
                defer { withExtendedLifetime(agent) {}; fixture.coordinator.onEvent = nil; window.close() }
                fixture.coordinator.resumeAfterAuthentication(authorization: access)
                await waitForState(fixture.coordinator, .reviewing)
                let review = try presentedReview(fixture.coordinator)
                let controller = try XCTUnwrap(window.contentViewController as? ApproveViewController)
                controller.actionButtonTapped(controller.okButton as Any)
                await fulfillment(of: [entered], timeout: 3)
                switch retirement {
                case "close": window.close()
                case "replace":
                    review.invalidate()
                    window.contentViewController = WaitingViewController.with(reason: "replacement")
                case "lock": accessFixture.access.lock(reason: .systemSleep)
                default:
                    clock.setDate(review.request.admissionDeadline)
                    clock.advanceUptime(by: 900_000_000_000)
                }
                gate.resolve(())
                await fulfillment(of: [returned], timeout: 3)
                await Task.yield()
                XCTAssertFalse(controller.okButton.isEnabled)
                XCTAssertEqual(finalizations, 0)
            }
        }
    }

    func testReturningToReviewPreservesTheSelectedSolanaClusterAndExplicitRejection() throws {
        let review = try nativeReviewForTesting()
        defer { review.invalidate() }
        let account = WalletAccount(address: WalletCoreProxyTestVectors.solanaAddressFromPublicKey, coin: .solana,
            derivation: .default, derivationPath: "m/44'/501'/0'/0'", publicKey: "", extendedPublicKey: "")
        var selections = [Solana.Cluster?]()
        var rejections = 0
        let controller = ApproveViewController.with(subject: .approveTransaction, meta: "Cluster review",
            account: account, walletId: "cluster", solanaClusterOptions: .init(suggestedCluster: .devnet, availableClusters: [.devnet]),
            review: review, access: NativeWalletAccess(try unlockedWalletAccessForTesting())) { _, decision in
                switch decision {
                case .approved(let cluster): selections.append(cluster)
                case .rejected: rejections += 1
                }
            }
        _ = controller.view
        controller.actionButtonTapped(controller.okButton as Any)
        XCTAssertTrue(controller.resumeReview(after: .cancelled))
        controller.actionButtonTapped(controller.okButton as Any)
        XCTAssertEqual(selections, [.devnet, .devnet])
        XCTAssertTrue(controller.resumeReview(after: .cancelled))
        controller.cancelButtonTapped(controller.cancelButton)
        controller.cancelButtonTapped(controller.cancelButton)
        XCTAssertEqual(rejections, 1)
        XCTAssertFalse(controller.resumeReview(after: .cancelled))
    }


    func testApprovalHostingSheetPreservesMainContentAndSize() async throws {
        let windowController = try XCTUnwrap(
            NSStoryboard.main.instantiateController(
                withIdentifier: "initial"
            ) as? WalletWindowController
        )
        windowController.approvalPeer = PeerMeta(title: "wallet.example")
        let controller = NSViewController()
        controller.view = NSView()
        windowController.contentViewController = controller

        let sheet = controller.makeHostingWindow(content: EmptyView())

        XCTAssertTrue(sheet.contentView is NSHostingView<EmptyView>)
        XCTAssertEqual(
            sheet.contentRect(forFrameRect: sheet.frame).size,
            NSSize(width: 300, height: 400)
        )
    }


    func testApprovalAlertPreservesAccessoryAndParentSheet() async throws {
        let windowController = try XCTUnwrap(
            NSStoryboard.main.instantiateController(
                withIdentifier: "initial"
            ) as? WalletWindowController
        )
        windowController.approvalPeer = PeerMeta(title: "wallet.example")
        let controller = NSViewController()
        controller.view = NSView()
        windowController.contentViewController = controller
        let alert = NSAlert()
        alert.messageText = "Review"
        alert.addButton(withTitle: Strings.ok)
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 230, height: 24))
        alert.accessoryView = input

        controller.presentAlert(alert) { _ in }

        XCTAssertTrue(alert.window.sheetParent === windowController.window)
        XCTAssertTrue(alert.accessoryView === input)
        XCTAssertEqual(input.frame.size, NSSize(width: 230, height: 24))
        windowController.window?.endSheet(
            alert.window,
            returnCode: .abort
        )
    }


    func testOrdinaryHostingSheetPreservesMainContentAndSize() async throws {
        let windowController = try XCTUnwrap(
            NSStoryboard.main.instantiateController(
                withIdentifier: "initial"
            ) as? WalletWindowController
        )
        let controller = NSViewController()
        controller.view = NSView()
        windowController.contentViewController = controller

        let sheet = controller.makeHostingWindow(content: EmptyView())

        XCTAssertTrue(sheet.contentView is NSHostingView<EmptyView>)
        XCTAssertEqual(
            sheet.contentRect(forFrameRect: sheet.frame).size,
            NSSize(width: 300, height: 400)
        )
    }


    func testSuspendedFinalizationSurvivesCloseAndRecoveryBudget() async throws {
        let finalizer = TestGate<NativeApprovalOperation.Result>()
        let started = expectation(description: "finalizer suspended")
        var decisions = 0
        let fixture = try makeFixture(attemptNativeDecision: { _ in
            decisions += 1
            started.fulfill()
            return await finalizer.wait()
        })
        fixture.store.rejectHandler = { _, _, _ in
            XCTFail("Closing an accepted approval must only dismiss")
            return .persisted
        }
        start(fixture)
        await waitForState(fixture.coordinator, .awaitingAuthentication)
        let (agent, approval, window) = try attachApprovalWindow(to: fixture)
        defer { fixture.coordinator.onEvent = nil; window.close(); _ = agent }
        fixture.coordinator.resumeAfterAuthentication(authorization: NativeApprovalTestAuthorization.accessSession())
        await waitForState(fixture.coordinator, .reviewing)
        let nativeReview = try presentedReview(fixture.coordinator)
        fixture.coordinator.approveAccounts([], ethereumNetwork: nil, review: nativeReview)
        await fulfillment(of: [started], timeout: 1)
        window.close()
        XCTAssertTrue(approval.isDismissed)
        fixture.clock.advance(to: fixture.clock.date.addingTimeInterval(11))
        fixture.coordinator.retryRecovery()
        fixture.coordinator.reject()
        XCTAssertEqual(fixture.coordinator.phase, .waiting)
        XCTAssertEqual(decisions, 1)
        XCTAssertEqual(fixture.store.interruptionCount, 0)
        finalizer.resolve(.responseReady)
        await waitForState(fixture.coordinator, .finished)
        XCTAssertEqual(decisions, 1)
    }


    func testFinalizerInterruptionPublishesRejectingBeforeFirstPersistenceCompletes() async throws {
        let gate = TestGate<ExtensionBridge.NativeInterruptionResult>()
        let started = expectation(description: "interruption persistence suspended")
        var decisions = 0
        let fixture = try makeFixture(attemptNativeDecision: { _ in
            decisions += 1
            return .interruptionRequired
        })
        fixture.store.interruptionHandler = {
            started.fulfill()
            return await gate.wait()
        }
        start(fixture)
        await waitForState(fixture.coordinator, .awaitingAuthentication)
        let (agent, approval, window) = try attachApprovalWindow(to: fixture)
        defer {
            fixture.coordinator.onEvent = nil
            window.close()
        }
        fixture.coordinator.resumeAfterAuthentication(authorization: NativeApprovalTestAuthorization.accessSession())
        await waitForState(fixture.coordinator, .reviewing)
        let nativeReview = try presentedReview(fixture.coordinator)
        fixture.coordinator.approveAccounts([], ethereumNetwork: nil, review: nativeReview)
        let activations = window.activationCount
        await fulfillment(of: [started], timeout: 1)

        XCTAssertEqual(fixture.coordinator.phase, .rejecting)
        XCTAssertEqual(window.activationCount, activations)
        guard case .rejecting? = fixture.coordinator.currentPresentation?.presentation else {
            gate.resolve(.interrupted)
            return XCTFail("Interruption must replace waiting before its first write settles")
        }
        let revision = fixture.coordinator.currentPresentation?.revision
        fixture.coordinator.retryRecovery()
        fixture.coordinator.reject()
        fixture.coordinator.approveAccounts([], ethereumNetwork: nil, review: nativeReview)
        XCTAssertEqual(fixture.coordinator.currentPresentation?.revision, revision)
        XCTAssertEqual(fixture.store.interruptionCount, 1)
        XCTAssertEqual(decisions, 1)

        gate.resolve(.interrupted)
        await waitForState(fixture.coordinator, .finished)
        guard case .interrupted? = fixture.coordinator.currentPresentation?.presentation else {
            return XCTFail("Expected terminal interruption")
        }
        XCTAssertEqual(fixture.store.interruptionCount, 1)
        XCTAssertEqual(decisions, 1)
        XCTAssertFalse(nativeReview.isActive)
        agent.renderCurrentPresentation(for: fixture.key.handle, coordinator: fixture.coordinator)
        XCTAssertEqual(window.activationCount, activations)
    }


    func testDismissedWindowRendersLatestRecoverySnapshotWithoutRetrying() async throws {
        let clock = TestClock(uptimeNanoseconds: 0)
        var rejecting = false
        let fixture = try makeFixture(clock: clock, environment: nativeApprovalEnvironmentForTesting(
            now: { clock.date }, authorityID: NativeApprovalTestAuthorization.authorityID, uptime: { (Double(clock.uptimeNanoseconds) / 1_000_000_000) },
            wait: { delay in
                if rejecting {
                    clock.advanceUptime(by: UInt64((Double(delay) / 1_000_000_000) * 1_000_000_000))
                    await Task.yield()
                } else {
                    try? await TestDeferred<Void>().value()
                }
            },
            prepare: { binding, _ in self.approvalPreparation(binding) }
        ))
        start(fixture)
        await waitForState(fixture.coordinator, .awaitingAuthentication)
        let (agent, approval, window) = try attachApprovalWindow(to: fixture)
        defer { fixture.coordinator.onEvent = nil; window.close() }
        fixture.coordinator.resumeAfterAuthentication(authorization: NativeApprovalTestAuthorization.accessSession())
        await waitForState(fixture.coordinator, .reviewing)
        let review = try XCTUnwrap(window.contentViewController)
        var rejections = 0
        fixture.store.rejectHandler = { _, _, _ in
            rejecting = true
            rejections += 1
            return .retryablePersistenceFailure
        }
        window.close()
        window.resetActivationCount()
        await waitForState(fixture.coordinator, .paused)
        XCTAssertTrue(approval.isDismissed)
        XCTAssertNil(window.contentViewController)
        XCTAssertTrue(review.view.isHidden)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(window.activationCount, 0)
        guard case .retryRequired? = fixture.coordinator.currentPresentation?.presentation else {
            return XCTFail("The coordinator must retain the latest hidden presentation")
        }
        let pausedRejections = rejections
        XCTAssertGreaterThan(pausedRejections, 0)
        agent.restoreOldestRecoverableApproval()
        XCTAssertFalse(approval.isDismissed)
        XCTAssertGreaterThan(window.activationCount, 0)
        XCTAssertEqual(fixture.coordinator.phase, .paused)
        XCTAssertEqual(rejections, pausedRejections)
        let recovery = try XCTUnwrap(window.contentViewController as? WaitingViewController)
        XCTAssertEqual(recovery.okButton.title, Strings.tryAgain)
        fixture.store.rejectHandler = { _, _, _ in rejections += 1; return .persisted }
        recovery.actionButtonTapped(self)
        await waitForState(fixture.coordinator, .finished)
        XCTAssertEqual(rejections, pausedRejections + 1)
        XCTAssertEqual(fixture.store.maximumOutstandingWrites, 1)
    }


    func testAccessibilityRetryRenewsAccessAndRetiredRetryCannotRenewAgain() async throws {
        let clock = TestClock(uptimeNanoseconds: 0)
        let accessClock = TestClock(uptimeNanoseconds: 0)
        var preparations = 0
        let fixture = try makeFixture(clock: clock, environment: nativeApprovalEnvironmentForTesting(
            now: { clock.date }, authorityID: NativeApprovalTestAuthorization.authorityID,
            uptime: { Double(clock.uptimeNanoseconds) / 1_000_000_000 },
            wait: { _ in try? await TestDeferred<Void>().value() },
            prepare: { binding, _ in
                preparations += 1
                if preparations == 1 { return .needsCatalog { _ in .needsCatalog { _ in .unavailable } } }
                return self.approvalPreparation(binding)
            },
            reloadWallets: { true },
            currentReviewCatalog: { reviewCatalogForTesting(action: self.accountSelectionAction()) }
        ))
        fixture.store.rejectHandler = { _, _, _ in .persisted }
        let credentials = authenticationCredentials(accessClock: { accessClock.instant })
        let scheduler = WalletAccessTestFixture.Scheduler()
        let access = WalletAccessController(credentials: credentials, expirationScheduler: scheduler,
            activityClock: { accessClock.instant })
        let attempt = access.beginAuthentication(onCancelled: { _ in })
        let grant = try XCTUnwrap(credentials.verify(password: "test-password", challenge: credentials.makeWalletAccessChallenge()))
        let session = try XCTUnwrap(credentials.accessSession(authorization: grant))
        XCTAssertTrue(attempt.complete(session))
        let originalExpiration = try XCTUnwrap(scheduler.expirations.last)
        start(fixture)
        await waitForState(fixture.coordinator, .awaitingAuthentication)
        let (agent, approval, window) = try attachApprovalWindow(to: fixture, access: access, credentials: credentials)
        defer {
            fixture.coordinator.onEvent = nil
            access.lock(reason: .idle)
            fixture.coordinator.reject()
            window.close()
            withExtendedLifetime(agent) {}
        }
        fixture.coordinator.resumeAfterAuthentication(authorization: session)
        await waitForState(fixture.coordinator, .paused)
        let recovery = try XCTUnwrap(window.contentViewController as? WaitingViewController)
        XCTAssertEqual(recovery.okButton.title, Strings.tryAgain)
        accessClock.advanceUptime(by: 899_000_000_000)
        let beforeRetry = scheduler.expirations.count

        _ = recovery.okButton.accessibilityPerformPress()

        XCTAssertEqual(scheduler.expirations.count, beforeRetry + 1)
        XCTAssertTrue(originalExpiration.cancelled)
        XCTAssertEqual(credentials.remainingAccessLifetime(session), .seconds(900))
        await waitForState(fixture.coordinator, .reviewing)
        XCTAssertEqual(preparations, 2)
        accessClock.advanceUptime(by: 2_000_000_000)
        originalExpiration.action()
        XCTAssertTrue(access.validateCurrentAccess())
        XCTAssertEqual(credentials.remainingAccessLifetime(session), .seconds(898))
        XCTAssertEqual(fixture.coordinator.phase, .reviewing)

        fixture.coordinator.reject()
        await waitForState(fixture.coordinator, .finished)
        XCTAssertTrue(approval.isRetired)
        let afterRetirement = scheduler.expirations.count
        recovery.actionButtonTapped(self)
        XCTAssertEqual(scheduler.expirations.count, afterRetirement)
        XCTAssertTrue(access.validateCurrentAccess())

        access.lock(reason: .systemSleep)
        let afterLock = scheduler.expirations.count
        recovery.actionButtonTapped(self)
        XCTAssertEqual(scheduler.expirations.count, afterLock)
        XCTAssertTrue(access.isLocked)

        let replacementAttempt = access.beginAuthentication(onCancelled: { _ in })
        let replacementGrant = try XCTUnwrap(credentials.verify(password: "test-password", challenge: credentials.makeWalletAccessChallenge()))
        let replacement = try XCTUnwrap(credentials.accessSession(authorization: replacementGrant))
        XCTAssertTrue(replacementAttempt.complete(replacement))
        let afterUnlock = scheduler.expirations.count
        recovery.actionButtonTapped(self)
        XCTAssertEqual(scheduler.expirations.count, afterUnlock)
        XCTAssertTrue(access.session === replacement)
        XCTAssertEqual(preparations, 2)
        XCTAssertEqual(fixture.coordinator.phase, .finished)
    }


    func testRepeatedDeliveryShowsWaitingDuringInitialLoad() async throws {
        let fixture = try makeFixture()
        start(fixture)
        await waitForState(fixture.coordinator, .awaitingAuthentication)
        let approval = Agent.ActiveApproval(coordinator: fixture.coordinator, access: try unlockedWalletAccessForTesting())
        var inbox = ApprovalInbox<Agent.ActiveApproval>()
        XCTAssertTrue(inbox.register(fixture.coordinator))
        XCTAssertTrue(inbox.activate(approval, for: fixture.key))
        let agent = Agent(approvalInbox: inbox, credentialDependencies: .init(access: approval.walletAccess.controller))
        fixture.coordinator.onEvent = { [weak agent, weak coordinator = fixture.coordinator] event in
            if case .presentationChanged = event, let coordinator {
                agent?.renderCurrentPresentation(for: coordinator.handle, coordinator: coordinator)
            }
        }
        let snapshot = try XCTUnwrap(fixture.store.snapshot)
        let loadGate = TestGate<ExtensionBridge.SnapshotResult>()
        let loadStarted = expectation(description: "initial approval load started")
        fixture.store.loadHandler = { _ in
            loadStarted.fulfill()
            return await loadGate.wait()
        }
        defer {
            fixture.coordinator.onEvent = nil
            fixture.store.loadHandler = nil
            fixture.store.snapshot = nil
            loadGate.resolve(.missing)
            approval.windowController?.close()
        }
        fixture.coordinator.resumeAfterAuthentication(authorization: NativeApprovalTestAuthorization.accessSession())
        await fulfillment(of: [loadStarted], timeout: 1)
        guard case .waiting? = fixture.coordinator.currentPresentation?.presentation else {
            return XCTFail("Loading must publish waiting without opening a window")
        }
        let revision = fixture.coordinator.currentPresentation?.revision
        XCTAssertNil(approval.windowController)

        let route = NativeAgentRoute.approval(
            workflowVersion: ExtensionBridge.workflowVersion,
            handle: fixture.key.handle,
            nativeDeliveryNonce: fixture.key.nativeDeliveryNonce
        )
        agent.process(route: route)
        let window = try XCTUnwrap(approval.windowController?.window)
        window.isReleasedWhenClosed = false
        XCTAssertTrue(window.isVisible)
        let waiting = try XCTUnwrap(window.contentViewController as? WaitingViewController)
        XCTAssertFalse(waiting.progressIndicator.isHidden)
        XCTAssertEqual(fixture.coordinator.currentPresentation?.revision, revision)
        agent.process(route: route)
        XCTAssertTrue(window.contentViewController === waiting)
        XCTAssertEqual(fixture.coordinator.currentPresentation?.revision, revision)

        fixture.store.loadHandler = nil
        loadGate.resolve(.found(snapshot))
        await waitForState(fixture.coordinator, .reviewing)
        XCTAssertTrue(approval.windowController?.window === window)
        XCTAssertTrue(window.contentViewController is NativeAccountSelectionViewController)
    }


    func testRepeatedDeliveryShowsWaitingDuringSilentResponsePersistence() async throws {
        let clock = TestClock(uptimeNanoseconds: 0)
        var preparations = 0
        let fixture = try makeFixture(clock: clock, environment: nativeApprovalEnvironmentForTesting(
            now: { clock.date }, authorityID: NativeApprovalTestAuthorization.authorityID, uptime: { (Double(clock.uptimeNanoseconds) / 1_000_000_000) },
            wait: { _ in XCTFail("The pending write must settle before recovery") },
            prepare: { request, _ in
                preparations += 1
                return .immediate(.failure(.userRejected))
            }))
        let gate = TestGate<ExtensionBridge.StoreMutationResult>()
        let started = expectation(description: "silent response persistence")
        var writes = 0
        fixture.store.completeHandler = { _, _, _, _ in
            writes += 1
            started.fulfill()
            return await gate.wait()
        }
        fixture.store.rejectHandler = { _, _, _ in
            XCTFail("An accepted response cannot be replaced by rejection")
            return .persisted
        }
        start(fixture)
        await waitForState(fixture.coordinator, .awaitingAuthentication)
        let approval = Agent.ActiveApproval(coordinator: fixture.coordinator, access: try unlockedWalletAccessForTesting())
        var inbox = ApprovalInbox<Agent.ActiveApproval>()
        XCTAssertTrue(inbox.register(fixture.coordinator))
        XCTAssertTrue(inbox.activate(approval, for: fixture.key))
        let agent = Agent(approvalInbox: inbox, credentialDependencies: .init(access: approval.walletAccess.controller))
        fixture.coordinator.onEvent = { [weak agent, weak coordinator = fixture.coordinator] event in
            if case .presentationChanged = event, let coordinator {
                agent?.renderCurrentPresentation(for: coordinator.handle, coordinator: coordinator)
            }
        }
        defer {
            withExtendedLifetime(agent) {
                fixture.coordinator.onEvent = nil
                gate.resolve(.persisted)
                approval.windowController?.close()
            }
        }
        fixture.coordinator.resumeAfterAuthentication(authorization: NativeApprovalTestAuthorization.accessSession())
        await fulfillment(of: [started], timeout: 1)
        XCTAssertEqual(fixture.coordinator.phase, .responding)
        guard case .waiting? = fixture.coordinator.currentPresentation?.presentation else {
            return XCTFail("Response persistence must publish waiting without opening a window")
        }
        let revision = fixture.coordinator.currentPresentation?.revision
        XCTAssertNil(approval.windowController)

        let route = NativeAgentRoute.approval(
            workflowVersion: ExtensionBridge.workflowVersion,
            handle: fixture.key.handle,
            nativeDeliveryNonce: fixture.key.nativeDeliveryNonce
        )
        let window = TrackingWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 320, height: 320),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        approval.windowController = WalletWindowController(window: window)
        XCTAssertFalse(window.isVisible)
        agent.process(route: route)
        let waiting = try XCTUnwrap(window.contentViewController as? WaitingViewController)
        XCTAssertTrue(window.isVisible)
        XCTAssertGreaterThan(window.activationCount, 0)
        XCTAssertFalse(waiting.progressIndicator.isHidden)
        XCTAssertEqual(fixture.coordinator.currentPresentation?.revision, revision)
        agent.process(route: route)
        fixture.coordinator.retryRecovery()
        XCTAssertTrue(window.contentViewController === waiting)
        XCTAssertEqual(fixture.coordinator.currentPresentation?.revision, revision)
        XCTAssertEqual(preparations, 1)
        XCTAssertEqual(writes, 1)

        gate.resolve(.persisted)
        await waitForState(fixture.coordinator, .finished)
        XCTAssertEqual(window.closeCount, 1)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(fixture.store.maximumOutstandingWrites, 1)
    }


    func testImmediateResponseFinishesWithoutCreatingApprovalWindow() async throws {
        let clock = TestClock(uptimeNanoseconds: 0)
        let fixture = try makeFixture(clock: clock, environment: nativeApprovalEnvironmentForTesting(
            now: { clock.date }, authorityID: NativeApprovalTestAuthorization.authorityID, uptime: { (Double(clock.uptimeNanoseconds) / 1_000_000_000) },
            wait: { _ in XCTFail("An immediate response must not poll") },
            prepare: { request, _ in
                .immediate(.failure(.userRejected))
            }))
        var writes = 0
        fixture.store.completeHandler = { _, _, _, _ in
            writes += 1
            return .persisted
        }
        start(fixture)
        await waitForState(fixture.coordinator, .awaitingAuthentication)
        let approval = Agent.ActiveApproval(coordinator: fixture.coordinator, access: try unlockedWalletAccessForTesting())
        var inbox = ApprovalInbox<Agent.ActiveApproval>()
        XCTAssertTrue(inbox.register(fixture.coordinator))
        XCTAssertTrue(inbox.activate(approval, for: fixture.key))
        let agent = Agent(approvalInbox: inbox, credentialDependencies: .init(access: approval.walletAccess.controller))
        fixture.coordinator.onEvent = { [weak agent, weak coordinator = fixture.coordinator] event in
            if case .presentationChanged = event, let coordinator {
                agent?.renderCurrentPresentation(for: coordinator.handle, coordinator: coordinator)
                XCTAssertNil(approval.windowController)
            }
        }
        defer { fixture.coordinator.onEvent = nil }

        fixture.coordinator.resumeAfterAuthentication(authorization: NativeApprovalTestAuthorization.accessSession())
        await waitForState(fixture.coordinator, .finished)

        XCTAssertEqual(writes, 1)
        XCTAssertNil(approval.windowController)
        XCTAssertNil(approval.beginRenderingCurrentPresentation(allowNewWaitingWindow: true))
        agent.renderCurrentPresentation(
            for: fixture.key.handle,
            coordinator: fixture.coordinator,
            allowNewWaitingWindow: true
        )
        XCTAssertNil(approval.windowController)
    }


    func testRepeatedDeliveryPreservesReviewControllerAndSheet() async throws {
        let fixture = try makeFixture()
        start(fixture)
        await waitForState(fixture.coordinator, .awaitingAuthentication)
        let (agent, _, window) = try attachApprovalWindow(to: fixture)
        defer { fixture.coordinator.onEvent = nil; window.close() }
        fixture.coordinator.resumeAfterAuthentication(authorization: NativeApprovalTestAuthorization.accessSession())
        await waitForState(fixture.coordinator, .reviewing)
        let review = try XCTUnwrap(window.contentViewController as? NativeAccountSelectionViewController)
        let selection = try XCTUnwrap(review.accountSelection)
        let revision = fixture.coordinator.currentPresentation?.revision
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                             styleMask: [.titled], backing: .buffered, defer: false)
        window.beginSheet(sheet, completionHandler: { _ in })
        defer { window.endSheet(sheet); sheet.orderOut(nil) }
        window.resetActivationCount()
        agent.renderCurrentPresentation(for: fixture.key.handle, coordinator: fixture.coordinator)
        XCTAssertEqual(window.activationCount, 0)
        let route = NativeAgentRoute.approval(
            workflowVersion: ExtensionBridge.workflowVersion,
            handle: fixture.key.handle,
            nativeDeliveryNonce: fixture.key.nativeDeliveryNonce
        )
        agent.process(route: route)
        agent.process(route: route)
        XCTAssertTrue(window.contentViewController === review)
        XCTAssertTrue(review.accountSelection === selection)
        XCTAssertTrue(window.sheets.contains { $0 === sheet })
        XCTAssertEqual(fixture.coordinator.currentPresentation?.revision, revision)
        XCTAssertEqual(fixture.coordinator.phase, .reviewing)
    }


    func testInterruptedPresentationRetainsOnlyVisibleErrorWindow() async throws {
        for dismissed in [false, true] {
            let clock = TestClock(uptimeNanoseconds: 0)
            let waits = ScheduledWaits()
            let finalizer = TestGate<NativeApprovalOperation.Result>()
            let started = expectation(description: "finalizer suspended")
            let fixture = try makeFixture(clock: clock, environment: nativeApprovalEnvironmentForTesting(
                now: { clock.date }, authorityID: NativeApprovalTestAuthorization.authorityID, uptime: { (Double(clock.uptimeNanoseconds) / 1_000_000_000) },
                wait: { await waits.wait($0) },
                prepare: { binding, _ in self.approvalPreparation(binding) },
                attemptNativeDecision: { _ in started.fulfill(); return await finalizer.wait() }
            ))
            start(fixture)
            await waitForState(fixture.coordinator, .awaitingAuthentication)
            let (agent, approval, window) = try attachApprovalWindow(to: fixture)
            defer {
                fixture.coordinator.onEvent = nil
                waits.resumeAll()
                window.close()
            }
            fixture.coordinator.resumeAfterAuthentication(authorization: NativeApprovalTestAuthorization.accessSession())
            await waitForState(fixture.coordinator, .reviewing)
            let nativeReview = try presentedReview(fixture.coordinator)
            let selection = try XCTUnwrap((window.contentViewController as? NativeAccountSelectionViewController)?.accountSelection)
            await waitForScheduledWait(waits, count: 1)
            var rejections = 0
            fixture.store.rejectHandler = { _, _, _ in rejections += 1; return .persisted }
            fixture.coordinator.approveAccounts([], ethereumNetwork: nil, review: nativeReview)
            await fulfillment(of: [started], timeout: 1)
            if dismissed { window.close() }
            let activations = window.activationCount
            finalizer.resolve(.interruptionRequired)
            await waitForState(fixture.coordinator, .finished)
            guard case .interrupted? = fixture.coordinator.currentPresentation?.presentation else {
                return XCTFail("Expected a terminal interrupted presentation")
            }
            XCTAssertEqual(window.isVisible, !dismissed)
            if !dismissed {
                let error = try XCTUnwrap(window.contentViewController as? WaitingViewController)
                XCTAssertTrue(error.progressIndicator.isHidden)
                XCTAssertEqual(error.titleLabel.stringValue, Strings.approvalInterrupted)
            }
            XCTAssertFalse(nativeReview.isActive)
            selection.complete(accounts: nil)
            agent.renderCurrentPresentation(for: fixture.key.handle, coordinator: fixture.coordinator)
            approval.activate()
            XCTAssertEqual(window.activationCount, activations)
            XCTAssertEqual(rejections, 0)
        }
    }


    func testRetiredApprovalFencesRetainedSelectionAndWindowCallbacks() async throws {
        let fixture = try makeFixture()
        start(fixture)
        await waitForState(fixture.coordinator, .awaitingAuthentication)
        let approval = Agent.ActiveApproval(coordinator: fixture.coordinator, access: try unlockedWalletAccessForTesting())
        var inbox = ApprovalInbox<Agent.ActiveApproval>()
        XCTAssertTrue(inbox.register(fixture.coordinator))
        XCTAssertTrue(inbox.activate(approval, for: fixture.key))
        let agent = Agent(approvalInbox: inbox, credentialDependencies: .init(access: approval.walletAccess.controller))
        let window = TrackingWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 320, height: 320),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        approval.windowController = WalletWindowController(window: window)
        fixture.coordinator.resumeAfterAuthentication(authorization: NativeApprovalTestAuthorization.accessSession())
        await waitForState(fixture.coordinator, .reviewing)
        let nativeReview = try presentedReview(fixture.coordinator)
        agent.renderCurrentPresentation(for: fixture.key.handle, coordinator: fixture.coordinator)
        let accountsList = try XCTUnwrap(window.contentViewController as? NativeAccountSelectionViewController)
        let selection = try XCTUnwrap(accountsList.accountSelection)
        let outgoing = ReviewTeardownParticipant()
        var teardowns = 0
        outgoing.onInvalidate = { [weak approval, weak agent] in
            guard let approval else { return XCTFail("The approval must own teardown") }
            teardowns += 1
            agent?.renderCurrentPresentation(for: fixture.key.handle, coordinator: fixture.coordinator)
            XCTAssertFalse(nativeReview.isActive)
            fixture.coordinator.reject(review: nativeReview)
            XCTAssertNil(approval.beginRenderingCurrentPresentation())
        }
        nativeReview.register(outgoing)
        window.contentViewController = NSViewController()

        fixture.store.snapshot = nil
        fixture.coordinator.reject()
        await waitForState(fixture.coordinator, .finished)
        agent.renderCurrentPresentation(for: fixture.key.handle, coordinator: fixture.coordinator)

        window.resetActivationCount()
        selection.complete(accounts: nil)
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        approval.activate()
        agent.renderCurrentPresentation(for: fixture.key.handle, coordinator: fixture.coordinator)
        XCTAssertEqual(teardowns, 1)
        XCTAssertFalse(nativeReview.isActive)
        XCTAssertEqual(fixture.coordinator.phase, .finished)
        XCTAssertEqual(window.activationCount, 0)
        XCTAssertTrue(window.contentViewController is WaitingViewController)
        fixture.store.snapshot = nil
    }


    func testWaitingSurfaceReplacesRetryActionAndSpinnerMode() async {
        var retries = 0
        let controller = WaitingViewController.with(
            reason: Strings.somethingWentWrong,
            retryAction: { retries += 1 }, closeCompletion: {}
        )
        _ = controller.view
        XCTAssertTrue(controller.progressIndicator.isHidden)
        XCTAssertEqual(controller.okButton.title, Strings.tryAgain)
        controller.actionButtonTapped(self)
        XCTAssertEqual(retries, 1)
        controller.update(reason: Strings.loading)
        XCTAssertFalse(controller.progressIndicator.isHidden)
        XCTAssertEqual(controller.okButton.title, Strings.ok)
        controller.actionButtonTapped(self)
        XCTAssertEqual(retries, 1)
        controller.update(reason: Strings.approvalInterrupted, isWorking: false)
        XCTAssertTrue(controller.progressIndicator.isHidden)
        XCTAssertEqual(controller.okButton.title, Strings.ok)
    }

    func testTransactionRetryExplanationLeavesRoomForTheRetryButton() throws {
        var retries = 0
        let controller = WaitingViewController.with(reason: Strings.sendTransaction, detail: Strings.preflightExpired,
            isWorking: false, retryAction: { retries += 1 })
        let view = controller.view
        view.setFrameSize(NSSize(width: 250, height: 350))
        view.layoutSubtreeIfNeeded()
        let scroll = controller.detailScrollView
        let text = try XCTUnwrap(scroll.documentView as? NSTextView)
        XCTAssertEqual(text.string, Strings.preflightExpired)
        XCTAssertFalse(scroll.isHidden)
        XCTAssertTrue(scroll.hasVerticalScroller)
        XCTAssertGreaterThan(scroll.contentSize.height, 0)
        let button = try XCTUnwrap(controller.okButton)
        let buttonFrame = button.convert(button.bounds, to: view)
        XCTAssertTrue(view.bounds.contains(buttonFrame))
        XCTAssertFalse(scroll.frame.intersects(buttonFrame))
        XCTAssertEqual(button.title, Strings.tryAgain)
        button.performClick(nil)
        XCTAssertEqual(retries, 1)

        controller.update(reason: Strings.sendTransaction, detail: Strings.nonceConflict, isWorking: false,
                          retryAction: { retries += 1 })
        XCTAssertEqual(text.string, Strings.nonceConflict)
        controller.update(reason: Strings.loading)
        XCTAssertTrue(scroll.isHidden)
        XCTAssertEqual(text.string, "")
        XCTAssertFalse(controller.progressIndicator.isHidden)
    }


    func testClosingUnapprovedRecoveryWindowRejectsTheRequest() async throws {
        let clock = TestClock(uptimeNanoseconds: 0)
        let waits = ScheduledWaits()
        let outage = LockedTestValue(false)
        let fixture = try makeFixture(clock: clock, environment: nativeApprovalEnvironmentForTesting(
            now: { clock.date }, authorityID: NativeApprovalTestAuthorization.authorityID, uptime: { (Double(clock.uptimeNanoseconds) / 1_000_000_000) },
            wait: { delay in
                if outage.value {
                    clock.advanceUptime(by: UInt64((Double(delay) / 1_000_000_000) * 1_000_000_000))
                    await Task.yield()
                } else { await waits.wait(delay) }
            },
            prepare: { binding, _ in self.approvalPreparation(binding) }
        ))
        defer { waits.resumeAll() }
        start(fixture)
        await waitForState(fixture.coordinator, .awaitingAuthentication)
        let approval = Agent.ActiveApproval(coordinator: fixture.coordinator, access: try unlockedWalletAccessForTesting())
        var inbox = ApprovalInbox<Agent.ActiveApproval>()
        XCTAssertTrue(inbox.register(fixture.coordinator))
        XCTAssertTrue(inbox.activate(approval, for: fixture.key))
        let agent = Agent(approvalInbox: inbox, credentialDependencies: .init(access: approval.walletAccess.controller))
        let window = TrackingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 300),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = NSViewController()
        approval.windowController = WalletWindowController(window: window)
        fixture.coordinator.resumeAfterAuthentication(authorization: NativeApprovalTestAuthorization.accessSession())
        await waitForState(fixture.coordinator, .reviewing)
        await waitForScheduledWait(waits, count: 1)
        fixture.coordinator.onEvent = { [weak agent] event in
            if case .presentationChanged = event {
                agent?.renderCurrentPresentation(for: fixture.key.handle, coordinator: fixture.coordinator)
            }
        }
        outage.value = true
        fixture.store.loadHandler = { _ in .unavailable }
        waits.resume(0)
        await waitForState(fixture.coordinator, .paused)
        XCTAssertEqual((window.contentViewController as? WaitingViewController)?.okButton.title,
                       Strings.tryAgain)
        XCTAssertTrue(fixture.coordinator.canReactivate)
        fixture.store.loadHandler = nil
        var rejections = 0
        fixture.store.rejectHandler = { _, _, _ in rejections += 1; return .persisted }
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        await waitForState(fixture.coordinator, .finished)
        XCTAssertEqual(rejections, 1)
        XCTAssertEqual(fixture.store.maximumOutstandingWrites, 1)
        fixture.coordinator.onEvent = nil
        window.orderOut(nil)
    }


    func testGenericForegroundReopensDismissedOutstandingApprovalWithoutRetrying() async throws {
        let gate = TestGate<NativeApprovalOperation.Result>()
        let started = expectation(description: "finalization in flight")
        var decisions = 0
        let fixture = try makeFixture(attemptNativeDecision: { _ in
            decisions += 1
            started.fulfill()
            return await gate.wait()
        })
        start(fixture)
        await waitForState(fixture.coordinator, .awaitingAuthentication)
        let approval = Agent.ActiveApproval(coordinator: fixture.coordinator, access: try unlockedWalletAccessForTesting())
        var inbox = ApprovalInbox<Agent.ActiveApproval>()
        XCTAssertTrue(inbox.register(fixture.coordinator))
        XCTAssertTrue(inbox.activate(approval, for: fixture.key))
        let agent = Agent(approvalInbox: inbox, credentialDependencies: .init(access: approval.walletAccess.controller))
        let window = TrackingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 300),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = NSViewController()
        approval.windowController = WalletWindowController(window: window)
        fixture.coordinator.resumeAfterAuthentication(authorization: NativeApprovalTestAuthorization.accessSession())
        await waitForState(fixture.coordinator, .reviewing)
        let nativeReview = try presentedReview(fixture.coordinator)
        fixture.coordinator.onEvent = { [weak agent] event in
            if case .presentationChanged = event {
                agent?.renderCurrentPresentation(for: fixture.key.handle, coordinator: fixture.coordinator)
            }
        }
        fixture.store.rejectHandler = { _, _, _ in
            XCTFail("Closing an accepted approval must only dismiss")
            return .persisted
        }
        fixture.coordinator.approveAccounts([], ethereumNetwork: nil, review: nativeReview)
        await fulfillment(of: [started], timeout: 1)
        window.resetActivationCount()
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        XCTAssertTrue(approval.isDismissed)
        agent.restoreOldestRecoverableApproval()
        XCTAssertFalse(approval.isDismissed)
        XCTAssertGreaterThan(window.activationCount, 0)
        let waiting = try XCTUnwrap(window.contentViewController as? WaitingViewController)
        XCTAssertEqual(waiting.okButton.title, Strings.ok)
        XCTAssertFalse(waiting.progressIndicator.isHidden)
        XCTAssertEqual(decisions, 1)
        XCTAssertEqual(fixture.store.maximumOutstandingWrites, 1)
        fixture.store.snapshot = try ownedSnapshot(fixture, phase: .approving)
        gate.resolve(.responseReady)
        await waitForState(fixture.coordinator, .finished)
        fixture.coordinator.onEvent = nil
        window.close()
    }


    final class TrackingWindow: NSWindow {
        private(set) var activationCount = 0
        private(set) var deminiaturizationCount = 0
        private(set) var closeCount = 0

        override func deminiaturize(_ sender: Any?) {
            deminiaturizationCount += 1
        }

        override func makeKeyAndOrderFront(_ sender: Any?) {
            activationCount += 1
            super.makeKeyAndOrderFront(sender)
        }

        override func close() {
            closeCount += 1
            super.close()
        }

        func resetActivationCount() {
            activationCount = 0
        }
    }


    func authenticationCredentials(
        password: String? = "test-password",
        accessClock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) -> WalletCredentials {
        let reader = KeychainCopyMatchingStub()
        reader.passwordData = password.map { Data($0.utf8) }
        return WalletCredentials(keychain: Keychain(copyMatching: reader.copyMatching), messages: .testingEnglish,
            authorityID: NativeApprovalTestAuthorization.authorityID, accessClock: accessClock)
    }


    private func messageApprovalFixture(
        clock: TestClock = TestClock(uptimeNanoseconds: 0),
        finalize: @escaping @MainActor @Sendable (ReviewConsent) async -> NativeApprovalOperation.Result
    ) throws -> Fixture {
        let account = WalletAccount(address: "0x0000000000000000000000000000000000000001", coin: .ethereum,
            derivation: .default, derivationPath: "m/44'/60'/0'/0/0", publicKey: "", extendedPublicKey: "")
        let action = DappRequestAction.approveMessage(SignMessageAction(subject: .signPersonalMessage,
            walletId: "message-review", account: account, meta: "Reviewed message",
            payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))))
        return try makeFixture(clock: clock, environment: nativeApprovalEnvironmentForTesting(
            now: { clock.date }, monotonicClock: { clock.instant }, authorityID: NativeApprovalTestAuthorization.authorityID,
            uptime: { Double(clock.uptimeNanoseconds) / 1_000_000_000 },
            wait: { _ in try? await TestDeferred<Void>().value() },
            prepare: { binding, _ in self.approvalPreparation(binding, action: action) },
            attemptNativeDecision: finalize
        ), requestAction: action)
    }

    func attachApprovalWindow(to fixture: Fixture, access: WalletAccessController? = nil, credentials: WalletCredentials? = nil,
                              authenticate: Agent.ActiveApproval.Authentication? = nil,
                              inbox initialInbox: ApprovalInbox<Agent.ActiveApproval> = .init()) throws -> (Agent, Agent.ActiveApproval, TrackingWindow) {
        let access = try access ?? unlockedWalletAccessForTesting()
        let approval: Agent.ActiveApproval
        if let authenticate { approval = Agent.ActiveApproval(coordinator: fixture.coordinator, access: access, authenticate: authenticate) }
        else { approval = Agent.ActiveApproval(coordinator: fixture.coordinator, access: access) }
        var inbox = initialInbox
        XCTAssertTrue(inbox.register(fixture.coordinator))
        XCTAssertTrue(inbox.activate(approval, for: fixture.key))
        var dependencies = StartupCredentialCoordinator.Dependencies()
        dependencies.access = access
        if let credentials { dependencies.credentials = credentials }
        let agent = Agent(approvalInbox: inbox, credentialDependencies: dependencies)
        let window = TrackingWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 320, height: 320),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        let controller = WalletWindowController(window: window)
        controller.bindAccess(access, unlock: {})
        approval.windowController = controller
        fixture.coordinator.onEvent = { [weak agent, weak coordinator = fixture.coordinator, events = fixture.events] event in
            events.record(event, coordinator: coordinator)
            if case .presentationChanged = event, let coordinator {
                agent?.renderCurrentPresentation(for: coordinator.handle, coordinator: coordinator)
            }
        }
        return (agent, approval, window)
    }


    func titleTopSpacing(
        _ title: NSTextField,
        in view: NSView
    ) throws -> CGFloat {
        try XCTUnwrap(view.constraints.first {
            ($0.firstItem as? NSView) === title &&
                $0.firstAttribute == .top &&
                ($0.secondItem as? NSView) === view &&
                $0.secondAttribute == .top
        }).constant
    }

}
