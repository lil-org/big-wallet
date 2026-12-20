import WalletDomain
@testable import WalletAuthority
import Foundation
import Security
import XCTest
@testable import Big_Wallet

#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor
final class SecretHandlingTests: XCTestCase {
    func testInvalidationRejectsLateSecretResultsAndCallbacks() async {
        let session = SecretPresentationSession(validateExport: { _ in true })
        let token = session.begin()
        XCTAssertTrue(session.store(WalletExportedSecret(text: "secret"), for: token))
        let copyValue = { await session.textForTesting(for: token) }
        let copied = await copyValue()
        XCTAssertEqual(copied, "secret")

        session.invalidate()

        XCTAssertFalse(session.isCurrent(token))
        await session.assertText(nil, for: token)
        let lateCopy = await copyValue()
        XCTAssertNil(lateCopy)
        XCTAssertFalse(session.store(WalletExportedSecret(text: "late secret"), for: token))
        await session.assertText(nil, for: token)
    }

    func testNewPresentationClearsOldSecretAndRejectsOldTokens() async {
        let session = SecretPresentationSession(validateExport: { _ in true })
        let first = session.begin()
        XCTAssertTrue(session.store(WalletExportedSecret(text: "first secret"), for: first))

        let second = session.begin()

        XCTAssertNotEqual(first, second)
        XCTAssertFalse(session.isCurrent(first))
        XCTAssertTrue(session.isCurrent(second))
        await session.assertText(nil, for: first)
        await session.assertText(nil, for: second)
        XCTAssertFalse(session.store(WalletExportedSecret(text: "late first secret"), for: first))
        XCTAssertTrue(session.store(WalletExportedSecret(text: "second secret"), for: second))
        await session.assertText("second secret", for: second)
    }

    func testSourceChangeRetriesAnUnreadableValidationBeforeDiscardingSecret() async {
        var pending: CheckedContinuation<Void, Never>?
        var attempts = 0
        let session = SecretPresentationSession(validateExport: { _ in
            attempts += 1
            if attempts == 1 {
                await withCheckedContinuation { pending = $0 }
                throw WalletCredentialError.invalidPasswordData
            }
            return true
        })
        let token = session.begin()
        let secret = WalletExportedSecret(text: "secret")
        XCTAssertTrue(session.store(secret, for: token))
        let validated = expectation(description: "Current source is validated")
        session.validate(token) { outcome in
            guard case .valid(let current) = outcome else {
                XCTFail("Reported an obsolete read failure")
                validated.fulfill()
                return
            }
            XCTAssertTrue(current === secret)
            validated.fulfill()
        }
        defer { pending?.resume(); session.invalidate() }
        guard await expectEventually({ pending != nil }) else { return }

        session.sourceDidChange { _, _ in XCTFail("Replaced the pending validation completion") }
        pending?.resume()
        pending = nil

        await fulfillment(of: [validated], timeout: 2)
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(secret.withText { XCTAssertEqual($0, "secret") })
    }

    func testCopyWaitsForAnAutomaticCheckAndOwnsTheResult() async {
        enum Result: CaseIterable { case current, unreadable, stale, staleDuringReload, transientDuringReload, dismissed }
        for result in Result.allCases {
            var pending: CheckedContinuation<Void, Never>?
            var checks = 0
            var finished = false
            let session = SecretPresentationSession(validateExport: { secret in
                checks += 1
                if checks > 1 {
                    XCTAssertTrue(finished)
                    return true
                }
                await withCheckedContinuation { pending = $0 }
                finished = true
                switch result {
                case .current, .dismissed: return true
                case .unreadable:
                    secret.invalidate()
                    throw WalletsManager.Error.unreadableBackup
                case .stale, .staleDuringReload: return false
                case .transientDuringReload: throw WalletCredentialError.failedToRead(errSecInteractionNotAllowed)
                }
            })
            defer { pending?.resume(); session.invalidate() }
            let token = session.begin()
            let secret = WalletExportedSecret(text: "secret")
            XCTAssertTrue(session.store(secret, for: token))
            session.sourceDidChange { _, _ in XCTFail("Passive validation replaced Copy") }
            guard await expectEventually({ pending != nil }) else { return }
            var completions = 0
            session.validateCopy(token, changeCount: { 12 }, begin: { true }) { outcome, count in
                completions += 1
                XCTAssertEqual(count, 12)
                switch (result, outcome) {
                case (.current, .valid(let current)), (.transientDuringReload, .valid(let current)):
                    XCTAssertTrue(current === secret)
                case (.unreadable, .unreadable): XCTAssertTrue(secret.isInvalidated)
                case (.stale, .stale), (.staleDuringReload, .stale): XCTAssertTrue(secret.isInvalidated)
                default: XCTFail("Unexpected Copy result")
                }
            }
            if result == .dismissed { session.invalidate() }
            if result == .staleDuringReload || result == .transientDuringReload {
                session.sourceDidChange { _, _ in XCTFail("Reload replaced the pending Copy") }
            }
            pending?.resume()
            pending = nil
            await expectEventually { finished && (result == .dismissed || completions > 0) }
            XCTAssertEqual(completions, result == .dismissed ? 0 : 1)
            XCTAssertEqual(checks, result == .current || result == .transientDuringReload ? 2 : 1)
        }
    }

