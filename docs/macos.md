# macOS build

`scripts/build-mac.sh` builds **Claude Extra.app** from Anthropic's official
Claude.app. It copies the app, patches the copy's `app.asar` and
`ion-dist.asar` with the patches listed in [`patches/darwin.txt`](../patches/darwin.txt),
and re-signs the copy. It never changes `/Applications/Claude.app`.

```bash
brew install nim node
./scripts/build-mac.sh            # -> build/mac/Claude Extra.app
./scripts/build-mac.sh --install  # also copies it to ~/Applications
```

To update in one step (merge upstream, download the official Claude.app of the
version in `.upstream-version`, build, install), run `./scripts/update-mac.sh`;
`--push` also pushes the branch, `--no-merge` and `--no-install` skip those steps.

Options: `--app PATH` (default `/Applications/Claude.app`), `--out DIR`,
`--name NAME`, `--sign IDENTITY` (default `-` = ad-hoc). The patches are
validated against the version in `.upstream-version`. If the installed
Claude.app is a different version, the build warns, and it fails when a patch
no longer matches.

## What macOS gets

| Carried (Settings → Extra) | Left out, and why |
|---|---|
| Themes, theme picker (<kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>T</kbd>), backdrops | Computer Use bridges, CU Escape abort: macOS has native Computer Use |
| Community features: power-saving animations, panel tabs, diff views, files quick open, transcript limits, Jira tracker, Auto-fix notices/authors, auto-archive delay, session-start "Allow always", Code session instructions, GitHub alert callouts, Sessions sidebar row, frosted message input, developer tools switch, non-Anthropic models | Cowork (Linux) page: Cowork runs on Virtualization.framework natively |
| Models (custom Anthropic-compatible providers) | Profiles, Quick Entry `--toggle`: built on the Linux launcher |
| Anthropic feature-flag overrides | Deployment panel: edits `/etc/claude-desktop`, which macOS does not read |
| | Window controls, transparency, tray, Wayland/KDE fixes: Linux desktop integration |
| | Custom shortcuts: global triggers use the Linux portal, socket and launcher |
| | System info panel: reads /proc and /sys, and macOS memory figures would read as full |
| | About card: reads the Linux packages' release file |

The Extra panel hides what is not carried: the nav shows Themes, Community,
Models and Anthropic, and switches whose handlers answer "Linux only" drop out.

## How it works

1. **Patch selection.** `CDB_PLATFORM=darwin scripts/apply_patches.py` applies
   only the 32 patches in `patches/darwin.txt` (pinned by
   `EXPECTED_DARWIN_PATCH_COUNT`). Patch binaries see `CDB_PLATFORM` too; the
   Extra settings patch uses it to skip its QEMU-probe capture, which the macOS
   bundle does not contain.
2. **Gates.** The injected modules of the carried features accept
   `process.platform === "darwin"` next to `"linux"`; Linux behavior is
   unchanged.
3. **ASAR integrity.** The macOS build enforces Electron's
   `EnableEmbeddedAsarIntegrityValidation` fuse. Two places pin the archives:
   - `Info.plist` → `ElectronAsarIntegrity`: SHA256 of each archive's JSON header
     (`scripts/mac/asar_header_hash.py`).
   - Electron Framework (since Electron 38): a SHA256 of that plist dictionary in
     the `__DATA_CONST,__asar_integrity` section
     (`scripts/mac/asar_integrity_digest.py`). Without it the app dies at start
     with `Failed to get integrity for validatable asar archive`.
4. **Signing.** Electron Framework, the four `Claude Helper*.app` and the outer
   bundle are re-signed. Ad-hoc signing drops the hardened runtime, whose library
   validation would refuse a framework that Anthropic's team did not sign.
   Entitlements that need Anthropic's provisioning profile
   (`application-identifier`, `team-identifier`, `associated-domains`,
   `keychain-access-groups`) are
   removed, with `embedded.provisionprofile`, so macOS will launch the app.

## Power

An animated theme backdrop is the most expensive thing the app draws: the scene
moves on every display refresh and every frosted-glass surface over it is
blurred again each frame, idle or not. `"backdropMotion": false` in
`claude-desktop-extra.json(c)` keeps the theme and its picture but stops the
scene (read when a window loads, so restart or re-apply the theme after
changing it). The UI's own animations keep their full frame rate.

The opt-in **Power-saving animations** switch (Extra → Community → App and
window) goes further and runs claude.ai's looping animations at 12 fps
(3 fps in the background); it trades smoothness for power.

## Name

The bundle is shown as "Claude Extra" (menu bar, Dock, battery menu, Activity
Monitor): `CFBundleName`/`CFBundleDisplayName`, and the four Electron helpers
renamed to `Claude Extra Helper …` because Electron finds them by the bundle
name. `app.name`, and with it the data folder, still comes from package.json
(`Claude`).

## Trade-offs of the re-signed app

- **Same data as the stock app.** The bundle id and the app name stay the same,
  so both use `~/Library/Application Support/Claude` and your sign-in. Run one
  of them at a time: a second one hands over to the running one.
- **Keychain prompt.** On first launch, and after every rebuild, macOS asks
  whether "Claude Extra" may use the "Claude Safe Storage" keychain item. Choose
  **Always Allow**.
- **Privacy permissions** (Screen Recording, Accessibility, microphone, ...) are
  granted per signature, so the re-signed app asks for them again.
- **Lost with the keychain access groups:** features that need Anthropic's
  team keychain groups (passkey/WebAuthn and hardware device keys, Microsoft
  enterprise sign-in) may not work in Claude Extra.
- **Updates.** The stock Claude.app keeps updating itself. Claude Extra still
  runs Anthropic's updater, which will either fail (the signature no longer
  matches) or replace it with the stock version (not yet tested). Rebuild Claude
  Extra after Claude.app updates and the patches have been refitted to that
  version.
- **Logs.** Patch diagnostics from the main process go to stdout. To see them,
  start the app from a terminal:
  `"~/Applications/Claude Extra.app/Contents/MacOS/Claude"`.

## Testing without touching your running Claude

```bash
"build/mac/Claude Extra.app/Contents/MacOS/Claude" \
  --user-data-dir="$(mktemp -d)" --use-mock-keychain
```

A separate user-data dir avoids the single-instance hand-off to a running
Claude, and the mock keychain avoids the keychain prompt.
