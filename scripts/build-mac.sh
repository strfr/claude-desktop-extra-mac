#!/bin/bash
#
# macOS build of claude-desktop-extra.
#
# Takes Anthropic's official Claude.app (by default the one in /Applications),
# patches a COPY of its app.asar with the patches listed in patches/darwin.txt,
# and writes "Claude Extra.app" next to it in build/mac/. The original app is
# never modified.
#
# Why a re-sign is needed: the macOS build enforces Electron's
# EnableEmbeddedAsarIntegrityValidation fuse, so Info.plist carries the SHA256
# of each asar header (ElectronAsarIntegrity). After patching we write the new
# hashes there. Electron >= 38 also pins a digest of that plist dictionary in
# the Electron Framework binary, which we rewrite too. The framework, the four
# Electron helper apps that load it and the outer bundle are then re-signed
# (ad-hoc by default, or with --sign IDENTITY); every other nested binary
# (Squirrel, the Helpers/ tools, the .node modules) keeps Anthropic's signature.
#
# Entitlements that only a provisioning profile of Anthropic's team can grant
# (application-identifier, team-identifier, associated-domains,
# keychain-access-groups) are dropped,
# or macOS would refuse to launch the re-signed app. See docs/macos.md for what
# that costs.
#
# Usage: ./scripts/build-mac.sh [--app PATH] [--out DIR] [--sign IDENTITY] [--install]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
PATCHES_DIR="$PROJECT_DIR/patches"

SRC_APP="/Applications/Claude.app"
OUT_DIR="$PROJECT_DIR/build/mac"
APP_NAME="Claude Extra"
SIGN_ID="-"
INSTALL=false

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
log_info() { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1" >&2; }

while [[ $# -gt 0 ]]; do
    case $1 in
        --app) SRC_APP="${2%/}"; shift 2 ;;
        --out) OUT_DIR="$2"; shift 2 ;;
        --name) APP_NAME="$2"; shift 2 ;;
        --sign) SIGN_ID="$2"; shift 2 ;;
        --install|-i) INSTALL=true; shift ;;
        --help|-h)
            cat <<EOF
Usage: $0 [OPTIONS]

  --app PATH       Official Claude.app to patch (default: /Applications/Claude.app)
  --out DIR        Output directory (default: build/mac)
  --name NAME      Name of the produced bundle (default: "Claude Extra")
  --sign IDENTITY  codesign identity (default: "-" = ad-hoc)
  --install, -i    Copy the result to ~/Applications

The source app is copied, never modified.
EOF
            exit 0 ;;
        *) log_error "Unknown option: $1"; exit 1 ;;
    esac
done

[ "$(uname -s)" = Darwin ] || { log_error "build-mac.sh runs on macOS only"; exit 1; }
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

# ── Dependencies ───────────────────────────────────────────────────────────
MISSING=()
for dep in nim make node npm python3 codesign ditto /usr/libexec/PlistBuddy; do
    command -v "$dep" >/dev/null 2>&1 || MISSING+=("$dep")
