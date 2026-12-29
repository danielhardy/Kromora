#!/bin/zsh
set -euo pipefail

usage() {
  print -u2 "usage: scripts/app-store-build.sh [verify|archive] [--keep-build-number]"
  exit 2
}

# The integer assigned to CURRENT_PROJECT_VERSION. Exactly one such assignment is required.
current_project_version() {
  local config="$1" value
  [[ -f "$config" ]] || { print -u2 "missing build settings: $config"; exit 1; }
  if ! value="$(awk '
    /^CURRENT_PROJECT_VERSION = [0-9]+[[:space:]]*$/ { value = $3; count++ }
    END {
      if (count != 1) exit 2
      print value
    }
  ' "$config")"; then
    print -u2 "$config must contain exactly one integer CURRENT_PROJECT_VERSION assignment."
    exit 1
  fi
  print -r -- "$value"
}

# Writes current + 1 back to the same file. Archive mode does this so each upload gets a new
# build number. The caller passes --keep-build-number to archive the number already in the file.
bump_current_project_version() {
  local config="$1" current next tmp
  current="$(current_project_version "$config")" || exit 1
  next=$((current + 1))
  tmp="$(mktemp)"
  # `updated` rather than `next`: BSD awk treats `next` as a statement, not a variable.
  if ! awk -v updated="$next" '
    /^CURRENT_PROJECT_VERSION = [0-9]+[[:space:]]*$/ && !replaced {
      print "CURRENT_PROJECT_VERSION = " updated
      replaced = 1
      next
    }
    { print }
  ' "$config" > "$tmp"; then
    rm -f "$tmp"
    exit 1
  fi
  cat "$tmp" > "$config"
  rm -f "$tmp"
  print "CURRENT_PROJECT_VERSION is now ${next} in ${config}."
}

# The value of one build setting, from its single assignment in an xcconfig. Exactly one is required.
xcconfig_setting() {
  local name="$1" config="$2" value
  [[ -f "$config" ]] || { print -u2 "missing build settings: $config"; return 1; }
  if ! value="$(awk -v name="$name" '
    $1 == name && $2 == "=" && NF >= 3 { value = $3; count++ }
    END {
      if (count != 1) exit 2
      print value
    }
  ' "$config")"; then
    print -u2 "$config must contain exactly one $name assignment."
    return 1
  fi
  print -r -- "$value"
}

# The PRODUCT_BUNDLE_IDENTIFIER argument for this build, or nothing when the production identifier
# applies. A verification build (KROMORA_VERIFICATION_BUILD=1) must name a throwaway identifier, since
# its library override must never ride on the production identity. Any other build refuses a different
# identifier rather than silently building the production one. xcodebuild ignores the environment for a
# setting that an xcconfig defines, so the identifier has to be passed on the command line.
bundle_identity_arg() {
  local production="$1" requested="${PRODUCT_BUNDLE_IDENTIFIER:-}"
  local pattern='^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$'
  if [[ "${KROMORA_VERIFICATION_BUILD:-}" != "1" ]]; then
    if [[ -n "$requested" && "$requested" != "$production" ]]; then
      print -u2 "PRODUCT_BUNDLE_IDENTIFIER=$requested applies only to a verification build (KROMORA_VERIFICATION_BUILD=1). This build keeps the production identifier $production."
      return 1
    fi
    return 0
  fi
  if [[ -z "$requested" || "$requested" == "$production" ]]; then
    print -u2 "KROMORA_VERIFICATION_BUILD=1 requires PRODUCT_BUNDLE_IDENTIFIER set to a throwaway identifier, not the production identifier $production."
    return 1
  fi
  if [[ ! "$requested" =~ $pattern ]]; then
    print -u2 "PRODUCT_BUNDLE_IDENTIFIER must be a reverse-DNS identifier, not: $requested"
    return 1
  fi
  print -r -- "PRODUCT_BUNDLE_IDENTIFIER=$requested"
}

# Tests source this file and call the functions above. An executed build continues.
if [[ ${ZSH_EVAL_CONTEXT:-} == *file* ]]; then
  return 0
fi

project_root="${0:A:h}/.."
cd "$project_root"

mode="verify"
keep_build_number=0
seen_mode=0
while (( $# )); do
  case "$1" in
    verify|archive)
      if (( seen_mode )); then
        usage
      fi
      mode="$1"
      seen_mode=1
      ;;
    --keep-build-number)
      keep_build_number=1
      ;;
    *)
      usage
      ;;
  esac
  shift
done
if (( keep_build_number )) && [[ "$mode" != "archive" ]]; then
  print -u2 -- "--keep-build-number applies only to archive."
  usage
fi

project="Kromora.xcodeproj"
configuration="Release"
destination="platform=macOS,arch=arm64"
derived_data_path=".build/xcode"

[[ -d "$project" ]] || { print -u2 "missing Xcode project: $project"; exit 1; }