    func testSourceChangeCannotReviveARejectedRevealOrCopy() async {
        for copying in [false, true] {
            let entered = expectation(description: "Validation started")
            let finished = expectation(description: "Rejected validation finished")
            let release = TestGate<Void>()
            var checks = 0
            let session = SecretPresentationSession(validateExport: { _ in
                checks += 1
                guard checks == 1 else { return true }
                entered.fulfill()
                await release.wait()
                return false
            })
            defer { release.resolve(()); session.invalidate() }
            let token = session.begin()
            let secret = WalletExportedSecret(text: "secret")
            XCTAssertTrue(session.store(secret, for: token))
            let complete: @MainActor (SecretPresentationSession.ValidationOutcome) -> Void = { outcome in
                if case .valid = outcome { XCTFail("A reload revived a rejected export") }
                if case .unreadable = outcome { XCTFail("A rejected export was reported as unreadable") }
                finished.fulfill()
            }
            if copying {
                session.validateCopy(token, changeCount: { 0 }, begin: { true }) { outcome, _ in complete(outcome) }
            } else {
                session.validate(token, then: complete)
            }
            await fulfillment(of: [entered], timeout: 2)
            session.sourceDidChange { _, _ in XCTFail("Reload replaced the pending validation") }
            release.resolve(())
            await fulfillment(of: [finished], timeout: 2)
            XCTAssertEqual(checks, 1)
            XCTAssertTrue(secret.isInvalidated)
        }
    }

    func testCopyKeepsTheFirstRequestAcrossReentryAndSourceChanges() async {
        var pending: CheckedContinuation<Void, Never>?
        var checks = 0
        let session = SecretPresentationSession(validateExport: { _ in
            checks += 1
            if checks == 1 { await withCheckedContinuation { pending = $0 } }
            return true
        })
        defer { pending?.resume(); session.invalidate() }
        let token = session.begin()
        let secret = WalletExportedSecret(text: "secret")
        XCTAssertTrue(session.store(secret, for: token))
        var starts = 0
        var reads = 0
        var completions = [Int]()
        func copy() {
            session.validateCopy(token, changeCount: { reads += 1; return reads }, begin: {
                starts += 1
                if starts == 1 { copy() }
                return true
            }) { outcome, count in
                guard case .valid(let value) = outcome else { return XCTFail("Expected a current export") }
                XCTAssertTrue(value === secret)
                completions.append(count)
            }
        }

        copy()
        guard await expectEventually({ pending != nil }) else { return }
        copy()
        session.sourceDidChange { _, _ in XCTFail("Lost the pending copy") }
        pending?.resume()
        pending = nil
        await expectEventually { !completions.isEmpty }
        copy()
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(completions, [1])
    }