done
if [ ${#MISSING[@]} -ne 0 ]; then
    log_error "Missing: ${MISSING[*]}"
    echo "  brew install nim node   (python3, codesign, ditto come with the Xcode command line tools)"
    exit 1
fi
if ! nimble path regex >/dev/null 2>&1; then
    log_info "Installing the Nim regex package (nimble install regex)..."
    nimble install -y regex >/dev/null
fi

# @electron/asar, installed once into the build dir.
TOOLS_DIR="$OUT_DIR/.tools"
ASAR="$TOOLS_DIR/node_modules/.bin/asar"
if [ ! -x "$ASAR" ]; then
    log_info "Installing @electron/asar into $TOOLS_DIR..."
    mkdir -p "$TOOLS_DIR"
    npm install --silent --prefix "$TOOLS_DIR" @electron/asar@3 >/dev/null
fi

# ── Source app ─────────────────────────────────────────────────────────────
SRC_RES="$SRC_APP/Contents/Resources"
if [ ! -f "$SRC_RES/app.asar" ]; then
    log_error "$SRC_APP is not a Claude.app (no Contents/Resources/app.asar)"
    exit 1
fi
SRC_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$SRC_APP/Contents/Info.plist")"
if [ "$SRC_ID" != "com.anthropic.claudefordesktop" ]; then
    log_error "$SRC_APP has bundle id $SRC_ID, expected com.anthropic.claudefordesktop"
    exit 1
fi
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$SRC_APP/Contents/Info.plist")"
PINNED="$(tr -d '[:space:]' < "$PROJECT_DIR/.upstream-version" 2>/dev/null || true)"
log_info "Source: $SRC_APP ($VERSION)"
if [ -n "$PINNED" ] && [ "$PINNED" != "$VERSION" ]; then
    log_warn "Patches were last validated against $PINNED, the app is $VERSION: a patch that no longer matches fails the build"
fi
# A previous build of ours is not a pristine source.
if grep -aq '__cdb' "$SRC_RES/app.asar"; then
    log_error "$SRC_APP/Contents/Resources/app.asar is already patched; point --app at Anthropic's own Claude.app"
    exit 1
fi

# ── Workspace ──────────────────────────────────────────────────────────────
WORK_DIR="$OUT_DIR/work"
PATCH_DIR="$WORK_DIR/patch"          # holds app.asar.contents/ and resources/ion-dist/
APP_OUT="$OUT_DIR/$APP_NAME.app"
rm -rf "$WORK_DIR" "$APP_OUT"
mkdir -p "$PATCH_DIR/resources"

log_info "Compiling Nim patches..."
make -s -C "$PATCHES_DIR" -j"$(sysctl -n hw.ncpu)" >/dev/null

log_info "Extracting app.asar and ion-dist.asar..."
"$ASAR" extract "$SRC_RES/app.asar" "$PATCH_DIR/app.asar.contents"
"$ASAR" extract "$SRC_RES/ion-dist.asar" "$PATCH_DIR/resources/ion-dist"
UNPACKED_LIST="$WORK_DIR/upstream-unpacked.txt"
( cd "$SRC_RES/app.asar.unpacked" && find . -type f | sed 's|^\./||' | LC_ALL=C sort ) > "$UNPACKED_LIST"

# ── Patch ──────────────────────────────────────────────────────────────────
log_info "Applying the darwin patch set (patches/darwin.txt)..."
CDB_PLATFORM=darwin python3 "$SCRIPT_DIR/apply_patches.py" "$PATCHES_DIR" "$PATCH_DIR"

# ion-dist (nim-dir) patches, in basename order, limited to the darwin list.
DARWIN_NAMES="$(sed -e 's/#.*//' -e 's/[[:space:]]//g' "$PATCHES_DIR/darwin.txt" | grep -v '^$')"
ION_COUNT=0
while IFS= read -r src; do
    name="$(basename "$src" .nim)"
    grep -qx "$name" <<<"$DARWIN_NAMES" || continue
    bin="${src%.nim}"
    [ -x "$bin" ] || { log_error "ion-dist patch binary not compiled: $bin"; exit 1; }
    CDB_PLATFORM=darwin "$bin" "$PATCH_DIR/resources/ion-dist" || { log_error "ion-dist patch failed: $name"; exit 1; }
    ION_COUNT=$((ION_COUNT + 1))
done < <(grep -l '^# @patch-type: nim-dir$' "$PATCHES_DIR"/*/*.nim | awk -F/ '{print $NF "\t" $0}' | LC_ALL=C sort | cut -f2)
log_info "Applied $ION_COUNT ion-dist patch(es)"

log_info "Checking JavaScript syntax..."
find "$PATCH_DIR/app.asar.contents/.vite" "$PATCH_DIR/resources/ion-dist" -name '*.js' -print0 |
    xargs -0 -n 1 -P "$(sysctl -n hw.ncpu)" sh -c 'node --check "$1" 2>/dev/null || { echo "[ERROR] Syntax error in $1" >&2; exit 255; }' _

# ── Repack ─────────────────────────────────────────────────────────────────
log_info "Repacking app.asar..."
UNPACK_GLOB=""
while IFS= read -r rel; do
    UNPACK_GLOB="$UNPACK_GLOB,**/$rel"
done < "$UNPACKED_LIST"
UNPACK_GLOB="{${UNPACK_GLOB#,}}"
( cd "$WORK_DIR" && "$ASAR" pack patch/app.asar.contents app.asar --unpack "$UNPACK_GLOB" )
# The header must flag exactly upstream's unpacked set. The bytes in the new
# app.asar.unpacked/ are copies; we ship upstream's own directory instead so
# every native module keeps its signature and mode untouched.
if ! diff -q <(cd "$WORK_DIR/app.asar.unpacked" && find . -type f | sed 's|^\./||' | LC_ALL=C sort) "$UNPACKED_LIST" >/dev/null; then
    log_error "repacked app.asar does not flag exactly upstream's unpacked files"
    diff <(cd "$WORK_DIR/app.asar.unpacked" && find . -type f | sed 's|^\./||' | LC_ALL=C sort) "$UNPACKED_LIST" >&2 || true
    exit 1
fi
rm -rf "$WORK_DIR/app.asar.unpacked"

log_info "Repacking ion-dist.asar..."
"$ASAR" pack "$PATCH_DIR/resources/ion-dist" "$WORK_DIR/ion-dist.asar"

# ── Assemble the bundle ────────────────────────────────────────────────────
log_info "Copying $SRC_APP -> $APP_OUT..."
ditto "$SRC_APP" "$APP_OUT"
cp -f "$WORK_DIR/app.asar" "$APP_OUT/Contents/Resources/app.asar"
cp -f "$WORK_DIR/ion-dist.asar" "$APP_OUT/Contents/Resources/ion-dist.asar"

PLIST="$APP_OUT/Contents/Info.plist"
# The name macOS shows (menu bar, Dock, battery menu, Activity Monitor) is the
# bundle's. Electron takes app.name, and with it userData and the logs folder,
# from package.json's productName ("Claude"), so sign-in and data stay shared.
/usr/libexec/PlistBuddy -c "Set :CFBundleName $APP_NAME" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $APP_NAME" "$PLIST" 2>/dev/null ||
    /usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string $APP_NAME" "$PLIST"
# Electron finds its helpers as "<CFBundleName> Helper (...).app", so they are
# renamed with the bundle (dir, executable, CFBundleExecutable/CFBundleName);
# bundle ids stay. They are re-signed below either way.
if [ "$APP_NAME" != "Claude" ]; then
    for helper in "$APP_OUT/Contents/Frameworks/Claude Helper"*.app; do
        old="$(basename "$helper" .app)"
        new="$APP_NAME${old#Claude}"
        mv "$helper/Contents/MacOS/$old" "$helper/Contents/MacOS/$new"
        /usr/libexec/PlistBuddy -c "Set :CFBundleExecutable $new" -c "Set :CFBundleName $new" "$helper/Contents/Info.plist"
        /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $new" "$helper/Contents/Info.plist" 2>/dev/null || true
        mv "$helper" "$APP_OUT/Contents/Frameworks/$new.app"
    done
fi

# Own bundle id, so macOS (battery menu, Activity Monitor, Dock, privacy
# permissions) tells it apart from Anthropic's Claude.app instead of naming it
# after the app that owns com.anthropic.claudefordesktop. The app's data folder
# comes from package.json, not from the bundle id, so sign-in stays shared.
if [ "$APP_NAME" != "Claude" ]; then
    NEW_ID="com.anthropic.claudefordesktop.extra"
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $NEW_ID" "$PLIST"
    for helper in "$APP_OUT/Contents/Frameworks/"*Helper*.app; do
        hid="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$helper/Contents/Info.plist")"
        /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier ${hid/com.anthropic.claudefordesktop/$NEW_ID}" "$helper/Contents/Info.plist"
    done
fi
for archive in app.asar ion-dist.asar; do
    key=":ElectronAsarIntegrity:Resources/$archive:hash"
    /usr/libexec/PlistBuddy -c "Print $key" "$PLIST" >/dev/null 2>&1 ||
        { log_error "Info.plist has no $key - the integrity layout changed"; exit 1; }
    hash="$(python3 "$SCRIPT_DIR/mac/asar_header_hash.py" "$APP_OUT/Contents/Resources/$archive")"
    /usr/libexec/PlistBuddy -c "Set $key $hash" "$PLIST"
    log_info "ElectronAsarIntegrity $archive = $hash"
done

# Electron >= 38 also pins a digest of that dictionary inside the framework
# binary (shell/common/asar/integrity_digest.mm); without the matching digest
# every asar lookup fails at startup. The stock slot must match the stock plist
# first, so a changed slot format fails here and not at launch.
FW_DIR="$APP_OUT/Contents/Frameworks/Electron Framework.framework"
FW_BIN="$FW_DIR/Electron Framework"
python3 "$SCRIPT_DIR/mac/asar_integrity_digest.py" check \
    "$SRC_APP/Contents/Frameworks/Electron Framework.framework/Electron Framework" \
    "$SRC_APP/Contents/Info.plist" >/dev/null ||
    { log_error "stock Electron Framework digest slot does not match the stock Info.plist - the format changed"; exit 1; }
python3 "$SCRIPT_DIR/mac/asar_integrity_digest.py" write "$FW_BIN" "$PLIST"
python3 "$SCRIPT_DIR/mac/asar_integrity_digest.py" check "$FW_BIN" "$PLIST" >/dev/null

# ── Sign ───────────────────────────────────────────────────────────────────
ENT_IN="$WORK_DIR/entitlements.upstream.plist"
ENT_OUT="$WORK_DIR/entitlements.plist"
codesign -d --entitlements - --xml "$SRC_APP" > "$ENT_IN" 2>/dev/null
cp "$ENT_IN" "$ENT_OUT"
# associated-domains (webcredentials:claude.ai, since 19.39161) is restricted as
# well: AMFI kills an ad-hoc signed app that still carries it.
for key in com.apple.application-identifier com.apple.developer.team-identifier \
           com.apple.developer.associated-domains keychain-access-groups; do
    /usr/libexec/PlistBuddy -c "Delete :$key" "$ENT_OUT" >/dev/null 2>&1 || true
done
rm -f "$APP_OUT/Contents/embedded.provisionprofile"

log_info "Signing (identity: $SIGN_ID)..."
# The patched framework and every process that loads it (the Electron helpers
# and the main app) get our signature; everything else keeps Anthropic's.
# Ad-hoc signing drops the hardened runtime: its library validation would
# refuse a framework signed by a different (or no) team.
RUNTIME=()
[ "$SIGN_ID" = "-" ] || RUNTIME=(--options runtime)
sign_with_own_entitlements() {
    local target="$1" ent
    ent="$(mktemp)"
    codesign -d --entitlements - --xml "$target" > "$ent" 2>/dev/null || true
    if [ -s "$ent" ]; then
        codesign --force --sign "$SIGN_ID" ${RUNTIME[@]+"${RUNTIME[@]}"} --entitlements "$ent" "$target"
    else
        codesign --force --sign "$SIGN_ID" ${RUNTIME[@]+"${RUNTIME[@]}"} "$target"
    fi
    rm -f "$ent"
}
codesign --force --sign "$SIGN_ID" "$FW_DIR" 2>&1 | grep -v 'replacing existing signature' || true
for helper in "$APP_OUT/Contents/Frameworks/"*Helper*.app; do
    sign_with_own_entitlements "$helper" 2>&1 | grep -v 'replacing existing signature' || true
done
codesign --force --sign "$SIGN_ID" ${RUNTIME[@]+"${RUNTIME[@]}"} --entitlements "$ENT_OUT" "$APP_OUT" 2>&1 |
    grep -v 'replacing existing signature' || true
codesign --verify --deep --strict "$APP_OUT"
log_info "Signature verified"

rm -rf "$WORK_DIR"
log_info "Built: $APP_OUT"

if [ "$INSTALL" = true ]; then
    DEST="$HOME/Applications/$APP_NAME.app"
    mkdir -p "$HOME/Applications"
    if pgrep -f "$DEST/Contents/MacOS/" >/dev/null 2>&1; then
        log_error "$DEST is running; quit it first"
        exit 1
    fi
    rm -rf "$DEST"
    ditto "$APP_OUT" "$DEST"
    log_info "Installed: $DEST"
fi
