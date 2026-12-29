# Universal purchase and mobile release preparation

> Phase 0 decision and local evidence (P0-01, KRMA-1290), 2026-12-20.

Use the existing Kromora App Store identity for a native iPhone/iPad app alongside the native
Mac app, subject to the release owner's confirmation of the existing record at B5-01.
This design implements the approved mobile roadmap. [Mac packaging](../operations/packaging.md)
and the [submission worksheet](../operations/app-store-submission.md) describe the current Mac
release. The proposed mobile settings below are inputs to the implementation tickets.

## Local identity and distribution audit

Audited revision `971d454f335666b914817cd95c025ab250bdcf94` on Apple Silicon, macOS 27.2.1
(26B131), Xcode 27.2 (27B52), macOS and iPhoneOS SDKs 27.2. The product deployment floor is
26.0 on both platforms. The compiled issue referenced the approved roadmap at
`.context/plans/2026-12-17-ios-ipados-universal-app-plan.md`; it was missing in this worktree
but available in the main checkout. The tracked version in `.context/ideas/` predates the
approved Phase 0–5B plan.

Read-only commands from the audited project root and their results:

| Command | Observed result |
| --- | --- |
| `git rev-parse HEAD`, `sw_vers`, `xcodebuild -version`, `xcrun --sdk macosx --show-sdk-version`, `xcrun --sdk iphoneos --show-sdk-version` | Revision, OS and SDK versions above. |
| `xcodebuild -project Kromora.xcodeproj -list -json` | One application target, Kromora, with Debug/Release configurations. Shared package scheme available. |
| `xcodebuild -project Kromora.xcodeproj -scheme Kromora -configuration Release -destination 'generic/platform=macOS' CODE_SIGNING_ALLOWED=NO -showBuildSettings -json` | Effective settings shown below. |
| `plutil -lint Kromora/Info.plist Kromora/Kromora.entitlements` | Both files passed. |
| `git ls-files '*PrivacyInfo.xcprivacy'` | No tracked manifest. |
| `rg -n 'StoreKit\|AppTransaction\|Transaction\.currentEntitlements' Sources` | StoreKit is imported by the [review prompt coordinator](../../Sources/KromoraKit/ViewModels/ReviewPromptCoordinator.swift) for App Store reviews. No purchase-entitlement implementation was found. |

| Field | Observed effective Mac setting |
| --- | --- |
| Product and target name | Kromora |
| Bundle ID | `com.last8.kromora.photo` |
| `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` | `0.1` / `6` |
| `SUPPORTED_PLATFORMS` / `ARCHS` / minimum OS | `macosx` / `arm64` / 26.0 |
| App Sandbox / Hardened Runtime | Both enabled |
| Inject base entitlements (Release) | `NO` |
| Info.plist generation | Enabled, including Photos usage and non-exempt encryption flag (`NO`) |

The source of identity and version settings is [Base.xcconfig](../../Config/Base.xcconfig).
[Package.swift](../../Package.swift) declares macOS 26 and Swift 6, with Apple frameworks only.
The [Mac Info.plist](../../Kromora/Info.plist) exports the package types
`com.kromora.kromoralibrary` and `com.kromora.original-settings-bundle`. The [Mac entitlements
file](../../Kromora/Kromora.entitlements) contains the five capabilities described in the
packaging guide. The existing build script verifies the bundle and signature locally and
archives for release using Xcode Organizer.

These are configuration and source inspection results. Mobile compilation, actual bundled
products, device behavior, account ownership, purchase history and listing state require
subsequent evidence. No signing, archive, upload or account operation was performed.

## Distribution and commercial policy

