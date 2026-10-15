#!/bin/bash
#
# Archives the app and uploads it to App Store Connect (TestFlight).
#
#   ./publish_testflight.sh                 bump the patch version, archive, upload
#   ./publish_testflight.sh 2.0.0           archive and upload as 2.0.0
#   ./publish_testflight.sh --upload-only   re-upload the newest archive, no rebuild
#   ./publish_testflight.sh --upload-only build/testflight/<build>/EPUBPlayer.xcarchive
#
# Environment:
#   DRY_RUN=1          print what would happen; change nothing, upload nothing
#   BUILD_NUMBER, TEAM_ID, ARTIFACT_ROOT, DEVELOPER_DIR   override defaults
#   ASC_KEY_ID, ASC_ISSUER_ID, ASC_PRIVATE_KEY_PATH
#                      authenticate with an App Store Connect API key instead of
#                      the account signed in to Xcode (all three required)
#
# The marketing version is written to project.pbxproj only after the upload
# succeeds, so a failed run no longer uses up a version number.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_PATH="$SCRIPT_DIR/EPUB Player.xcodeproj"
PBXPROJ_PATH="$PROJECT_PATH/project.pbxproj"
SCHEME_NAME="EPUB Player"
APP_NAME="EPUB Player"
ARCHIVE_PRODUCT_NAME="EPUBPlayer"
DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
TEAM_ID="${TEAM_ID:-9LK4YZ82JR}"
DRY_RUN="${DRY_RUN:-0}"
SYSTEM_TOOL_PATH="/usr/bin:/bin:/usr/sbin:/sbin"

UPLOAD_ONLY=0
APP_VERSION=""
UPLOAD_ARCHIVE=""
case "${1:-}" in
  --upload-only)
    UPLOAD_ONLY=1
    UPLOAD_ARCHIVE="${2:-}"
    ;;
  -h|--help)
    sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *)
    APP_VERSION="${1:-}"
    ;;
esac

if [ ! -d "$DEVELOPER_DIR" ]; then
  printf 'Missing Xcode developer directory: %s\n' "$DEVELOPER_DIR" >&2
  exit 1
fi

if [ ! -f "$PBXPROJ_PATH" ]; then
  printf 'Missing project file: %s\n' "$PBXPROJ_PATH" >&2
  exit 1
fi

# A supplied version must be MAJOR.MINOR.PATCH before it reaches xcodebuild
# and project.pbxproj.
if [ -n "$APP_VERSION" ] && ! printf '%s' "$APP_VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
  printf 'Invalid version "%s". Expected MAJOR.MINOR.PATCH, e.g. ./publish_testflight.sh 2.0.0\n' "$APP_VERSION" >&2
  exit 1
fi

# The app target uses a three-component version (e.g. 1.0.5); the test target
# uses "1.0". Match only the three-component value to avoid touching the test
# target. `|| true` keeps `set -e` from exiting before the friendly message.
CURRENT_VERSION="$(grep -Eo 'MARKETING_VERSION = [0-9]+\.[0-9]+\.[0-9]+;' "$PBXPROJ_PATH" | head -n 1 | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+' || true)"
if [ -z "$CURRENT_VERSION" ]; then
  printf 'Could not read a MAJOR.MINOR.PATCH MARKETING_VERSION from %s\n' "$PBXPROJ_PATH" >&2
  exit 1
fi

# App Store Connect API key authentication, when configured. Expanded with the
# `${arr[@]+...}` form because macOS bash 3.2 treats an empty array as unbound
# under `set -u`.
AUTH_ARGS=()
if [ -n "${ASC_KEY_ID:-}" ] && [ -n "${ASC_ISSUER_ID:-}" ] && [ -n "${ASC_PRIVATE_KEY_PATH:-}" ]; then
  AUTH_ARGS=(
    -authenticationKeyPath "$ASC_PRIVATE_KEY_PATH"
    -authenticationKeyID "$ASC_KEY_ID"
    -authenticationKeyIssuerID "$ASC_ISSUER_ID"
  )
fi

