# Changelog

All notable changes to `sage` are documented in this file.

## [0.4.1] - 2026-12-24

### Changed
- Refreshed `site/bun.lock` transitive dependency `magic-string` (`1.5.1` → `1.5.3`) for Tailwind CSS v4 CLI builds.

## [0.4.0] - 2026-12-20

### Breaking Changes
- Raised minimum supported Node.js version in `cli/package.json` (`engines.node`) from `>=18` to `>=22`, dropping end-of-life Node 18 and Node 20.

### Fixed
- Surfaced Google Gemini `net_usage` fetch errors instead of reporting misleading `0% used / 100% remaining`.
- Enforced strict JSON parsing in `httpJson` so non-empty non-JSON HTTP 200 responses fail explicitly instead of collapsing to `null`.
- Completed migration to shared strict `toFiniteNumber` parsing across providers and subscriptions.

### Changed
- Upgraded CI and release workflows to Active LTS Node.js `26`.
- Upgraded GitHub Pages workflow actions to `actions/checkout@v7`, `actions/configure-pages@v6`, `actions/upload-pages-artifact@v5` (with explicit `include-hidden-files: false`), and `actions/deploy-pages@v5`.
- Migrated `site/` from the legacy Tailwind CSS v3 Play CDN to an ahead-of-time compiled Tailwind CSS v4 CLI build (`tailwindcss@4.3.5`, `@tailwindcss/cli@4.3.5`, `site/src/styles.css` → `site/dist/styles.css`), eliminating external CDN requests at runtime.
- Hardened CI and release workflows to fail fast on `TAP_TOKEN` write permissions, use header-based auth for Homebrew tap pushes, cut redundant macOS runs, and enforce job timeouts.

## [0.3.4] - 2026-12-13

### Fixed
- Preserved JSON `0`/`1` numeric values in Swift `number()` decoding and tolerated empty Anthropic `amount` strings.
- Parsed Anthropic `cost_report` decimal cents strings with pagination, rejected null coercion, and guarded directory `chmod`.
- Expanded Swift pagination and Antigravity unit tests.

## [0.3.3] - 2026-11-29

### Changed
- Hardened cache, CLI flag, and GCP parity; modularized Swift sources and added CI + Swift unit tests.

## [0.3.2] - 2026-11-29

### Added
- Added Antigravity CLI `statusLine` hook and subscription tracking.

## [0.3.1] - 2026-11-29

### Added
- Added environment variable and `gcloud` default project auto-discovery.

### Fixed
- Fixed Homebrew `libexec/` skill install path resolution.

## [0.3.0] - 2026-11-29

### Added
- Added first-party Google Gemini API (Cloud Monitoring quotas, BigQuery spend) and Gemini CLI subscription support.

## [0.2.0] - 2026-08-10

### Changed
- Renamed Homebrew cask to `sage-app` to fix CLI link collision and made the agent skill installable via `skills.sh`.
