export const SAFARI_TEST_CLASS = "SafariLifecycleTests";
export const SAFARI_ARTIFACT_ERROR_EXIT_CODE = 74;

export function safariTestDeadlineSeconds(platform, iterations) {
    if (!["macos", "ios"].includes(platform) || ![1, 10].includes(iterations)) {
        throw new Error("Invalid Safari test platform or iteration count");
    }
    if (iterations === 1) { return 2 * 3600; }
    return (platform === "ios" ? 12 : 6) * 3600;
}

export const SAFARI_SCENARIOS = Object.freeze([
    ["install-native-roundtrip", "testInstallAndNativeRoundtrip"],
    ["ethereum-signing", "testEthereumConnectionAndMessage"],
    ["solana-signing", "testSolanaConnectionAndMessage"],
    ["solana-transaction-signing", "testSolanaTransactionSigning"],
    ["rejection-duplicate-approval", "testRejectionAndDuplicateApproval"],
    ["ethereum-broadcast", "testEthereumTransactionBroadcast"],
    ["solana-broadcast", "testSolanaTransactionBroadcast"],
    ["navigation-tab-closure", "testNavigationAndTabClosure"],
    ["macos-auth-isolation", "testApprovalWindowAuthenticationIsolation", ["macos"]],
    ["ios-popup-recovery", "testPopupDismissalAndRecovery", ["ios"]],
    ["browser-restart", "testBrowserRestartAndRecovery"],
    ["background-foreground", "testBackgroundAndForeground"],
    ["profiles-private", "testProfilesAndPrivateBrowsing"],
    ["authority-revocation", "testAuthorityRevocationDuringApproval"],
    ["fee-auth-cancel", "testFeeReviewAndAuthenticationCancellation"],
    ["ambiguous-broadcast", "testAmbiguousBroadcastRecovery"],
    ["rpc-failure-capacity", "testRPCFailureAndCapacity"],
    ["native-process-recovery", "testNativeProcessRecovery"],
    ["document-reload", "testSameOriginReloadAndDocumentIsolation"],
    ["account-chain-switch", "testAccountAndChainSwitching"],
    ["malformed-requests", "testMalformedRequests"],
    ["fee-change-reapproval", "testFeeChangeRequiresFreshApproval"],
    ["nonce-editor", "testNonceEditSurvivesInterruption"],
    ["popup-execution-recovery", "testPopupExecutionCheckpointRecovery", ["ios"]],
    ["account-removal", "testAccountRemovalDuringApproval"],
    ["vault-replacement", "testVaultReplacementDuringApproval", ["ios"]],
    ["custom-network-replacement", "testCustomNetworkReplacementDuringApproval"],
].map(([id, method, platforms = ["macos", "ios"]]) => Object.freeze({id, method, platforms: Object.freeze(platforms)})));
