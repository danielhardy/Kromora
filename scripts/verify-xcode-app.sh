#!/bin/zsh
set -euo pipefail

project_root="${0:A:h}/.."
caller_directory="$PWD"

if (( $# > 1 )); then
  print -u2 "usage: scripts/verify-xcode-app.sh [path/to/Kromora.app]"
  exit 2
fi

if (( $# == 1 )); then
  app_bundle="$1"
  [[ "$app_bundle" == /* ]] || app_bundle="$caller_directory/$app_bundle"
else
  app_bundle="$project_root/.build/xcode/Build/Products/Release/Kromora.app"
fi

[[ -d "$app_bundle" ]] || {
  print -u2 "missing app bundle: $app_bundle; run scripts/app-store-build.sh first"
  exit 1
}

info_plist="$app_bundle/Contents/Info.plist"
executable="$app_bundle/Contents/MacOS/Kromora"
[[ -f "$info_plist" ]] || { print -u2 "missing app Info.plist: $info_plist"; exit 1; }
[[ -f "$executable" ]] || { print -u2 "missing app executable: $executable"; exit 1; }

python3 - "$info_plist" "$project_root/Config/Base.xcconfig" <<'PY'
import os
import pathlib
import plistlib
import re
import sys

info = plistlib.loads(pathlib.Path(sys.argv[1]).read_bytes())
config_directory = pathlib.Path(sys.argv[2]).parent
xcconfig = pathlib.Path(sys.argv[2]).read_text() + (config_directory / "Version.xcconfig").read_text()


def setting(name):
    match = re.search(rf"^{name}\s*=\s*(.*?)\s*$", xcconfig, re.MULTILINE)
    if not match:
        raise SystemExit(f"Config/Base.xcconfig does not set {name}")
    return match.group(1)


# Only a verification build sets KromoraAllowLibraryOverride, so the key selects the identity to expect.
# A verification bundle carries the throwaway identifier that app-store-build.sh passed as
# PRODUCT_BUNDLE_IDENTIFIER, never the production one. Every other bundle carries the production
# identifier and an empty override key.
production_id = setting("PRODUCT_BUNDLE_IDENTIFIER")
verification = info.get("KromoraAllowLibraryOverride") == "YES"
if verification:
    bundle_id = os.environ.get("PRODUCT_BUNDLE_IDENTIFIER", "")
    if not bundle_id or bundle_id == production_id:
        raise SystemExit(
            "verification bundle has the library override, so PRODUCT_BUNDLE_IDENTIFIER must be set to the "
            "throwaway identifier the build used (not the production identifier)"
        )
else:
    bundle_id = production_id

# The xcconfig is the single source of identity and version; the built plist must reflect it.
expected = {
    "CFBundleShortVersionString": setting("MARKETING_VERSION"),
    "CFBundleVersion": setting("CURRENT_PROJECT_VERSION"),
    "CFBundleName": setting("PRODUCT_NAME"),
    "CFBundleExecutable": setting("PRODUCT_NAME"),
    "CFBundlePackageType": "APPL",
    "NSPrincipalClass": "NSApplication",
    "NSHighResolutionCapable": True,
    "CFBundleIdentifier": bundle_id,
    "KromoraAllowLibraryOverride": "YES" if verification else "",
    "LSApplicationCategoryType": "public.app-category.photography",
    "ITSAppUsesNonExemptEncryption": False,
    "LSMinimumSystemVersion": "26.0",
}
incorrect = {
    key: {"actual": info.get(key), "expected": value}
    for key, value in expected.items()
    if info.get(key) != value or type(info.get(key)) is not type(value)
}
usage = info.get("NSPhotoLibraryUsageDescription")
if not isinstance(usage, str) or not usage.strip() or usage != setting("INFOPLIST_KEY_NSPhotoLibraryUsageDescription"):
    incorrect["NSPhotoLibraryUsageDescription"] = {"actual": usage, "expected": "the non-empty xcconfig string"}
if incorrect:
    raise SystemExit(f"Xcode app Info.plist does not match required metadata: {incorrect}")

kind = "verification" if verification else "production"
print(f"verified {kind} bundle identity {bundle_id} and library override key, versions from xcconfig, principal class, category, encryption flag, Photos usage string, and macOS 26 minimum")
PY

# Exercise the same Foundation Bundle lookup used by KromoraKitResourceBundle and
# BundledLookLibrary against this app bundle, including every manifest-listed LUT.
/usr/bin/swift - "$app_bundle" <<'SWIFT'
import Foundation

guard CommandLine.arguments.count == 2 else {
    fatalError("expected the Xcode-built app bundle path")
}
let appURL = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
guard let appBundle = Bundle(url: appURL), let resourcesURL = appBundle.resourceURL else {
    fatalError("could not open Xcode app bundle or its resource directory: \(appURL.path)")
}
let packageURL = resourcesURL.appendingPathComponent("Kromora_KromoraKit.bundle", isDirectory: true)
guard let packageBundle = Bundle(url: packageURL) else {
    fatalError("could not resolve Kromora_KromoraKit.bundle from Bundle.main.resourceURL: \(packageURL.path)")
}
guard let manifestURL = packageBundle.url(
    forResource: "manifest",
    withExtension: "json",
    subdirectory: "KromoraResources/StarterLooks"
) else {
    fatalError("could not resolve KromoraResources/StarterLooks/manifest.json from the Xcode app's package bundle")
}
let manifestData = try Data(contentsOf: manifestURL)
let manifest = try JSONSerialization.jsonObject(with: manifestData)
guard let object = manifest as? [String: Any],
      let looks = object["looks"] as? [[String: Any]],
      !looks.isEmpty else {
    fatalError("Starter Looks manifest contains no Looks")
}
for look in looks {
    guard let resource = look["resource"] as? String else {
        fatalError("Starter Looks manifest has an entry without a resource")
    }
    let name = (resource as NSString).deletingPathExtension
    let ext = (resource as NSString).pathExtension
    guard packageBundle.url(
        forResource: name,
        withExtension: ext,
        subdirectory: "KromoraResources/StarterLooks"
    ) != nil else {
        fatalError("could not resolve Starter Look resource from the Xcode app bundle: \(resource)")
    }
}
print("verified Xcode app bundle lookup for StarterLooks/manifest.json and all \(looks.count) bundled Looks")
SWIFT

updater_matches="$(/usr/bin/strings "$executable" | /usr/bin/grep -F 'api.github.com' || true)"
[[ -z "$updater_matches" ]] || {
  print -u2 "Xcode app executable contains GitHub updater endpoint remnants:"
  print -u2 -- "$updater_matches"
  exit 1
}
print "verified executable has no api.github.com updater endpoint remnants"

"$project_root/scripts/verify-app-signature.sh" "$app_bundle"
"$project_root/scripts/verify-app-icon.sh" "$app_bundle"

print "verified Xcode-built app: $app_bundle"
