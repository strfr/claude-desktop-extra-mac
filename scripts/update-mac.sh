#!/bin/bash
#
# One-command update of the macOS build (Claude Extra.app).
#
#   1. merges patrickjaja/claude-desktop-extra (remote "upstream") into the
#      current branch; a merge conflict aborts the merge and stops here,
#   2. fetches the official macOS Claude.app of the version in .upstream-version
#      (the version the patches were validated against) from Anthropic's update
#      feed, and checks Anthropic's signature,
#   3. builds Claude Extra.app with scripts/build-mac.sh,
#   4. installs it to ~/Applications, waiting for a running Claude Extra to quit,
#   5. with --push, pushes the branch to origin.
#
# Usage: ./scripts/update-mac.sh [--push] [--no-merge] [--no-install]
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
UPSTREAM_URL="https://github.com/patrickjaja/claude-desktop-extra.git"
FEED_URL="https://downloads.claude.ai/releases/darwin/universal/RELEASES.json"
ANTHROPIC_TEAM_ID="Q6L2SF6YDW"
CACHE_DIR="$PROJECT_DIR/build/mac/official"
DEST="$HOME/Applications/Claude Extra.app"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
log_info() { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1" >&2; }

PUSH=false
MERGE=true
INSTALL=true
while [[ $# -gt 0 ]]; do
    case $1 in
        --push) PUSH=true; shift ;;
        --no-merge) MERGE=false; shift ;;
        --no-install) INSTALL=false; shift ;;
        --help|-h)
            sed -n '3,14p' "$0" | sed 's/^# \{0,1\}//'
            exit 0 ;;
        *) log_error "Unknown option: $1"; exit 1 ;;
    esac
done

[ "$(uname -s)" = Darwin ] || { log_error "update-mac.sh runs on macOS only"; exit 1; }
cd "$PROJECT_DIR"

# ── 1. Merge upstream ──────────────────────────────────────────────────────
if [ "$MERGE" = true ]; then
    if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
        log_error "Uncommitted changes in the repository; commit or stash them first"
        exit 1
    fi
    git remote get-url upstream >/dev/null 2>&1 || git remote add upstream "$UPSTREAM_URL"
    log_info "Fetching upstream..."
    git fetch --quiet upstream
    if ! git merge --no-edit upstream/master >/dev/null 2>&1; then
        conflicts="$(git diff --name-only --diff-filter=U)"
        git merge --abort
        log_error "Upstream conflicts with the macOS port in:"
        echo "$conflicts" | sed 's/^/    /' >&2
        echo "  The merge was aborted; nothing changed. Resolve it by hand:" >&2
        echo "    git merge upstream/master" >&2
        exit 1
    fi
    log_info "Merged upstream ($(git rev-parse --short HEAD))"
fi

VERSION="$(tr -d '[:space:]' < .upstream-version)"
log_info "Patches are validated against Claude $VERSION"

# ── 2. Official Claude.app of that version ─────────────────────────────────
OFFICIAL="$CACHE_DIR/$VERSION/Claude.app"
installed_version() {
    /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$1/Contents/Info.plist" 2>/dev/null || true
}
if [ "$(installed_version "$OFFICIAL")" != "$VERSION" ]; then
    if [ "$(installed_version /Applications/Claude.app)" = "$VERSION" ]; then
        OFFICIAL="/Applications/Claude.app"
    else
        feed="$(curl -fsSL --max-time 30 "$FEED_URL")"
        current="$(plutil -extract currentRelease raw -o - - <<<"$feed")"
        if [ "$current" != "$VERSION" ]; then
            log_error "Anthropic's feed offers Claude $current, the patches need $VERSION."
            echo "  Wait until upstream has validated $current (then run this again), or" >&2
            echo "  pass the matching app yourself: ./scripts/build-mac.sh --app PATH --install" >&2
            exit 1
        fi
        url="$(plutil -extract releases.0.updateTo.url raw -o - - <<<"$feed")"
        case "$url" in
            https://downloads.claude.ai/*) ;;
            *) log_error "Unexpected download URL in the feed: $url"; exit 1 ;;
        esac
        log_info "Downloading Claude $VERSION..."
        rm -rf "$CACHE_DIR/$VERSION"
        mkdir -p "$CACHE_DIR/$VERSION"
        curl -fL --max-time 900 --progress-bar -o "$CACHE_DIR/$VERSION/Claude.zip" "$url"
        ditto -x -k "$CACHE_DIR/$VERSION/Claude.zip" "$CACHE_DIR/$VERSION"
        rm -f "$CACHE_DIR/$VERSION/Claude.zip"
    fi
fi
codesign --verify --deep --strict "$OFFICIAL"
team="$(codesign -dv "$OFFICIAL" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
if [ "$team" != "$ANTHROPIC_TEAM_ID" ]; then
    log_error "$OFFICIAL is not signed by Anthropic (team: ${team:-none})"
    exit 1
fi
log_info "Official app: $OFFICIAL (signed by Anthropic)"

# ── 3. Build ───────────────────────────────────────────────────────────────
"$SCRIPT_DIR/build-mac.sh" --app "$OFFICIAL"

# ── 4. Install ─────────────────────────────────────────────────────────────
if [ "$INSTALL" = true ]; then
    if pgrep -f "$DEST/Contents/MacOS/" >/dev/null 2>&1; then
        log_warn "Claude Extra is running. Quit it (Cmd+Q) to install; waiting..."
        while pgrep -f "$DEST/Contents/MacOS/" >/dev/null 2>&1; do sleep 1; done
    fi
    mkdir -p "$HOME/Applications"
    rm -rf "$DEST"
    ditto "$PROJECT_DIR/build/mac/Claude Extra.app" "$DEST"
    log_info "Installed: $DEST"
fi

# ── 5. Push ────────────────────────────────────────────────────────────────
if [ "$PUSH" = true ]; then
    git push origin HEAD
fi
log_info "Done: Claude Extra $VERSION"
