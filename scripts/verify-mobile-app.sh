#!/bin/zsh
# Verifies a built KromoraMobile app bundle (device or simulator) against Config/MobileBase.xcconfig:
# bundle identity and versions, device families, deployment target, orientations, the single-scene
# manifest, the absence of every Mac-only key, the privacy manifest, the declared permissions and
# background modes, the binary's platform and architecture, the absence of entitlements and a
# provisioning profile, and the SwiftPM resource bundle (Starter Looks and the destination's kernel
# library).
#
# It is the iPhone/iPad counterpart of scripts/verify-xcode-app.sh and needs no signing identity, so it
# runs on an unsigned build. The app declares no entitlements; checking what a distribution profile adds
# to a signed archive is part of B5-01 (docs/operations/packaging.md).
#
# usage: scripts/verify-mobile-app.sh path/to/Kromora.app
set -euo pipefail

project_root="${0:A:h}/.."
caller_directory="$PWD"

if (( $# != 1 )); then
  print -u2 "usage: scripts/verify-mobile-app.sh path/to/Kromora.app"
  exit 2
fi
app_bundle="$1"
[[ "$app_bundle" == /* ]] || app_bundle="$caller_directory/$app_bundle"
[[ -d "$app_bundle" ]] || { print -u2 "missing app bundle: $app_bundle"; exit 1; }
[[ -f "$app_bundle/Info.plist" ]] || { print -u2 "missing app Info.plist (not an iOS bundle?): $app_bundle/Info.plist"; exit 1; }

python3 -I - "$app_bundle" "$project_root" <<'PY'
import json
import pathlib
import plistlib
import re
import subprocess
import sys

app = pathlib.Path(sys.argv[1])
root = pathlib.Path(sys.argv[2])
info = plistlib.loads((app / "Info.plist").read_bytes())
config = (root / "Config/MobileBase.xcconfig").read_text() + (root / "Config/Version.xcconfig").read_text()


def setting(name):
    matches = re.findall(rf"^{name}\s*=\s*(.*?)\s*$", config, re.MULTILINE)
    if len(matches) != 1:
        raise SystemExit(f"Config/MobileBase.xcconfig and Version.xcconfig must set {name} exactly once")
    return matches[0]


def run(*command):
    return subprocess.run(command, check=True, capture_output=True, text=True).stdout


platforms = info.get("CFBundleSupportedPlatforms")
if platforms == ["iPhoneOS"]:
    destination, vtool_platform, kernel_sdk = "device", "IOS", "iphoneos"
elif platforms == ["iPhoneSimulator"]:
    destination, vtool_platform, kernel_sdk = "simulator", "IOSSIMULATOR", "iphonesimulator"
else:
    raise SystemExit(f"CFBundleSupportedPlatforms must name one iOS SDK, not {platforms}")

phone = setting("INFOPLIST_KEY_UISupportedInterfaceOrientations_iPhone").split()
pad = setting("INFOPLIST_KEY_UISupportedInterfaceOrientations_iPad").split()
expected = {
    "CFBundleIdentifier": setting("PRODUCT_BUNDLE_IDENTIFIER"),
    "CFBundleShortVersionString": setting("MARKETING_VERSION"),
    "CFBundleVersion": setting("CURRENT_PROJECT_VERSION"),
    "CFBundleName": setting("PRODUCT_NAME"),
    "CFBundleExecutable": setting("PRODUCT_NAME"),
    "CFBundleDisplayName": setting("INFOPLIST_KEY_CFBundleDisplayName"),
    "CFBundlePackageType": "APPL",
    "MinimumOSVersion": setting("IPHONEOS_DEPLOYMENT_TARGET"),
    "UIDeviceFamily": [1, 2],
    "UISupportedInterfaceOrientations~iphone": phone,
    "UISupportedInterfaceOrientations~ipad": pad,
    "LSApplicationCategoryType": "public.app-category.photography",
    "ITSAppUsesNonExemptEncryption": False,
    "NSPhotoLibraryUsageDescription": setting("INFOPLIST_KEY_NSPhotoLibraryUsageDescription"),
    "NSPhotoLibraryAddUsageDescription": setting("INFOPLIST_KEY_NSPhotoLibraryAddUsageDescription"),
}
incorrect = {
    key: {"actual": info.get(key), "expected": value}
    for key, value in expected.items()
    if info.get(key) != value or type(info.get(key)) is not type(value)
}
manifest = info.get("UIApplicationSceneManifest")
if not isinstance(manifest, dict) or manifest.get("UIApplicationSupportsMultipleScenes") is not False:
    incorrect["UIApplicationSceneManifest"] = {
        "actual": manifest,
        "expected": "UIApplicationSupportsMultipleScenes = false (one writable workspace per process)",
    }
if "UIRequiresFullScreen" in info:
    incorrect["UIRequiresFullScreen"] = {"actual": info["UIRequiresFullScreen"], "expected": "absent (resizable iPad windows)"}
for mac_only in ("NSPrincipalClass", "NSHighResolutionCapable", "LSMinimumSystemVersion", "KromoraAllowLibraryOverride"):
    if mac_only in info:
        incorrect[mac_only] = {"actual": info[mac_only], "expected": "absent from an iOS bundle"}
types = [entry.get("UTTypeIdentifier") for entry in info.get("UTExportedTypeDeclarations", [])]
if types != ["com.kromora.kromoralibrary", "com.kromora.original-settings-bundle"]:
    incorrect["UTExportedTypeDeclarations"] = {"actual": types, "expected": "the two Kromora package types"}
if incorrect:
    raise SystemExit(f"{destination} Info.plist does not match the mobile configuration: {incorrect}")

# Declared permissions match what the code asks for: the two Photos strings (checked above) and nothing
# else. Background modes and task identifiers stay absent while continued processing is off.
usage = sorted(key for key in info if key.endswith("UsageDescription"))
if usage != ["NSPhotoLibraryAddUsageDescription", "NSPhotoLibraryUsageDescription"]:
    raise SystemExit(f"unexpected usage descriptions: {usage}")
for gated in ("UIBackgroundModes", "BGTaskSchedulerPermittedIdentifiers", "UIFileSharingEnabled"):
    if gated in info:
        raise SystemExit(f"{gated} must be absent: {info[gated]}")

# Privacy manifest at the bundle root, identical to the checked-in one. XcodeProjectInvariantTests keeps
# the source manifest in step with the required-reason APIs the code calls.
manifest_path = app / "PrivacyInfo.xcprivacy"
if not manifest_path.is_file():
    raise SystemExit("PrivacyInfo.xcprivacy is missing from the app bundle root")
privacy = plistlib.loads(manifest_path.read_bytes())
if privacy != plistlib.loads((root / "KromoraMobile/PrivacyInfo.xcprivacy").read_bytes()):
    raise SystemExit("the bundled PrivacyInfo.xcprivacy differs from KromoraMobile/PrivacyInfo.xcprivacy")
if privacy.get("NSPrivacyTracking") is not False or privacy.get("NSPrivacyTrackingDomains") != [] \
        or privacy.get("NSPrivacyCollectedDataTypes") != []:
    raise SystemExit("the privacy manifest must declare no tracking and no collected data")
reasons = privacy.get("NSPrivacyAccessedAPITypes") or []
if not reasons or not all(entry.get("NSPrivacyAccessedAPITypeReasons") for entry in reasons):
    raise SystemExit("every required-reason category needs at least one reason")

# Entitlements: the app declares none, so an unsigned build carries no profile, no entitlements file
# and no signature that grants one.
if re.search(r"^CODE_SIGN_ENTITLEMENTS\s*=", config, re.MULTILINE):
    raise SystemExit("the mobile configuration must not declare an entitlements file")
embedded = [p.name for p in app.rglob("*") if p.suffix in (".entitlements", ".xcent", ".mobileprovision")]
if embedded:
    raise SystemExit(f"unexpected signing material in the bundle: {embedded}")
signed = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", str(app)], capture_output=True)
granted = plistlib.loads(signed.stdout) if signed.returncode == 0 and signed.stdout.strip() else {}
# Keys a provisioning profile adds by itself; anything else is a capability nobody declared.
automatic = {"application-identifier", "com.apple.developer.team-identifier", "get-task-allow", "keychain-access-groups"}
if set(granted) - automatic:
    raise SystemExit(f"unexpected entitlements: {sorted(set(granted) - automatic)}")

# Binary: one arm64 slice built for this destination at the deployment floor, with no AppKit.
executable = app / expected["CFBundleExecutable"]
if not executable.is_file():
    raise SystemExit(f"missing executable: {executable}")
archs = run("lipo", "-archs", str(executable)).split()
if archs != ["arm64"]:
    raise SystemExit(f"executable must be arm64 only, not {archs}")
build = run("xcrun", "vtool", "-show-build", str(executable))
platform = re.search(r"^\s*platform (\S+)", build, re.MULTILINE)
minos = re.search(r"^\s*minos (\S+)", build, re.MULTILINE)
if not platform or platform.group(1) != vtool_platform:
    raise SystemExit(f"executable platform must be {vtool_platform}, not {platform and platform.group(1)}")
if not minos or minos.group(1) != expected["MinimumOSVersion"]:
    raise SystemExit(f"executable minimum OS must be {expected['MinimumOSVersion']}, not {minos and minos.group(1)}")
linked = run("otool", "-L", str(executable))
if "AppKit.framework" in linked:
    raise SystemExit("the iOS executable links AppKit")

# SwiftPM resource bundle: the Starter Looks manifest and every Look it lists, plus this destination's
# Core Image kernel library with its source hash. The other SDK's sidecar may ride along, but the
# destination's own must be present.
bundle = app / "Kromora_KromoraKit.bundle"
resources = bundle / "KromoraResources"
if not (bundle / "Info.plist").is_file() or not resources.is_dir():
    raise SystemExit(f"missing SwiftPM resource bundle contents: {bundle}")
looks = json.loads((resources / "StarterLooks/manifest.json").read_text())["looks"]
if not looks:
    raise SystemExit("Starter Looks manifest lists no Looks")
for look in looks:
    if not (resources / "StarterLooks" / look["resource"]).is_file():
        raise SystemExit(f"missing bundled Look: {look['resource']}")
for name in (f"KromoraCIKernels-{kernel_sdk}.ci.metallib", "KromoraCIKernels.sha256", "KromoraPresentation.metallib"):
    if not (resources / name).is_file() or (resources / name).stat().st_size == 0:
        raise SystemExit(f"missing or empty resource for {destination}: {name}")

# The icon is compiled into the asset catalog and named by the generated icon dictionary.
if not (app / "Assets.car").is_file() or info.get("CFBundleIcons", {}).get("CFBundlePrimaryIcon", {}).get("CFBundleIconName") != "Kromora":
    raise SystemExit("the app icon is missing from Assets.car or CFBundleIcons")

print(
    f"verified {destination} bundle {expected['CFBundleIdentifier']} {expected['CFBundleShortVersionString']} "
    f"({expected['CFBundleVersion']}): families 1,2, iOS {expected['MinimumOSVersion']}, arm64 {vtool_platform}, "
    f"single scene, orientations, UTIs, privacy manifest, Photos-only permissions, no entitlements, "
    f"no AppKit, {len(looks)} Looks and the {kernel_sdk} kernel library"
)
PY
