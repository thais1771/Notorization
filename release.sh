#!/usr/bin/env bash
#
# release.sh — build, sign, notarize, and package a macOS app as a .dmg.
#
# Usage:
#   release.sh <version> [options]
#
#   release.sh 1.0.0                          # build + dmg + notarize only
#   release.sh 1.0.0 --publish                # also commit bump, tag, push, gh release
#   release.sh 1.0.0 --team-id ABCDE12345     # override the signing team id
#
# Options (all optional except where noted):
#   --publish                 Commit version bump, tag, push, and create a GitHub release.
#   --root <dir>              Project root (default: current directory).
#   --project <name.xcodeproj> Xcode project (default: the single .xcodeproj in the root).
#   --scheme <name>           Xcode scheme (default: project name).
#   --app-name <name>         Built .app / product name (default: project name).
#   --team-id <id>            Apple Developer Team ID (or set TEAM_ID env var).
#   --notary-profile <name>   notarytool keychain profile (default: <app-name>-notary,
#                             or the NOTARY_PROFILE env var).
#   --export-options <path>   ExportOptions.plist (default: ExportOptions.plist or
#                             scripts/ExportOptions.plist under the root).
#
# One-time setup:
#   1. brew install create-dmg gh
#   2. In Xcode → Settings → Accounts → Manage Certificates, create a
#      "Developer ID Application" certificate.
#   3. Generate an app-specific password at https://appleid.apple.com,
#      then store credentials for notarytool:
#        xcrun notarytool store-credentials <notary-profile> \
#          --apple-id <your-apple-id> \
#          --team-id <your-team-id> \
#          --password <app-specific-password>
#
# On failure after the version bump, restore the project file with:
#   git checkout -- <project>.xcodeproj/project.pbxproj

set -euo pipefail

# ---- args ------------------------------------------------------------------

VERSION="${1:-}"
PUBLISH=false
PROJECT_ROOT="${PROJECT_ROOT:-$PWD}"
PROJECT=""
SCHEME=""
APP_NAME=""
TEAM_ID="${TEAM_ID:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"
EXPORT_OPTIONS=""

usage() {
  echo "Usage: release.sh <version> [--publish] [--root <dir>] [--project <name.xcodeproj>]" >&2
  echo "                  [--scheme <name>] [--app-name <name>] [--team-id <id>]" >&2
  echo "                  [--notary-profile <name>] [--export-options <path>]" >&2
}

shift || true
while [[ $# -gt 0 ]]; do
  case "$1" in
    --publish)         PUBLISH=true ;;
    --root)            PROJECT_ROOT="$2"; shift ;;
    --project)         PROJECT="$2"; shift ;;
    --scheme)          SCHEME="$2"; shift ;;
    --app-name)        APP_NAME="$2"; shift ;;
    --team-id)         TEAM_ID="$2"; shift ;;
    --notary-profile)  NOTARY_PROFILE="$2"; shift ;;
    --export-options)  EXPORT_OPTIONS="$2"; shift ;;
    -h|--help)         usage; exit 0 ;;
    *) echo "Unknown flag: $1" >&2; usage; exit 1 ;;
  esac
  shift
done

if [[ -z "$VERSION" ]]; then
  usage
  exit 1
fi
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Version must be semver (e.g. 1.0.0), got: $VERSION" >&2
  exit 1
fi

# ---- resolve config --------------------------------------------------------

PROJECT_ROOT="$(cd "$PROJECT_ROOT" && pwd)" || { echo "Root not found: $PROJECT_ROOT" >&2; exit 1; }
cd "$PROJECT_ROOT"

step() { printf "\n\033[1;34m▸ %s\033[0m\n" "$*"; }
fail() { printf "\n\033[1;31m✗ %s\033[0m\n" "$*" >&2; exit 1; }