    func testCopyFailureSurvivesReloadOnlyForTheOriginalPresentation() async {
        for replace in [false, true] {
            var pending: CheckedContinuation<Void, Never>?
            var finished = false
            var attempts = 0
            let session = SecretPresentationSession(validateExport: { secret in
                attempts += 1
                secret.invalidate()
                if attempts == 1 { await withCheckedContinuation { pending = $0 } }
                finished = true
                throw WalletsManager.Error.unreadableBackup
            })
            let token = session.begin()
            let secret = WalletExportedSecret(text: "secret")
            XCTAssertTrue(session.store(secret, for: token))
            var failures = 0
            session.validateCopy(token, changeCount: { 10 }, begin: { true }) { outcome, _ in
                guard case .unreadable = outcome else { return XCTFail("Lost the copy error") }
                failures += 1
            }
            defer { pending?.resume(); session.invalidate() }
            guard await expectEventually({ pending != nil }) else { return }
            XCTAssertTrue(session.isFinishingFailedValidation)
            XCTAssertFalse(secret.withText { _ in XCTFail("The copy still had readable bytes") })
            session.sourceDidChange { _, _ in XCTFail("Reload replaced the in-flight copy") }
            session.validateCopy(token, changeCount: { XCTFail("Duplicate copy recaptured the clipboard"); return 11 },
                                 begin: { XCTFail("Duplicate copy renewed access"); return true }) { _, _ in
                XCTFail("Duplicate copy replaced the first error")
            }
            if replace { _ = session.begin() }
            pending?.resume()
            pending = nil
            await expectEventually { finished && !session.isFinishingFailedValidation }
            XCTAssertFalse(session.isFinishingFailedValidation)
            XCTAssertEqual(failures, replace ? 0 : 1)
            XCTAssertEqual(attempts, 1)
        }
    }

    func testClipboardUsesLocalOnlyOptionsAndExpiresAfterThirtySeconds() {
        let fixture = ClipboardFixture()

        XCTAssertTrue(fixture.clipboard.copy("secret"))
        XCTAssertEqual(fixture.scheduler.intervals.count, 1)

        XCTAssertEqual(fixture.pasteboard.value, "secret")
        XCTAssertEqual(fixture.scheduler.intervals, [30])
        #if os(macOS)
        XCTAssertEqual(fixture.pasteboard.options, [.currentHostOnly])
        #endif

        fixture.clock.advance(by: 29_000_000_000)
        fixture.scheduler.fire(0)
        XCTAssertEqual(fixture.scheduler.intervals.count, 2)
        XCTAssertEqual(fixture.scheduler.cancellations, [true, false])
        XCTAssertEqual(fixture.pasteboard.value, "secret")
        XCTAssertEqual(fixture.scheduler.intervals, [30, 1])

        fixture.clock.advance(by: 1_000_000_000)
        fixture.scheduler.fire(1)
        XCTAssertEqual(fixture.pasteboard.clearCount, 1)
        XCTAssertNil(fixture.pasteboard.value)
    }

    func testClipboardExpirationPreservesReplacementContents() {
        let fixture = ClipboardFixture()
        fixture.clipboard.copy("secret")
        XCTAssertEqual(fixture.scheduler.intervals.count, 1)
        fixture.pasteboard.replace(with: "public address")
        fixture.clock.advance(by: 30_000_000_000)

        fixture.scheduler.fire(0)
        XCTAssertTrue(fixture.pasteboard.readCount > 0)

        XCTAssertEqual(fixture.pasteboard.value, "public address")
        XCTAssertEqual(fixture.pasteboard.clearCount, 0)
    }

    func testWallClockRollbackCannotExtendManagedClipboardExpiration() {
        let fixture = ClipboardFixture()
        fixture.clipboard.copy("secret")
        XCTAssertEqual(fixture.scheduler.intervals.count, 1)
        fixture.clock.setDate(fixture.clock.date.addingTimeInterval(-3_600))
        fixture.clock.advance(by: 30_000_000_000)

        fixture.scheduler.fire(0)
        XCTAssertEqual(fixture.pasteboard.clearCount, 1)

        XCTAssertNil(fixture.pasteboard.value)
        XCTAssertEqual(fixture.scheduler.intervals, [30])
    }

    func testRepeatedCopiesRetireOldTimerAndUseNewDeadline() {
        let fixture = ClipboardFixture()
        fixture.clipboard.copy("first secret")
        XCTAssertEqual(fixture.scheduler.intervals.count, 1)
        fixture.clock.advance(by: 10_000_000_000)
        fixture.clipboard.copy("second secret")
        XCTAssertEqual(fixture.scheduler.intervals.count, 2)
        XCTAssertEqual(fixture.scheduler.cancellations, [true, false])

        fixture.clock.advance(by: 20_000_000_000)
        fixture.scheduler.fire(0, evenIfCancelled: true)

        XCTAssertEqual(fixture.pasteboard.value, "second secret")
        XCTAssertEqual(fixture.pasteboard.clearCount, 0)
        XCTAssertEqual(fixture.scheduler.intervals.count, 2)
        XCTAssertEqual(fixture.scheduler.cancellations, [true, false])
        fixture.scheduler.fire(1)
        XCTAssertEqual(fixture.scheduler.intervals.count, 3)
        XCTAssertEqual(fixture.scheduler.intervals, [30, 30, 10])

        fixture.clock.advance(by: 10_000_000_000)
        fixture.scheduler.fire(2)
        XCTAssertEqual(fixture.pasteboard.clearCount, 1)
        XCTAssertNil(fixture.pasteboard.value)
    }

