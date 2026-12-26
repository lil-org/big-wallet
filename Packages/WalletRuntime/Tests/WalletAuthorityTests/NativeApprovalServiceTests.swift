import WalletDomain
import Foundation
import XCTest
@testable import WalletAuthority
@testable import WalletFlows
import WalletRuntimeTestSupport

@MainActor
final class NativeApprovalServiceTests: XCTestCase {
    private func fixture() throws -> NativeApprovalServiceTestFixture {
        let fixture = try NativeApprovalServiceTestFixture()
        addTeardownBlock { @MainActor in try await fixture.cleanup() }
        return fixture
    }

    func testVerifiedToolbarIntentUsesIndependentAdmissionAndFocusDelivery() async throws {
        for explicit in [false, true] {
            for intent in [NativeApprovalService.ReconciliationIntent.admission, .focus] {
                let f = try fixture()
                let request = f.request(manual: true)
                f.onLaunch = { _, _, completion in f.deliver(request); completion(true) }
                let service = f.service()
                let result = try await f.finish {
                    await service.reconcile(.init(request, isToolbarAction: explicit), intent: intent)
                }
                XCTAssertTrue(result == .pending || result == .opened)
                let expected = explicit
                    ? NativeAgentRoute.toolbarApproval(workflowVersion: ExtensionBridge.workflowVersion,
                        handle: request.handle, nativeDeliveryNonce: request.nativeDeliveryNonce)
                    : f.route(request)
                XCTAssertEqual(f.launches.map(\.route), [expected])
            }
        }
    }

    func testToolbarFocusSendsToTheRunningHelper() async throws {
        let f = try fixture()
        let request = f.request(manual: true)
        let owner = f.runtime(pid: 43)
        f.deliver(request, runtime: owner)
        f.processes[42] = f.runtime()
        f.onLaunch = { _, _, completion in completion(true) }
        let service = f.service()
        let result = try await f.finish {
            await service.reconcile(.init(request, isToolbarAction: true), intent: .focus)
        }
        XCTAssertEqual(result, .opened)
        XCTAssertEqual(f.launches.map(\.route), [.toolbarApproval(workflowVersion: ExtensionBridge.workflowVersion,
            handle: request.handle, nativeDeliveryNonce: request.nativeDeliveryNonce)])
        XCTAssertEqual(f.launches.map(\.target), [.running(url: f.bundleURL.standardizedFileURL,
            processIdentifier: owner.processIdentifier, runtimeInstanceIdentifier: owner.instanceIdentifier)])
        XCTAssertTrue(f.quits.isEmpty)
        XCTAssertTrue(f.clears.isEmpty)
    }

    func testToolbarDeliveryClearsAnAbsentOwnerBeforeRedelivering() async throws {
        for intent in [NativeApprovalService.ReconciliationIntent.admission, .focus] {
            let f = try fixture()
            let request = f.request(manual: true)
            f.deliver(request)
            let receipt = try XCTUnwrap(f.snapshots[request.handle]?.nativeDeliveryReceipt)
            f.processes.removeAll()
            let replacement = f.runtime(pid: 43)
            f.onLaunch = { _, _, completion in
                XCTAssertEqual(f.clears, [receipt])
                guard f.snapshots[request.handle]?.nativeDeliveryReceipt == nil else {
                    XCTFail("Toolbar delivery retained the absent owner's receipt")
                    completion(false)
                    return
                }
                f.deliver(request, runtime: replacement)
                completion(true)
            }
            let reference = NativeApprovalService.RequestReference(request, isToolbarAction: true)
            let service = f.service()
            let result = try await f.finish { await service.reconcile(reference, intent: intent) }

            XCTAssertEqual(result, .opened)
            XCTAssertEqual(f.launches.map(\.route), [try XCTUnwrap(reference.route)])
            XCTAssertEqual(f.clears, [receipt])
            XCTAssertTrue(f.quits.isEmpty)
            XCTAssertEqual(f.snapshots[request.handle]?.nativeDeliveryReceipt?.owner,
                replacement.nativeDeliveryOwner)
            XCTAssertEqual(f.snapshots[request.handle]?.phase, .queued)
            XCTAssertFalse(f.interrupted.contains(request.handle))
        }
    }

    func testToolbarDeliveryWaitsForIncompatibleOwnerExitBeforeClearingAndRedelivering() async throws {
        for intent in [NativeApprovalService.ReconciliationIntent.admission, .focus] {
            let f = try fixture()
            let request = f.request(manual: true)
            f.deliver(request, runtime: f.runtime(build: "147"))
            let receipt = try XCTUnwrap(f.snapshots[request.handle]?.nativeDeliveryReceipt)
            f.onQuit = { _ in true }
            let replacement = f.runtime(pid: 43)
            f.onLaunch = { _, _, completion in
                XCTAssertEqual(f.clears, [receipt])
                XCTAssertNil(f.processes[receipt.owner.processIdentifier])
                guard f.snapshots[request.handle]?.nativeDeliveryReceipt == nil else {
                    XCTFail("Toolbar delivery retained the retired owner's receipt")
                    completion(false)
                    return
                }
                f.deliver(request, runtime: replacement)
                completion(true)
            }
            let reference = NativeApprovalService.RequestReference(request, isToolbarAction: true)
            let service = f.service()
            let pollDeadline = f.clock.uptimeNanoseconds + NativeApprovalTiming.launchPollIntervalNanoseconds
            let task = Task { await service.reconcile(reference, intent: intent) }
            defer { task.cancel() }
            try await f.eventually {
                f.quits == [receipt.owner.processIdentifier] && f.clock.pendingSleeps.map(\.deadline).contains(pollDeadline)
            }
            XCTAssertTrue(f.clears.isEmpty)
            XCTAssertTrue(f.launches.isEmpty)
            f.processes.removeAll()
            f.clock.advance(to: pollDeadline)
            let result = try await f.finish { await task.value }

            XCTAssertEqual(result, .opened)
            XCTAssertEqual(f.launches.map(\.route), [try XCTUnwrap(reference.route)])
            XCTAssertEqual(f.clears, [receipt])
            XCTAssertEqual(f.snapshots[request.handle]?.nativeDeliveryReceipt?.owner,
                replacement.nativeDeliveryOwner)
            XCTAssertEqual(f.snapshots[request.handle]?.phase, .queued)
            XCTAssertFalse(f.interrupted.contains(request.handle))
        }
    }

    func testToolbarDeliveryRecoversActiveExecutionWithoutReturningToReview() async throws {
        enum Owner: CaseIterable { case current, absent, incompatible }
        for intent in [NativeApprovalService.ReconciliationIntent.admission, .focus] {
            for owner in Owner.allCases {
                let f = try fixture()
                let request = f.request(manual: true)
                f.deliver(request, runtime: f.runtime(build: owner == .incompatible ? "147" : "148"), executing: true)
                let receipt = try XCTUnwrap(f.snapshots[request.handle]?.nativeDeliveryReceipt)
                if owner == .absent { f.processes.removeAll() }
                let replacement = f.runtime(pid: 43)
                f.onLaunch = { _, _, completion in
                    XCTAssertEqual(f.snapshots[request.handle]?.phase, owner == .current ? .approving : .responded)
                    XCTAssertEqual(f.clears, owner == .current ? [] : [receipt])
                    if owner != .current { f.processes[replacement.processIdentifier] = replacement }
                    completion(true)
                }
                let reference = NativeApprovalService.RequestReference(request, isToolbarAction: true)
                let service = f.service()
                let result = try await f.finish { await service.reconcile(reference, intent: intent) }

                XCTAssertEqual(result, .opened)
                XCTAssertEqual(f.launches.map(\.route), [try XCTUnwrap(reference.route)])
                XCTAssertEqual(f.quits, owner == .incompatible ? [receipt.owner.processIdentifier] : [])
                XCTAssertEqual(f.snapshots[request.handle]?.phase, owner == .current ? .approving : .responded)
                XCTAssertEqual(f.interrupted.contains(request.handle), owner != .current)
            }
        }
    }

    func testVerifiedToolbarIntentSurvivesCompletedOrDeletedRequests() async throws {
        for deleted in [false, true] {
            let f = try fixture()
            let request = f.request(manual: true)
            let reference = NativeApprovalService.RequestReference(request, isToolbarAction: true)
            if deleted { f.snapshots[request.handle] = nil }
            else { f.setState(.responded, for: request) }
            f.onLaunch = { _, _, completion in
                f.processes[42] = f.runtime()
                completion(true)
            }
            let service = f.service()
            let result = try await f.finish { await service.reconcile(reference, intent: .focus) }
            XCTAssertEqual(result, .opened)
            XCTAssertEqual(f.launches.map(\.route), [try XCTUnwrap(reference.route)])
            XCTAssertTrue(f.clears.isEmpty)
            XCTAssertEqual(f.snapshots[request.handle]?.phase, deleted ? nil : .responded)
        }
    }

    func testVerifiedToolbarIntentSurvivesCompletionDuringHelperPreparation() async throws {
        for deleted in [false, true] {
            let f = try fixture()
            let request = f.request(manual: true)
            let gate = f.makeGate()
            f.onValidate = { _ in await gate.wait(); return true }
            f.onLaunch = { _, _, completion in
                f.processes[42] = f.runtime()
                completion(true)
            }
            let service = f.service()
            let delivery = Task { await service.reconcile(.init(request, isToolbarAction: true), intent: .admission) }
            defer { delivery.cancel(); gate.resolve(()) }
            try await f.eventually { !f.validations.isEmpty }
            if deleted { f.snapshots[request.handle] = nil }
            else { f.setState(.responded, for: request) }
            gate.resolve(())
            let result = try await f.finish { await delivery.value }
            XCTAssertEqual(result, .opened)
            XCTAssertEqual(f.launches.map(\.route), [.toolbarApproval(workflowVersion: ExtensionBridge.workflowVersion,
                handle: request.handle, nativeDeliveryNonce: request.nativeDeliveryNonce)])
            XCTAssertEqual(f.snapshots[request.handle]?.phase, deleted ? nil : .responded)
        }
    }

