# Install & Self-Sign Quillore (Agent Prompt)

Copy this document—or point your AI coding agent (Claude Code, Cursor, Codex, Antigravity, etc.) to it—to download, install, and locally self-sign **Quillore** on macOS.

---

## Prompt for AI Agent

You are helping the user install **Quillore** (`https://github.com/nullskymc/Quillore`) on their Mac. Because current GitHub Release builds do not include an Apple Developer signing certificate or notarization, you must clear macOS quarantine attributes and ad-hoc self-sign `/Applications/Quillore.app` locally after installing.

### Safety Rules
- **Never** modify, delete, or overwrite any existing user vault folder or `~/.config/quillore/`.
- If `Quillore` is already running (`pgrep -x Quillore`), ask the user before quitting it (`osascript -e 'tell application "Quillore" to quit'`).
- Always detach the mounted DMG (`hdiutil detach`) and remove temporary download directories when finished, even if an error occurs.
- If macOS refuses writing to `/Applications` due to permissions, stop and ask the user whether to run with elevated privileges or install to `~/Applications/Quillore.app`.

### Step 1 — Preflight Check
Run and verify the host environment:
```bash
uname -s && uname -m && sw_vers -productVersion
```
- Require `Darwin`, `arm64` (Apple Silicon), and macOS `26.0` or newer. If unsupported, stop and inform the user.

### Step 2 — Download Latest Release DMG
Fetch the latest `Quillore-*.dmg` asset URL from GitHub Releases and download it into a temporary directory:
```bash
WORK_DIR="$(mktemp -d)"
DMG_URL="$(curl -fsSL https://api.github.com/repos/nullskymc/Quillore/releases/latest | python3 -c 'import json,sys; data=json.load(sys.stdin); assets=[a["browser_download_url"] for a in data.get("assets",[]) if a["name"].endswith(".dmg")]; print(assets[0])')"
DMG_PATH="$WORK_DIR/$(basename "$DMG_URL")"
curl -fL "$DMG_URL" -o "$DMG_PATH"
```

### Step 3 — Mount & Install to `/Applications`
```bash
MOUNT_DIR="$(mktemp -d)"
hdiutil attach -nobrowse -readonly -mountpoint "$MOUNT_DIR" "$DMG_PATH"
test -d "$MOUNT_DIR/Quillore.app"
rm -rf /Applications/Quillore.app
cp -R "$MOUNT_DIR/Quillore.app" /Applications/Quillore.app
hdiutil detach "$MOUNT_DIR"
rm -rf "$WORK_DIR" "$MOUNT_DIR"
```

### Step 4 — Clear Quarantine & Local Self-Sign
```bash
xattr -cr /Applications/Quillore.app
codesign --force --deep --sign - /Applications/Quillore.app
codesign --verify --deep --strict /Applications/Quillore.app
```

### Step 5 — Verify Version & Launch
```bash
defaults read /Applications/Quillore.app/Contents/Info CFBundleShortVersionString
open /Applications/Quillore.app
```

### Step 6 — Optional Follow-Ups (Ask User First)
Once `Quillore.app` launches, report the installed version and ask the user whether they would also like you to:
1. **Install the `quillore` CLI** by symlinking `/Applications/Quillore.app/Contents/Helpers/quillore` to `~/.local/bin/quillore` (and checking whether `~/.local/bin` is in `PATH`).
2. **Download the offline semantic search model** (~512 MiB `Qwen3-Embedding` for Apple Neural Engine) via `quillore model install`.
3. **Install the Quillore Agent Skill** from `skills/quillore/SKILL.md` into their active AI assistant's skills directory.