    func testReleasingClipboardCancelsTimerAndRejectsItsLateCallback() {
        let clock = TestClock(date: Date(timeIntervalSince1970: 1_000))
        let scheduler = ClipboardScheduler()
        let pasteboard = ClipboardPasteboard()
        var clipboard: SecretClipboard? = SecretClipboard(
            pasteboard: pasteboard.adapter,
            now: { clock.date },
            monotonicNow: { clock.instant },
            schedule: { scheduler.schedule($0, callback: $1) }
        )
        clipboard?.copy("secret")
        XCTAssertEqual(scheduler.cancellations, [false])

        clipboard = nil

        XCTAssertEqual(scheduler.cancellations, [true])
        pasteboard.replace(with: "replacement")
        clock.advance(by: 30_000_000_000)
        scheduler.fire(0, evenIfCancelled: true)
        XCTAssertEqual(pasteboard.value, "replacement")
        XCTAssertEqual(pasteboard.clearCount, 0)
    }

    func testFailedClipboardReplacementPreservesOriginalExpiration() {
        let fixture = ClipboardFixture()
        fixture.clipboard.copy("first secret")
        fixture.clock.advance(by: 10_000_000_000)
        fixture.pasteboard.writeFailsBeforeReplacement = true

        XCTAssertFalse(fixture.clipboard.copy("second secret"))

        XCTAssertEqual(fixture.pasteboard.value, "first secret")
        XCTAssertEqual(fixture.scheduler.intervals, [30])
        XCTAssertEqual(fixture.scheduler.cancellations, [false])
        fixture.clock.advance(by: 20_000_000_000)
        fixture.scheduler.fire(0)

        XCTAssertNil(fixture.pasteboard.value)
        XCTAssertEqual(fixture.pasteboard.clearCount, 1)
        XCTAssertEqual(fixture.scheduler.cancellations, [true])
    }

    func testFailedClipboardReplacementPreservesTerminationCleanup() {
        let fixture = ClipboardFixture()
        fixture.clipboard.copy("first secret")
        fixture.clock.advance(by: 10_000_000_000)
        fixture.pasteboard.writeFailsBeforeReplacement = true

        fixture.clipboard.copy("second secret")
        fixture.applicationNotifications.post(name: terminationNotification, object: nil)

        XCTAssertNil(fixture.pasteboard.value)
        XCTAssertEqual(fixture.pasteboard.clearCount, 1)
        XCTAssertEqual(fixture.scheduler.intervals, [30])
        XCTAssertEqual(fixture.scheduler.cancellations, [true])
    }

    #if os(macOS)
    func testClipboardPublishesConfidentialAndTransientMarkersWithTheSecret() throws {
        let fixture = ClipboardFixture()

        fixture.clipboard.copy("disposable secret")

        let item = try XCTUnwrap(fixture.pasteboard.item)
        XCTAssertEqual(item.string(forType: .string), "disposable secret")
        XCTAssertEqual(Set(item.types), [.string, .init("org.nspasteboard.ConcealedType"), .init("org.nspasteboard.TransientType")])
        XCTAssertNotNil(item.data(forType: .init("org.nspasteboard.ConcealedType")))
        XCTAssertNotNil(item.data(forType: .init("org.nspasteboard.TransientType")))
    }

    func testMarkedClipboardItemRetainsOwnershipThroughSystemPublication() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let clock = TestClock(date: Date(timeIntervalSince1970: 1_000))
        let scheduler = ClipboardScheduler()
        let clipboard = SecretClipboard(
            pasteboard: .macOS(
                prepare: { pasteboard.prepareForNewContents(with: $0) },
                writeItem: { pasteboard.writeObjects([$0]) },
                changeCount: { pasteboard.changeCount },
                clear: { pasteboard.clearContents() }
            ),
            monotonicNow: { clock.instant },
            schedule: { scheduler.schedule($0, callback: $1) }
        )

        XCTAssertTrue(clipboard.copy("disposable secret"))