    func testFailedToolbarDeliveryCannotSucceedFromACompletedResponse() async throws {
        let f = try fixture()
        let request = f.request(manual: true)
        f.setState(.responded, for: request)
        f.onLaunch = { _, _, completion in completion(false) }
        let service = f.service()
        let result = try await f.finish {
            await service.reconcile(.init(request, isToolbarAction: true), intent: .focus)
        }
        XCTAssertEqual(result, .unavailable)
        XCTAssertEqual(f.snapshots[request.handle]?.phase, .responded)
    }

    func testToolbarFocusDoesNotCoalesceWithAnOrdinaryDeliveryWaitingForReceipt() async throws {
        let f = try fixture()
        let request = f.request(manual: true)
        let runtime = f.runtime()
        let toolbar = NativeAgentRoute.toolbarApproval(workflowVersion: ExtensionBridge.workflowVersion,
            handle: request.handle, nativeDeliveryNonce: request.nativeDeliveryNonce)
        f.onLaunch = { _, route, completion in
            f.processes[runtime.processIdentifier] = runtime
            if route == toolbar { f.deliver(request, runtime: runtime) }
            completion(true)
        }
        let service = f.service()
        let ordinary = Task { await service.reconcile(.init(request), intent: .admission) }
        defer { ordinary.cancel() }
        try await f.eventually {
            f.launches.count == 1 && f.clock.pendingSleeps.contains { $0.deadline == f.clock.uptimeNanoseconds + 50_000_000 }
        }
        let focused = try await f.finish {
            await service.reconcile(.init(request, isToolbarAction: true), intent: .focus)
        }
        XCTAssertEqual(focused, .opened)
        XCTAssertEqual(f.launches.map(\.route), [f.route(request), toolbar])
        try await f.advanceClock(by: 50_000_000)
        let admitted = try await f.finish { await ordinary.value }
        XCTAssertEqual(admitted, .pending)
    }

    func testMaintenanceCannotPromoteAReferenceToToolbarDelivery() async throws {
        for manual in [false, true] {
            let f = try fixture()
            let request = f.request(manual: manual)
            f.onLaunch = { _, _, completion in f.deliver(request); completion(true) }
            let service = f.service()
            let result = try await f.finish {
                await service.reconcile(.init(request, isToolbarAction: true), intent: .maintenance(allowDelivery: true))
            }
            XCTAssertEqual(result, .pending)
            XCTAssertEqual(f.launches.map(\.route), manual ? [] : [f.route(request)])
        }
    }

    func testResponsePollCommandAcceptsOnlyResponseIdentityAndMaintenanceMode() throws {
        let token = UUID().uuidString.lowercased()
        for maintenance in ["none", "interactive"] {
            let message: [String: Any] = [
                "subject": "pollResponse", "id": 41,
                "workflowVersion": ExtensionBridge.workflowVersion,
                "configurationKey": "https://wallet.example", "requestToken": token,
                "maintenance": maintenance,
            ]
            let decoded = try JSONDecoder().decode(
                InternalSafariRequest.self,
                from: JSONSerialization.data(withJSONObject: message)
            )
            guard case .worker(.pollResponse(let identity)) = decoded.command else {
                return XCTFail("Expected worker response poll")
            }
            XCTAssertEqual(identity.response.token.rawValue, token)
            XCTAssertEqual(identity.response.configurationKey, "https://wallet.example")
            XCTAssertEqual(identity.maintenance.rawValue, maintenance)
            for (key, value) in [
                "claimID": UUID().uuidString.lowercased(),
                "revisions": ["ethereum": 0, "solana": 0],
                "executionDeadline": 1_800_000_100_000,
                "manualOnly": true,
                "decision": ["approved": true],
            ] as [String: Any] {
                var invalid = message
                invalid[key] = value
                XCTAssertThrowsError(try JSONDecoder().decode(
                    InternalSafariRequest.self,
                    from: JSONSerialization.data(withJSONObject: invalid)
                ), "pollResponse accepted \(key)")
            }
        }
    }

    func testResponsePollCommandRequiresAnExplicitMaintenanceMode() throws {
        let message: [String: Any] = [
            "subject": "pollResponse", "id": 43,
            "workflowVersion": ExtensionBridge.workflowVersion,
            "configurationKey": "https://wallet.example",
            "requestToken": UUID().uuidString.lowercased(),
            "maintenance": "interactive",
        ]
        let decoded = try JSONDecoder().decode(
            InternalSafariRequest.self,
            from: JSONSerialization.data(withJSONObject: message)
        )
        guard case .worker(.pollResponse(let identity)) = decoded.command else {
            return XCTFail("Expected worker response poll")
        }
        XCTAssertEqual(identity.maintenance, .interactive)
        for value in [nil, true, 1, "automatic", NSNull()] as [Any?] {
            var invalid = message
            invalid["maintenance"] = value
            XCTAssertThrowsError(try JSONDecoder().decode(
                InternalSafariRequest.self,
                from: JSONSerialization.data(withJSONObject: invalid)
            ))
        }
        var extra = message
        extra["decision"] = ["approved": true]
        XCTAssertThrowsError(try JSONDecoder().decode(
            InternalSafariRequest.self,
            from: JSONSerialization.data(withJSONObject: extra)
        ))
    }

    func testBatchMaintenanceChecksEachOwnerOnceWithoutReloadingOrChangingReceipts() async throws {
        let f = try fixture()
        let service = f.service()
        let current = f.runtime(pid: 41)
        let incompatible = f.runtime(pid: 42, build: "147")
        let replaced = f.runtime(pid: 43)
        f.processes = [41: current, 42: incompatible, 43: f.runtime(pid: 43)]
        let owners = try [current, current, incompatible, replaced].map { try XCTUnwrap($0.nativeDeliveryOwner) }
        let missing = await service.hasAbsentExecutionOwner(owners)
        XCTAssertFalse(missing)
        XCTAssertEqual(f.observedProcesses, [41, 42, 43])

        f.processes[42] = nil
        f.observedProcesses = []
        let exited = await service.hasAbsentExecutionOwner(owners)
        XCTAssertTrue(exited)
        XCTAssertEqual(f.observedProcesses, [41, 42])
        XCTAssertTrue(f.loads.isEmpty)
        XCTAssertTrue(f.clears.isEmpty)
        XCTAssertTrue(f.maintainedProfiles.isEmpty)
        XCTAssertTrue(f.validations.isEmpty)
        XCTAssertTrue(f.launches.isEmpty)
        XCTAssertTrue(f.quits.isEmpty)
    }

    func testCancelledOrExpiredBatchDoesNotCheckOwners() async throws {
        let f = try fixture()
        let owner = try XCTUnwrap(f.runtime().nativeDeliveryOwner)
        let expired = await f.service(timeout: 0).hasAbsentExecutionOwner([owner])
        XCTAssertFalse(expired)
        let gate = f.makeGate()
        let service = f.service()
        let task = Task { await gate.wait(); return await service.hasAbsentExecutionOwner([owner]) }
        task.cancel()
        gate.resolve(())
        let cancelled = await task.value
        XCTAssertFalse(cancelled)
        XCTAssertTrue(f.observedProcesses.isEmpty)
    }

    func testQuietMaintenanceRecoversOnlyActiveExecutionWithoutDeliveringOrRetiringHelper() async throws {
        for (manual, allowDelivery) in [(false, false), (true, true), (true, false)] {
            for executing in [false, true] {
                for exists in [false, true] {
                    let f = try fixture()
                    let request = f.request(manual: manual)
                    f.deliver(request, runtime: f.runtime(build: "147"), executing: executing)
                    if !exists { f.processes.removeAll() }
                    let result = await f.maintain(f.service(), request, allowDelivery: allowDelivery)
                    switch result {
                    case .pending: XCTAssertFalse(executing)
                    case .responseReady: XCTAssertTrue(executing && !exists)
                    case .unavailable: XCTAssertTrue(executing && exists)
                    case .missing, .opened: XCTFail("Expected the delivered request to remain present")
                    }
                    XCTAssertEqual(f.maintainedProfiles.count, 1)
                    XCTAssertTrue(f.launches.isEmpty)
                    XCTAssertTrue(f.quits.isEmpty)
                    XCTAssertEqual(f.clears.count, executing && !exists ? 1 : 0)
                }
            }
        }
    }

    func testAdmissionReconcilesReceiptAfterFailedLaunchCallback() async throws {
        for outcome in ["delivered", "completed", "replaced"] {
            let f = try fixture()
            let request = f.request()
            f.onLaunch = { _, _, completion in
                switch outcome {
                case "delivered": f.deliver(request)
                case "completed": f.setState(.responded, for: request)
                default:
                    let replacement = f.request(id: 2)
                    f.snapshots[request.handle] = replacement
                }
                completion(false)
            }
            let service = f.service()
            let result = try await f.finish {
                await service.reconcile(.init(request), intent: .admission)
            }
            XCTAssertEqual(result, outcome == "delivered" ? .pending : outcome == "completed" ? .responseReady : .missing)
            XCTAssertEqual(f.launches.count, 1)
        }
    }

    func testConfirmedAdmissionDoesNotRequireAnotherStoreRead() async throws {
        let f = try fixture()
        let request = f.request()
        var confirmed = false
        f.onLoad = { handle in
            guard !confirmed else { return .unavailable }
            let snapshot = f.snapshots[handle]!
            if snapshot.nativeDeliveryReceipt != nil { confirmed = true }
            return .found(snapshot)
        }
        f.onLaunch = { _, _, completion in f.deliver(request); completion(true) }
        let service = f.service()
        let result = try await f.finish {
            await service.reconcile(.init(request), intent: .admission)
        }
        XCTAssertEqual(result, .pending)
        XCTAssertTrue(confirmed)
    }

    func testSuccessfulLaunchPreservesCompletedResponseWithoutAnotherRead() async throws {
        for intent in [NativeApprovalService.ReconciliationIntent.admission, .focus] {
            let f = try fixture()
            let request = f.request()
            var completed = false
            f.onLoad = { handle in
                guard !completed else { return .unavailable }
                let snapshot = f.snapshots[handle]!
                completed = snapshot.phase == .responded
                return .found(snapshot)
            }
            f.onLaunch = { _, _, completion in
                f.setState(.responded, for: request)
                completion(true)
            }
            let service = f.service()
            let result = try await f.finish {
                await service.reconcile(.init(request), intent: intent)
            }
            XCTAssertEqual(result, .responseReady)
            XCTAssertTrue(completed)
            XCTAssertEqual(f.launches.count, 1)
        }
    }

