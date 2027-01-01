import WalletDomain
import WalletNetworking
@testable import WalletAuthority
@testable import WalletFlows
import Foundation
import Darwin
import XCTest
@testable import Big_Wallet

@MainActor
final class ApprovalExecutionTests: XCTestCase, PopupTestSupport {
    func testRequestScopeInvalidatesOwnedAccessOnceWithoutClearingBorrowedCatalog() {
        for explicitlyInvalidate in [false, true] {
            let catalog = WalletReviewCatalog(account: popupTestAccount())
            let owned = PopupSigningProbe(sign: { _ in .failure(.failedToSign) })
            var scoped: WalletSigningPreparation? = makeWalletSigningPreparationForTesting(
                scope: walletSigningScopeForTesting(approvedAccount: popupTestAccountDescriptor()),
                isCurrent: { true },
                sign: { operation, _ in await owned.sign(operation) },
                retireSigningMaterial: { owned.retireSigningMaterial() },
                commit: .vault(acquire: { WalletExecutionLease(release: {}) })
            )
            weak let scopedReference = scoped

            XCTAssertTrue(scoped?.validateCurrent() == true)
            if explicitlyInvalidate {
                scoped?.invalidate()
                scoped?.invalidate()
                XCTAssertFalse(scoped?.validateCurrent() == true)
                XCTAssertEqual(owned.retirementCount, 1)
            }
            scoped = nil

            XCTAssertNil(scopedReference)
            XCTAssertEqual(owned.retirementCount, 1)
            XCTAssertEqual(catalog.orderedAccounts.count, 1)
        }
    }

