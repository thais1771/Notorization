## Releasing (build, sign, notarize, package)

`scripts/release.sh` builds a Release archive of your macOS app, signs it with your
**Developer ID Application** certificate, packages it into a `.dmg`, notarizes it with
Apple, staples the ticket, and (optionally) publishes a GitHub release.

### One-time setup

1. Install the tools:
   ```bash
   brew install create-dmg gh
   ```
2. In **Xcode → Settings → Accounts → Manage Certificates**, create a
   **Developer ID Application** certificate.
3. Generate an app-specific password at <https://appleid.apple.com>, then store
   credentials for `notarytool` (the profile name defaults to `<app-name>-notary`):
   ```bash
   xcrun notarytool store-credentials myapp-notary \
     --apple-id you@example.com \
     --team-id YOUR_TEAM_ID \
     --password <app-specific-password>
   ```
4. Copy `ExportOptions.plist` into your project (root or `scripts/`) and replace
   `YOUR_TEAM_ID` with your Apple Developer Team ID.

### Usage

Run from your project root (the folder containing your `.xcodeproj`):

```bash
# Build + dmg + notarize only
scripts/release.sh 1.0.0

# Also commit the version bump, tag, push, and create a GitHub release
scripts/release.sh 1.0.0 --publish
```

The script auto-detects the single `.xcodeproj` in the root and derives the scheme,
app name, and notary profile from it. Override anything with flags:

| Flag | Default | Purpose |
|------|---------|---------|
| `--publish` | off | Commit bump, tag, push, and create a GitHub release |
| `--root <dir>` | current directory | Project root |
| `--project <name.xcodeproj>` | the single `.xcodeproj` found | Xcode project |
| `--scheme <name>` | project name | Xcode scheme |
| `--app-name <name>` | project name | Built `.app` / product name |
| `--team-id <id>` | `TEAM_ID` env var | Apple Developer Team ID |
| `--notary-profile <name>` | `<app-name>-notary` | `notarytool` keychain profile |
| `--export-options <path>` | `ExportOptions.plist` (root or `scripts/`) | Export options plist |

Environment variables `PROJECT_ROOT`, `TEAM_ID`, and `NOTARY_PROFILE` are also honored.

### Requirements

- The version argument must be semver (e.g. `1.0.0`).
- The working tree must be clean (commit or stash first).
- Your target must have **Hardened Runtime** enabled (Signing & Capabilities) — the
  script verifies this and fails otherwise.

The finished DMG is written to `build/dist/<app-name>-<version>.dmg`.