    func testApprovedAdmissionBypassesUnrelatedLaunchQueue() async throws {
        let f = try fixture()
        let request = f.request()
        f.deliver(request, executing: true)
        let gate = f.makeGate()
        var firstValidation = true
        f.onValidate = { _ in
            if firstValidation { firstValidation = false; await gate.wait() }
            return true
        }
        f.onLaunch = { _, _, completion in completion(true) }
        let service = f.service()
        let wallet = Task { await service.openWallet() }
        try await f.eventually { !f.validations.isEmpty }
        let result = await service.reconcile(.init(request), intent: .admission)
        XCTAssertEqual(result, .pending)
        XCTAssertTrue(f.launches.isEmpty)
        gate.resolve(())
        let opened = await wallet.value
        XCTAssertTrue(opened)
    }

    func testMaintenanceRedeliversAfterHelperExit() async throws {
        let f = try fixture()
        let request = f.request()
        f.deliver(request)
        f.processes.removeAll()
        f.onLaunch = { _, _, completion in f.deliver(request); completion(true) }
        let service = f.service()
        let result = try await f.finish { await f.maintain(service, request) }
        guard case .pending = result else { return XCTFail("Expected pending review") }
        XCTAssertEqual(f.clears.count, 1)
        XCTAssertEqual(f.launches.count, 1)
        XCTAssertEqual(f.snapshots[request.handle]?.phase, .queued)
        XCTAssertFalse(f.interrupted.contains(request.handle))
    }

    func testMaintenanceRejectsChangedRuntimeIdentity() async throws {
        let f = try fixture()
        let request = f.request()
        f.deliver(request)
        f.processes[42] = f.runtime(instance: UUID())
        let result = await f.maintain(f.service(), request)
        guard case .unavailable = result else { return XCTFail("Expected unverified owner") }
        XCTAssertTrue(f.clears.isEmpty)
        XCTAssertTrue(f.launches.isEmpty)
    }

    func testRepeatedCompatibleOwnershipObservationDoesNotVerifyCode() async throws {
        for executing in [false, true] {
            let f = try fixture()
            let request = f.request()
            f.deliver(request, executing: executing)
            f.onValidate = { _ in
                XCTFail("Observing an existing owner must not verify code")
                return false
            }
            let service = f.service()

            for _ in 0..<3 {
                let admitted = await service.reconcile(.init(request), intent: .admission)
                let maintained = await f.maintain(service, request)
                XCTAssertEqual(admitted, .pending)
                XCTAssertEqual(maintained, .pending)
            }

            XCTAssertTrue(f.validations.isEmpty)
            XCTAssertTrue(f.launches.isEmpty)
            XCTAssertTrue(f.quits.isEmpty)
            XCTAssertTrue(f.clears.isEmpty)
        }
    }

    func testUnidentifiedReceiptOwnerIsRetained() async throws {
        let f = try fixture()
        let request = f.request()
        f.deliver(request)
        let runtime = f.processes[42]!
        f.processes.removeAll()
        f.unidentifiedProcesses[42] = .init(
            processIdentifier: 42, bundleURL: f.bundleURL,
            processStartDate: runtime.launchedAt, isRunning: { true })
        let result = await f.maintain(f.service(), request)
        guard case .unavailable = result else { return XCTFail("Expected unavailable") }
        XCTAssertTrue(f.clears.isEmpty)
        XCTAssertTrue(f.quits.isEmpty)
    }

    func testQuietRecoveryDoesNotReplaceIncompatibleHelper() async throws {
        let f = try fixture()
        let request = f.request(manual: true)
        f.deliver(request, runtime: f.runtime(build: "147"), executing: true)
        let result = await f.maintain(f.service(), request)
        guard case .unavailable = result else { return XCTFail("Expected quiet unavailability") }
        XCTAssertTrue(f.clears.isEmpty)
        XCTAssertTrue(f.quits.isEmpty)
        XCTAssertTrue(f.launches.isEmpty)
    }

    func testReceiptReplacementAfterClearCannotConfirmOldDelivery() async throws {
        for manual in [false, true] {
            let f = try fixture()
            let request = f.request(manual: manual)
            f.deliver(request, executing: true)
            f.processes.removeAll()
            f.onClear = { _, _ in
                let replacement = f.request(id: 2)
                f.snapshots[request.handle] = replacement
                return .persisted
            }
            let result = await f.maintain(f.service(), request)
            if manual {
                guard case .pending = result else { return XCTFail("Expected pending") }
            } else {
                guard case .pending = result else { return XCTFail("Replacement has no response") }
            }
            XCTAssertEqual(f.clears.count, 1)
            XCTAssertTrue(f.quits.isEmpty)
            XCTAssertTrue(f.launches.isEmpty)
        }
    }

    func testIncompatibleOwnerExitsBeforeReceiptClear() async throws {
        let f = try fixture()
        let request = f.request()
        f.deliver(request, runtime: f.runtime(build: "147"), executing: true)
        f.onQuit = { _ in true }
        let service = f.service()
        let pollDeadline = f.clock.uptimeNanoseconds + NativeApprovalTiming.launchPollIntervalNanoseconds
        let task = Task { await f.maintain(service, request) }
        try await f.eventually { f.quits == [42] && f.clock.pendingSleeps.map(\.deadline).contains(pollDeadline) }
        XCTAssertTrue(f.clears.isEmpty)
        f.processes.removeAll()
        f.clock.advance(to: pollDeadline)
        guard case .responseReady = await task.value else { return XCTFail("Expected interrupted response") }
        XCTAssertEqual(f.clears.count, 1)
        XCTAssertTrue(f.launches.isEmpty)
    }

    func testOwnerExitDuringReceiptReloadClearsWithoutQuitting() async throws {
        let f = try fixture()
        let request = f.request()
        f.deliver(request, runtime: f.runtime(build: "147"), executing: true)
        let receipt = try XCTUnwrap(f.snapshots[request.handle]?.nativeDeliveryReceipt)
        f.onLoad = { handle in
            if f.loads.count == 3 {
                XCTAssertEqual(f.validations.count, 1)
                f.processes.removeAll()
            }
            return .found(f.snapshots[handle]!)
        }
        let result = await f.maintain(f.service(), request)
        guard case .responseReady = result else { return XCTFail("Expected interrupted response") }
        XCTAssertEqual(f.clears, [receipt])
        XCTAssertTrue(f.quits.isEmpty)
        XCTAssertTrue(f.launches.isEmpty)
    }

    func testOwnerBecomingCompatibleDuringReceiptReloadIsReassessed() async throws {
        let f = try fixture()
        let request = f.request()
        let compatible = f.runtime()
        let incompatible = AmbientRuntimeIdentity(
            instanceIdentifier: compatible.instanceIdentifier,
            processIdentifier: compatible.processIdentifier,
            bundlePath: compatible.bundlePath,
            version: compatible.version,
            workflowVersion: compatible.workflowVersion + 1,
            launchedAt: compatible.launchedAt
        )
        f.deliver(request, runtime: incompatible, executing: true)
        let receipt = try XCTUnwrap(f.snapshots[request.handle]?.nativeDeliveryReceipt)
        f.onLoad = { handle in
            if f.loads.count == 3 {
                XCTAssertEqual(f.validations.count, 1)
                f.processes[compatible.processIdentifier] = compatible
            }
            return .found(f.snapshots[handle]!)
        }
        let service = f.service()
        let result = await f.maintain(service, request)
        guard case .pending = result else { return XCTFail("Expected pending approval") }
        XCTAssertEqual(f.validations.count, 1)
        XCTAssertEqual(f.snapshots[request.handle]?.nativeDeliveryReceipt, receipt)
        XCTAssertTrue(f.quits.isEmpty)
        XCTAssertTrue(f.clears.isEmpty)
        XCTAssertTrue(f.launches.isEmpty)
    }

    func testRetirementRejectsAnInstalledVersionDifferentFromVerifiedVersion() async throws {
        let f = try fixture()
        let runtime = f.runtime(build: "147")
        f.processes[runtime.processIdentifier] = runtime
        let owner = try XCTUnwrap(runtime.nativeDeliveryOwner)
        let observed = NativeAgentLauncher.IdentifiedRuntime(
            helper: try XCTUnwrap(f.helper(runtime.processIdentifier)),
            identity: runtime
        )
        let previouslyVerified = NativeAgentLauncher.ExpectedRuntime(
            url: f.bundleURL,
            version: .init(marketing: "1.0.99", build: "146")
        )
        XCTAssertEqual(AmbientRuntimeIdentity.bundleVersion(at: f.bundleURL)?.build, "148")
        let result = await NativeAgentLauncher(dependencies: f.launcherDependencies)
            .retireVerifiedOwner(
                owner: owner, observedRuntime: observed,
                expected: previouslyVerified, deadline: UInt64.max
            )
        guard case .unavailable = result else { return XCTFail("Expected changed installation to be unavailable") }
        XCTAssertTrue(f.quits.isEmpty)
        XCTAssertTrue(f.launches.isEmpty)
    }

    func testReceiptReplacementDuringVerificationPreventsQuittingOldOwner() async throws {
        for replacementPoint in ["validation", "reload"] {
            let f = try fixture()
            let request = f.request()
            f.deliver(request, runtime: f.runtime(build: "147"), executing: true)
            if replacementPoint == "validation" {
                var replaced = false
                f.onValidate = { _ in
                    if !replaced { replaced = true; f.deliver(request, runtime: f.runtime(pid: 43)) }
                    return true
                }
            } else {
                var reads = 0
                f.onLoad = { handle in
                    reads += 1
                    if reads == 3 { f.deliver(request, runtime: f.runtime(pid: 43)) }
                    return .found(f.snapshots[handle]!)
                }
            }
            let service = f.service()
            _ = await f.maintain(service, request)
            XCTAssertTrue(f.quits.isEmpty)
            XCTAssertTrue(f.clears.isEmpty)
            XCTAssertTrue(f.launches.isEmpty)
        }
    }

