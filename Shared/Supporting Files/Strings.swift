import WalletDomain
import WalletAuthority
import WalletNetworking
// ∅ 2026 lil org

import Foundation

struct Strings {
    
    static let sendTransaction = loc("Send Transaction")
    static let signMessage = loc("Sign Message")
    static let signPersonalMessage = loc("Sign Personal Message")
    static let signTypedData = loc("Sign Typed Data")
    static let cancel = loc("Cancel")
    static let ok = loc("OK")
    static let apply = loc("Apply")
    static let approvalInterrupted = loc("Approval interrupted. Please try again from the website.")
    static let nonceConflict = loc("Another transaction is using this nonce. Try again to refresh.")
    static let preflightExpired = loc("The transaction was not sent because the review expired. Check the updated fees before approving again.")
    static let somethingWentWrong = loc("Something went wrong")
    static let failedToSend = loc("Failed to send")
    static let failedToSign = loc("Failed to sign")
    static let enterWallet = loc("Enter Wallet")
    static let unlock = loc("Unlock")
    static let walletLocked = loc("Wallet Locked")
    static let enableSafariExtension = loc("Enable Safari Extension")
    static let dropUsALine = loc("Mail")
    static let start = loc("Start")
    static let removeAccount = loc("Remove Account")
    static let removeWallet = loc("Remove Wallet")
    static let showPrivateKey = loc("Show Private Key")
    static let showSecretWords = loc("Show Secret Words")
    static let password = loc("Password")
    static let enterKeystorePassword = loc("Enter Keystore Password")
    static let importWalletTextFieldPlaceholder = loc("Options:\n\n• Private key\n• Secret words\n• Keystore")
    static let failedToImportWallet = loc("Failed to import wallet")
    static let importInputTooLarge = loc("This input is too large to import")
    static let walletImportLimitExceeded = loc("This keystore exceeds the supported import limits")
    static let welcomeScreenText = loc("Sign crypto\ntransactions\nin Safari")
    static let createPassword = loc("Create Password")
    static let repeatPassword = loc("Repeat Password")
    static let enterPassword = loc("Enter Password")
    static let copyAddress = loc("Copy Address")
    static let viewOn = loc("View on")
    static let viewOnSolanaExplorer = loc("View on Solana explorer")
    static let testnets = loc("Testnets")
    static let backUpNewWallet = loc("Back up new wallet")
    static let youWillSeeSecretWords = loc("You will see 12 secret words")
    static let removedWalletsCantBeRecovered = loc("Removed wallets can't be recovered")
    static let removeAnyway = loc("Remove anyway")
    static let iUnderstandTheRisks = loc("I understand the risks")
    static let privateKey = loc("Private Key")
    static let secretWords = loc("Secret Words")
    static let copy = loc("Copy")
    static let copyFailed = loc("Copy failed")
    static let canceled = loc("Canceled")
    static let failedToVerify = loc("Failed to verify")
    static let wallets = loc("Wallets")
    static let selectAccount = loc("Select Account")
    static let selectNetwork = loc("Select Network")
    static let importWallet = loc("Import Wallet")
    static let addWallet = loc("Add Wallet")
    static let manageWallets = loc("Manage Wallets")
    static let manageWalletsToConnect = loc("Manage wallets in Big Wallet, then return here to connect.")
    static let createNew = loc("Create New")
    static let importExisting = loc("Import")
    static let passwordDoesNotMatch = loc("Password does not match")
    static let toRemoveWallet = loc("to remove wallet")
    static let secretWordsGiveFullAccess = loc("Secret words give full access to your funds")
    static let privateKeyGivesFullAccess = loc("Private key gives full access to your funds")
    static let toShowSecretWords = loc("to show secret words")
    static let toShowPrivateKey = loc("to show private key")
    static let loading = loc("Loading")
    static let failedToLoad = loc("Failed to load")
    static let walletRecoveryAvailable = loc("Some wallets could not be loaded. Try backing up the wallets shown.")
    static let walletUnlockRecovery = loc("Some wallets can’t be unlocked. Their data is unchanged. Import a backup to use them again.")
    static let walletVerificationLimitFormat = loc("Automatic verification limit exceeded. Choose “%@” to back up this wallet, then import the backup.")
    static let walletVerificationLimitSummary = loc("Automatic verification limit exceeded. Select a marked account for backup instructions.")
    static let walletBackupFailed = loc("Wallet backup failed")
    static let createdWalletBackupHelp = loc("Your wallet was created. Choose “%@” from its menu to back it up.")
    static let failedToRemoveWallet = loc("Failed to remove wallet")
    static let busy = loc("Big Wallet is busy. Try again shortly.")
    static let tryAgain = loc("Try Again")
    static let noData = loc("There is no data yet")
    static let refresh = loc("Refresh")
    static let reloadWebsite = loc("Reload website")
    static let walletUpdatedReloadWebsite = loc("Big Wallet was updated. Reload this website to continue. Unsaved changes on the website may be lost.")
    static let nothingHere = loc("Nothing here")
    static let typeAtLeast = loc("Type at least 4 characters")
    static let unknownWebsite = loc("Unknown Website")
    static let calculating = loc("Calculating")
    static let approveTransaction = loc("Approve Transaction")
    static let multicoinWallet = loc("Multicoin Wallet")
    static let privateKeyWallets = loc("Private Key Wallets")
    static let editAccounts = loc("Edit Accounts")
    static let removingTheLastAccount = loc("Removing the last account removes the wallet as well")
    static let data = loc("Data")
    static let sendingTransaction = loc("Sending transaction")
    static let disconnect = loc("Disconnect")
    static let switchAccount = loc("Switch Account")
    static let manualSwitchCapacityReached = loc("Too many account switches are pending. Finish one, then try again.")
    static let originCapacityReached = loc("This Safari profile has reached its website limit. Disconnect unused websites or try again later.")
    static let rawSolanaTransactionWarning = loc("Raw Solana transaction. Big Wallet cannot display decoded instructions for this request. Only approve if you trust this website and expected this transaction.")
    static let suggestedByWebsite = loc("Suggested by website")
    static let alchemyRPC = loc("Alchemy RPC")
    static let publicRPC = loc("Public RPC")
    static let solanaBlockhashNotFound = loc("Solana blockhash not found. Check the selected network and try again.")
    static let solanaConfirmationFailed = loc("Solana transaction was sent, but confirmation failed.")
    static let solanaConfirmationTimedOut = loc("Solana transaction was sent, but confirmation timed out.")
    static let transactionSubmissionStatusUnknown = loc("Transaction submission status is unknown. Check the transaction ID before trying again.")
    static let transactionSubmissionUnknownWithoutID = loc("Transaction submission status is unknown.")
    static let unsupportedSolanaSendOptions = loc("Unsupported Solana send options")
    static let privateBrowsingUnsupported = loc("Big Wallet requests are unavailable in Private Browsing.")
    static let secureApprovalSetupRequired = loc("Safari approvals require a device passcode. Enable one in Settings if needed, then open Big Wallet and return to Safari to retry.")
    static let unrecognizedChainId = loc("Unrecognized chain ID")
    static let providerNotReady = loc("provider is not ready")
    static let done = loc("Done")
    static let pinned = loc("Pinned")
    static let mainnets = loc("Mainnets")
    static let nonce = loc("Nonce")
    static let gasPrice = loc("Gas price")
    static let maxPriorityFee = loc("Max priority fee")
    static let priorityFee = loc("Priority fee")
    static let maxFee = loc("Max fee")
    static let customNonce = loc("Custom nonce")
    static let customGasPrice = loc("Custom gas price")
    static let customMaxPriorityFee = loc("Custom max priority fee")
    static let customMaxFee = loc("Custom max fee")
    static let reset = loc("Reset")
    static let resetFees = loc("Reset fees")
    static let resetNonce = loc("Reset nonce")
    static let resetTo = loc("Reset to")
    static let transactionSpeedHint = loc("Adjust how quickly the transaction is likely to be included.")
    static let feesUpdated = loc("Network fees updated")
    static let feesUpdatedReview = loc("Network conditions changed. Review the updated fees, then approve again.")
    static let nonceChangedReview = loc("Review the updated nonce, then approve again.")
    static let unsafeFees = loc("Fee settings need attention")
    static let unsafeFeesEdit = loc("Network conditions changed. Edit the fees before approving.")
    static let editFees = loc("Edit Fees")
    static let fee = loc("Fee")
    static let value = loc("Value")
    static let to = loc("To")
    static let contractCreation = loc("Contract creation")
    static let connect = loc("Connect")
    static let paste = loc("Paste")
    static let getStarted = loc("Get Started")
    static let rateOnTheAppStore = loc("Rate on the App Store")
    static let addNetwork = loc("Add Network")
    static let customNetworks = loc("Custom Networks")
    static let repairCustomNetworks = loc("Repair Custom Networks")
    static let customNetworkRepairRequired = loc("Custom network data needs repair. Open Big Wallet and choose Repair Custom Networks in preferences. After repair, re-add the required network from the website, then retry.")
    static let resetCustomNetworks = loc("Reset Custom Networks?")
    static let customNetworkRecoveryExplanation = loc("Saved custom network data is damaged. Resetting will remove all custom networks, including any that still work. A backup of the original data will be kept, and you can add networks again.")
    static let customNetworksReady = loc("Custom Networks Are Ready")
    static let customNetworksNoRepairNeeded = loc("Your saved custom networks loaded successfully. No repair is needed.")
    static let customNetworksReset = loc("Custom Networks Reset")
    static let customNetworksCanBeAddedAgain = loc("You can add custom networks again from a website.")
    static let customNetworkRecoveryFailed = loc("Could Not Repair Custom Networks")
    static let customNetworkRecoveryRetry = loc("Open Repair Custom Networks in preferences to try again.")
    static let customNetworkRecoveryChanged = loc("Your saved custom networks changed. Open Repair Custom Networks in preferences to review them again.")
    static let setName = loc("Set Name")
    static let editName = loc("Edit Name")
    static let failedToSaveName = loc("Failed to save name")
    static let nameMigrationRequired = loc("Open Big Wallet from Applications and unlock it, then try saving the name again.")
    
