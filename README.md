# big wallet by [lil.org](https://lil.org)
crypto wallet with a safari extension

ios / macos / visionos

connect like metamask in safari

download on the [app store](https://lil.org/get)

## Updating to the new Safari extension

Your wallets and custom networks stay in place. Safari now stores website
connections separately for each profile. Reconnect each website you want to
use in a regular Safari tab. Wallet requests are unavailable in Private Browsing.

- If Safari asks you to reload an open website, save your work on that page first.
- On iOS and visionOS, Safari approvals require a device passcode. Open Big Wallet
  once after updating, then return to Safari to review requests in the extension.
- On macOS, if saved account names appear as shortened addresses, open and unlock
  Big Wallet once to migrate the names. You can use **Manage Wallets** in
  Safari’s account picker.

## development

Use Xcode 27 or newer with Swift 6.4. Native targets use Swift 6 language mode.
Minimum supported versions are iOS 26, macOS 26, and visionOS 26.

Open `Wallet.xcodeproj` in Xcode. Its JSON configuration lives in
`Wallet.xcodeproj/project.xcproj`. After editing it by hand, run
`xcrun xcprojformatter --update Wallet.xcodeproj` with Xcode 27.2 or newer.
The release scripts use the same formatter when updating the project-wide
version and build number.

Use Xcode groups and assign files to targets explicitly. The source and
resource checks reject synchronized folders because Xcode infers target
membership for their contents.

### Native screens

The app targets share SwiftUI screens and controls in [Shared/Views](Shared/Views).
[WalletScreen.swift](Shared/Views/WalletScreen.swift) defines the hosting helpers
and Mac window sizes. UIKit and AppKit handle navigation, field editing, table
events, and the immediate removal of protected content when the wallet locks.
The Mac app and its embedded helper share [WalletApplication.swift](App%20macOS/WalletApplication.swift).
The iOS launch screen uses `UILaunchScreen` and the mobile asset catalog.

Protected screens capture the current access generation at creation. Pass the
same `NativeWalletAccess` to child screens. Keep password and import text in the
native editors so retirement can clear their drafts and editing history.

The app and helper entry points own [ApplicationServices](Shared/Services/ApplicationServices.swift).
Each screen takes its services at construction. Pass those services through
navigation, including the return from account editing and import. On iOS all
scenes share the app delegate's access controller and scene registry.

[WalletListModel](Shared/Wallets/WalletListModel.swift) derives sections,
status and actions from one wallet snapshot per render. Recheck the current
wallet and access generation when a user invokes an action. A menu can stay
open while a reload replaces its wallet.

### Testing

Builds and tests run in the dedicated headless macOS VM. From the repository root:

```sh
Scripts/test_vm.sh doctor
Scripts/test_vm.sh setup
Scripts/test_vm.sh run all
```

The default suite uses fixture dependencies and ad-hoc signing without Apple
signing credentials or the production RPC proof key. `--signing apple` adds builds
using the provisioned Apple identity, production entitlements, and proof resource.
Use `run extended` for the broader suite, or `run all --stage STAGE` for focused validation. Native builds,
tests, simulators, authentication, and helper cleanup must stay off the working
host; an unavailable VM has no local fallback.

- [VM setup, suites, lifecycle checks, and reports](Scripts/vm/README.md)
- [Runtime architecture, authority, and secret handling](Packages/WalletRuntime/README.md)
- [Safari protocol, provider behavior, and generation](Safari%20Shared/Protocol/README.md)
- [Maintenance, release checks, and troubleshooting](MAINTENANCE.md)
- [Alchemy JWT Worker operations](Workers/alchemy-jwt/README.md)