# Checked before anything is built or the build number is bumped, so a refused identity changes nothing.
# KROMORA_VERIFICATION_BUILD=1 enables the KROMORA_LIBRARY_PACKAGE override for an isolated smoke against
# a throwaway bundle id. It is verify-only so no archive can carry the override, and its products go to
# their own derived data so the override never sits beside the App Store app.
production_bundle_id="$(xcconfig_setting PRODUCT_BUNDLE_IDENTIFIER Config/Base.xcconfig)" || exit 1
identity_args=()
identity_arg="$(bundle_identity_arg "$production_bundle_id")" || exit 1
if [[ -n "$identity_arg" ]]; then
  identity_args+=("$identity_arg")
fi
if [[ "${KROMORA_VERIFICATION_BUILD:-}" == "1" ]]; then
  [[ "$mode" == "verify" ]] || { print -u2 "KROMORA_VERIFICATION_BUILD=1 is not allowed for archive builds."; exit 1; }
  identity_args+=("KROMORA_ALLOW_LIBRARY_OVERRIDE=YES")
  derived_data_path=".build/xcode-verification"
fi

# The Swift package exports a product with the same name. Once Xcode has resolved the package it
# lists the app scheme as "Kromora (Kromora project)"; a fresh checkout, such as CI, lists plain
# "Kromora". Select whichever name this checkout actually exposes.
scheme="Kromora"
source scripts/heavy-job-lock.sh
acquire_heavy_job_lock "app-store-build" || exit 75

if xcodebuild -project "$project" -list 2>/dev/null | grep -qx '[[:space:]]*Kromora (Kromora project)'; then
  scheme="Kromora (Kromora project)"
fi

# One "label<TAB>team<TAB>hash" line per valid codesigning identity. The team is the
# certificate subject OU. An Apple Development common name puts a different identifier in
# parentheses, so that display name is not the team Xcode shows. The hash is the SHA-1
# fingerprint, which codesign accepts when more than one certificate shares a label.
signing_identity_rows() {
  local label pem rest cert hash team valid_hashes
  local -a labels=("Apple Development" "Apple Distribution" "Developer ID Application")
  valid_hashes="$(security find-identity -v -p codesigning 2>/dev/null | sed -nE 's/^[[:space:]]*[0-9]+) ([A-F0-9]{40}) .*/\1/p')"
  for label in "${labels[@]}"; do
    pem="$(security find-certificate -a -c "$label" -p 2>/dev/null || true)"
    rest="$pem"
    while [[ "$rest" == *"BEGIN CERTIFICATE"* ]]; do
      cert="${rest#*-----BEGIN CERTIFICATE-----}"
      cert="-----BEGIN CERTIFICATE-----${cert%%-----END CERTIFICATE-----*}-----END CERTIFICATE-----"
      rest="${rest#*-----END CERTIFICATE-----}"
      hash="$(print -r -- "$cert" | openssl x509 -noout -fingerprint -sha1 2>/dev/null | sed -nE 's/.*=([0-9A-F:]+)/\1/p' | tr -d ':')"
      [[ -n "$hash" && "$valid_hashes" == *"$hash"* ]] || continue
      team="$(print -r -- "$cert" | openssl x509 -noout -subject -nameopt RFC2253 2>/dev/null | sed -nE 's/.*OU=([A-Z0-9]{10}).*/\1/p')"
      [[ -n "$team" ]] || continue
      print -r -- "${label}"$'\t'"${team}"$'\t'"${hash}"
    done
  done
}