    static let bigWallet = "Big Wallet"
    static let network = loc("Network")
    static let chainID = loc("Chain ID")
    static let currencySymbol = loc("Currency symbol")
    static let currencyDecimals = loc("Currency decimal places")
    static let baseUnits = loc("%@ base units")
    static let balance = loc("Balance")
    static let advanced = loc("Advanced")
    static let invalidValues = loc("Invalid values")
    static let reviewChanged = loc("Review changed. Check the values and apply again.")
    static let noActivePage = loc("No active page")
    static let notConnected = loc("Not connected")
    static let connectWallet = loc("Connect Wallet")
    static let addAccountToConnect = loc("Add %@ account to connect")
    static let queuePosition = loc("%1$@ of %2$@")
    static let previous = loc("Previous")
    static let next = loc("Next")

    static let viewOnGithub = "GitHub"
    static let viewOnX = "𝕏"
    static let gwei = "gwei"
    static let rpc = "RPC"

    // The Safari popup is HTML, so its chrome cannot read the string catalog itself.
    // These ride along with the first native response and are applied to the static labels.
    static var popup: [String: String] {
        return [
            "switchAccount": switchAccount,
            "disconnect": disconnect,
            "network": network,
            "chainID": chainID,
            "currencySymbol": currencySymbol,
            "currencyDecimals": currencyDecimals,
            "selectNetwork": selectNetwork,
            "to": to,
            "contractCreation": contractCreation,
            "balance": balance,
            "fee": fee,
            "data": data,
            "advanced": advanced,
            "gasPrice": gasPrice + " (" + gwei + ")",
            "maxPriorityFee": maxPriorityFee + " (" + gwei + ")",
            "maxFee": maxFee + " (" + gwei + ")",
            "nonce": nonce,
            "customNonce": customNonce,
            "invalidValues": invalidValues,
            "reviewChanged": reviewChanged,
            "resetFees": resetFees,
            "resetNonce": resetNonce,
            "apply": apply,
            "tryAgain": tryAgain,
            "editFees": editFees,
            "rpc": rpc,
            "cancel": cancel,
            "ok": ok,
            "noActivePage": noActivePage,
            "notConnected": notConnected,
            "privateBrowsingUnsupported": privateBrowsingUnsupported,
            "failedToLoad": failedToLoad,
            "busy": busy,
            "refresh": refresh,
            "reloadWebsite": reloadWebsite,
            "walletUpdatedReloadWebsite": walletUpdatedReloadWebsite,
            "calculating": calculating.withEllipsis,
            "queuePosition": queuePosition,
            "previous": previous,
            "next": next,
        ]
    }
    
    private static func loc(_ string: String.LocalizationValue) -> String {
        return String(localized: string)
    }
    
}