if [ "$UPLOAD_ONLY" = 1 ]; then
  # Re-upload an existing archive: the given one, or the newest under
  # build/testflight. Its version comes from the archive itself.
  if [ -z "$UPLOAD_ARCHIVE" ]; then
    UPLOAD_ARCHIVE="$(ls -dt "$SCRIPT_DIR"/build/testflight/*/"$ARCHIVE_PRODUCT_NAME".xcarchive 2>/dev/null | head -n 1 || true)"
  fi
  if [ -z "$UPLOAD_ARCHIVE" ] || [ ! -d "$UPLOAD_ARCHIVE" ]; then
    printf 'No archive to upload. Pass one: ./publish_testflight.sh --upload-only path/to/%s.xcarchive\n' "$ARCHIVE_PRODUCT_NAME" >&2
    exit 1
  fi
  ARCHIVE_PATH="$(cd "$(dirname "$UPLOAD_ARCHIVE")" && pwd)/$(basename "$UPLOAD_ARCHIVE")"
  ARTIFACT_ROOT="$(dirname "$ARCHIVE_PATH")"
  TARGET_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :ApplicationProperties:CFBundleShortVersionString' "$ARCHIVE_PATH/Info.plist")"
  BUILD_NUMBER="$(/usr/libexec/PlistBuddy -c 'Print :ApplicationProperties:CFBundleVersion' "$ARCHIVE_PATH/Info.plist")"
  printf 'Re-uploading existing archive (no rebuild)\n'
else
  BUILD_NUMBER="${BUILD_NUMBER:-$(date +%Y%m%d%H%M)}"
  ARTIFACT_ROOT="${ARTIFACT_ROOT:-$SCRIPT_DIR/build/testflight/$BUILD_NUMBER}"
  ARCHIVE_PATH="$ARTIFACT_ROOT/$ARCHIVE_PRODUCT_NAME.xcarchive"

  # Resolve the marketing version: a supplied argument wins; otherwise the
  # current patch component is incremented.
  if [ -n "$APP_VERSION" ]; then
    TARGET_VERSION="$APP_VERSION"
    printf 'Using version from argument: %s\n' "$TARGET_VERSION"
  else
    MAJOR="${CURRENT_VERSION%%.*}"
    REST="${CURRENT_VERSION#*.}"
    MINOR="${REST%%.*}"
    PATCH="${REST#*.}"
    TARGET_VERSION="$MAJOR.$MINOR.$((PATCH + 1))"
    printf 'Auto-bumped marketing version: %s -> %s\n' "$CURRENT_VERSION" "$TARGET_VERSION"
  fi

  # Say what is being shipped. Anything uncommitted besides project.pbxproj
  # goes into the build without being on GitHub.
  if git -C "$SCRIPT_DIR" rev-parse --git-dir >/dev/null 2>&1; then
    printf 'Commit: %s\n' "$(git -C "$SCRIPT_DIR" log -1 --format='%h %s')"
    if [ -n "$(git -C "$SCRIPT_DIR" status --porcelain -- . ':(exclude)EPUB Player.xcodeproj/project.pbxproj')" ]; then
      printf 'Warning: uncommitted changes will be included in this build:\n' >&2
      git -C "$SCRIPT_DIR" status --short -- . ':(exclude)EPUB Player.xcodeproj/project.pbxproj' >&2
    fi
  fi
fi

EXPORT_PATH="$ARTIFACT_ROOT/export"
EXPORT_OPTIONS_PLIST="$ARTIFACT_ROOT/ExportOptions.plist"
ARCHIVE_LOG="$ARTIFACT_ROOT/archive.log"
EXPORT_LOG="$ARTIFACT_ROOT/export.log"

printf 'Version: %s\n' "$TARGET_VERSION"
printf 'Build: %s\n' "$BUILD_NUMBER"
printf 'Artifacts: %s\n' "$ARTIFACT_ROOT"

if [ "$DRY_RUN" = 1 ]; then
  if [ "$UPLOAD_ONLY" = 0 ]; then
    printf 'DRY_RUN: would archive %s to %s\n' "$APP_NAME" "$ARCHIVE_PATH"
  fi
  printf 'DRY_RUN: would upload %s\n' "$ARCHIVE_PATH"
  if [ "$TARGET_VERSION" != "$CURRENT_VERSION" ]; then
    printf 'DRY_RUN: on success would set project.pbxproj MARKETING_VERSION %s -> %s\n' "$CURRENT_VERSION" "$TARGET_VERSION"
  fi
  exit 0