signing_args=()
if [[ "$mode" == "archive" ]]; then
  # The team ID stays out of the repo. DEVELOPMENT_TEAM still wins; otherwise use the
  # team stamped on the local codesigning certificates when exactly one team is present.
  identity_rows="$(signing_identity_rows)"
  if [[ -z "${DEVELOPMENT_TEAM:-}" ]]; then
    teams=("${(@f)$(print -r -- "$identity_rows" | cut -f2 | sort -u)}")
    teams=("${(@)teams:#}")
    # A personal team often sits beside the App Store team. Prefer the single team that
    # holds the Apple Distribution certificate so the personal team is not selected.
    distribution_teams=("${(@f)$(print -r -- "$identity_rows" | awk -F '\t' '$1 == "Apple Distribution" { print $2 }' | sort -u)}")
    distribution_teams=("${(@)distribution_teams:#}")
    if (( ${#teams} == 1 )); then
      DEVELOPMENT_TEAM="${teams[1]}"
      print "Using DEVELOPMENT_TEAM ${DEVELOPMENT_TEAM} from the local signing certificate."
    elif (( ${#distribution_teams} == 1 )); then
      DEVELOPMENT_TEAM="${distribution_teams[1]}"
      print "Using DEVELOPMENT_TEAM ${DEVELOPMENT_TEAM} from the local Apple Distribution certificate."
    elif (( ${#teams} == 0 )); then
      print -u2 "archive mode requires DEVELOPMENT_TEAM; no local codesigning certificate includes a team ID. Set DEVELOPMENT_TEAM to your Apple Developer team ID."
      exit 1
    else
      print -u2 "archive mode found more than one team (${(j:, :)teams}). Set DEVELOPMENT_TEAM to the one to use."
      exit 1
    fi
  fi

  if [[ -n "${KROMORA_CODESIGN_IDENTITY:-}" ]]; then
    archive_identity="$KROMORA_CODESIGN_IDENTITY"
  elif print -r -- "$identity_rows" | awk -F '\t' -v team="$DEVELOPMENT_TEAM" '$1 == "Apple Development" && $2 == team { found = 1 } END { exit !found }'; then
    archive_identity="Apple Development"
  else
    print -u2 "No Apple Development certificate for team ${DEVELOPMENT_TEAM} is installed on this Mac."
    print -u2 "Automatic signing cannot use an Apple Distribution or Developer ID certificate. Create an Apple Development certificate in Xcode Settings > Accounts > Manage Certificates, or export that certificate and its private key from the other Mac and import it here."
    exit 1
  fi

  signing_args+=("CODE_SIGN_STYLE=Automatic" "DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM")
  signing_args+=("CODE_SIGN_IDENTITY=$archive_identity")
else
  if [[ -n "${KROMORA_CODESIGN_IDENTITY:-}" ]]; then
    signing_args+=("CODE_SIGN_STYLE=Manual" "CODE_SIGN_IDENTITY=$KROMORA_CODESIGN_IDENTITY")
    if [[ -n "${DEVELOPMENT_TEAM:-}" ]]; then
      signing_args+=("DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM")
    fi
  elif [[ -n "${DEVELOPMENT_TEAM:-}" ]]; then
    signing_args+=("CODE_SIGN_STYLE=Automatic" "DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM")
    signing_args+=("CODE_SIGN_IDENTITY=Apple Development")
  else
    signing_args+=("CODE_SIGN_STYLE=Manual" "CODE_SIGN_IDENTITY=-")
  fi
fi

xcodebuild_args=(
  -project "$project"
  -scheme "$scheme"
  -configuration "$configuration"
  -destination "$destination"
  -derivedDataPath "$derived_data_path"
)

# Base.xcconfig sets ARCHS = arm64 on the app target only. The Swift package target
# otherwise builds ARCHS_STANDARD (arm64 and x86_64) for Release, and Float16 is
# unavailable in the Intel slice. A command-line setting applies to that target too.
architecture_args=(ARCHS=arm64)

# Preserve the short revision shown in About for distributable builds while letting
# direct Xcode development builds use the existing "Development build" fallback.
git_commit="$(git rev-parse --short=12 HEAD 2>/dev/null || true)"
build_metadata_args=()
if [[ -n "$git_commit" ]]; then
  build_metadata_args+=("KROMORA_GIT_COMMIT=$git_commit")
fi

if [[ "$mode" == "verify" ]]; then
  xcodebuild "${xcodebuild_args[@]}" "${signing_args[@]}" "${build_metadata_args[@]}" "${identity_args[@]}" "${architecture_args[@]}" build
  "$project_root/scripts/verify-xcode-app.sh" "$derived_data_path/Build/Products/Release/Kromora.app"
else
  version_config="Config/Version.xcconfig"
  if (( keep_build_number )); then
    kept="$(current_project_version "$version_config")" || exit 1
    print "Keeping CURRENT_PROJECT_VERSION ${kept}."
  else
    bump_current_project_version "$version_config"
  fi

  archive_path="$derived_data_path/Kromora.xcarchive"
  if ! xcodebuild "${xcodebuild_args[@]}" "${signing_args[@]}" "${build_metadata_args[@]}" "${identity_args[@]}" "${architecture_args[@]}" -archivePath "$archive_path" archive; then
    if (( ! keep_build_number )); then
      print -u2 "The archive failed after CURRENT_PROJECT_VERSION was incremented. Re-run with --keep-build-number to reuse it."
    fi
    exit 1
  fi

  # Archives are signed with the Apple Development certificate and Organizer re-signs the app with
  # Apple Distribution at upload, but it leaves the SwiftPM resource bundle under Contents/Resources
  # as it was. App Store Connect then rejects the build (ITMS-90284: the bundle must be signed with
  # the certificate in the provisioning profile), so sign the bundle with Apple Distribution here.
  distribution_identity="$(print -r -- "$identity_rows" | awk -F '\t' -v team="$DEVELOPMENT_TEAM" '$1 == "Apple Distribution" && $2 == team { print $3; exit }')"
  [[ -n "$distribution_identity" ]] || {
    print -u2 "no Apple Distribution certificate for team $DEVELOPMENT_TEAM in the keychain."
    exit 1
  }
  for resource_bundle in "$archive_path"/Products/Applications/Kromora.app/Contents/Resources/*.bundle(N); do
    codesign --force --sign "$distribution_identity" "$resource_bundle"
  done
  print "Archive created at ${archive_path:A}"
  print "Open that .xcarchive to show it in Xcode Organizer, then choose Distribute App > App Store Connect."
fi
