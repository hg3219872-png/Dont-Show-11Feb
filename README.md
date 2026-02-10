# ScreenRedactorPro (SwiftPM)

Redaction overlay utility for macOS.

**Requirements**
1. macOS 12+
2. Xcode (or Swift toolchain) installed
3. Permissions: Screen Recording + Accessibility

**Quick Start (One Click)**
1. Open `dist/ScreenRedactorPro.app`
2. If macOS blocks it, right‑click → Open

**Build a Fresh .app**
1. `./scripts/build-app.sh`
2. This script **signs and verifies** the app bundle so Screen Recording permissions persist. Do not remove the codesign step.

**Quick Start (Terminal)**
1. `./scripts/build.sh`
2. `./scripts/run.sh`

**Notes**
1. The app runs via `swift run` (SwiftPM) for dev. For distribution, use the prebuilt `dist/ScreenRedactorPro.app` or rebuild via `build-app.sh`.
2. When first run, macOS will prompt for Screen Recording and Accessibility permissions.

**Project Structure**
1. `Sources/ScreenRedactorPro` — app source
2. `scripts/` — build and run helpers
