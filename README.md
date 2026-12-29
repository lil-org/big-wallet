# big wallet by [lil.org](https://lil.org)
crypto wallet with a safari extension

ios / macos / visionos

connect like metamask in safari

download on the [app store](https://lil.org/get)

If your saved account names appear as shortened addresses in Safari after updating Big Wallet on macOS, open Big Wallet once to migrate the names. You can open it from **Manage Wallets** in Safari’s account picker.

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