# Auto-detect the Xcode project if not given.
if [[ -z "$PROJECT" ]]; then
  shopt -s nullglob
  projects=(*.xcodeproj)
  shopt -u nullglob
  if [[ ${#projects[@]} -eq 0 ]]; then
    fail "No .xcodeproj found in $PROJECT_ROOT. Pass --project or run from the project root."
  elif [[ ${#projects[@]} -gt 1 ]]; then
    fail "Multiple .xcodeproj found in $PROJECT_ROOT. Pass --project to pick one: ${projects[*]}"
  fi
  PROJECT="${projects[0]}"
fi

# Derive names from the project if not overridden.
PROJECT_BASENAME="$(basename "$PROJECT" .xcodeproj)"
SCHEME="${SCHEME:-$PROJECT_BASENAME}"
APP_NAME="${APP_NAME:-$PROJECT_BASENAME}"
NOTARY_PROFILE="${NOTARY_PROFILE:-$(echo "$APP_NAME" | tr '[:upper:]' '[:lower:]')-notary}"

# Locate ExportOptions.plist if not given.
if [[ -z "$EXPORT_OPTIONS" ]]; then
  if [[ -f "$PROJECT_ROOT/ExportOptions.plist" ]]; then
    EXPORT_OPTIONS="$PROJECT_ROOT/ExportOptions.plist"
  elif [[ -f "$PROJECT_ROOT/scripts/ExportOptions.plist" ]]; then
    EXPORT_OPTIONS="$PROJECT_ROOT/scripts/ExportOptions.plist"
  else
    fail "ExportOptions.plist not found. Pass --export-options <path>."
  fi
fi

BUILD_DIR="$PROJECT_ROOT/build"
ARCHIVE_PATH="$BUILD_DIR/$APP_NAME.xcarchive"
EXPORT_DIR="$BUILD_DIR/export"
DIST_DIR="$BUILD_DIR/dist"
PBXPROJ="$PROJECT/project.pbxproj"
DMG_PATH="$DIST_DIR/$APP_NAME-$VERSION.dmg"

# ---- preflight -------------------------------------------------------------

step "Preflight checks"

echo "  Project        = $PROJECT"
echo "  Scheme         = $SCHEME"
echo "  App name       = $APP_NAME"
echo "  Notary profile = $NOTARY_PROFILE"
[[ -n "$TEAM_ID" ]] && echo "  Team ID        = $TEAM_ID"

command -v xcodebuild >/dev/null || fail "xcodebuild not found"
command -v create-dmg >/dev/null || fail "create-dmg not found — brew install create-dmg"
command -v gh         >/dev/null || fail "gh not found — brew install gh"

[[ -f "$PBXPROJ" ]] || fail "Project file not found: $PBXPROJ"
[[ -f "$EXPORT_OPTIONS" ]] || fail "ExportOptions.plist not found: $EXPORT_OPTIONS"

security find-identity -v -p codesigning | grep -q "Developer ID Application" \
  || fail "No 'Developer ID Application' certificate in keychain. Create one in Xcode → Settings → Accounts → Manage Certificates."

xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 \
  || fail "notarytool profile '$NOTARY_PROFILE' not configured — see header of this script."

if [[ -n "$(git status --porcelain)" ]]; then
  fail "Working tree is dirty. Commit or stash first."
fi

# ---- version bump ----------------------------------------------------------

step "Bump version → $VERSION"

CURRENT_BUILD="$(grep -m1 'CURRENT_PROJECT_VERSION =' "$PBXPROJ" | sed -E 's/.*= ([0-9]+).*/\1/')"
NEW_BUILD=$((CURRENT_BUILD + 1))

perl -i -pe "s/MARKETING_VERSION = [^;]+;/MARKETING_VERSION = $VERSION;/g" "$PBXPROJ"
perl -i -pe "s/CURRENT_PROJECT_VERSION = [0-9]+;/CURRENT_PROJECT_VERSION = $NEW_BUILD;/g" "$PBXPROJ"

echo "  MARKETING_VERSION       = $VERSION"
echo "  CURRENT_PROJECT_VERSION = $NEW_BUILD"

# ---- build -----------------------------------------------------------------

step "Clean build directory"
rm -rf "$BUILD_DIR"
mkdir -p "$EXPORT_DIR" "$DIST_DIR"

step "Archive ($SCHEME, Release)"
xcodebuild \
  -project "$PROJECT" \
  -scheme "$SCHEME" \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -archivePath "$ARCHIVE_PATH" \
  archive

step "Export signed .app"
xcodebuild \
  -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportOptionsPlist "$EXPORT_OPTIONS" \
  -exportPath "$EXPORT_DIR"

step "Verify signing & hardened runtime"
SIGN_INFO="$(codesign -dv --verbose=2 "$EXPORT_DIR/$APP_NAME.app" 2>&1)"
echo "$SIGN_INFO" | grep -q "Developer ID Application" \
  || fail "App is not signed with Developer ID. Check Xcode signing settings."
echo "$SIGN_INFO" | grep -q "flags=.*runtime" \
  || fail "App is not built with Hardened Runtime. Enable in target → Signing & Capabilities."

# ---- dmg -------------------------------------------------------------------

step "Create DMG"
create-dmg \
  --volname "$APP_NAME $VERSION" \
  --window-size 600 400 \
  --icon-size 100 \
  --icon "$APP_NAME.app" 175 190 \
  --app-drop-link 425 190 \
  --no-internet-enable \
  "$DMG_PATH" \
  "$EXPORT_DIR/$APP_NAME.app"

step "Sign DMG"
DEVID_IDENTITY="$(security find-identity -v -p codesigning | grep 'Developer ID Application' | head -1 | sed -E 's/.*"(.*)".*/\1/')"
codesign --sign "$DEVID_IDENTITY" --timestamp "$DMG_PATH"
codesign --verify --verbose=2 "$DMG_PATH"

# ---- notarize --------------------------------------------------------------

step "Notarize DMG (this can take 2–15 minutes)"
xcrun notarytool submit "$DMG_PATH" \
  --keychain-profile "$NOTARY_PROFILE" \
  --wait

step "Staple notarization ticket"
xcrun stapler staple "$DMG_PATH"
xcrun stapler validate "$DMG_PATH"

step "Verify Gatekeeper acceptance"
spctl -a -t open --context context:primary-signature -v "$DMG_PATH" \
  || fail "Gatekeeper rejected the DMG"

printf "\n\033[1;32m✓ DMG ready: %s\033[0m\n" "$DMG_PATH"
ls -lh "$DMG_PATH"

# ---- publish ---------------------------------------------------------------

if [[ "$PUBLISH" == true ]]; then
  step "Commit version bump"
  git add "$PBXPROJ"
  git commit -m "chore: release v$VERSION"

  step "Tag v$VERSION"
  git tag -a "v$VERSION" -m "$APP_NAME $VERSION"

  step "Push branch and tag"
  git push origin HEAD
  git push origin "v$VERSION"

  step "Create GitHub release"
  gh release create "v$VERSION" "$DMG_PATH" \
    --title "$APP_NAME $VERSION" \
    --generate-notes
else
  cat <<EOF

Build complete. To publish, run these manually (or re-run with --publish):

  git add $PBXPROJ
  git commit -m "chore: release v$VERSION"
  git tag -a v$VERSION -m "$APP_NAME $VERSION"
  git push origin HEAD
  git push origin v$VERSION
  gh release create v$VERSION "$DMG_PATH" --title "$APP_NAME $VERSION" --generate-notes

EOF
fi