        let item = try XCTUnwrap(pasteboard.pasteboardItems?.first)
        XCTAssertEqual(item.string(forType: .string), "disposable secret")
        XCTAssertNotNil(item.data(forType: .init("org.nspasteboard.ConcealedType")))
        XCTAssertNotNil(item.data(forType: .init("org.nspasteboard.TransientType")))
        clock.advance(by: 30_000_000_000)
        scheduler.fire(0)
        XCTAssertNil(pasteboard.string(forType: .string))
    }

    func testManagedClipboardExpiresWhileTaskIsInsideAppKitModalLoop() async throws {
        let observation = await Task { @MainActor in
            ClipboardModalProbe(replacesClipboard: false).run()
        }.value
        let observed = try XCTUnwrap(observation)

        XCTAssertTrue(observed.isModalRunning)
        XCTAssertNil(observed.value)
        XCTAssertEqual(observed.clearCount, 1)
        XCTAssertGreaterThan(observed.ownershipChecks, 0)
    }

    func testManagedClipboardPreservesReplacementInsideAppKitModalLoop() async throws {
        let observation = await Task { @MainActor in
            ClipboardModalProbe(replacesClipboard: true).run()
        }.value
        let observed = try XCTUnwrap(observation)

        XCTAssertTrue(observed.isModalRunning)
        XCTAssertEqual(observed.value, "replacement")
        XCTAssertEqual(observed.clearCount, 0)
        XCTAssertGreaterThan(observed.ownershipChecks, 0)
    }

    func testClipboardUsesOwnershipReturnedByPrepareRatherThanLaterChangeCount() {
        let fixture = ClipboardFixture()
        fixture.pasteboard.replacementDuringWrite = "another application's text"
        XCTAssertFalse(fixture.clipboard.copy("secret"))
        XCTAssertTrue(fixture.scheduler.intervals.isEmpty)
        XCTAssertTrue(fixture.pasteboard.readCount > 0)

        XCTAssertEqual(fixture.pasteboard.value, "another application's text")
        XCTAssertEqual(fixture.pasteboard.clearCount, 0)
    }

    func testFailedClipboardWriteDoesNotScheduleCleanupForAnotherOwner() {
        let fixture = ClipboardFixture()
        fixture.clipboard.copy("first secret")
        XCTAssertEqual(fixture.scheduler.intervals.count, 1)
        fixture.pasteboard.writeSucceeds = false
        fixture.pasteboard.replacementDuringWrite = "replacement"

        XCTAssertFalse(fixture.clipboard.copy("second secret"))
        XCTAssertEqual(fixture.scheduler.cancellations, [true])
        fixture.clock.advance(by: 30_000_000_000)
        fixture.scheduler.fire(0, evenIfCancelled: true)

        XCTAssertEqual(fixture.scheduler.intervals.count, 1)
        XCTAssertEqual(fixture.pasteboard.value, "replacement")
        XCTAssertEqual(fixture.pasteboard.clearCount, 0)
    }

    func testWakeClearsOverdueSecretAndRetiresScheduledTimer() {
        let fixture = ClipboardFixture()
        fixture.clipboard.copy("secret")
        XCTAssertEqual(fixture.scheduler.intervals.count, 1)
        fixture.clock.advance(by: 31_000_000_000)

        fixture.workspaceNotifications.post(name: NSWorkspace.didWakeNotification, object: nil)

        XCTAssertNil(fixture.pasteboard.value)
        XCTAssertEqual(fixture.pasteboard.clearCount, 1)
        XCTAssertEqual(fixture.scheduler.cancellations, [true])
        fixture.pasteboard.replace(with: "replacement")
        fixture.scheduler.fire(0, evenIfCancelled: true)
        XCTAssertEqual(fixture.pasteboard.value, "replacement")
        XCTAssertEqual(fixture.pasteboard.clearCount, 1)
    }

    func testWakeReschedulesRemainingTimeWithoutClearingNewContents() {
        let fixture = ClipboardFixture()
        fixture.clipboard.copy("secret")
        XCTAssertEqual(fixture.scheduler.intervals.count, 1)
        fixture.clock.advance(by: 20_000_000_000)

        fixture.workspaceNotifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(fixture.scheduler.intervals.count, 2)
        XCTAssertEqual(fixture.scheduler.intervals, [30, 10])
        XCTAssertEqual(fixture.scheduler.cancellations, [true, false])
        XCTAssertEqual(fixture.pasteboard.value, "secret")

        fixture.pasteboard.replace(with: "replacement")
        fixture.clock.advance(by: 11_000_000_000)
        fixture.workspaceNotifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(fixture.pasteboard.value, "replacement")
        XCTAssertEqual(fixture.pasteboard.clearCount, 0)
        XCTAssertEqual(fixture.scheduler.cancellations, [true, true])
    }
    #endif

    func testTerminationClearsOnlyOwnedSecret() {
        for replaceBeforeTermination in [false, true] {
            let fixture = ClipboardFixture()
            fixture.clipboard.copy("secret")
            XCTAssertEqual(fixture.scheduler.intervals.count, 1)
            if replaceBeforeTermination {
                fixture.pasteboard.replace(with: "replacement")
            }

            fixture.applicationNotifications.post(name: terminationNotification, object: nil)

            XCTAssertEqual(fixture.pasteboard.value, replaceBeforeTermination ? "replacement" : nil)
            XCTAssertEqual(fixture.pasteboard.clearCount, replaceBeforeTermination ? 0 : 1)
            XCTAssertEqual(fixture.scheduler.cancellations, [true])
            fixture.pasteboard.replace(with: "later replacement")
            fixture.clock.advance(by: 30_000_000_000)
            fixture.scheduler.fire(0, evenIfCancelled: true)
            XCTAssertEqual(fixture.pasteboard.value, "later replacement")
        }
    }

    func testAppDeactivationLeavesClipboardTimerRunning() {
        let fixture = ClipboardFixture()
        fixture.clipboard.copy("secret")
        XCTAssertEqual(fixture.scheduler.intervals.count, 1)

        fixture.applicationNotifications.post(name: deactivationNotification, object: nil)

        XCTAssertEqual(fixture.pasteboard.value, "secret")
        XCTAssertEqual(fixture.scheduler.cancellations, [false])
        fixture.clock.advance(by: 30_000_000_000)
        fixture.scheduler.fire(0)
        XCTAssertEqual(fixture.pasteboard.clearCount, 1)
        XCTAssertNil(fixture.pasteboard.value)
    }

    func testPresentationInvalidationDoesNotCancelClipboardExpiration() async {
        let fixture = ClipboardFixture()
        let session = SecretPresentationSession(validateExport: { _ in true })
        let token = session.begin()
        session.store(WalletExportedSecret(text: "secret"), for: token)
        let value = await session.textForTesting(for: token)
        fixture.clipboard.copy(value!)
        XCTAssertEqual(fixture.scheduler.intervals.count, 1)

        session.invalidate()

        await session.assertText(nil, for: token)
        XCTAssertEqual(fixture.pasteboard.value, "secret")
        XCTAssertEqual(fixture.scheduler.cancellations, [false])
        fixture.clock.advance(by: 30_000_000_000)
        fixture.scheduler.fire(0)
        XCTAssertEqual(fixture.pasteboard.clearCount, 1)
        XCTAssertNil(fixture.pasteboard.value)
    }

    func testSystemManagedClipboardNeverSchedulesOrManuallyClearsContents() {
        let clock = TestClock(date: Date(timeIntervalSince1970: 1_000))
        let notifications = NotificationCenter()
        var value: String?
        var deadline: Date?
        var writes = 0
        var schedules = 0
        let clipboard = SecretClipboard(
            pasteboard: .systemManaged { secret, expiresAt in
                value = secret
                deadline = expiresAt
                writes += 1
                return true
            },
            now: { clock.date },
            schedule: { _, _ in
                schedules += 1
                return {}
            },
            applicationNotifications: notifications,
            workspaceNotifications: notifications
        )
        clipboard.copy("secret")
        XCTAssertEqual(value, "secret")
        XCTAssertEqual(deadline, clock.date.addingTimeInterval(30))
        value = "another application's text"
        clock.advance(by: 31_000_000_000)

        notifications.post(name: activationNotification, object: nil)
        notifications.post(name: terminationNotification, object: nil)
        #if os(macOS)
        notifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        #endif

        XCTAssertEqual(value, "another application's text")
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(schedules, 0)
    }

    #if !os(macOS)
    func testUIKitReportsNoChangeWhenPasteboardWriteIsIgnored() {
        let clipboard = SecretClipboard(pasteboard: .uiKit(changeCount: { 3 }) { _, _ in })
        XCTAssertFalse(clipboard.copy("secret"))
    }

    func testUIKitAdapterWritesLocalOnlySystemExpirationWithoutAdoptingReplacement() {
        let clock = TestClock(date: Date(timeIntervalSince1970: 1_000))
        let notifications = NotificationCenter()
        var items = [[String: Any]]()
        var options = [UIPasteboard.OptionsKey: Any]()
        var schedules = 0
        var changes = 0
        let clipboard = SecretClipboard(
            pasteboard: .uiKit(changeCount: { changes }) { writtenItems, writtenOptions in
                items = writtenItems
                options = writtenOptions
                changes += 1
            },
            now: { clock.date },
            schedule: { _, _ in
                schedules += 1
                return {}
            },
            applicationNotifications: notifications
        )

        XCTAssertTrue(clipboard.copy("secret"))

        XCTAssertEqual(items.first?[UIPasteboard.typeAutomatic] as? String, "secret")
        XCTAssertEqual(options[.localOnly] as? Bool, true)
        XCTAssertEqual(options[.expirationDate] as? Date, clock.date.addingTimeInterval(30))
        items = [[UIPasteboard.typeAutomatic: "replacement"]]
        clock.advance(by: 31_000_000_000)
        notifications.post(name: activationNotification, object: nil)
        notifications.post(name: terminationNotification, object: nil)
        XCTAssertEqual(items.first?[UIPasteboard.typeAutomatic] as? String, "replacement")
        XCTAssertEqual(schedules, 0)
    }
    #endif

    func testActivationRechecksOverdueClipboardWithoutWaitingForTimer() {
        let fixture = ClipboardFixture()
        fixture.clipboard.copy("secret")
        fixture.clock.advance(by: 31_000_000_000)

        fixture.applicationNotifications.post(name: activationNotification, object: nil)

        XCTAssertNil(fixture.pasteboard.value)
        XCTAssertEqual(fixture.pasteboard.clearCount, 1)
    }

    private var terminationNotification: Notification.Name {
        #if os(macOS)
        NSApplication.willTerminateNotification
        #else
        UIApplication.willTerminateNotification
        #endif
    }

    private var activationNotification: Notification.Name {
        #if os(macOS)
        NSApplication.didBecomeActiveNotification
        #else
        UIApplication.didBecomeActiveNotification
        #endif
    }

    private var deactivationNotification: Notification.Name {
        #if os(macOS)
        NSApplication.didResignActiveNotification
        #else
        UIApplication.didEnterBackgroundNotification
        #endif
    }
}