    func testSigningValidationRollbackDoesNotAcquireWalletLease() async throws {
        let store = try makeStore()
        let setup = try await makeExecutionSetup(store: store, id: 602)
        var acquisitions = 0
        let executor = DurableApprovalExecutor(
            store: store,
            environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in .rollback }) { _ in
                    .immediate(.failure(.internalError))
                }
            )
        )
        let result = await execute(executor, setup: setup, signing: makeWalletSigningPreparationForTesting(
                scope: walletSigningScopeForTesting(
                    approvedAccount: popupTestAccountDescriptor(), handle: setup.snapshot.handle,
                    deadline: setup.claim.executionDeadline
                ),
                commit: .vault(acquire: { acquisitions += 1; return WalletExecutionLease(release: {}) })
            ))
        XCTAssertEqual(result, .abandoned)
        XCTAssertEqual(acquisitions, 0)
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon"])
    }

    func testOrdinarySigningClaimRejectsNativeCommitBeforeResolution() async throws {
        let store = try makeStore()
        let setup = try await makeExecutionSetup(store: store, id: 612)
        let session = makeWalletSigningPreparationForTesting(
            scope: walletSigningScopeForTesting(
                approvedAccount: popupTestAccountDescriptor(), handle: setup.claim.handle,
                deadline: setup.claim.executionDeadline
            ),
            sign: { _, _ in
                XCTFail("An ordinary claim must reject native signing access")
                return .failure(.failedToSign)
            },
            commit: .native
        )
        let executor = DurableApprovalExecutor(store: store, environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                XCTFail("An ordinary claim must not execute with native commit authority")
                return .rollback
            })
        ))

        let result = await executor.execute(claim: setup.claim, prepare: { _ -> DurableApprovalExecutor.Preparation<Never> in
            .ready(consent: setup.consent, signing: session)
        }, resolve: { _ in
            XCTFail("Commit policy must be checked before resolving the approval")
            return .approved(setup.approval)
        })

        XCTAssertEqual(result, .finished(.abandoned))
        XCTAssertFalse(session.validateCurrent())
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon"])
    }

    func testUnavailableVaultCommitAbandonsOrdinaryAndNativeClaims() async throws {
        for native in [false, true] {
            let store = try makeStore()
            let setup = try await makeExecutionSetup(store: store, id: 613, native: native)
            var acquisitions = 0
            let session = makeWalletSigningPreparationForTesting(
                scope: WalletSigningScope(
                    handle: setup.claim.handle, approvedAccount: popupTestAccountDescriptor(),
                    signingDeadline: setup.claim.authority.signingDeadline(for: setup.claim.request)
                ),
                commit: .vault(acquire: { acquisitions += 1; return nil })
            )
            let executor = DurableApprovalExecutor(store: store, environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, permit in
                    approvedFailureForTesting(.userRejected, permit: permit)
                })
            ))

            let result = await execute(executor, setup: setup, signing: session)

            XCTAssertEqual(result, .abandoned)
            XCTAssertEqual(acquisitions, 1)
            XCTAssertFalse(session.validateCurrent())
            let events = await store.events()
            XCTAssertEqual(events, [native ? "nativeClaim" : "claim", "abandon"])
        }
    }

    func testUnavailablePreparationAbandonsOrdinaryAndNativeClaimsBeforeResolution() async throws {
        for native in [false, true] {
            for invalidated in [false, true] {
                let store = try makeStore()
                let setup = try await makeExecutionSetup(store: store, id: 614, native: native)
                let source = TestWalletSigningSource(
                    approvedAccount: popupTestAccountDescriptor(),
                    isCurrent: { invalidated },
                    sign: { _, _ in
                        XCTFail("Unavailable preparation must not sign")
                        return .failure(.authorizationUnavailable)
                    },
                    commit: native ? .native : .vault(acquire: {
                        XCTFail("Unavailable preparation must not acquire a commit lease")
                        return nil
                    })
                )
                let preparation = WalletSigningPreparation(
                    source: source,
                    scope: WalletSigningScope(
                        handle: setup.claim.handle, approvedAccount: popupTestAccountDescriptor(),
                        signingDeadline: setup.claim.authority.signingDeadline(for: setup.claim.request)
                    )
                )
                if invalidated { preparation.invalidate() }
                var resolutions = 0
                var authorizations = 0
                await store.setAuthorizationHook { authorizations += 1 }
                let executor = DurableApprovalExecutor(store: store, environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor()))

                let result = await executor.execute(
                    claim: setup.claim,
                    prepare: { _ -> DurableApprovalExecutor.Preparation<Never> in
                        .ready(consent: setup.consent, signing: preparation)
                    },
                    resolve: { _ in
                        resolutions += 1
                        return .approved(setup.approval)
                    }
                )

                XCTAssertEqual(result, .finished(.abandoned))
                XCTAssertEqual(resolutions, 0)
                XCTAssertEqual(authorizations, 0)
                XCTAssertFalse(preparation.validateCurrent())
                XCTAssertEqual(source.materialRetirementCount, 1)
                XCTAssertEqual(source.invalidationCount, 1)
                let events = await store.events()
                XCTAssertEqual(events, [native ? "nativeClaim" : "claim", "abandon"])
            }
        }
    }

    func testMobileDeadlineRollsBackAtEveryExactPrecommitBoundary() async throws {
        enum Boundary: CaseIterable { case postValidation, responseCompletion, broadcastCheckpoint }
        for (index, boundary) in Boundary.allCases.enumerated() {
            let clock = TestClock(date: Date(timeIntervalSince1970: 1_700_000_000))
            let leaseReleases = LockedTestValue(0)
            let store = try makeStore(clock: { clock.date })
            let setup = try await makeExecutionSetup(store: store, id: 450 + index)
            let deadline = setup.claim.executionDeadline
            if boundary == .responseCompletion { await store.setPermitCompletionHook { clock.setDate(deadline) } }
            if boundary == .broadcastCheckpoint { await store.setBroadcastCheckpointHook { clock.setDate(deadline) } }
            let processor = CompactPopupProcessor(execute: { _, _, signer, permit in
                boundary == .broadcastCheckpoint ? await popupPreparedBroadcast(permit: permit, signer: signer)
                    : approvedFailureForTesting(.internalError, permit: permit)
            }) { _ in .immediate(.failure(.internalError)) }
            let executor = DurableApprovalExecutor(
                store: store,
                environment: popupExecutionEnvironment(requestProcessor: processor,
                    broadcaster: PopupBroadcastSender { _, _ in
                        XCTFail("Expired broadcast must not be sent")
                        return .submissionUnknown(.ethereum(.transport))
                    },
                    clock: { clock.date }
                )
            )
            let result = await execute(executor, setup: setup, signing: makeWalletSigningPreparationForTesting(
                    scope: walletSigningScopeForTesting(
                        approvedAccount: popupTestAccountDescriptor(), handle: setup.snapshot.handle, deadline: deadline
                    ),
                    commit: .vault(acquire: {
                        if boundary == .postValidation { clock.setDate(deadline) }
                        return WalletExecutionLease { leaseReleases.withValue { $0 += 1 } }
                    }), clock: { clock.date }
                ))
            XCTAssertEqual(result, boundary == .responseCompletion ? .ownershipLost : .abandoned)
            XCTAssertEqual(leaseReleases.value, 1)
            let events = await store.events()
            XCTAssertEqual(events, boundary == .responseCompletion ? ["claim"] : ["claim", "abandon"])
            let recovered = try await store.snapshot(handle: setup.snapshot.handle)
            XCTAssertEqual(recovered.phase, .queued)
            let response = await store.response(handle: setup.snapshot.handle)
            XCTAssertNil(response)
            let checkpointed = await store.checkpointApprovalWasCommitted(handle: setup.snapshot.handle)
            XCTAssertFalse(checkpointed)
        }
    }

    func testBroadcastStillSendsWhenDeadlineExpiresAfterCheckpoint() async throws {
        let clock = TestClock(date: Date(timeIntervalSince1970: 1_700_000_000))
        let store = try makeStore(clock: { clock.date })
        let setup = try await makeExecutionSetup(store: store, id: 455)
        let deadline = setup.claim.executionDeadline
        let executor = DurableApprovalExecutor(
            store: store,
            environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, signer, permit in
                    await popupPreparedBroadcast(permit: permit, signer: signer)
                }) { _ in .immediate(.failure(.internalError)) },
                broadcaster: PopupBroadcastSender { _, _ in
                    await store.record("send")
                    return .rejected(.ethereum(.rpc(.serverError(4001, Strings.canceled))))
                },
                clock: { clock.date }
            )
        )
        let result = await execute(executor, setup: setup, signing: makeWalletSigningPreparationForTesting(
                scope: walletSigningScopeForTesting(
                    approvedAccount: popupTestAccountDescriptor(), handle: setup.snapshot.handle, deadline: deadline
                ),
                commit: .vault(acquire: { WalletExecutionLease { clock.setDate(deadline) } }),
                clock: { clock.date }
            ))
        XCTAssertEqual(result, .persisted)
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "checkpoint", "send", "complete"])
        let code = await store.completedErrorCode(handle: setup.snapshot.handle)
        XCTAssertEqual(code, 4001)
    }

    func testExecutionLeaseCoversDurableCommitAndEndsBeforeBroadcast() async throws {
        for broadcasts in [false, true] {
            let store = try makeStore()
            let setup = try await makeExecutionSetup(store: store, id: broadcasts ? 454 : 453)
            let state = CompactExecutionLeaseState()
            await store.setPermitCompletionHook { state.observeDurableCommit() }
            await store.setBroadcastCheckpointHook { state.observeDurableCommit() }
            let executor = DurableApprovalExecutor(
                store: store,
                environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, signer, permit in
                        broadcasts ? await popupPreparedBroadcast(permit: permit, signer: signer)
                            : approvedFailureForTesting(.internalError, permit: permit)
                    }) { _ in .immediate(.failure(.internalError)) },
                    broadcaster: PopupBroadcastSender { _, _ in
                        state.observeBroadcast()
                        return .rejected(.ethereum(.rpc(.serverError(4001, Strings.canceled))))
                    })
            )
            let result = await execute(executor, setup: setup, signing: makeWalletSigningPreparationForTesting(
                    scope: walletSigningScopeForTesting(
                        approvedAccount: popupTestAccountDescriptor(), handle: setup.snapshot.handle,
                        deadline: setup.claim.executionDeadline
                    ),
                    commit: .vault(acquire: { WalletExecutionLease { state.release() } })
                ))
            XCTAssertEqual(result, .persisted)
            XCTAssertTrue(state.wasHeldAtDurableCommit)
            XCTAssertTrue(state.isReleased)
            if broadcasts { XCTAssertTrue(state.wasReleasedBeforeBroadcast) }
        }
    }

    func testExecutorMapsClaimAbandonmentOutcomes() async throws {
        let outcomes: [(ExtensionBridge.StoreMutationResult, DurableApprovalExecutor.Result)] = [
            (.persisted, .abandoned),
            (.ownershipLost, .ownershipLost),
            (.retryablePersistenceFailure, .retryablePersistenceFailure),
        ]
        for (release, expected) in outcomes {
            let store = try makeStore()
            let setup = try await makeExecutionSetup(store: store, id: 611, signing: false)
            if release != .persisted { await store.forceNextAbandonResult(release) }
            let executor = DurableApprovalExecutor(store: store, environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                    XCTFail("An unprepared approval must not execute")
                    return .rollback
                })
            ))
            let result = await executor.execute(claim: setup.claim, prepare: { _ -> DurableApprovalExecutor.Preparation<Never> in
                .abandon
            }, resolve: { _ in
                XCTFail("An unprepared approval must not resolve consent")
                return .abandon
            })
            XCTAssertEqual(result, .finished(expected))
            let events = await store.events()
            XCTAssertEqual(events, ["claim", "abandon"])
            let lockURL = await store.operationLockURL(handle: setup.snapshot.handle)
            if FileManager.default.fileExists(atPath: lockURL.path) {
                XCTAssertTrue(try popupOperationLockIsAvailable(at: lockURL))
            }
        }
    }

    func testCancellationBeforePreparationReturnsOrdinaryAbandonment() async throws {
        let store = try makeStore()
        let setup = try await makeExecutionSetup(store: store, id: 731, signing: false)
        let executor = DurableApprovalExecutor(store: store, environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor()))
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await executor.execute(claim: setup.claim, prepare: { _ in
                XCTFail("Canceled execution must not enter preparation")
                return .stopped("unreachable")
            }, resolve: { _ in
                XCTFail("Canceled execution must not resolve consent")
                return .abandon
            })
        }
        let outcome = await task.value
        XCTAssertEqual(outcome, .finished(.abandoned))
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon"])
    }

    func testStoppedPreparationPreservesReasonAndClaimReleaseOutcome() async throws {
        enum Stop: CaseIterable, Equatable, Sendable {
            case notAccepted, authenticationCancelled, feeCorrectionRequired
        }
        for reason in Stop.allCases {
            for release in [ExtensionBridge.StoreMutationResult.persisted, .ownershipLost, .retryablePersistenceFailure] {
                let store = try makeStore()
                let setup = try await makeExecutionSetup(store: store, id: 730, signing: false)
                if release != .persisted { await store.forceNextAbandonResult(release) }
                let executor = DurableApprovalExecutor(store: store, environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                        XCTFail("Stopped preparation must not execute")
                        return .rollback
                    })
                ))
                let outcome = await executor.execute(claim: setup.claim, prepare: { _ in
                    .stopped(reason)
                }, resolve: { _ in
                    XCTFail("Stopped preparation must not resolve consent")
                    return .abandon
                })
                XCTAssertEqual(outcome, .preparationStopped(reason: reason, release: release))
                let events = await store.events()
                XCTAssertEqual(events, ["claim", "abandon"])
                let lockURL = await store.operationLockURL(handle: setup.snapshot.handle)
                if FileManager.default.fileExists(atPath: lockURL.path) {
                    XCTAssertTrue(try popupOperationLockIsAvailable(at: lockURL))
                }
                let replay = await executor.execute(claim: setup.claim, prepare: { _ in
                    XCTFail("Released preparation cannot be entered again")
                    return .stopped(reason)
                }, resolve: { _ in
                    XCTFail("Released preparation cannot resolve consent")
                    return .abandon
                })
                XCTAssertEqual(replay, .finished(.ownershipLost))
                let replayEvents = await store.events()
                XCTAssertEqual(replayEvents, events)
            }
        }
    }

    func testCorrectionReviewRequiresCurrentBindingCatalogAndNetwork() async throws {
        enum Change: CaseIterable { case none, catalog, missingNetwork, endpoint, binding }
        for change in Change.allCases {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(id: 726, provider: .ethereum, method: "signTransaction"), in: store)
            let other = try await enqueue(popupSnapshot(id: 727, provider: .ethereum, method: "signTransaction"), in: store)
            let catalog = WalletReviewCatalog(account: popupTestAccount())
            var currentCatalog = catalog
            let network = popupTransactionNetwork()
            var currentNetwork: ApprovalNetworkResolution = .resolved(.init(network: network, source: .custom))
            let signer = PopupSigningProbe(sign: { _ in
                XCTFail("A correction cannot sign")
                return .failure(.failedToSign)
            })
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: popupWalletEnvironment(reviewCatalog: { currentCatalog }) { _, authorization in
                    .unlocked(catalog: catalog, preparation: makeWalletSigningPreparationForTesting(
                        scope: authorization,
                        sign: { operation, _ in await signer.sign(operation) },
                        retireSigningMaterial: { signer.retireSigningMaterial() }
                    ))
                },
                loadsTransactionContext: false,
                transactionApprovalOperations: .init(prepare: { transaction, _, _ in
                    let source = PopupPreparationSource()
                    let prepared = popupPreparedTransaction(transaction)
                    source.yieldPreparedFields(prepared)
                    source.ready()
                    return source.stream
                }, preflight: { transaction, _ in
                    switch change {
                    case .none: break
                    case .catalog: currentCatalog = WalletReviewCatalog(account: popupTestAccount())
                    case .missingNetwork: currentNetwork = .missing
                    case .endpoint:
                        currentNetwork = .resolved(.init(network: EthereumNetwork(
                            chainId: network.chainId, name: network.name, symbol: network.symbol,
                            nativeCurrencyDecimals: 18,
                            rpcEndpoint: .unauthenticated(URL(string: "https://changed.example")!),
                            isTestnet: true, mightShowPrice: false, explorer: nil
                        ), source: .custom))
                    case .binding:
                        await store.transformNextLoad { value in
                            .init(handle: value.handle, state: value.state, nativeDeliveryNonce: value.nativeDeliveryNonce,
                                  host: value.host, configurationKey: value.configurationKey, revisions: value.revisions,
                                  createdAt: value.createdAt, enqueueAttempt: value.enqueueAttempt,
                                  sequence: value.sequence, requestBinding: other.requestBinding)
                        }
                    }
                    var updated = transaction
                    updated.replacePreparedFee(.legacy(gasPrice: 25), provenance: .init(gasPrice: .automatic))
                    return .walletManagedUpdated(.init(preparedFee: updated.preparedFee!, provenance: updated.feeProvenance), popupTransactionEstimate())
                }),
                approvalNetworkResolver: { _ in currentNetwork },
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                    XCTFail("A correction cannot execute")
                    return .rollback
                }) { _ in .approval(popupTransactionAction()) })
            )
            let token = try await materializeToken(controller: controller, snapshot: snapshot)
            let result = await controller.dispatchJSON(request: try popupCommand(
                subject: "approveRequest", id: snapshot.handle.id, requestToken: snapshot.handle.requestToken,
                reviewToken: token, payload: [:]
            ), profileIdentifier: nil)
            XCTAssertEqual(result["status"] as? String, "ok")
            XCTAssertEqual(signer.retirementCount, 1)
            XCTAssertTrue(signer.operations.isEmpty)
            let events = await store.events()
            XCTAssertEqual(events, ["claim", "abandon"])
            if change == .none {
                let review = try XCTUnwrap(result["review"] as? [String: Any])
                XCTAssertNotEqual(review["reviewToken"] as? String, token)
                XCTAssertNotNil(review["notice"])
            } else {
                XCTAssertEqual(result["state"] as? String, "error")
                XCTAssertNil(result["review"])
            }
        }
    }

    func testCatalogResolutionDeadlineReleasesClaimAndDiscardsLateApproval() async throws {
        let clock = TestClock(date: Date(timeIntervalSince1970: 1_700_000_000))
        let store = try makeStore(clock: { clock.date })
        let setup = try await makeExecutionSetup(store: store, id: 610, signing: false)
        let gate = makeGate()
        let started = expectation(description: "catalog refresh started")
        let finished = expectation(description: "catalog deadline returned before refresh")
        let late = expectation(description: "late catalog refresh discarded")
        let executor = DurableApprovalExecutor(
            store: store,
            environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                    XCTFail("A catalog result arriving after the deadline must not execute")
                    return .rollback
                }),
                clock: { setup.claim.executionDeadline.addingTimeInterval(-0.01) }
            )
        )
        let task = Task {
            let result = await executor.execute(
                claim: setup.claim,
                prepare: { _ -> DurableApprovalExecutor.Preparation<Never> in .ready(consent: setup.consent, signing: nil) },
                resolve: { _ in
                    started.fulfill()
                    await gate.wait()
                    XCTAssertTrue(Task.isCancelled)
                    late.fulfill()
                    return .approved(setup.approval)
                }
            )
            XCTAssertEqual(result, .finished(.abandoned))
            finished.fulfill()
        }
        await fulfillment(of: [started, finished], timeout: 1)
        let beforeLateResult = await store.events()
        XCTAssertEqual(beforeLateResult, ["claim", "abandon"])
        gate.resolve(())
        await task.value
        await fulfillment(of: [late], timeout: 1)
        let afterLateResult = await store.events()
        XCTAssertEqual(afterLateResult, beforeLateResult)
    }

    func testOperationTimeoutReturnsBeforeUncooperativeWorkAndNeverSendsLateBroadcast() async throws {
        let clock = TestClock(date: Date(timeIntervalSince1970: 1_700_000_000))
        let store = try makeStore(clock: { clock.date })
        let setup = try await makeExecutionSetup(store: store, id: 456)
        let gate = makeGate()
        let deadlineGate = makeGate()
        let started = expectation(description: "signed broadcast prepared before operation stalls")
        let finished = expectation(description: "timed out before gate opened")
        let late = expectation(description: "late operation returned")
        clock.setDate(setup.claim.executionDeadline.addingTimeInterval(-0.1))
        var leases = 0
        let executor = DurableApprovalExecutor(
            store: store,
            environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, signer, permit in
                    let prepared = await popupPreparedBroadcast(permit: permit, signer: signer)
                    guard case .broadcast = prepared else {
                        XCTFail("Expected a signed broadcast before the operation stalls")
                        return .rollback
                    }
                    started.fulfill()
                    await gate.wait()
                    XCTAssertTrue(Task.isCancelled)
                    late.fulfill()
                    return prepared
                }) { _ in .immediate(.failure(.internalError)) },
                broadcaster: PopupBroadcastSender { _, _ in
                    XCTFail("Late prepared broadcast must not send")
                    return .submissionUnknown(.ethereum(.transport))
                },
                clock: { clock.date },
                waitForExecutionDeadline: { deadline in
                    await deadlineGate.wait()
                    guard !Task.isCancelled else { return }
                    clock.setDate(deadline)
                }
            )
        )
        let task = Task { @MainActor in
            let result = await execute(executor, setup: setup, signing: makeWalletSigningPreparationForTesting(
                    scope: walletSigningScopeForTesting(
                        approvedAccount: popupTestAccountDescriptor(), handle: setup.snapshot.handle,
                        deadline: setup.claim.executionDeadline
                    ),
                    commit: .vault(acquire: { leases += 1; return WalletExecutionLease(release: {}) }),
                    clock: { clock.date }
                ))
            XCTAssertEqual(result, .abandoned)
            finished.fulfill()
        }
        await fulfillment(of: [started], timeout: 1)
        deadlineGate.resolve(())
        await fulfillment(of: [finished], timeout: 1)
        XCTAssertEqual(leases, 0)
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon"])
        gate.resolve(())
        await task.value
        await fulfillment(of: [late], timeout: 1)
        let after = await store.events()
        XCTAssertEqual(after, events)
    }

    func testExpiredOperationDeadlineNeverStartsWorkOrAcquiresLease() async throws {
        for kind in ["ordinary", "mobile", "native"] {
            for offset in [0.0, 1.0] {
                let clock = TestClock(date: Date(timeIntervalSince1970: 1_700_000_000))
                let store = try makeStore(clock: { clock.date })
                let setup = try await makeExecutionSetup(store: store, id: 457, native: kind == "native", signing: kind != "ordinary")
                let executor = DurableApprovalExecutor(
                    store: store,
                    environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                            XCTFail("Expired operation must not start")
                            return .rollback
                        }) { _ in .immediate(.failure(.internalError)) },
                        clock: { setup.claim.executionDeadline.addingTimeInterval(offset) }
                    )
                )
                let result: DurableApprovalExecutor.Result
                if kind == "ordinary" {
                    result = await execute(executor, setup: setup, signing: nil)
                } else {
                    let session = makeWalletSigningPreparationForTesting(
                        scope: walletSigningScopeForTesting(
                            approvedAccount: popupTestAccountDescriptor(), handle: setup.snapshot.handle,
                            deadline: setup.claim.authority.signingDeadline(for: setup.claim.request)
                        ),
                        sign: { _, _ in
                            XCTFail("Expired operation must not sign"); return .failure(.failedToSign)
                        },
                        commit: kind == "native" ? .native : .vault(acquire: { XCTFail("Expired operation must not acquire a lease"); return nil }),
                        clock: { setup.claim.executionDeadline.addingTimeInterval(offset) }
                    )
                    defer { session.invalidate() }
                    result = await execute(executor, setup: setup, signing: session)
                }
                XCTAssertEqual(result, .abandoned)
                let events = await store.events()
                XCTAssertEqual(events, [kind == "native" ? "nativeClaim" : "claim", "abandon"])
            }
        }
    }

    func testCallerCancellationAfterCheckpointPersistsTheBroadcastResult() async throws {
        for native in [false, true] {
            let busy = LockedTestValue(false)
            var operations = AuthorityFileLock.Operations.live
            operations.flock = { descriptor, operation in
                if operation & LOCK_EX != 0 && busy.withValue({ pending in
                    defer { pending = false }
                    return pending
                }) { throw POSIXError(.EAGAIN) }
                try AuthorityFileLock.Operations.live.flock(descriptor, operation)
            }
            let store = try ApprovalStoreTestFixture(lockOperations: operations)
            addTeardownBlock { try await store.cleanup() }
            await store.setPermitCompletionHook { busy.value = true }
            let setup = try await makeExecutionSetup(store: store, id: 607, native: native)
            let gate = makeGate()
            let started = expectation(description: "broadcast started after checkpoint")
            let executor = DurableApprovalExecutor(
                store: store,
                environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, signer, permit in
                        await popupPreparedBroadcast(permit: permit, signer: signer)
                    }) { _ in .immediate(.failure(.internalError)) },
                    broadcaster: PopupBroadcastSender { _, _ in
                            await store.record("send")
                            started.fulfill()
                            await gate.wait()
                            XCTAssertFalse(Task.isCancelled)
                            return .rejected(.ethereum(.rpc(.serverError(4001, Strings.canceled))))
                        })
            )
            let task = Task { @MainActor in
                await execute(executor, setup: setup, signing: makeExecutionSigningSession(setup, native: native))
            }
            await fulfillment(of: [started], timeout: 1)
            task.cancel()
            gate.resolve(())
            let taskResult = await task.value
            XCTAssertEqual(taskResult, .persisted)
            XCTAssertFalse(busy.value)
            let events = await store.events()
            XCTAssertEqual(events, [native ? "nativeClaim" : "claim", "checkpoint", "send", "complete"])
            let response = await store.response(handle: setup.snapshot.handle)
            XCTAssertEqual(response?["approvalCommitted"] as? Bool, true)
            XCTAssertEqual((response?["error"] as? [String: Any])?["code"] as? Int, 4001)

        }
    }

    func testCancellationAtCommittedCheckpointStillStartsBroadcastOnce() async throws {
        for native in [false, true] {
            let store = try makeStore()
            let setup = try await makeExecutionSetup(store: store, id: 608, native: native)
            await store.setBroadcastCheckpointCommittedHook { withUnsafeCurrentTask { $0?.cancel() } }
            let executor = DurableApprovalExecutor(
                store: store,
                environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, signer, permit in
                        await popupPreparedBroadcast(permit: permit, signer: signer)
                    }) { _ in .immediate(.failure(.internalError)) },
                    broadcaster: PopupBroadcastSender { _, _ in
                            XCTAssertFalse(Task.isCancelled)
                            await store.record("send")
                            return .rejected(.ethereum(.rpc(.serverError(4001, Strings.canceled))))
                        })
            )
            let task = Task { @MainActor in
                await execute(executor, setup: setup, signing: makeExecutionSigningSession(setup, native: native))
            }
            let taskResult = await task.value
            XCTAssertEqual(taskResult, .persisted)
            XCTAssertTrue(task.isCancelled)
            let events = await store.events()
            XCTAssertEqual(events, [native ? "nativeClaim" : "claim", "checkpoint", "send", "complete"])
            let response = await store.response(handle: setup.snapshot.handle)
            XCTAssertEqual(response?["approvalCommitted"] as? Bool, true)

        }
    }

    func testCopiedClaimCannotPrepareTwiceAcrossExecutors() async throws {
        let store = try makeStore()
        let setup = try await makeExecutionSetup(store: store, id: 609)
        let gate = makeGate()
        let started = expectation(description: "original preparation started")
        let access = PopupSigningProbe(sign: { _ in .failure(.failedToSign) })
        let signer = makeWalletSigningPreparationForTesting(
            scope: walletSigningScopeForTesting(
                approvedAccount: popupTestAccountDescriptor(), handle: setup.claim.handle,
                deadline: setup.claim.executionDeadline
            ),
            isCurrent: { true },
            sign: { operation, _ in await access.sign(operation) },
            retireSigningMaterial: { access.retireSigningMaterial() },
            commit: .vault(acquire: { WalletExecutionLease(release: {}) })
        )
        var preparations = 0
        var executions = 0
        let processor = CompactPopupProcessor(execute: { _, _, _, permit in
            executions += 1
            return approvedFailureForTesting(.userRejected, permit: permit)
        }) { _ in .immediate(.failure(.internalError)) }
        let original = DurableApprovalExecutor(
            store: store,
            environment: popupExecutionEnvironment(requestProcessor: processor
            )
        )
        let duplicate = DurableApprovalExecutor(
            store: store,
            environment: popupExecutionEnvironment(requestProcessor: processor
            )
        )
        let task = Task { @MainActor in
            await original.execute(claim: setup.claim, prepare: { context -> DurableApprovalExecutor.Preparation<Never> in
                preparations += 1
                XCTAssertEqual(context.handle, setup.claim.handle)
                XCTAssertEqual(context.executionDeadline, setup.claim.executionDeadline)
                started.fulfill()
                await gate.wait()
                return .ready(consent: setup.consent, signing: signer)
            }, resolve: { _ in .approved(setup.approval) })
        }
        await fulfillment(of: [started], timeout: 1)
        let copiedClaim = setup.claim
        let duplicateResult = await duplicate.execute(claim: copiedClaim, prepare: { _ -> DurableApprovalExecutor.Preparation<Never> in
            XCTFail("A copied claim must not start another authentication or preparation")
            return .ready(consent: setup.consent, signing: signer)
        }, resolve: { _ in
            XCTFail("A copied claim must not resolve the original approval")
            return .approved(setup.approval)
        })
        XCTAssertEqual(duplicateResult, .finished(.ownershipLost))
        XCTAssertEqual(preparations, 1)
        XCTAssertEqual(access.retirementCount, 0)
        XCTAssertTrue(signer.validateCurrent())
        let before = await store.events()
        XCTAssertEqual(before, ["claim"])
        let lockURL = await store.operationLockURL(handle: setup.claim.handle)
        XCTAssertFalse(try popupOperationLockIsAvailable(at: lockURL))

        gate.resolve(())
        let result = await task.value
        XCTAssertEqual(result, .finished(.persisted))
        XCTAssertEqual(executions, 1)
        XCTAssertEqual(access.retirementCount, 1)
        let after = await store.events()
        XCTAssertEqual(after, ["claim", "complete"])
    }

    func testDuplicateExecutionCannotReleaseTheOriginalPermit() async throws {
        for signing in [false, true] {
            let store = try makeStore()
            let setup = try await makeExecutionSetup(store: store, id: signing ? 604 : 603, signing: signing)
            let gate = makeGate()
            let started = expectation(description: "original execution started")
            var executions = 0
            let executor = DurableApprovalExecutor(
                store: store,
                environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, permit in
                        executions += 1
                        started.fulfill()
                        await gate.wait()
                        return approvedFailureForTesting(.userRejected, permit: permit)
                    }) { _ in .immediate(.failure(.internalError)) }
                )
            )
            let session = makeWalletSigningPreparationForTesting(
                scope: walletSigningScopeForTesting(
                    approvedAccount: popupTestAccountDescriptor(), handle: setup.snapshot.handle,
                    deadline: setup.claim.executionDeadline
                )
            )
            defer { session.invalidate() }
            let task = Task { @MainActor in
                signing ? await execute(executor, setup: setup, signing: session)
                    : await execute(executor, setup: setup, signing: nil)
            }
            await fulfillment(of: [started], timeout: 1)
            let duplicate = signing
                ? await execute(executor, setup: setup, signing: session)
                : await execute(executor, setup: setup, signing: nil)
            XCTAssertEqual(duplicate, .ownershipLost)
            if signing { XCTAssertFalse(session.validateCurrent()) }
            let lockURL = await store.operationLockURL(handle: setup.snapshot.handle)
            XCTAssertFalse(try popupOperationLockIsAvailable(at: lockURL))
            guard case .found(let held) = await store.load(handle: setup.snapshot.handle) else {
                gate.resolve(()); _ = await task.value
                return XCTFail("Expected original execution")
            }
            XCTAssertEqual(held.phase, .approving)
            gate.resolve(())
            let taskResult = await task.value
        XCTAssertEqual(taskResult, .persisted)
            XCTAssertEqual(executions, 1)
        }
    }

    func testExecutorReleasesUnapprovedLeaseWhenAuthorizationAndAbandonFail() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 606, provider: .ethereum, method: "addEthereumChain"), in: store)
        await store.failNextAuthorization()
        await store.forceNextAbandonResult(.retryablePersistenceFailure)
        let controller = popupController(store: store)
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        _ = await controller.dispatchJSON(request: try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
        ), profileIdentifier: nil)
        let lockURL = await store.operationLockURL(handle: snapshot.handle)
        if FileManager.default.fileExists(atPath: lockURL.path) {
            XCTAssertTrue(try popupOperationLockIsAvailable(at: lockURL))
        }
        guard case .found(let recovered) = await store.load(handle: snapshot.handle) else {
            return XCTFail("Expected recoverable claim")
        }
        XCTAssertEqual(recovered.phase, .queued)
    }

    func testCallerCancellationStopsUncommittedWorkAndDisposesLateResults() async throws {
        for native in [false, true] {
            for phase in ["resolution", "execution", "signing", "lease"] where !native || phase != "lease" {
                let store = try makeStore()
                let setup = try await makeExecutionSetup(store: store, id: 458, native: native)
                let gate = makeGate()
                let started = expectation(description: "cancellation boundary reached")
                let finished = expectation(description: "cancellation settles before late work")
                let late = expectation(description: "late work returned")
                let releases = LockedTestValue(0)
                let session = makeWalletSigningPreparationForTesting(
                    scope: WalletSigningScope(
                        handle: setup.claim.handle, approvedAccount: popupTestAccountDescriptor(),
                        signingDeadline: setup.claim.authority.signingDeadline(for: setup.claim.request)
                    ),
                    sign: { operation, _ in
                        let result = walletSigningResultForTesting(operation)
                        if phase == "signing" {
                            started.fulfill()
                            await gate.wait()
                            late.fulfill()
                            XCTAssertTrue(Task.isCancelled)
                        }
                        return result
                    },
                    commit: native ? .native : .vault(acquire: {
                        if phase == "lease" {
                            started.fulfill()
                            await gate.wait()
                            late.fulfill()
                        }
                        return WalletExecutionLease { releases.withValue { $0 += 1 } }
                    })
                )
                let executor = DurableApprovalExecutor(
                    store: store,
                    environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, signer, permit in
                            if phase == "signing" {
                                return await popupPreparedBroadcast(permit: permit, signer: signer)
                            }
                            if phase == "execution" {
                                started.fulfill()
                                await gate.wait()
                                late.fulfill()
                                XCTAssertTrue(Task.isCancelled)
                            }
                            return approvedFailureForTesting(.userRejected, permit: permit)
                        }))
                )
                let task = Task { @MainActor in
                    let result = await executor.execute(
                        claim: setup.claim,
                        prepare: { _ -> DurableApprovalExecutor.Preparation<Never> in
                            .ready(consent: setup.consent, signing: session)
                        },
                        resolve: { _ in
                            if phase == "resolution" {
                                started.fulfill()
                                await gate.wait()
                                late.fulfill()
                                XCTAssertTrue(Task.isCancelled)
                            }
                            return .approved(setup.approval)
                        })
                    finished.fulfill()
                    return result
                }
                await fulfillment(of: [started], timeout: 1)
                task.cancel()
                await fulfillment(of: [finished], timeout: 1)
                let result = await task.value
                XCTAssertEqual(result, .finished(.abandoned))
                XCTAssertFalse(session.validateCurrent())
                XCTAssertFalse(setup.consent.authorizationIsAvailable)
                let events = await store.events()
                XCTAssertEqual(events, [native ? "nativeClaim" : "claim", "abandon"])
                gate.resolve(())
                await fulfillment(of: [late], timeout: 1)
                if phase == "lease" {
                    try await waitForCondition { releases.value == 1 }
                } else {
                    XCTAssertEqual(releases.value, 0)
                }
                let after = await store.events()
                XCTAssertEqual(after, events)
                let recovered = try await store.snapshot(handle: setup.snapshot.handle)
                XCTAssertEqual(recovered.phase, native ? .responded : .queued)
            }
        }
    }

    func testStoppedEthereumDispatchReleasesCheckpointedNonce() async throws {
        let store = try makeStore()
        let setup = try await makeExecutionSetup(store: store, id: 459, automaticNonce: "0x0")
        let executor = DurableApprovalExecutor(store: store, environment: popupExecutionEnvironment(
            requestProcessor: CompactPopupProcessor(execute: { _, _, signer, permit in
                await popupPreparedBroadcast(permit: permit, signer: signer)
            }),
            broadcaster: PopupBroadcastSender { _, _ in
                XCTFail("Stopped dispatch reached the broadcaster")
                return .submissionUnknown(.ethereum(.transport))
            },
            hooks: .init(checkpoint: { point, _ in
                if point == .beforeDispatch { throw CancellationError() }
            }, event: { _ in })
        ))
        let result = await execute(executor, setup: setup, signing: makeExecutionSigningSession(setup, native: false))
        XCTAssertEqual(result, .persisted)
        let response = await store.response(handle: setup.snapshot.handle)
        let error = try XCTUnwrap(response?["error"] as? [String: Any])
        XCTAssertNil(error["data"])
        guard case .rejected? = store.nonceOutcome(for: setup.snapshot.handle) else {
            return XCTFail("Expected a definitive rejection for the undispatched transaction")
        }
    }

    func testZeroBroadcastTimeoutPersistsRecoveryWithoutLateRedispatch() async throws {
        let store = try makeStore()
        let setup = try await makeExecutionSetup(store: store, id: 459)
        let gate = makeGate()
        let finished = expectation(description: "zero timeout recovery")
        var sendStarted = false
        var recoveryCompleted = false
        let senderReturned = XCTestExpectation(description: "started sender returned")
        let lateSend = expectation(description: "recovery cannot start another send")
        let duplicateCompletion = expectation(description: "recovery completes only once")
        lateSend.isInverted = true
        duplicateCompletion.isInverted = true
        let completions = LockedTestValue(0)
        await store.setPermitCompletionHook {
            let count = completions.withValue { $0 += 1; return $0 }
            if count > 1 { duplicateCompletion.fulfill() }
        }
        let executor = DurableApprovalExecutor(
            store: store,
            environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, signer, permit in
                    await popupPreparedBroadcast(permit: permit, signer: signer)
                }) { _ in .immediate(.failure(.internalError)) },
                broadcaster: PopupBroadcastSender { _, _ in
                    if recoveryCompleted { lateSend.fulfill() }
                    sendStarted = true
                    await store.record("send")
                    await gate.wait()
                    senderReturned.fulfill()
                    return .rejected(.ethereum(.rpc(.serverError(4001, Strings.canceled))))
                },
                broadcastTimeoutNanoseconds: 0
            )
        )
        let task = Task { @MainActor in
            let result = await execute(executor, setup: setup, signing: makeWalletSigningPreparationForTesting(scope: walletSigningScopeForTesting(
                    approvedAccount: popupTestAccountDescriptor(), handle: setup.snapshot.handle,
                    deadline: setup.claim.executionDeadline
                )))
            XCTAssertEqual(result, .persisted)
            recoveryCompleted = true
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 1)
        let before = await store.completedErrorCode(handle: setup.snapshot.handle)
        XCTAssertEqual(before, ProviderResponseError.internalErrorCode)
        let startedAtCompletion = sendStarted
        gate.resolve(())
        await task.value
        if sendStarted { await fulfillment(of: [senderReturned], timeout: 2) }
        await fulfillment(of: [lateSend, duplicateCompletion], timeout: 0.1)
        XCTAssertEqual(sendStarted, startedAtCompletion)
        let events = await store.events()
        XCTAssertLessThanOrEqual(events.filter { $0 == "send" }.count, 1)
        XCTAssertEqual(events.filter { $0 == "complete" }.count, 1)
        let after = await store.completedErrorCode(handle: setup.snapshot.handle)
        XCTAssertEqual(after, before)
    }

    private func makeExecutionSigningSession(_ setup: PopupExecutionSetup, native: Bool) -> WalletSigningPreparation {
        makeWalletSigningPreparationForTesting(
            scope: WalletSigningScope(
                handle: setup.claim.handle, approvedAccount: popupTestAccountDescriptor(),
                signingDeadline: setup.claim.authority.signingDeadline(for: setup.claim.request)
            ),
            commit: native ? .native : .vault(acquire: { WalletExecutionLease(release: {}) })
        )
    }

    private func execute(
        _ executor: DurableApprovalExecutor,
        setup: PopupExecutionSetup,
        signing: WalletSigningPreparation?
    ) async -> DurableApprovalExecutor.Result {
        let outcome = await executor.execute(claim: setup.claim, prepare: { _ -> DurableApprovalExecutor.Preparation<Never> in
            .ready(consent: setup.consent, signing: signing)
        }, resolve: { _ in .approved(setup.approval) })
        switch outcome {
        case .finished(let result): return result
        case .preparationStopped(let reason, _): switch reason {}
        }
    }
}

@_silgen_name("flock")
private func popupTestFlock(_ descriptor: Int32, _ operation: Int32) -> Int32

private func popupOperationLockIsAvailable(at url: URL) throws -> Bool {
    let descriptor = Darwin.open(url.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    defer { Darwin.close(descriptor) }
    while popupTestFlock(descriptor, LOCK_EX | LOCK_NB) != 0 {
        let failure = errno
        if failure == EINTR { continue }
        if failure == EACCES || failure == EAGAIN || failure == EWOULDBLOCK { return false }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(failure))
    }
    _ = popupTestFlock(descriptor, LOCK_UN)
    return true
}