    func testRuntimeReplacementOrExpiryBeforeRetirementPreventsQuit() async throws {
        for (replacementPoint, expires) in [
            ("validation", false), ("validation", true),
            ("reload", false), ("reload", true),
        ] {
            let f = try fixture()
            let request = f.request()
            f.deliver(request, runtime: f.runtime(build: "147"), executing: true)
            let replaceOrExpire = {
                if expires { f.clock.advance(to: f.clock.uptimeNanoseconds + 6_000_000_000) }
                else { f.processes[42] = f.runtime(instance: UUID()) }
            }
            if replacementPoint == "validation" {
                f.onValidate = { _ in replaceOrExpire(); return true }
            } else {
                f.onLoad = { handle in
                    if f.loads.count == 3 {
                        XCTAssertEqual(f.validations.count, 1)
                        replaceOrExpire()
                    }
                    return .found(f.snapshots[handle]!)
                }
            }
            let result = await f.maintain(f.service(), request)
            guard case .unavailable = result else { return XCTFail("Expected unavailable") }
            XCTAssertTrue(f.quits.isEmpty)
            XCTAssertTrue(f.clears.isEmpty)
            XCTAssertTrue(f.launches.isEmpty)
        }
    }

    func testCancellationDuringReceiptReloadPreventsRetirement() async throws {
        let f = try fixture()
        let request = f.request()
        f.deliver(request, runtime: f.runtime(build: "147"), executing: true)
        let gate = f.makeGate()
        defer { gate.resolve(()) }
        f.onLoad = { handle in
            if f.loads.count == 3 {
                XCTAssertEqual(f.validations.count, 1)
                await gate.wait()
            }
            return .found(f.snapshots[handle]!)
        }
        let service = f.service()
        let task = Task { await f.maintain(service, request) }
        defer { task.cancel() }
        try await f.eventually { f.loads.count == 3 }
        task.cancel()
        gate.resolve(())
        guard case .unavailable = await task.value else { return XCTFail("Expected cancellation") }
        try await f.waitForCallbacks()
        XCTAssertTrue(f.quits.isEmpty)
        XCTAssertTrue(f.clears.isEmpty)
        XCTAssertTrue(f.launches.isEmpty)
    }

    func testCancelledMaintenanceCannotRepairAfterSuspension() async throws {
        for manual in [false, true] {
            let f = try fixture()
            let request = f.request(manual: manual)
            f.deliver(request, executing: true)
            f.processes.removeAll()
            let gate = f.makeGate()
            f.onLoad = { handle in await gate.wait(); return .found(f.snapshots[handle]!) }
            let service = f.service()
            let task = Task { await f.maintain(service, request) }
            try await f.eventually { !f.loads.isEmpty }
            task.cancel()
            guard case .unavailable = await task.value else { return XCTFail("Expected cancellation") }
            gate.resolve(())
            try await f.waitForCallbacks()
            XCTAssertTrue(f.quits.isEmpty)
            XCTAssertTrue(f.clears.isEmpty)
            XCTAssertTrue(f.launches.isEmpty)
        }
    }

    func testCancelledMaintenanceDoesNotStartWork() async throws {
        let f = try fixture()
        let request = f.request()
        let gate = f.makeGate()
        let service = f.service()
        let task = Task { await gate.wait(); return await f.maintain(service, request) }
        task.cancel()
        gate.resolve(())
        guard case .pending = await task.value else { return XCTFail("Expected pending") }
        XCTAssertTrue(f.loads.isEmpty)
    }

    func testActiveExecutionCannotBeExplicitlyReactivated() async throws {
        let f = try fixture()
        let request = f.request()
        f.deliver(request, executing: true)
        f.onLaunch = { _, _, completion in completion(true) }
        let service = f.service()
        let result = try await f.finish { await service.reconcile(.init(request), intent: .focus) }
        XCTAssertEqual(result, .pending)
        XCTAssertTrue(f.launches.isEmpty)
        XCTAssertTrue(f.clears.isEmpty)
        XCTAssertTrue(f.quits.isEmpty)
    }

    func testDeliveredApprovalIsSilentUntilExplicitReactivation() async throws {
        let f = try fixture()
        let request = f.request()
        let owner = f.runtime(pid: 43)
        f.deliver(request, runtime: owner)
        f.processes[42] = f.runtime()
        let service = f.service()
        let opened = try await f.finish { await service.reconcile(.init(request), intent: .admission) }
        XCTAssertEqual(opened, .pending)
        XCTAssertTrue(f.launches.isEmpty)
        f.onLaunch = { _, _, completion in completion(true) }
        let reactivated = try await f.finish { await service.reconcile(.init(request), intent: .focus) }
        XCTAssertEqual(reactivated, .opened)
        XCTAssertEqual(
            f.launches.map(\.target),
            [
                .running(
                    url: f.bundleURL.standardizedFileURL, processIdentifier: 43,
                    runtimeInstanceIdentifier: owner.instanceIdentifier)
            ])
        let wrongNonce = await service.reconcile(
            .init(
                handle: request.handle,
                configurationKey: request.configurationKey,
                expectedNonce: .init(value: UUID())
            ),
            intent: .focus
        )
        XCTAssertEqual(wrongNonce, .missing)
        XCTAssertEqual(f.launches.count, 1)
        f.setState(.responded, for: request)
        let terminal = await service.reconcile(.init(request), intent: .focus)
        XCTAssertEqual(terminal, .responseReady)
        XCTAssertEqual(f.launches.count, 1)
    }

    func testReactivationWithoutReceiptRequiresConfirmedDelivery() async throws {
        for publish in [false, true] {
            let f = try fixture()
            let request = f.request()
            f.onLaunch = { _, _, completion in
                if publish { f.deliver(request) }
                completion(true)
            }
            let service = f.service()
            let result = try await f.finish(afterStarting: {
                if !publish { try await f.advanceClock(by: 50_000_000, steps: 100) }
            }) { await service.reconcile(.init(request), intent: .focus) }
            XCTAssertEqual(result, publish ? .opened : .unavailable)
            XCTAssertEqual(f.launches.count, 1)
        }
    }

    func testSingleLaunchWaitsUntilAdmissionDeadline() async throws {
        let f = try fixture()
        let request = f.request()
        f.onLaunch = { _, _, completion in completion(true) }
        let service = f.service(timeout: 1_000_000_000)
        let started = f.clock.uptimeNanoseconds
        let result = try await f.finish(afterStarting: {
            try await f.advanceClock(by: 50_000_000, steps: 20)
        }) { await service.reconcile(.init(request), intent: .admission) }
        XCTAssertEqual(result, .unavailable)
        XCTAssertEqual(f.launches.map { $0.time - started }, [0])
        XCTAssertEqual(f.launches.map(\.route), [f.route(request)])
        XCTAssertEqual(f.clock.uptimeNanoseconds - started, 1_000_000_000)
    }

    func testExplicitRetryCanPublishTheSameApprovalReceipt() async throws {
        let f = try fixture()
        let request = f.request()
        f.onLaunch = { _, _, completion in
            if f.launches.count == 2 { f.deliver(request) }
            completion(true)
        }
        let service = f.service()
        let first = try await f.finish(afterStarting: {
            try await f.advanceClock(by: 50_000_000, steps: 100)
        }) { await service.reconcile(.init(request), intent: .admission) }
        XCTAssertEqual(first, .unavailable)
        XCTAssertEqual(f.launches.count, 1)
        let result = try await f.finish { await service.reconcile(.init(request), intent: .admission) }
        XCTAssertEqual(result, .pending)
        XCTAssertEqual(f.launches.map(\.route), [f.route(request), f.route(request)])
    }

    func testUnavailablePreflightStopsButUnavailableConfirmationPolls() async throws {
        for afterLaunch in [false, true] {
            let f = try fixture()
            let request = f.request()
            f.onLoad = { _ in
                if !afterLaunch || !f.launches.isEmpty { return .unavailable }
                return .found(request)
            }
            f.onLaunch = { _, _, completion in completion(true) }
            let service = f.service(timeout: 800_000_000)
            let result = try await f.finish(afterStarting: {
                if afterLaunch { try await f.advanceClock(by: 50_000_000, steps: 16) }
            }) { await service.reconcile(.init(request), intent: .admission) }
            XCTAssertEqual(result, .unavailable)
            XCTAssertEqual(f.launches.count, afterLaunch ? 1 : 0)
            if afterLaunch { XCTAssertGreaterThan(f.loads.count, 3) }
        }
    }

    func testReceiptRepairPrecedesSingleLaunch() async throws {
        let f = try fixture()
        let request = f.request()
        f.deliver(request, runtime: f.runtime(build: "147"))
        f.onLaunch = { _, _, completion in
            f.deliver(request)
            completion(true)
        }
        f.onQuit = { _ in true }
        let service = f.service()
        let task = Task { await service.reconcile(.init(request), intent: .admission) }
        try await f.eventually { f.quits.count == 1 && !f.clock.pendingSleeps.map(\.deadline).isEmpty }
        XCTAssertTrue(f.launches.isEmpty)
        f.clock.advance(to: f.clock.uptimeNanoseconds + 350_000_000)
        f.processes.removeAll()
        let result = try await f.finish { await task.value }
        XCTAssertEqual(result, .pending)
        XCTAssertEqual(f.clears.count, 1)
        XCTAssertEqual(f.launches.count, 1)
    }

    func testNonceReplacementStopsDelivery() async throws {
        let f = try fixture()
        let request = f.request()
        f.onLaunch = { _, _, completion in
            let other = f.request(id: 2)
            f.snapshots[request.handle] = other
            completion(true)
        }
        let service = f.service()
        let result = try await f.finish { await service.reconcile(.init(request), intent: .admission) }
        XCTAssertEqual(result, .missing)
        XCTAssertEqual(f.launches.count, 1)
    }

    func testShowWalletRequiresRuntimeConfirmation() async throws {
        for publish in [false, true] {
            let f = try fixture()
            f.onLaunch = { _, _, completion in
                if publish { f.processes[42] = f.runtime() }
                completion(true)
            }
            let service = f.service()
            let result = try await f.finish(afterStarting: {
                if !publish { try await f.advanceClock(by: 50_000_000, steps: 100) }
            }) {
                await service.openWallet()
            }
            XCTAssertEqual(result, publish)
            XCTAssertEqual(f.launches.count, 1)
            XCTAssertEqual(f.validations.count, 1)
        }
    }