#if os(macOS)
@MainActor
private final class ClipboardModalProbe: NSObject {
    struct Observation {
        let isModalRunning: Bool
        let value: String?
        let clearCount: Int
        let ownershipChecks: Int
    }

    private let pasteboard = ClipboardPasteboard()
    private let instant = ContinuousClock().now
    private let alert = NSAlert()
    private let replacesClipboard: Bool
    private var clockReads = 0
    private var observation: Observation?

    init(replacesClipboard: Bool) {
        self.replacesClipboard = replacesClipboard
    }

    func run() -> Observation? {
        let application = NSApplication.shared
        let previousKeyWindow = application.keyWindow
        let owner = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 300, height: 100),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        owner.isReleasedWhenClosed = false
        owner.alphaValue = 0
        owner.orderFront(nil)
        alert.messageText = "Disposable clipboard expiration test"
        alert.addButton(withTitle: "OK")
        alert.window.alphaValue = 0
        alert.window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))

        let clipboard = SecretClipboard(
            pasteboard: pasteboard.adapter,
            monotonicNow: { [self] in
                clockReads += 1
                return instant.advanced(by: .milliseconds(
                    clockReads == 1 ? 0 : clockReads == 2 ? 29_900 : 31_000
                ))
            }
        )
        var timers = [
            Timer(timeInterval: 0.3, target: self, selector: #selector(observe(_:)), userInfo: nil, repeats: false),
            Timer(timeInterval: 0.5, target: self, selector: #selector(closeModal(_:)), userInfo: nil, repeats: false),
        ]
        if replacesClipboard {
            timers.append(Timer(
                timeInterval: 0.05, target: self, selector: #selector(replaceClipboard(_:)), userInfo: nil, repeats: false
            ))
        }
        defer {
            timers.forEach { $0.invalidate() }
            alert.window.orderOut(nil)
            owner.close()
            previousKeyWindow?.makeKey()
        }
        clipboard.copy("disposable secret")
        timers.forEach { RunLoop.main.add($0, forMode: .modalPanel) }
        withExtendedLifetime(clipboard) {
            _ = alert.runModal()
        }
        return observation
    }

    @objc private func replaceClipboard(_ timer: Timer) {
        pasteboard.replace(with: "replacement")
    }

    @objc private func observe(_ timer: Timer) {
        observation = Observation(
            isModalRunning: NSApplication.shared.modalWindow === alert.window,
            value: pasteboard.value,
            clearCount: pasteboard.clearCount,
            ownershipChecks: pasteboard.readCount
        )
    }

    @objc private func closeModal(_ timer: Timer) {
        alert.buttons[0].performClick(nil)
    }
}
#endif