Apple's documented universal purchase uses a single App Store Connect record with the same
bundle identifier and independently uploaded native platform binaries. iPhone and iPad are
supported by one iOS app. Once two platform versions receive approval, the record becomes a
permanent universal purchase and individual platforms cannot be removed from it. Existing
separate records cannot be merged. The intended route is therefore to add iOS to the existing
Mac record, after confirming its identity and eligibility. [Apple, Add platforms](https://developer.apple.com/help/app-store-connect/create-an-app-record/add-platforms/)
and [Universal purchase](https://developer.apple.com/help/glossary/universal-purchase).

- Preserve the existing Mac record, SKU and Apple ID (numeric app identifier) and bundle ID.
- Plan for one acquisition covering Mac, iPhone and iPad, including access for existing
  purchasers through the App Store. Keep the current record's price/availability as the
  planning assumption. The actual pricing tier, territories, free/paid status and agreements
  are account facts to confirm. A paid app requires an active Paid Apps Agreement.
  [Apple, Pricing and availability](https://developer.apple.com/help/app-store-connect/reference/pricing-and-availability/app-pricing-and-availability).
- Local editing, file import/export and explicit package transfer work offline after app
  acquisition; importing a cloud-only Photos original may require a network connection. The
  planned launch requires no new IAP, subscription, account, network receipt
  validation or app-owned entitlement gate. Review prompting uses an independent StoreKit API.
  If the record currently has IAPs or subscriptions, B5-01 must establish the entitlement
  contract and preservation strategy before release. Any future premium StoreKit product or
  access policy requires an explicit product decision and cross-platform entitlement tests.
- Universal purchase covers distribution. Library continuity is through verified explicit
  transfer at this milestone, with automatic CloudKit synchronization reserved for Phase 6A.

## Native target and build settings (P1-06)

> Implemented by P1-06 (KRMA-1310); the settings in effect, the verifier and the build commands are in
> [Packaging](../operations/packaging.md#native-iphone-and-ipad-target). The table below is the original proposal.

| Setting / structure | Proposed mobile configuration |
| --- | --- |
| Target and shared scheme | `KromoraMobile` in `Kromora.xcodeproj`, one thin SwiftUI native launcher using `KromoraKit`. |
| Product and display name | Kromora, using separate build directories per destination and platform. |
| `PRODUCT_BUNDLE_IDENTIFIER` | `com.last8.kromora.photo`, identical to the native Mac app for shipping. |
| `SUPPORTED_PLATFORMS` | `iphoneos iphonesimulator`; no Mac Catalyst. |
| `TARGETED_DEVICE_FAMILY` | `1,2` (both iPhone and iPad). |
| `IPHONEOS_DEPLOYMENT_TARGET` | `26.0` (also the iPadOS minimum). |
| Swift and CPU selection | Swift 6 in app and package, SDK-standard architectures for device and simulator. Add iOS 26 to SwiftPM. |
| Orientation and scene | Native scene lifecycle with one writable workspace per process. iPhone portrait and both landscapes, iPad all four orientations; test rotation and resizable iPad windows. |
| Bundle inputs | Separate synchronized `KromoraMobile/` folder for launcher, assets, Info.plist, privacy manifest and mobile entitlements as needed. Export the existing package UTIs with the same type IDs and tags. Use asset catalog/icon tooling for the supported appearances and sizes. |
| Info.plist | Generated identity and version fields, platform-appropriate Photos descriptions and launch/scene/orientation settings. Include a source revision substitution for release evidence. |

Move the common identity and version values into a shared xcconfig included by platform
base configs when the mobile target lands. Keep platform-specific settings in their
respective configs, including the Mac principal class, App Sandbox, Hardened Runtime,
Pictures/bookmark rights, exclusions and throwaway library override. Preserve the Mac
launcher-only invariant and adapt [the build script](../../scripts/app-store-build.sh),
[Mac app verifier](../../scripts/verify-xcode-app.sh) and existing xcconfig invariant tests
together if the settings move, since they currently read assignments from `Base.xcconfig`
directly. Add corresponding mobile checks for the resolved settings and actual built bundle.

### Version and build allocation

Use shared identity, one default marketing version for a coordinated platform release, and
one monotonically increasing integer build allocator across both targets. Current source
values are 0.1 and 6. The v1.2 roadmap label is a planning identifier. Choose the public
marketing version with the release owner (the roadmap anticipates public 1.0) using actual
App Store Connect version history. Apple permits separate platform versions and build strings,
so a platform can ship an independent fix with its own marketing version override if needed.
[Apple, Add platforms](https://developer.apple.com/help/app-store-connect/create-an-app-record/add-platforms/).

- Keep the shared counter in version control. Allocate the next integer for each distribution
  archive, serialized across the two platforms, starting above the highest previously uploaded
  number on either platform. For example, with confirmed maximum 6, archive Mac as 7 and
  iOS as 8. Verify/simulator builds reuse the current value without writing to the counter.
- The current Mac archive script increments on archive and supports `--keep-build-number` for
  retries before upload. Extend the same allocation contract to mobile at P4-15. Commit each
  allocation and record platform, marketing version, build number, exact revision and archive
  identifier. Verify each archive against its recorded allocation even after the shared counter
  advances. Coordinate manual Organizer archives with the counter. Disable Organizer's
  automatic build-number management when distributing via this counter and inspect the final
  upload values. Never reuse a number already uploaded. [Apple, Preparing for distribution](https://developer.apple.com/documentation/xcode/preparing-your-app-for-distribution).
- The platform-specific versions in Connect must match the respective archive's
  `CFBundleShortVersionString`; the build string identifies the uploaded revision. Keep
  generated plists and verification scripts aligned. [Apple, Upload builds](https://developer.apple.com/help/app-store-connect/manage-builds/upload-builds/).

### Build and signing progression

P1-06 and P1-12 implement the mobile scheme and unattended CI. After the scheme exists, use
commands of this form (planned, with separate derived data directories):

```sh
xcodebuild -project Kromora.xcodeproj -scheme KromoraMobile -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath .build/xcode-ios-device \
  CODE_SIGNING_ALLOWED=NO build

xcodebuild -project Kromora.xcodeproj -scheme KromoraMobile -configuration Release \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath .build/xcode-ios-simulator \
  CODE_SIGNING_ALLOWED=NO build
```

Select installed iPhone and iPad simulator destinations with `xcrun simctl list devices available`
for launch and UI tests. The device build checks compilation and bundle shape. Physical device
installation requires valid signing. P4-15 verifies unsigned Release builds and P4-17 hands
off exact revision, products, test evidence and installation instructions.

For B5-01, use the organization team that owns the existing explicit App ID. Apple allows one
App ID to serve iOS and macOS, and capabilities enabled in the account constrain the available
entitlements. Select automatic signing in Xcode for the mobile target, with the authorized team
supplied locally as `DEVELOPMENT_TEAM`. Register the test iPhone and iPad or have Xcode register
them, use an Apple Development certificate and iOS development profile, enable Developer Mode
for development installation as required, and run the signed app on both. Keep team identifiers,
private keys, profiles and credentials out of the repository. A signed build may have
system-generated provisioning entitlements that differ between Debug and distribution.
[Apple, Register an App ID](https://developer.apple.com/help/account/identifiers/register-an-app-id/)
and [Development profile](https://developer.apple.com/help/account/provisioning-profiles/create-a-development-provisioning-profile/).

For TestFlight and release, archive the native targets independently and use the team's
distribution signing and platform-specific App Store profiles. Organizer can manage profiles
during distribution. Run bundle/entitlement validation and inspect the exported products,
validate in Organizer, then upload the authorized builds and select the appropriate platform
TestFlight builds. Keep the existing Mac archive/resource-bundle signature checks.
[Apple, App Store profile](https://developer.apple.com/help/account/provisioning-profiles/create-an-app-store-provisioning-profile/).

## Capability and privacy checklist

| Feature | Mobile launch policy and verification |
| --- | --- |
| App sandbox and storage | Use the iOS app container for writable packages and caches. Do not inherit the five Mac sandbox entitlements or macOS Pictures/bookmark settings. Use security-scoped system document picker grants for external reads and writes; copy verified originals and transferred packages into the container. Check denied/revoked/unavailable access and backup/file protection policies. |
| Photos import | Use system picker and scoped PhotoKit read/write authorization when fetching selected originals; generate `NSPhotoLibraryUsageDescription` explaining imports and any full Photos access. Handle limited/denied authorization, cloud-only originals and cancellation. |
| Photos delivery | Prefer add-only authorization for simple export. Generate `NSPhotoLibraryAddUsageDescription`, e.g. “Kromora saves exported images to your Photos library.” If the workflow needs album lookup or other read/write access, request and explain that access at the relevant action. Verify both descriptors and permission routes. [Apple, Photos additions usage description](https://developer.apple.com/documentation/bundleresources/information-property-list/nsphotolibraryaddusagedescription). |
| Files and sharing | Use user-mediated document import/export and system share sheet. Preserve the two exported UTIs. Validate file-provider access and transfer with both permissions and revoked grants. No broad external storage, camera, microphone, location or local network prompt needed by the planned workflow. |
| Sync and sharing services | No CloudKit/iCloud containers, App Groups, associated domains, push, extensions or app-owned networking required for the initial explicit-transfer workflow. Revisit capabilities, privacy and provisioning for later features. |
| Background exports/transfer | Foreground work and durable checkpoint/resume are the baseline. P4 implementation audits any actual background-task identifier, Info.plist mode and capability required by the implemented adapter. Device-only continued processing with GPU access requires physical qualification (B5-02/B5-03) and appropriate entitlement before shipment. |
| Signing | No feature-specific mobile entitlements required by the initial local shell. Inspect the signed executable's entitlements against a mobile allowlist and the profile for release; allow provisioning-generated identity/team/keychain entries as appropriate, and require no debug-only `get-task-allow` in distribution. |
| Export compliance | Mac currently declares `ITSAppUsesNonExemptEncryption = NO` based on the existing source audit. Determine the mobile value from actual linked code and OS encryption usage before archive; SHA-256 for file integrity is the expected current cryptographic use. |
| Collection and tracking | Starting assumption is no app or partner collection, tracking or analytics. Verify actual mobile diagnostics, any off-device data transmission and all linked code. App Store privacy responses must reflect both platforms together, and privacy policy URLs must be supplied for both. [Apple, Manage app privacy](https://developer.apple.com/help/app-store-connect/manage-app-information/manage-app-privacy/). |

### Required-reason API preparation

The [Mac sandbox audit](../../.context/audits/2026-11-01-app-store-sandbox-audit.md#required-reason-api-inventory)
provides the baseline. Apple now requires reason declarations for covered APIs on iOS/iPadOS.
P4-15 must inventory the final shared and mobile executable, package resources and any
linked libraries and bundle the valid `PrivacyInfo.xcprivacy` at the mobile app bundle root
(and in any separately bundled code that requires its own manifest). The Mac-only decision
on required reasons is still supported by Apple's documented platform scope.
[Apple, Required reasons](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api)
and [Manifest placement](https://developer.apple.com/documentation/bundleresources/adding-a-privacy-manifest-to-your-app-or-third-party-sdk).

Source spot-check at the audited revision:

```sh
rg -n 'UserDefaults|@AppStorage|systemUptime|contentModificationDate|creationDateKey|\.modificationDate|\.fileSizeKey|attributesOfItem|\bstat\(|volumeAvailableCapacity|volumeTotalCapacity|systemFreeSize|systemSize|statfs|statvfs|activeInputModes' Sources/KromoraKit --glob '*.swift'
```

| Category | Evidence and candidate reason for mobile (validate shipped behavior) |
| --- | --- |
| User defaults (`NSPrivacyAccessedAPICategoryUserDefaults`) | `KromoraSettings`, `ActiveLibrarySelection`, `ReviewPromptPolicy`, `LUTLibrary`, export preferences and onboarding. `CA92.1` for app-private preferences. |
| File timestamps/metadata (`NSPrivacyAccessedAPICategoryFileTimestamp`) | `PhotoSourceFingerprint.file`, `LatestPreviewFrameStore`, `DiskCacheMaintenance`, `PortablePackageMaintenance` and import file attributes. `C617.1` for internal container files, `3B52.1` for explicitly granted external files. Verify each access against these boundaries. Mac-only mounted-volume reads stay in the Mac adapter. |
| System boot time (`NSPrivacyAccessedAPICategorySystemBootTime`) | `NeutralOriginSlider`, `MaskDiscoveryOverlay` and `MaskDiscoveryState` use uptime for in-app event timing. `35F9.1` when retained on mobile. |
| Disk space (`NSPrivacyAccessedAPICategoryDiskSpace`) | No free/total capacity access found by the spot-check. Planned import/export/transfer admission and low-space behavior may require `E174.1`; use `85F4.1` if displaying capacity information. Ensure behavior and data handling meet the chosen reason. |
| Active keyboards (`NSPrivacyAccessedAPICategoryActiveKeyboards`) | No `activeInputModes` access found. Keyboard and Pencil input do not by themselves require a declaration. Recheck the mobile UI. |

These are reason candidates, based on the [approved reasons list](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitypereasons).
In particular, timestamps/resource identifiers participate in the existing source fingerprint
and persisted snapshots. Audit their provenance, derived data and use in package transfer,
cache keys, diagnostics and logs against Apple's reason restrictions. Preserve original content
identity and edit semantics using the portable asset/content identities, keeping device-specific
observations local wherever necessary. Do not ship a guessed reason or use device signals for
tracking. Recheck actual call sites and new APIs after implementation.

If the no-collection/no-tracking assumption holds, set `NSPrivacyTracking` to false and set
`NSPrivacyTrackingDomains` and `NSPrivacyCollectedDataTypes` to empty arrays. Add accurate category/reason arrays under
`NSPrivacyAccessedAPITypes`. Validate the plist and actual bundle contents in unsigned builds,
then generate and inspect the privacy report from the signed archive before submission.
P4-15 should also validate display name, bundle ID, version/build, families, minimum OS,
orientations, icons, package UTIs, shared Looks/resources, usage descriptions, privacy manifest
and capability gating. Confirm all declared behavior in permission tests and in Phase 5A
device qualification.

> P4-15 (KRMA-1370) landed the shared version file, the privacy manifest and the bundle checks. The settings
> in effect and the signing and archive steps are in [Packaging](../operations/packaging.md).

## B5-01 (KRMA-1372) account and signed beta confirmation

The following evidence belongs to the integrated beta handoff and its B5-01 qualification.
Apple account access and authorized device signing are prerequisites for this later gate.

- [ ] Release owner confirms developer team membership, access roles and agreements, existing
  App Store Connect Mac record Apple ID/SKU, exact bundle ID and registered explicit App ID.
  Establish that the record offers the Add Platform option for iOS and resolve any conflicting
  existing app record with the owner before proceeding.
- [ ] Confirm current price/availability, any paid app agreement and existing IAP/subscription
  entitlements. Obtain explicit approval for universal purchase and any business changes,
  including its permanence after multi-platform approval. Confirm the authorized owner or
  App Store Connect Admin/App Manager can add iOS to that record, with no second app listing.
- [ ] Confirm uploaded marketing versions and highest build strings on both platforms and
  allocate the proposed versions/builds accordingly.
- [ ] Confirm Apple Development identity, automatic signing authority, registered test devices,
  required App ID capabilities, provisioning and signed installs on iPhone and iPad. Record
  actual devices/OS, exact build/revision and launch results.
- [ ] Confirm Apple Distribution identity and separate platform profiles; with owner approval,
  add iOS to the original record, validate and upload separate archives, set up platform-specific
  TestFlight groups and test installation. Verify existing Mac acquisition/access and
  continued Mac update identity; qualify purchase/redownload across platforms once available
  through the App Store. TestFlight is beta installation evidence rather than proof of a paid
  customer transaction.
- [ ] Before submission (Phase 5B), prepare platform-specific product metadata/screenshots,
  supported-device and accessibility information, privacy/support URLs, age rating, encryption
  answers and review steps including sample content and explicit library transfer. Confirm
  the signed builds and bundled privacy report substantiate all claims. Update the existing
  submission worksheet and packaging guide for the actual shipped configuration.

The local audit supports P1-06 and P1-12 proceeding when their other dependencies are satisfied,
using the shared identity assumption.
P4-15 and P4-17 supply the verified configuration and beta candidate. Account eligibility,
price, historical purchases, authorized signing, upload and physical installation remain open
B5-01 evidence. This is a release gate only; the Phase 0–4 implementation remains executable
with local unsigned builds and simulator verification.