fi

mkdir -p "$ARTIFACT_ROOT" "$EXPORT_PATH"

cat > "$EXPORT_OPTIONS_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>destination</key>
	<string>upload</string>
	<key>manageAppVersionAndBuildNumber</key>
	<false/>
	<key>method</key>
	<string>app-store-connect</string>
	<key>signingStyle</key>
	<string>automatic</string>
	<key>teamID</key>
	<string>$TEAM_ID</string>
	<key>uploadSymbols</key>
	<true/>
</dict>
</plist>
EOF

if [ "$UPLOAD_ONLY" = 0 ]; then
  printf 'Archiving %s (log: %s)\n' "$APP_NAME" "$ARCHIVE_LOG"
  # The version is passed on the command line only; project.pbxproj is not
  # touched until the upload succeeds.
  DEVELOPER_DIR="$DEVELOPER_DIR" xcodebuild \
    -project "$PROJECT_PATH" \
    -scheme "$SCHEME_NAME" \
    -configuration Release \
    -destination "generic/platform=iOS" \
    -archivePath "$ARCHIVE_PATH" \
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
    MARKETING_VERSION="$TARGET_VERSION" \
    -allowProvisioningUpdates \
    ${AUTH_ARGS[@]+"${AUTH_ARGS[@]}"} \
    archive 2>&1 | tee "$ARCHIVE_LOG"
fi

printf 'Uploading archive to App Store Connect (log: %s)\n' "$EXPORT_LOG"

# Force Apple's rsync during IPA packaging. Homebrew rsync breaks Xcode exportArchive.
set +e
PATH="$SYSTEM_TOOL_PATH:$PATH" DEVELOPER_DIR="$DEVELOPER_DIR" xcodebuild \
  -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportPath "$EXPORT_PATH" \
  -exportOptionsPlist "$EXPORT_OPTIONS_PLIST" \
  -allowProvisioningUpdates \
  ${AUTH_ARGS[@]+"${AUTH_ARGS[@]}"} \
  2>&1 | tee "$EXPORT_LOG"
EXPORT_STATUS="${PIPESTATUS[0]}"
set -e

if [ "$EXPORT_STATUS" -ne 0 ]; then
  printf '\nUpload failed (xcodebuild exit %s). project.pbxproj was not changed.\n' "$EXPORT_STATUS" >&2
  if grep -q 'PLA Update available' "$EXPORT_LOG"; then
    printf -- '- Apple needs the Account Holder to accept the updated Program License Agreement:\n' >&2
    printf '  sign in at https://developer.apple.com/account and accept it (also check App Store Connect > Business).\n' >&2
  fi
  if grep -q 'No signing certificate' "$EXPORT_LOG"; then
    printf -- '- No distribution certificate. If the agreement error is also shown, fix that first; otherwise\n' >&2
    printf '  Xcode > Settings > Accounts > (team) > Manage Certificates > + > Apple Distribution.\n' >&2
  fi
  printf 'Retry the upload without rebuilding:\n  %s --upload-only "%s"\n' "$0" "$ARCHIVE_PATH" >&2
  exit "$EXPORT_STATUS"
fi

# Record the uploaded version only now, so a failed run never consumes one.
# Persist the resolved version to the app target's three-component
# MARKETING_VERSION lines; the test target's "1.0" stays untouched.
if [ "$TARGET_VERSION" != "$CURRENT_VERSION" ]; then
  TMP_PBXPROJ="$(mktemp)"
  sed "s/MARKETING_VERSION = $CURRENT_VERSION;/MARKETING_VERSION = $TARGET_VERSION;/g" "$PBXPROJ_PATH" > "$TMP_PBXPROJ"
  mv "$TMP_PBXPROJ" "$PBXPROJ_PATH"
  printf 'Updated project.pbxproj marketing version to %s. Commit it:\n' "$TARGET_VERSION"
  printf '  git commit -m "Bump marketing version to %s" -- "EPUB Player.xcodeproj/project.pbxproj"\n' "$TARGET_VERSION"
fi

printf 'Upload finished\n'
printf 'Archive: %s\n' "$ARCHIVE_PATH"
printf 'Export: %s\n' "$EXPORT_PATH"