@MainActor
private final class ClipboardFixture {
    let clock = TestClock(date: Date(timeIntervalSince1970: 1_000))
    let scheduler = ClipboardScheduler()
    let pasteboard = ClipboardPasteboard()
    let applicationNotifications = NotificationCenter()
    let workspaceNotifications = NotificationCenter()
    let clipboard: SecretClipboard

    init() {
        clipboard = SecretClipboard(
            pasteboard: pasteboard.adapter,
            now: { [clock] in clock.date },
            monotonicNow: { [clock] in clock.instant },
            schedule: { [scheduler] in scheduler.schedule($0, callback: $1) },
            applicationNotifications: applicationNotifications,
            workspaceNotifications: workspaceNotifications
        )
    }
}

@MainActor
private final class ClipboardScheduler {
    private(set) var intervals = [TimeInterval]()
    private(set) var cancellations = [Bool]()
    private var callbacks = [@MainActor () -> Void]()

    func schedule(_ interval: Duration, callback: @escaping @MainActor () -> Void) -> (@MainActor () -> Void) {
        let components = interval.components
        intervals.append(Double(components.seconds) + Double(components.attoseconds) / 1e18)
        let index = callbacks.count
        callbacks.append(callback)
        cancellations.append(false)
        return { [weak self] in self?.cancellations[index] = true }
    }

