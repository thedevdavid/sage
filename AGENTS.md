# sage — Agent Navigation Map

- **Four synced surfaces**: `cli/` (Node ≥ 18 / Bun zero-dep CLI), `sage/` (macOS SwiftUI menu bar app, auto-synced via Xcode `PBXFileSystemSynchronizedRootGroup`), `skills/sage/SKILL.md` (bundled agent skill), and `site/index.html` + `README.md`.
- **Shared local state**: `~/.sage/config.json`, `~/.sage/cache.json`, and `~/.sage/antigravity.json` are read and written by both `cli/` and Swift's strict `JSONDecoder` (`sage/Models.swift`, `sage/SageStore.swift`).
- **Verification**: run `make check` (`scripts/check.sh`) for JSON/syntax checks, version sync, static safety guards, CLI tests (`cli/test/`), Homebrew `libexec/` layout check, Swift unit tests (`scripts/test-swift.swift`), and `xcodebuild`.
- **Packaging, Homebrew tap & signing**: read `SIGNING.md` when touching `cli/bin/sage.js` skill resolution, `.github/workflows/release.yml`, `Makefile` releases, or `thedevdavid/homebrew-tap` (`Formula/sage.rb` installs `skills/sage` under `libexec/skills/sage/SKILL.md`).
- **Code review standards**: read `CODING_STANDARDS.md` during review for cross-surface judgement rules.