    func testWalletConfirmationAcceptsDelayedRuntimePublication() async throws {
        let f = try fixture()
        f.onLaunch = { _, _, completion in completion(true) }
        let service = f.service()
        let task = Task {
            await service.openWallet()
        }
        try await f.eventually { f.launches.count == 1 && f.clock.pendingSleeps.map(\.deadline).count > 1 }
        f.clock.advance(to: f.clock.uptimeNanoseconds + 350_000_000)
        f.processes[42] = f.runtime()
        let result = try await f.finish { await task.value }
        XCTAssertTrue(result)
        XCTAssertEqual(f.launches.count, 1)
        XCTAssertEqual(f.validations.count, 1)
    }

    func testReactivationPublishesAndReadsReceiptThroughFileStore() async throws {
        let f = try fixture()
        let store = try ApprovalStoreTestFixture()
        addTeardownBlock { try await store.cleanup() }
        let snapshot = try await store.enqueue(
            rawObject: [
                "id": 8_001, "name": "requestAccounts", "provider": "ethereum",
                "host": "wallet.example", "configurationKey": "https://wallet.example",
                "enqueueAttempt": String(repeating: "a", count: 32),
                "workflowVersion": ExtensionBridge.workflowVersion,
                "body": ["address": ""],
            ])
        let bridge = store.bridge
        let boundary = f.launcherDependencies
        let runtime = f.runtime()
        f.onLaunch = { _, _, completion in
            f.processes[42] = runtime
            Task {
                let result = await bridge.recordNativeDeliveryReceipt(
                    handle: snapshot.handle,
                    nativeDeliveryNonce: snapshot.nativeDeliveryNonce, owner: runtime.nativeDeliveryOwner!
                )
                completion(result == .persisted)
            }
        }
        let dependencies = approvalServiceTestDependencies(
            launcher: NativeAgentLauncher(dependencies: boundary), observeDelivery: { await bridge.observeDelivery(handle: $0) },
            clearReceipt: { handle, receipt in
                await bridge.clearNativeDeliveryReceipt(
                    handle: handle,
                    nativeDeliveryNonce: receipt.nativeDeliveryNonce,
                    runtimeInstanceIdentifier: receipt.owner.runtimeInstanceIdentifier)
            }
        )
        let service = NativeApprovalService(dependencies: dependencies)
        guard case .found(let initial) = await bridge.observeDelivery(handle: snapshot.handle) else {
            return XCTFail("The helper must see the queued request")
        }
        XCTAssertEqual(initial.handle, snapshot.handle)
        XCTAssertEqual(initial.configurationKey, snapshot.configurationKey)
        XCTAssertEqual(initial.nativeDeliveryNonce, snapshot.nativeDeliveryNonce)
        XCTAssertNil(initial.nativeDeliveryReceipt)
        XCTAssertEqual(initial.phase, .queued)
        XCTAssertFalse(initial.isManualSwitch)
        let reactivated = await service.reconcile(.init(initial), intent: .focus)
        XCTAssertEqual(reactivated, .opened)
        let stored = try await store.snapshot(handle: snapshot.handle)
        XCTAssertEqual(stored.nativeDeliveryReceipt?.owner, runtime.nativeDeliveryOwner)
        let delivered = await service.reconcile(.init(initial), intent: .admission)
        XCTAssertEqual(delivered, .pending)
        XCTAssertEqual(f.launches.count, 1)
        let rejected = await bridge.rejectNativeDelivery(handle: initial.handle, nativeDeliveryNonce: initial.nativeDeliveryNonce,
                                                         runtimeInstanceIdentifier: runtime.instanceIdentifier)
        XCTAssertEqual(rejected, .persisted)
        guard case .found(let finished) = await bridge.observeDelivery(handle: initial.handle) else {
            return XCTFail("The helper must see the completed request")
        }
        XCTAssertEqual(finished.phase, .responded)
        XCTAssertNil(finished.nativeDeliveryReceipt)
        XCTAssertEqual(finished.nativeDeliveryNonce, initial.nativeDeliveryNonce)
        let focused = await service.reconcile(.init(initial), intent: .focus)
        XCTAssertEqual(focused, .responseReady)
        XCTAssertEqual(f.launches.count, 1)
    }

    func testDeliveryObservationTracksManualSwitchClaimsAndRejectsWrongHandles() async throws {
        let store = try ApprovalStoreTestFixture()
        addTeardownBlock { try await store.cleanup() }
        let request = try await store.enqueue(rawObject: [
            "id": 8_002, "name": "switchAccount", "provider": "unknown",
            "host": "wallet.example", "configurationKey": "https://wallet.example",
            "enqueueAttempt": String(repeating: "b", count: 32),
            "workflowVersion": ExtensionBridge.workflowVersion, "body": [String: Any](),
        ])
        let bridge = store.bridge
        let other = RequestHandle(id: request.handle.id, token: .init(value: UUID()), profileIdentifier: nil)
        guard case .missing = await bridge.observeDelivery(handle: other),
              case .claimed(let claim) = await bridge.claim(handle: request.handle) else {
            return XCTFail("Only the original handle should locate the request")
        }
        guard case .found(let claimed) = await bridge.observeDelivery(handle: request.handle) else {
            return XCTFail("A live claim must remain visible")
        }
        XCTAssertEqual(claimed.phase, .approving)
        XCTAssertTrue(claimed.isManualSwitch)
        XCTAssertNil(claimed.nativeDeliveryReceipt)
        let released = await bridge.abandon(claim: claim)
        XCTAssertEqual(released, .persisted)
        let rejected = await bridge.reject(handle: request.handle)
        XCTAssertEqual(rejected, .persisted)
        guard case .found(let finished) = await bridge.observeDelivery(handle: request.handle) else {
            return XCTFail("The completed switch must retain its routing identity")
        }
        XCTAssertEqual(finished.phase, .responded)
        XCTAssertTrue(finished.isManualSwitch)
        XCTAssertEqual(finished.nativeDeliveryNonce, claimed.nativeDeliveryNonce)
    }

    func testLaunchNeverCompletesAndLateCompletionCannotChangeResult() async throws {
        let f = try fixture()
        var callback: ((Bool) -> Void)?
        f.onLaunch = { _, _, completion in callback = completion }
        let service = f.service(timeout: 100_000_000)
        let result = try await f.finish(afterStarting: {
            try await f.eventually { callback != nil }
            try await f.advanceClock(by: 100_000_000)
        }) {
            await service.openWallet()
        }
        XCTAssertFalse(result)
        XCTAssertEqual(f.launches.count, 1)
        callback?(true)
        try await f.waitForCallbacks()
        XCTAssertEqual(f.launches.count, 1)
    }

    private func blockMainActor(until signal: DispatchSemaphore) -> DispatchTimeoutResult {
        signal.wait(timeout: .now() + 5)
    }

    func testDeliveryDeadlineCompletesWhileMainActorIsBlocked() async throws {
        let f = try fixture()
        let clock = f.clock
        let deadline = clock.uptimeNanoseconds + 100_000_000
        let service = f.service(timeout: 100_000_000)
        var callback: ((Bool) -> Void)?
        f.onLaunch = { _, _, completion in callback = completion }
        let completed = DispatchSemaphore(value: 0)
        let delivery = Task.detached {
            let result = await service.openWallet()
            completed.signal()
            return result
        }
        try await f.eventually {
            callback != nil && clock.pendingSleeps.map(\.deadline) == [deadline]
        }

        let advanceClock = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            advanceClock.wait()
            clock.advance(to: deadline)
        }
        advanceClock.signal()
        let completedWhileBlocked = blockMainActor(until: completed)

