# Quillore Agent Instructions

## Local Code Signing on Mac Mini (Important)

- Do **not** change `CODE_SIGN_IDENTITY = "-"` in `src/macos/Quillore.xcodeproj/project.pbxproj` or `.github/workflows/release.yml`; GitHub Releases must remain `adhoc`-signed for external distribution.
- On the local Mac Mini (where the vault lives on `/Volumes/Data/Quillore`, an external USB volume), `adhoc` signing changes `cdhash` on every rebuild and breaks macOS TCC (`kTCCServiceSystemPolicyRemovableVolumes`) for the background `com.nullskymc.quillore.serve` LaunchAgent, causing `quillore serve` to hang on `getxattr`.
- When building or deploying locally on Mac Mini, always sign with the local self-signed code-signing certificate **`Quillore Local Sign`** (if present in `security find-identity -v -p codesigning`):
  - **Xcode build**:
    ```bash
    xcodebuild -project src/macos/Quillore.xcodeproj -scheme Quillore -configuration Release CODE_SIGN_IDENTITY="Quillore Local Sign" build
    ```
  - **CLI install**:
    ```bash
    make install-cli SIGN_IDENTITY="Quillore Local Sign"
    ```
  - **Re-signing an existing `/Applications/Quillore.app`** (e.g. after copying from `.derived*` or a Release DMG):
    ```bash
    codesign --force --sign "Quillore Local Sign" -i com.nullskymc.quillore.cli /Applications/Quillore.app/Contents/Helpers/quillore
    codesign --force --preserve-metadata=entitlements --sign "Quillore Local Sign" /Applications/Quillore.app
    codesign --verify --deep --strict /Applications/Quillore.app
    ```
- After updating `/Applications/Quillore.app`, restart the semantic search service:
  ```bash
  launchctl kickstart -k gui/$(id -u)/com.nullskymc.quillore.serve
  ```