    func fire(_ index: Int, evenIfCancelled: Bool = false) {
        guard evenIfCancelled || !cancellations[index] else { return }
        callbacks[index]()
    }
}

@MainActor
private final class ClipboardPasteboard {
    var value: String?
    var writeSucceeds = true
    var writeFailsBeforeReplacement = false
    var replacementDuringWrite: String?
    private var ownership = 0
    private(set) var clearCount = 0
    private(set) var readCount = 0
    #if os(macOS)
    private(set) var options = [NSPasteboard.ContentsOptions]()
    private(set) var item: NSPasteboardItem?
    #endif

    var adapter: SecretClipboard.Pasteboard {
        #if os(macOS)
        let adapter = SecretClipboard.Pasteboard.macOS(
            prepare: { [self] options in
                self.options.append(options)
                ownership += 1
                value = nil
                return ownership
            },
            writeItem: { [self] item in
                if writeSucceeds {
                    self.item = item
                    value = item.string(forType: .string)
                }
                if let replacementDuringWrite { replace(with: replacementDuringWrite) }
                return writeSucceeds
            },
            changeCount: { [self] in
                readCount += 1
                return ownership
            },
            clear: { [self] in clear() }
        )
        #else
        let adapter = SecretClipboard.Pasteboard.applicationManaged(
            write: { [self] secret in
                value = secret
                ownership += 1
                return ownership
            },
            changeCount: { [self] in
                readCount += 1
                return ownership
            },
            clear: { [self] in clear() }
        )
        #endif
        if case .applicationManaged(let write, let changeCount, let clear) = adapter {
            return .applicationManaged(
                write: { [self] secret in
                    guard !writeFailsBeforeReplacement else { return nil }
                    return write(secret)
                },
                changeCount: changeCount,
                clear: clear
            )
        }
        return adapter
    }

    func replace(with text: String) {
        value = text
        ownership += 1
    }

    private func clear() {
        value = nil
        ownership += 1
        clearCount += 1
    }
}

@MainActor
extension SecretPresentationSession {
    func textForTesting(for token: Token) async -> String? {
        await withCheckedContinuation { continuation in
            validate(token) { outcome in
                var text: String?
                if case .valid(let secret) = outcome { secret.withText { text = $0 } }
                continuation.resume(returning: text)
            }
        }
    }

    func assertText(_ expected: String?, for token: Token, file: StaticString = #filePath, line: UInt = #line) async {
        let text = await textForTesting(for: token)
        XCTAssertEqual(text, expected, file: file, line: line)
    }
}