        XCTAssertEqual(completedWhileBlocked, .success)
        let result = await delivery.value
        XCTAssertFalse(result)
        callback?(true)
        try await f.waitForCallbacks()
        XCTAssertEqual(f.launches.count, 1)
        XCTAssertTrue(clock.pendingSleeps.map(\.deadline).isEmpty)
    }

    func testResolutionTimeoutDoesNotLaunchOrQuitBeforeGrace() async throws {
        let f = try fixture()
        f.unidentifiedProcesses[42] = .init(
            processIdentifier: 42, bundleURL: f.bundleURL, processStartDate: f.clock.date,
            isRunning: { true },
            requestQuit: {
                XCTFail("Grace has not elapsed")
                return true
            })
        let service = f.service(timeout: 100_000_000)
        let result = try await f.finish(afterStarting: {
            try await f.advanceClock(by: 50_000_000, steps: 2)
        }) {
            await service.openWallet()
        }
        XCTAssertFalse(result)
        XCTAssertTrue(f.launches.isEmpty)
    }

    func testConcurrentWalletOpensShareOneDelivery() async throws {
        let f = try fixture()
        let gate = f.makeGate()
        defer { gate.resolve(()) }
        f.onValidate = { _ in
            await gate.wait()
            return true
        }
        f.onLaunch = { _, _, completion in
            f.processes[42] = f.runtime()
            completion(true)
        }
        let route = NativeAgentRoute.showWallet(workflowVersion: ExtensionBridge.workflowVersion)
        let service = f.service()
        let first = Task { await service.openWallet() }
        try await f.eventually { !f.validations.isEmpty }
        let secondDeadline = f.clock.uptimeNanoseconds + 4_000_000_000
        let second = Task { await service.openWallet(waitDeadline: secondDeadline) }
        try await f.eventually { f.clock.pendingSleeps.map(\.deadline).contains(secondDeadline) }
        gate.resolve(())

        let firstResult = try await f.finish { await first.value }
        let secondResult = try await f.finish { await second.value }
        XCTAssertTrue(firstResult)
        XCTAssertTrue(secondResult)
        XCTAssertEqual(f.launches.map(\.route), [route])
    }

    func testSharedDeliveryOwnsOneTimeoutWithoutEarlierCallerDeadlines() async throws {
        let f = try fixture()
        let request = f.request()
        let service = f.service()
        var completion: ((Bool) -> Void)?
        f.onLaunch = { _, _, callback in completion = callback }
        let deadline = f.clock.uptimeNanoseconds + 5_000_000_000
        let first = Task { await service.reconcile(.init(request), intent: .admission) }
        try await f.eventually { completion != nil && f.clock.pendingSleeps.map(\.deadline) == [deadline] }
        let second = Task { await service.reconcile(.init(request), intent: .admission) }
        let third = Task { await service.reconcile(.init(request), intent: .admission) }
        f.deliver(request)
        completion?(true)
        let results = await [first.value, second.value, third.value]
        XCTAssertEqual(results, [.pending, .pending, .pending])
        XCTAssertEqual(f.launches.count, 1)
        XCTAssertEqual(f.clock.registrations.filter { $0.deadline == deadline }.count, 1)
        XCTAssertTrue(f.clock.pendingSleeps.map(\.deadline).isEmpty)
    }

    func testIdenticalRoutesShareDeliveryDespiteCancelledWaiter() async throws {
        let f = try fixture()
        let request = f.request()
        let gate = f.makeGate()
        f.onValidate = { _ in
            await gate.wait()
            return true
        }
        f.onLaunch = { _, _, completion in
            f.deliver(request)
            completion(true)
        }
        let service = f.service()
        let first = Task { await service.reconcile(.init(request), intent: .admission) }
        try await f.eventually { !f.validations.isEmpty }
        let second = Task { await service.reconcile(.init(request), intent: .admission) }
        first.cancel()
        gate.resolve(())
        let result = try await f.finish { await second.value }
        XCTAssertEqual(result, .pending)
        let cancelledResult = await first.value
        XCTAssertEqual(cancelledResult, .unavailable)
        XCTAssertEqual(f.launches.count, 1)
    }

    func testReceiptWaitDoesNotBlockAnotherApprovalOrWalletOpen() async throws {
        let f = try fixture()
        let firstRequest = f.request()
        let secondRequest = f.request(id: 2)
        let runtime = f.runtime()
        f.onLaunch = { _, route, completion in
            f.processes[42] = runtime
            if route == f.route(secondRequest) { f.deliver(secondRequest, runtime: runtime) }
            completion(true)
        }
        let service = f.service()
        var firstResult: NativeApprovalReconciliationResult?
        let first = Task { firstResult = await service.reconcile(.init(firstRequest), intent: .admission) }
        try await f.eventually {
            f.launches.count == 1 && f.clock.pendingSleeps.map(\.deadline).contains(f.clock.uptimeNanoseconds + 50_000_000)
        }

        let secondResult = try await f.finish {
            await service.reconcile(.init(secondRequest), intent: .admission)
        }
        let opened = try await f.finish { await service.openWallet() }

        XCTAssertEqual(secondResult, .pending)
        XCTAssertTrue(opened)
        XCTAssertNil(firstResult)
        XCTAssertEqual(f.launches.map(\.route), [
            f.route(firstRequest), f.route(secondRequest),
            .showWallet(workflowVersion: ExtensionBridge.workflowVersion),
        ])
        XCTAssertEqual(f.launches.map(\.target), [
            .launch(url: f.bundleURL.standardizedFileURL),
            .running(url: f.bundleURL.standardizedFileURL, processIdentifier: 42,
                     runtimeInstanceIdentifier: runtime.instanceIdentifier),
            .running(url: f.bundleURL.standardizedFileURL, processIdentifier: 42,
                     runtimeInstanceIdentifier: runtime.instanceIdentifier),
        ])
        f.deliver(firstRequest, runtime: runtime)
        try await f.advanceClock(by: 50_000_000)
        try await f.finish { await first.value }
        XCTAssertEqual(firstResult, .pending)
    }

    func testStalledRunningSendDoesNotBlockAnotherRoute() async throws {
        let f = try fixture()
        let firstRequest = f.request()
        let secondRequest = f.request(id: 2)
        let runtime = f.runtime()
        f.processes[42] = runtime
        var firstCallback: ((Bool) -> Void)?
        f.onLaunch = { _, route, completion in
            if route == f.route(firstRequest) {
                firstCallback = completion
            } else {
                f.deliver(secondRequest, runtime: runtime)
                completion(true)
            }
        }
        let service = f.service()
        var firstResult: NativeApprovalReconciliationResult?
        let first = Task { firstResult = await service.reconcile(.init(firstRequest), intent: .admission) }
        try await f.eventually { firstCallback != nil }

        let secondResult = try await f.finish {
            await service.reconcile(.init(secondRequest), intent: .admission)
        }

        XCTAssertEqual(secondResult, .pending)
        XCTAssertNil(firstResult)
        XCTAssertEqual(f.launches.map(\.route), [f.route(firstRequest), f.route(secondRequest)])
        XCTAssertTrue(f.launches.allSatisfy {
            $0.target == .running(url: f.bundleURL.standardizedFileURL, processIdentifier: 42,
                                 runtimeInstanceIdentifier: runtime.instanceIdentifier)
        })
        f.deliver(firstRequest, runtime: runtime)
        firstCallback?(true)
        try await f.finish { await first.value }
        XCTAssertEqual(firstResult, .pending)
    }

    func testCompletedPreparationTailsAllowSeveralPendingRunningSends() async throws {
        let f = try fixture()
        let requests = (1...3).map { f.request(id: $0) }
        let runtime = f.runtime()
        f.processes[42] = runtime
        var completions = [Int: (Bool) -> Void]()
        f.onLaunch = { _, route, completion in
            guard case .approval(_, let handle, _) = route else {
                return XCTFail("Expected approval delivery")
            }
            completions[handle.id] = completion
        }
        let service = f.service()
        var tasks = [Task<NativeApprovalReconciliationResult, Never>]()
        for request in requests {
            tasks.append(Task { await service.reconcile(.init(request), intent: .admission) })
            try await f.eventually { completions[request.handle.id] != nil }
        }

        XCTAssertEqual(f.launches.map(\.route), requests.map(f.route))
        XCTAssertTrue(f.launches.allSatisfy {
            $0.target == .running(url: f.bundleURL.standardizedFileURL, processIdentifier: 42,
                                 runtimeInstanceIdentifier: runtime.instanceIdentifier)
        })
        for (index, request) in requests.enumerated().reversed() {
            f.deliver(request, runtime: runtime)
            completions[request.handle.id]?(true)
            let result = try await f.finish { await tasks[index].value }
            XCTAssertEqual(result, .pending)
        }
        XCTAssertTrue(f.clock.pendingSleeps.map(\.deadline).isEmpty)
    }

    func testOlderDeliveryCompletionDoesNotReleaseSuccessorsColdPreparation() async throws {
        let f = try fixture()
        let requests = (1...3).map { f.request(id: $0) }
        let runtime = f.runtime()
        f.processes[42] = runtime
        var firstCompletion: ((Bool) -> Void)?
        var secondCompletion: ((Bool) -> Void)?
        f.onLaunch = { _, route, completion in
            if route == f.route(requests[0]) {
                firstCompletion = completion
            } else if route == f.route(requests[1]) {
                secondCompletion = completion
            } else {
                f.deliver(requests[2], runtime: runtime)
                completion(true)
            }
        }
        let service = f.service()
        let first = Task { await service.reconcile(.init(requests[0]), intent: .admission) }
        try await f.eventually { firstCompletion != nil }
        f.processes.removeAll()
        let second = Task { await service.reconcile(.init(requests[1]), intent: .admission) }
        try await f.eventually { secondCompletion != nil }

        f.setState(.responded, for: requests[0])
        firstCompletion?(true)
        let firstResult = try await f.finish { await first.value }
        XCTAssertEqual(firstResult, .responseReady)

        let callerDeadline = f.clock.uptimeNanoseconds + 4_000_000_000
        let third = Task {
            await service.reconcile(.init(requests[2]), intent: .admission, waitDeadline: callerDeadline)
        }
        try await f.eventually { f.clock.pendingSleeps.map(\.deadline).contains(callerDeadline) }
        XCTAssertEqual(f.launches.map(\.route), requests.prefix(2).map(f.route))
        XCTAssertEqual(f.launches[1].target, .launch(url: f.bundleURL.standardizedFileURL))

        f.deliver(requests[1], runtime: runtime)
        secondCompletion?(true)
        let secondResult = try await f.finish { await second.value }
        let thirdResult = try await f.finish { await third.value }
        XCTAssertEqual(secondResult, .pending)
        XCTAssertEqual(thirdResult, .pending)
        XCTAssertEqual(f.launches.map(\.route), requests.map(f.route))
        XCTAssertEqual(f.launches[2].target, .running(
            url: f.bundleURL.standardizedFileURL, processIdentifier: 42,
            runtimeInstanceIdentifier: runtime.instanceIdentifier
        ))
    }

    func testFocusAndMaintenanceWaitWithOneCallerDeadline() async throws {
        for intent in [NativeApprovalService.ReconciliationIntent.focus, .maintenance(allowDelivery: true)] {
            let f = try fixture()
            let request = f.request()
            let service = f.service(timeout: 500_000_000)
            let callerDeadline = f.clock.uptimeNanoseconds + 100_000_000
            let deliveryDeadline = f.clock.uptimeNanoseconds + 500_000_000
            var completion: ((Bool) -> Void)?
            f.onLaunch = { _, _, callback in completion = callback }
            let caller = Task {
                await service.reconcile(.init(request), intent: intent, waitDeadline: callerDeadline)
            }
            try await f.eventually { completion != nil && f.clock.pendingSleeps.map(\.deadline).count >= 2 }
            XCTAssertEqual(f.clock.pendingSleeps.map(\.deadline), [callerDeadline, deliveryDeadline])

            f.clock.advance(to: callerDeadline)
            let result = try await f.finish { await caller.value }
            XCTAssertEqual(result, .unavailable)
            XCTAssertEqual(f.clock.pendingSleeps.map(\.deadline), [deliveryDeadline])

            f.deliver(request)
            completion?(true)
            try await f.eventually { f.clock.pendingSleeps.map(\.deadline).isEmpty }
            XCTAssertEqual(f.launches.count, 1)
        }
    }

    func testConcurrentColdDeliveriesLaunchOnceThenUseRunningHelper() async throws {
        let f = try fixture()
        let firstRequest = f.request()
        let secondRequest = f.request(id: 2)
        let runtime = f.runtime()
        var firstCallback: ((Bool) -> Void)?
        f.onLaunch = { _, route, completion in
            if route == f.route(firstRequest) {
                firstCallback = completion
            } else {
                f.deliver(secondRequest, runtime: runtime)
                completion(true)
            }
        }
        let service = f.service()
        let first = Task { await service.reconcile(.init(firstRequest), intent: .admission) }
        try await f.eventually { firstCallback != nil }
        let secondDeadline = f.clock.uptimeNanoseconds + 4_000_000_000
        let second = Task {
            await service.reconcile(.init(secondRequest), intent: .admission, waitDeadline: secondDeadline)
        }
        try await f.eventually { f.clock.pendingSleeps.map(\.deadline).contains(secondDeadline) }
        XCTAssertEqual(f.launches.count, 1)

        f.deliver(firstRequest, runtime: runtime)
        firstCallback?(true)
        let firstResult = try await f.finish { await first.value }
        let secondResult = try await f.finish { await second.value }

        XCTAssertEqual(firstResult, .pending)
        XCTAssertEqual(secondResult, .pending)
        XCTAssertEqual(f.launches.map(\.route), [f.route(firstRequest), f.route(secondRequest)])
        XCTAssertEqual(f.launches.map(\.target), [
            .launch(url: f.bundleURL.standardizedFileURL),
            .running(url: f.bundleURL.standardizedFileURL, processIdentifier: 42,
                     runtimeInstanceIdentifier: runtime.instanceIdentifier),
        ])
    }

    func testQueuedDeliveryUsesItsAdmissionBudget() async throws {
        let f = try fixture()
        let firstRequest = f.request()
        let secondRequest = f.request(id: 2)
        var firstCallback: ((Bool) -> Void)?
        f.onLaunch = { _, route, completion in
            if route == f.route(firstRequest) {
                firstCallback = completion
            } else {
                f.deliver(secondRequest)
                completion(true)
            }
        }
        let service = f.service(timeout: 500_000_000)
        let first = Task { await service.reconcile(.init(firstRequest), intent: .admission) }
        try await f.eventually { firstCallback != nil }
        let second = Task {
            await service.reconcile(.init(secondRequest), intent: .admission, waitDeadline: f.clock.uptimeNanoseconds + 50_000_000)
        }
        try await f.eventually { f.clock.pendingSleeps.map(\.deadline).contains(f.clock.uptimeNanoseconds + 50_000_000) }
        f.clock.advance(to: f.clock.uptimeNanoseconds + 50_000_000)
        let earlyResult = await second.value
        XCTAssertEqual(earlyResult, .unavailable)
        XCTAssertEqual(f.launches.count, 1)
        let firstResult = try await f.finish(afterStarting: {
            try await f.advanceClock(by: 450_000_000)
        }) { await first.value }
        XCTAssertEqual(firstResult, .unavailable)
        f.processes[42] = f.runtime(build: "147")
        firstCallback?(true)
        try await f.waitForCallbacks()
        XCTAssertEqual(f.launches.map(\.route), [f.route(firstRequest)])
        XCTAssertTrue(f.quits.isEmpty)
        f.processes.removeAll()
        let later = try await f.finish { await service.reconcile(.init(secondRequest), intent: .admission) }
        XCTAssertEqual(later, .pending)
    }

    func testFailedSharedDeliveryAllowsLaterRetry() async throws {
        let f = try fixture()
        let request = f.request()
        let gate = f.makeGate()
        defer { gate.resolve(()) }
        f.onValidate = { _ in
            await gate.wait()
            return false
        }
        let service = f.service()
        let first = Task { await service.reconcile(.init(request), intent: .admission) }
        try await f.eventually { !f.validations.isEmpty }
        let secondDeadline = f.clock.uptimeNanoseconds + 4_000_000_000
        let second = Task { await service.reconcile(.init(request), intent: .admission, waitDeadline: secondDeadline) }
        try await f.eventually { f.clock.pendingSleeps.map(\.deadline).contains(secondDeadline) }
        gate.resolve(())
        let firstResult = try await f.finish { await first.value }
        let secondResult = await second.value
        XCTAssertEqual(firstResult, .unavailable)
        XCTAssertEqual(secondResult, .unavailable)
        XCTAssertTrue(f.launches.isEmpty)
        XCTAssertEqual(f.validations.count, 1)
        f.onValidate = nil
        f.onLaunch = { _, _, completion in
            f.deliver(request)
            completion(true)
        }
        let retried = try await f.finish { await service.reconcile(.init(request), intent: .admission) }
        XCTAssertEqual(retried, .pending)
        XCTAssertEqual(f.launches.count, 1)
    }

    func testCallerDeadlineDoesNotCancelSharedDelivery() async throws {
        let f = try fixture()
        let request = f.request()
        let gate = f.makeGate()
        f.onValidate = { _ in
            await gate.wait()
            return true
        }
        f.onLaunch = { _, _, completion in
            f.deliver(request)
            completion(true)
        }
        let service = f.service()
        let first = Task { await service.reconcile(.init(request), intent: .admission, waitDeadline: f.clock.uptimeNanoseconds + 50_000_000) }
        try await f.eventually { !f.validations.isEmpty }
        let second = Task { await service.reconcile(.init(request), intent: .admission) }
        f.clock.advance(to: f.clock.uptimeNanoseconds + 50_000_000)
        let timedOut = await first.value
        XCTAssertEqual(timedOut, .unavailable)
        gate.resolve(())
        let result = try await f.finish { await second.value }
        XCTAssertEqual(result, .pending)
        XCTAssertEqual(f.launches.count, 1)
    }

    func testAdmissionCallerDeadlineDoesNotStartReceiptFallback() async throws {
        let f = try fixture()
        let request = f.request()
        let gate = f.makeGate()
        defer { gate.resolve(()) }
        f.onValidate = { _ in await gate.wait(); return true }
        let service = f.service()
        let deadline = f.clock.uptimeNanoseconds + 50_000_000
        var lateRead = false
        f.onLoad = { handle in
            lateRead = lateRead || f.clock.uptimeNanoseconds >= deadline
            return .found(f.snapshots[handle]!)
        }
        let delivery = Task {
            await service.reconcile(.init(request), intent: .admission, waitDeadline: deadline)
        }
        try await f.eventually { !f.validations.isEmpty }
        f.clock.advance(to: deadline)
        let result = await delivery.value
        XCTAssertEqual(result, .unavailable)
        XCTAssertFalse(lateRead)
        XCTAssertTrue(f.launches.isEmpty)
        f.onLoad = nil
    }

    func testQueuedCallerTimeoutDoesNotReleasePreparationForLaterRoutes() async throws {
        let f = try fixture()
        let requests = (1...3).map { f.request(id: $0) }
        let runtime = f.runtime()
        var firstCallback: ((Bool) -> Void)?
        f.onLaunch = { _, route, completion in
            if route == f.route(requests[0]) {
                firstCallback = completion
            } else if let request = requests.first(where: { f.route($0) == route }) {
                f.deliver(request, runtime: runtime)
                completion(true)
            }
        }
        let service = f.service()
        let first = Task { await service.reconcile(.init(requests[0]), intent: .admission) }
        try await f.eventually { firstCallback != nil }
        let callerDeadline = f.clock.uptimeNanoseconds + 50_000_000
        let second = Task {
            await service.reconcile(.init(requests[1]), intent: .admission, waitDeadline: callerDeadline)
        }
        try await f.eventually { f.clock.pendingSleeps.map(\.deadline).contains(callerDeadline) }
        f.clock.advance(to: callerDeadline)
        let secondResult = try await f.finish { await second.value }
        XCTAssertEqual(secondResult, .unavailable)

        let thirdDeadline = f.clock.uptimeNanoseconds + 5_000_000_000
        let third = Task { await service.reconcile(.init(requests[2]), intent: .admission) }
        try await f.eventually { f.clock.pendingSleeps.map(\.deadline).contains(thirdDeadline) }
        XCTAssertEqual(f.launches.map(\.route), [f.route(requests[0])])

        f.deliver(requests[0], runtime: runtime)
        firstCallback?(true)
        let firstResult = try await f.finish { await first.value }
        let thirdResult = try await f.finish { await third.value }
        XCTAssertEqual(firstResult, .pending)
        XCTAssertEqual(thirdResult, .pending)
        XCTAssertEqual(f.launches.map(\.route), requests.map(f.route))
    }

    func testExpiredPreparationReleasesQueuedSuccessorWithoutReleasingItsGateAgain() async throws {
        let f = try fixture()
        let requests = (1...3).map { f.request(id: $0) }
        let runtime = f.runtime()
        let firstValidation = f.makeGate()
        let secondValidation = f.makeGate()
        defer { firstValidation.resolve(()); secondValidation.resolve(()) }
        var firstValidationReturned = false
        f.onValidate = { _ in
            if f.validations.count == 1 {
                await firstValidation.wait()
                firstValidationReturned = true
            } else if f.validations.count == 2 {
                await secondValidation.wait()
            }
            return true
        }
        f.onLaunch = { _, route, completion in
            if let request = requests.first(where: { f.route($0) == route }) {
                f.deliver(request, runtime: runtime)
                completion(true)
            }
        }
        let service = f.service(timeout: 500_000_000)
        let firstDeadline = f.clock.uptimeNanoseconds + 500_000_000
        let first = Task { await service.reconcile(.init(requests[0]), intent: .admission) }
        try await f.eventually { f.validations.count == 1 }
        f.clock.advance(to: f.clock.uptimeNanoseconds + 100_000_000)
        let secondDeadline = f.clock.uptimeNanoseconds + 500_000_000
        let second = Task { await service.reconcile(.init(requests[1]), intent: .admission) }
        try await f.eventually { f.clock.pendingSleeps.map(\.deadline).contains(secondDeadline) }

        f.clock.advance(to: firstDeadline)
        let firstResult = try await f.finish { await first.value }
        XCTAssertEqual(firstResult, .unavailable)
        try await f.eventually { f.validations.count == 2 }
        firstValidation.resolve(())
        try await f.eventually { firstValidationReturned }

        let thirdDeadline = f.clock.uptimeNanoseconds + 500_000_000
        let third = Task { await service.reconcile(.init(requests[2]), intent: .admission) }
        try await f.eventually { f.clock.pendingSleeps.map(\.deadline).contains(thirdDeadline) }
        XCTAssertEqual(f.validations.count, 2)
        XCTAssertTrue(f.launches.isEmpty)

        secondValidation.resolve(())
        let secondResult = try await f.finish { await second.value }
        let thirdResult = try await f.finish { await third.value }
        XCTAssertEqual(secondResult, .pending)
        XCTAssertEqual(thirdResult, .pending)
        XCTAssertEqual(f.launches.map(\.route), requests.dropFirst().map(f.route))
    }

    func testExpiredSuspendedDeliveryDoesNotBlockExplicitRetry() async throws {
        let f = try fixture()
        let request = f.request()
        let gate = f.makeGate()
        f.onValidate = { _ in
            if f.validations.count == 1 { await gate.wait() }
            return true
        }
        f.onLaunch = { _, _, completion in f.deliver(request); completion(true) }
        let service = f.service()
        let first = Task { await service.reconcile(.init(request), intent: .admission) }
        try await f.eventually { f.validations.count == 1 }
        f.clock.advance(to: f.clock.uptimeNanoseconds + 5_000_000_000)
        let expired = await first.value
        XCTAssertEqual(expired, .unavailable)
        let retried = try await f.finish { await service.reconcile(.init(request), intent: .admission) }
        XCTAssertEqual(retried, .pending)
        gate.resolve(())
        try await f.waitForCallbacks()
        XCTAssertEqual(f.launches.count, 1)
    }

    func testExpiredCallerDoesNotStartWork() async throws {
        let f = try fixture()
        let request = f.request()
        let result = await f.service().reconcile(.init(request), intent: .admission, waitDeadline: f.clock.uptimeNanoseconds)
        XCTAssertEqual(result, .unavailable)
        let reactivated = await f.service().reconcile(.init(request), intent: .focus, waitDeadline: f.clock.uptimeNanoseconds)
        XCTAssertEqual(reactivated, .unavailable)
        XCTAssertTrue(f.loads.isEmpty)
        XCTAssertTrue(f.validations.isEmpty)
        XCTAssertTrue(f.launches.isEmpty)
    }

    func testReactivationTimeoutDoesNotWaitForValidationOrBlockRetry() async throws {
        let f = try fixture()
        let request = f.request()
        f.deliver(request)
        let gate = f.makeGate()
        defer { gate.resolve(()) }
        f.onValidate = { _ in
            if f.validations.count == 1 { await gate.wait() }
            return true
        }
        f.onLaunch = { _, _, completion in completion(true) }
        let service = f.service(timeout: 100_000_000)
        let start = f.clock.uptimeNanoseconds
        let expired = try await f.finish(afterStarting: {
            try await f.eventually { f.validations.count == 1 }
            try await f.advanceClock(by: 100_000_000)
        }) { await service.reconcile(.init(request), intent: .focus) }
        XCTAssertEqual(expired, .unavailable)
        XCTAssertEqual(f.clock.uptimeNanoseconds, start + 100_000_000)
        XCTAssertTrue(f.launches.isEmpty)
        let retried = try await f.finish { await service.reconcile(.init(request), intent: .focus) }
        XCTAssertEqual(retried, .opened)
        gate.resolve(())
        try await f.waitForCallbacks()
        XCTAssertEqual(f.launches.count, 1)
        XCTAssertTrue(f.clears.isEmpty)
        XCTAssertTrue(f.quits.isEmpty)
    }

    func testCancelledReactivationReturnsWithoutRepairingOrFocusingAfterValidation() async throws {
        for build in ["148", "147"] {
            let f = try fixture()
            let request = f.request()
            f.deliver(request, runtime: f.runtime(build: build))
            let gate = f.makeGate()
            defer { gate.resolve(()) }
            f.onValidate = { _ in
                await gate.wait()
                return true
            }
            f.onLaunch = { _, _, completion in completion(true) }
            let service = f.service()
            let started = f.clock.uptimeNanoseconds
            let task = Task { await service.reconcile(.init(request), intent: .focus) }
            try await f.eventually { !f.validations.isEmpty }
            task.cancel()
            let result = try await f.finish { await task.value }
            XCTAssertEqual(result, .unavailable)
            XCTAssertEqual(f.clock.uptimeNanoseconds, started)
            gate.resolve(())
            try await f.waitForCallbacks()
            XCTAssertTrue(f.launches.isEmpty)
            XCTAssertTrue(f.quits.isEmpty)
            XCTAssertTrue(f.clears.isEmpty)
            XCTAssertTrue(f.clock.pendingSleeps.map(\.deadline).isEmpty)
        }
    }

    func testReactivationVerifiesCodeOnlyBeforeSending() async throws {
        let f = try fixture()
        let request = f.request()
        let runtime = f.runtime()
        f.deliver(request, runtime: runtime)
        f.onLaunch = { _, _, completion in completion(true) }
        let service = f.service()

        let result = try await f.finish {
            await service.reconcile(.init(request), intent: .focus)
        }

        XCTAssertEqual(result, .opened)
        XCTAssertEqual(f.validations.count, 1)
        XCTAssertEqual(f.launches.map(\.target), [
            .running(url: f.bundleURL.standardizedFileURL, processIdentifier: 42,
                     runtimeInstanceIdentifier: runtime.instanceIdentifier),
        ])
    }

    func testReactivationReconcilesReceiptReplacementDuringPreSendReload() async throws {
        let f = try fixture()
        let request = f.request()
        f.deliver(request)
        let replacement = f.runtime(pid: 84)
        f.onLoad = { handle in
            if f.loads.count == 3 {
                XCTAssertTrue(f.validations.isEmpty)
                f.deliver(request, runtime: replacement)
            }
            return f.snapshots[handle].map(ExtensionBridge.DeliveryObservationResult.found) ?? .missing
        }
        f.onLaunch = { _, _, completion in completion(true) }
        let service = f.service()

        let result = try await f.finish {
            await service.reconcile(.init(request), intent: .focus)
        }

        XCTAssertEqual(result, .opened)
        XCTAssertEqual(f.validations.count, 1)
        XCTAssertEqual(f.launches.map(\.target), [
            .running(url: f.bundleURL.standardizedFileURL, processIdentifier: 84,
                     runtimeInstanceIdentifier: replacement.instanceIdentifier),
        ])
        XCTAssertTrue(f.quits.isEmpty)
        XCTAssertTrue(f.clears.isEmpty)
    }

    func testReactivationRejectsChangedCodeDespiteUnchangedBundleVersion() async throws {
        let f = try fixture()
        let request = f.request()
        f.deliver(request)
        let version = try XCTUnwrap(AmbientRuntimeIdentity.bundleVersion(at: f.bundleURL))
        f.onValidate = { _ in f.validations.count == 1 }
        f.onLaunch = { _, _, completion in completion(true) }
        let service = f.service()

        let first = try await f.finish {
            await service.reconcile(.init(request), intent: .focus)
        }
        XCTAssertEqual(first, .opened)
        XCTAssertEqual(f.validations.count, 1)
        XCTAssertEqual(f.launches.count, 1)

        let result = try await f.finish {
            await service.reconcile(.init(request), intent: .focus)
        }

        XCTAssertEqual(result, .unavailable)
        XCTAssertEqual(AmbientRuntimeIdentity.bundleVersion(at: f.bundleURL), version)
        XCTAssertEqual(f.validations.count, 2)
        XCTAssertEqual(f.launches.count, 1)
        XCTAssertTrue(f.quits.isEmpty)
        XCTAssertTrue(f.clears.isEmpty)
    }

    func testReactivationRejectsRuntimeReplacementWithUnchangedReceipt() async throws {
        let f = try fixture()
        let request = f.request()
        f.deliver(request)
        f.onLoad = { handle in
            if f.loads.count == 3 {
                XCTAssertTrue(f.validations.isEmpty)
                f.processes[42] = f.runtime()
            }
            return f.snapshots[handle].map(ExtensionBridge.DeliveryObservationResult.found) ?? .missing
        }
        f.onLaunch = { _, _, completion in completion(true) }
        let service = f.service()

        let result = try await f.finish {
            await service.reconcile(.init(request), intent: .focus)
        }

        XCTAssertEqual(result, .unavailable)
        XCTAssertTrue(f.validations.isEmpty)
        XCTAssertTrue(f.launches.isEmpty)
        XCTAssertTrue(f.quits.isEmpty)
        XCTAssertTrue(f.clears.isEmpty)
    }

    func testReactivationCancellationImmediatelyReachesFinalValidation() async throws {
        let f = try fixture()
        let request = f.request()
        f.deliver(request)
        var caller: Task<NativeApprovalReconciliationResult, Never>?
        f.onValidate = { _ in
            if f.validations.count == 1 {
                caller?.cancel()
                XCTAssertTrue(Task.isCancelled)
            }
            return true
        }
        f.onLaunch = { _, _, completion in completion(true) }
        let service = f.service()
        let task = Task { await service.reconcile(.init(request), intent: .focus) }
        caller = task
        let result = try await f.finish { await task.value }
        XCTAssertEqual(result, .unavailable)
        XCTAssertEqual(f.validations.count, 1)
        XCTAssertTrue(f.launches.isEmpty)
    }

    func testReactivationFallbackPreservesRemainingCallerBudget() async throws {
        let f = try fixture()
        let request = f.request()
        var reads = 0
        f.onLoad = { _ in
            reads += 1
            if reads == 1 { f.clock.advance(to: f.clock.uptimeNanoseconds + 80_000_000) }
            return .found(request)
        }
        f.onLaunch = { _, _, _ in }
        let started = f.clock.uptimeNanoseconds
        let service = f.service()
        let result = try await f.finish(afterStarting: {
            try await f.eventually { f.launches.count == 1 }
            try await f.advanceClock(by: 20_000_000)
        }) {
            await service.reconcile(.init(request), intent: .focus, waitDeadline: started + 100_000_000)
        }
        XCTAssertEqual(result, .unavailable)
        XCTAssertEqual(f.clock.uptimeNanoseconds, started + 100_000_000)
        f.clock.advance(to: started + 5_080_000_000)
        try await f.eventually { f.clock.activeSleepCount == 0 }
        XCTAssertEqual(f.launches.count, 1)
    }

}
