# KileDefract

A LiveContainer-style app container for iOS, written in Swift. Import, manage and
launch guest apps inside one sandboxed app - plus an APK intake toolkit
(IDeploy) with Husk integration and a built-in Pollinations AI assistant.

Native SwiftUI interface, SF Symbols throughout, no third-party dependencies.

## What it does

- **Library** - import `.ipa` packages from the Files app, from a share sheet
  hand-off, or from a direct http(s) URL. Packages are unpacked into the app
  container, indexed (bundle id, version, size, executable, architecture) and
  shown as a searchable grid with icons.
- **Launch** - guest apps run as their own processes via `posix_spawn`, with a
  `KD_GUEST_BUNDLE`/`KD_GUEST_ID` environment pointing at the guest bundle.
- **Catalog** - app discovery through the public iTunes Search API. Installing
  always requires a signed `.ipa` you provide (import or direct link).
- **IDeploy** - APK intake. Parses the binary AndroidManifest.xml (AXML) and
  resources.arsc, extracts label, package, version, permissions, main activity,
  launcher icon and all `res/`/`assets/` content, and produces an iOS porting
  package (Info.plist skeleton + resources + report, exported as `.zip`).
- **Husk support** - APKs can be handed straight to
  [Husk](https://github.com/Leviidev/Husk) through the iOS share sheet; Husk
  runs supported Android apps on iOS 15.5+ via its translation layer.
- **Assistant** - Pollinations AI: chat completions (OpenAI-compatible
  endpoint) and image generation. A token from enter.pollinations.ai raises
  rate limits; the free tier works without one.

## How launching works, and its requirement

Guest executables are spawned as child processes. iOS allows this only for
binaries signed with the **same certificate as the host app** - which is what
SideStore, AltStore, ESign and TrollStore do automatically when they re-sign a
whole `Payload` bundle. Import your guest `.ipa` files into the bundle (or
sign them with the same identity) before or after installing them here.

This is a launcher, not an emulator or a hypervisor. Guests share the host
container's storage and only one guest should run at a time.

## IDeploy scope

APK bytecode (Dalvik/ART) is not ARM-native code, so an APK cannot be turned
into a runnable iOS binary automatically - anything that claims otherwise
produces a shell that crashes on launch. IDeploy converts what is honestly
convertible (metadata, resources, icons, an Info.plist skeleton) and the
porting package is a starting point for an Xcode rebuild, or you run the
original APK through Husk.

## Building

Requirements: Xcode 15+, [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
brew install xcodegen
xcodegen generate
open KileDefract.xcodeproj   # build the "KileDefract" scheme
```

Every push to `main` runs CI (`.github/workflows/ci.yml`):

1. `core-tests` - the ZIP / Mach-O / APK parsers are Foundation-only and run
   under Linux Swift (`scripts/run_tests.sh`) against a generated fixture APK.
2. `ios-build` - XcodeGen + `xcodebuild` for a generic iOS device target,
   producing an **unsigned** `KileDefract-unsigned.ipa` artifact. Sign it with
   your own certificate (SideStore, ESign, TrollStore, ...).

## Project layout

```
Sources/App        entry point, root tabs, design tokens
Sources/Core/Zip   KDZipReader / KDZipWriter (zlib via module map)
Sources/Core/MachO KDMachO probe + in-place load-command patcher
Sources/Core/APK   AXML parser, resources.arsc parser, APK analyzer
Sources/Core/Guest posix_spawn launcher
Sources/Core/AI    Pollinations client (text + images)
Sources/Core/Catalog  iTunes Search API client
Sources/Core/Library  install pipeline + guest library store
Sources/Core/IDeploy  APK -> iOS porting package converter
Features/          Library, Catalog, IDeploy, Assistant, Settings views
Tests/             Linux-runnable core logic tests
scripts/           fixture + icon generators, test runner
project.yml        XcodeGen project definition
```

## Honest limitations

- Minimum iOS is **15.0**. Older releases (including iOS 5) cannot run Swift
  or the modern APIs this app is built on.
- Guest apps do not appear on the iOS home screen - iOS only shows apps
  installed by the system installer. Guests live in the Library inside
  KileDefract.
- Icons packed into an app's `Assets.car` catalog cannot be decoded without
  private APIs; those guests show an SF Symbol tile.
- Guest data containers are not isolated from each other (same as running
  portable apps from one directory).
- The catalog cannot hand out signed IPAs - App Store apps are signed by
  Apple for the store distribution channel only.

## License

MIT - see [LICENSE](LICENSE).
