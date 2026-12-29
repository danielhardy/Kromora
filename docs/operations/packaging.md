# App packaging and distribution

> How-to. Signed app, sandbox, and release steps.

This guide is the current reference for building, signing, archiving, and submitting Kromora. Test lanes are in [Testing](testing.md).

## Distribution model

Kromora's macOS app is distributed through the Mac App Store. Prerelease builds go to testers through TestFlight before App Store submission. Developers can build and run the source from this repository with SwiftPM; the source build is for development, while the Xcode project produces the sandboxed production app. The package has no third-party dependencies.

Direct-download distribution was retired.

## Layout

- [`Kromora/`](../../Kromora/) is the app folder, a file-system synchronized group of [`Kromora.xcodeproj`](../../Kromora.xcodeproj). It holds the thin production SwiftUI entry point, `Assets.xcassets`, `Kromora.icon`, `Info.plist`, and `Kromora.entitlements`. `project.pbxproj` does not list its files, and excludes `Info.plist` and the entitlements from the target's resources. Add nothing else to it; anything placed there is bundled.
- [`Kromora.xcodeproj`](../../Kromora.xcodeproj) sits at the repository root with its shared `Kromora` scheme. Always pass `-project Kromora.xcodeproj` to `xcodebuild`, because `Package.swift` is beside it.
- [`KromoraMobile/`](../../KromoraMobile/) is the native iPhone and iPad app folder, a second file-system synchronized group of the same project. It holds the thin SwiftUI launcher, `Assets.xcassets`, `Kromora.icon`, and the mobile `Info.plist`. The same rule applies: add nothing else to it. See [Native iPhone and iPad target](#native-iphone-and-ipad-target).
- [`Config/`](../../Config/) holds the Debug, Release, and base build settings for the Mac app and the `Mobile*` settings for the iPhone and iPad app, outside the synchronized folders so they are never bundled.
- [`scripts/fixtures/`](../../scripts/fixtures/) holds the smoke test's input image.
- [`Sources/Kromora/`](../../Sources/Kromora/) contains the thin SwiftPM development launcher (macOS only). Application functionality lives in the `KromoraKit` package target.

The packaged Release app is built at `.build/xcode/Build/Products/Release/Kromora.app`. Archive mode writes `.build/xcode/Kromora.xcarchive` for Xcode Organizer. A verification build (`KROMORA_VERIFICATION_BUILD=1`, see [testing](testing.md)) is written to `.build/xcode-verification` instead, so it never replaces the App Store products.

## Local verification

Run the production project build and its packaging checks with:

```sh
scripts/app-store-build.sh verify
```

Use Xcode 27 or newer with the macOS 27 SDK. This builds the Release, arm64 app with a macOS 26 (Tahoe) minimum. Local verification can use an ad-hoc signature; set `DEVELOPMENT_TEAM` in the environment to use Xcode automatic development signing.

[`scripts/verify-xcode-app.sh`](../../scripts/verify-xcode-app.sh) checks the built app's bundle identity and required Info.plist values, including the bundle identifier, name, executable, marketing version and build number (version and build must equal the `Version.xcconfig` values, the rest the `Base.xcconfig` values; a verification build instead carries the throwaway `PRODUCT_BUNDLE_IDENTIFIER` it was built with, and `KromoraAllowLibraryOverride` is `YES` only there, otherwise empty), Photography category, encryption flag, macOS 26 minimum, principal class, high-resolution flag, and the Photos usage string (which must equal the `Base.xcconfig` value). It opens the packaged resource bundle and checks every bundled Look listed by its manifest, then calls the signature and icon verifiers. [`scripts/verify-app-signature.sh`](../../scripts/verify-app-signature.sh) validates the code signature and exact sandbox entitlement set (the allowlist lives in [`check-sandbox-entitlements.py`](../../scripts/check-sandbox-entitlements.py), shared with `verify-library-package-metadata.sh`); [`scripts/verify-app-icon.sh`](../../scripts/verify-app-icon.sh) validates the packaged app icon and required assets.

## Native iPhone and iPad target

`Kromora.xcodeproj` has a second native target, `KromoraMobile`, with its own shared scheme. It is a separate
app, not a Catalyst or Designed-for-iPad build of the Mac app, and it links the same `KromoraKit` package
product and nothing else. Its settings are in [`MobileBase.xcconfig`](../../Config/MobileBase.xcconfig),
[`MobileDebug.xcconfig`](../../Config/MobileDebug.xcconfig) and [`MobileRelease.xcconfig`](../../Config/MobileRelease.xcconfig).

To run on a physical device, create `Config/Local.xcconfig` (gitignored) with `DEVELOPMENT_TEAM = <your team ID>`; `MobileBase.xcconfig` includes it when present. Leave the Team menu in Xcode alone, because choosing a team there writes it into the committed project file.

`MobileBase.xcconfig` does not include `Base.xcconfig`, so no Mac setting reaches the target and no iOS setting
reaches the Mac target (the Mac target is pinned to `SUPPORTED_PLATFORMS = macosx`).

| Property | Value |
| --- | --- |
| Bundle identifier | `com.last8.kromora.photo`, identical to the Mac app for universal purchase. A test keeps the two equal. |
| Platforms and devices | `iphoneos iphonesimulator`; `TARGETED_DEVICE_FAMILY = 1,2` (iPhone and iPad). |
| Deployment target and architecture | iOS and iPadOS 26.0; arm64 only. |
| Orientations | iPhone: portrait and both landscapes. iPad: all four, with resizable windows (no `UIRequiresFullScreen`). |
| Scenes | One. `KromoraMobile/Info.plist` sets `UIApplicationSupportsMultipleScenes` to `false` because Xcode's generated scene manifest always sets it to `true`, and the product has one writable workspace per process. |
| Entitlements | None. The App Sandbox, Hardened Runtime, Pictures, bookmark, principal-class and verification-override settings are Mac-only. |
| Photos | `NSPhotoLibraryUsageDescription` and `NSPhotoLibraryAddUsageDescription` are declared. The placeholder shell requests no authorization; import (P2) and export (P3) ask in context. |
| Package types | The same two exported UTIs as the Mac app, from the checked-in `Info.plist`. |
| Version and build | Both apps include [`Version.xcconfig`](../../Config/Version.xcconfig); see [Versioning](#versioning). |
| Privacy manifest | [`KromoraMobile/PrivacyInfo.xcprivacy`](../../KromoraMobile/PrivacyInfo.xcprivacy), at the app bundle root; see [Privacy manifest and permissions](#privacy-manifest-and-permissions). |
| Background execution | No background modes or task identifiers. Continued processing is compiled but off (`BackgroundContinuationPolicy`) until B5-02/B5-03. |

Not yet done, and owned by B5-01: signed builds, provisioning and archives (see
[iPhone and iPad signing and archive](#iphone-and-ipad-signing-and-archive)). The unsigned mobile CI job is present (P1-12): the `mobile` job in
`.github/workflows/ci.yml` runs `scripts/ci-mobile.sh build|verify|audit|test|smoke`, whose `build` subcommand is
the scripted form of the commands below with per-run artifact paths under `artifacts/mobile-ci/`. Library storage, writer ownership and
lifecycle checkpoints on iOS arrive with P2; until then the shell mounts on the shared `AppLaunch` but never opens a
library (see [application architecture](../architecture/application.md#ios-launcher-and-placeholder-shell-p1-06)).

Build and check the unsigned products from the repository root (no account, certificate or provisioning profile).
`scripts/ci-mobile.sh build` runs exactly these builds into a fresh `artifacts/mobile-ci/<run>` directory and
verifies each bundle; the direct commands remain the debugging form:

```sh
for kind in device simulator; do
  destination='generic/platform=iOS'; [ "$kind" = simulator ] && destination='generic/platform=iOS Simulator'
  xcodebuild -project Kromora.xcodeproj -scheme KromoraMobile -configuration Release \
    -destination "$destination" -derivedDataPath ".build/mobile-verify/$kind" \
    CODE_SIGNING_ALLOWED=NO SWIFT_TREAT_WARNINGS_AS_ERRORS=YES build || break
done
scripts/verify-mobile-app.sh .build/mobile-verify/device/Build/Products/Release-iphoneos/Kromora.app
scripts/verify-mobile-app.sh .build/mobile-verify/simulator/Build/Products/Release-iphonesimulator/Kromora.app
```

[`scripts/verify-mobile-app.sh`](../../scripts/verify-mobile-app.sh) is the iPhone and iPad counterpart of
`verify-xcode-app.sh`. It checks the built bundle against `MobileBase.xcconfig` and `Version.xcconfig`: identity and versions, device
families, minimum OS, orientations, the single-scene manifest, the absence of every Mac-only Info.plist key, the
exported UTIs, the executable (arm64 only, the right platform and minimum OS, no AppKit), the SwiftPM resource
bundle (Starter Looks and this destination's Core Image kernel library) and the compiled icon. It also checks the
privacy manifest, that the only usage descriptions are the two Photos strings, that no background mode or task
identifier is declared, and that the bundle carries no profile, entitlements file or undeclared entitlement.

### Privacy manifest and permissions

The manifest declares no tracking and no collected data: the app makes no network requests of its own, and a
diagnostic report leaves the device only when the user shares it. (The photo info map is Apple's MapKit, which
loads map tiles from Apple; the app asks for no location access.) Required-reason categories:

| Category | Reason | Use |
| --- | --- | --- |
| User defaults | `CA92.1` | App-private preferences. |
| File timestamps | `C617.1`, `3B52.1` | Cache ages and source fingerprints inside the container, and files the user picked. |
| System boot time | `35F9.1` | Uptime for in-app animation timing. |
| Disk space | `E174.1`, `85F4.1` | Refusing an import, copy or transfer that would not fit, and showing free space in Libraries and storage. |

`XcodeProjectInvariantTests` fails when the code starts or stops using a category. It matches categories, not
reasons, so review the reason when a new use appears. The Mac app carries no manifest (see below).

### iPhone and iPad signing and archive

None of this is needed for unsigned builds, and none of it has been run. It is the B5-01 (KRMA-1372) procedure:

1. Confirm the account facts in [mobile release preparation](../research/mobile-release-preparation.md): the
   existing Mac App Store record, its bundle ID `com.last8.kromora.photo`, the Add Platform option for iOS,
   price and agreements, and the highest build number already uploaded on either platform.
2. Set `DEVELOPMENT_TEAM` in `Config/Local.xcconfig` and keep automatic signing. The app declares no
   entitlements and no capabilities.
3. In `Config/Version.xcconfig`, set `CURRENT_PROJECT_VERSION` to the next unused integer (and
   `MARKETING_VERSION` if the release changes) and commit.
4. In Xcode choose the `KromoraMobile` scheme with **Any iOS Device**, then **Product > Archive**. In Organizer
   validate, generate and inspect the privacy report, then **Distribute App > App Store Connect > Upload** with
   automatic build-number management turned off. Inspect the signed entitlements of the exported app.
5. The Mac archive takes its own number: run `scripts/app-store-build.sh archive`, which increments the shared
   counter. Commit the result.

There is no scripted iOS archive. The Mac script re-signs its SwiftPM resource bundle to avoid ITMS-90284;
whether an iOS upload needs the same has not been observed, so check Organizer's validation result.

## Signing and capabilities

The production app uses the App Sandbox and Hardened Runtime. Both are enabled in [`Base.xcconfig`](../../Config/Base.xcconfig); [`Release.xcconfig`](../../Config/Release.xcconfig) prevents Xcode from injecting extra base entitlements, so the explicit set in [`Kromora.entitlements`](../../Kromora/Kromora.entitlements) is the Release capability contract:

| Entitlement | Why Kromora needs it |
| --- | --- |
| `com.apple.security.app-sandbox` | Runs the Mac App Store app inside the required App Sandbox. |
| `com.apple.security.files.user-selected.read-write` | Reads imports and writes exports or Look files chosen through system file panels. |
| `com.apple.security.files.bookmarks.app-scope` | Retains access to user-selected external files and folders across launches. |
| `com.apple.security.assets.pictures.read-write` | Stores the default library package, exports, and app-owned Looks under Pictures. |
| `com.apple.security.personal-information.photos-library` | Lets PhotoKit authorize, fetch, and transfer originals for Photos import and save exports to Photos; without it the sandbox denies PhotoKit. |

This is the complete set. There is no removable-media entitlement: the Mac App Store rejects `com.apple.security.files.removable-media.read-only` as unsupported on macOS, so camera cards are imported through an Open-panel grant. Kromora makes no app-owned network requests, so it does not request the network-client entitlement. Photos import and saving to Photos use PhotoKit with the existing `NSPhotoLibraryUsageDescription`, generated from `INFOPLIST_KEY_NSPhotoLibraryUsageDescription` in [`Base.xcconfig`](../../Config/Base.xcconfig). Standard open/save panels and sandbox grants do not need file or folder usage-description strings. The current privacy and permission analysis is in [sandbox audit](../../.context/audits/2026-11-01-app-store-sandbox-audit.md).

Required-reason API declarations in a privacy manifest are not a signing or packaging prerequisite for the native Mac target (the [iPhone and iPad app carries one](#privacy-manifest-and-permissions)). See the sandbox audit for the current platform scope and rationale; revisit the manifest requirements if target platforms or SDK requirements change. App Store Connect privacy answers are a separate submission task; see [`app-store-submission.md`](app-store-submission.md).

## Versioning

Identity lives in [`Base.xcconfig`](../../Config/Base.xcconfig) and the version and build number in [`Version.xcconfig`](../../Config/Version.xcconfig), which the Mac and mobile configurations both include. These settings generate the built `Info.plist`. The checked-in [`Info.plist`](../../Kromora/Info.plist) carries only keys with no build-setting form: `UTExportedTypeDeclarations`, `KromoraGitCommit` (substituted from `KROMORA_GIT_COMMIT`), and `NSHighResolutionCapable` (Xcode 27 has no `INFOPLIST_KEY_` setting that emits it). Do not re-add identity or version keys to the plist.

[`Version.xcconfig`](../../Config/Version.xcconfig) defines `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION`, one counter for both platforms: every distribution archive takes the next integer. Bump `MARKETING_VERSION` for a new user-facing release. `scripts/app-store-build.sh archive` increments `CURRENT_PROJECT_VERSION` before it archives, so each archive gets a new build number, including successive TestFlight builds of the same marketing version. Pass `--keep-build-number` to archive the number already in the file. Commit the updated `Version.xcconfig` after an upload. Do not reuse an uploaded build number. Verify mode leaves the file unchanged.

## Release procedure

Before archiving, the release owner needs Apple Developer Program membership and account access, an App Store Connect app record, the App ID `com.last8.kromora.photo`, and an App Store distribution certificate and provisioning profile. Xcode account access and signing assets must be configured for the team. Do not put credentials, private keys, or team identifiers in this repository.

1. Set `MARKETING_VERSION` in `Version.xcconfig` when the user-facing version changes, then run the required checks in [Testing](testing.md). The archive command assigns the build number.
2. Run `scripts/app-store-build.sh archive`. It increments `CURRENT_PROJECT_VERSION`, then writes `.build/xcode/Kromora.xcarchive`. Pass `--keep-build-number` to reuse the number already in `Version.xcconfig`; if the archive fails after an increment, that flag reuses the number just written. The script uses `DEVELOPMENT_TEAM` when that is set. Otherwise it uses the local signing certificate when exactly one team is present, or the team that holds the Apple Distribution certificate when a personal team is also installed. It signs each resource bundle with that team's Apple Distribution certificate. Organizer would otherwise leave those bundles on the development certificate, and App Store Connect rejects that with ITMS-90284. **Product > Archive** in Xcode uses the build number already in `Version.xcconfig` and does not increment it.
3. In Organizer, validate the archive and choose **Distribute App > App Store Connect > Upload**. Xcode performs the upload interactively; there is no automated upload step in this repository.
4. Wait for App Store Connect to process the build, make it available to internal TestFlight testers, and test that build before selecting it for App Review. Complete the listing, privacy, and review information in App Store Connect using [`app-store-submission.md`](app-store-submission.md) as the preparation checklist.

## CI

The `package` job in [`.github/workflows/ci.yml`](../../.github/workflows/ci.yml) runs `scripts/app-store-build.sh` on every push and pull request. It builds and verifies the Xcode Release app on the `xcode-27` runner, checks the icon, signature, and bundle identity, and checks that the build did not modify tracked source files. CI verifies the packaged app structure; it does not create a release archive or upload a build.
