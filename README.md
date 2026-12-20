# 🌿 sage

Know your LLM usage at a glance. Nothing else.

sage is a tiny, open-source, **local-only** toolkit that shows what you have
left: **subscription** usage for Claude Max, ChatGPT (Codex), Antigravity,
Gemini CLI, Kimi Code, and Cursor — plus billing-cycle spend, quotas, and
balance for **OpenAI**, **Anthropic**, **Google Gemini**, and **Kimi (Moonshot)**
APIs. No signup, no server, no database, no telemetry — everything lives in
`~/.sage/` on your machine.

Four pieces, one shared local store (the website is just this product's page):

| Piece | What it is |
| --- | --- |
| **CLI** (`cli/`) | Zero-dependency CLI (Bun or Node ≥ 22), on npm and Homebrew |
| **macOS app** (`sage/`) | Menu bar app, on Homebrew and GitHub releases |
| **Agent skill** (`skills/sage/`) | Teaches coding agents to answer usage questions via the CLI |
| **Website** (`site/`) | This product's single-page static site |

## Install

```bash
brew install thedevdavid/tap/sage              # CLI
brew install --cask thedevdavid/tap/sage-app   # macOS menu bar app
```

Or without Homebrew: run the CLI straight from npm
(`bunx @thedevdavid/sage status`), or grab `sage.app.zip` from
[GitHub releases](https://github.com/thedevdavid/sage/releases/latest).

## Quick start

```bash
sage add openai      # or anthropic, gemini, kimi — prompts securely for your key
sage add gemini --project MY_GCP_PROJECT --adc --billing-table BILLING_PROJECT.DATASET.TABLE
sage status
```

```
● claude · Max (20x)
  Weekly       ████████░░░░░░░░ 52% left · 3d 4h
  Session (5h) ██░░░░░░░░░░░░░░ 87% left · 2h 10m
● gemini-cli · Google AI Pro
  Model limits
    gemini-4-hydrogen ███░░░░░░░░░░░░░ 82% left · 18h 12m
● cursor · Pro
  Monthly ███████████░░░░░ 34% left · 2026-08-06

API keys
  openai     $14.20 spent this cycle
  gemini     $6.85 spent this cycle · 1,420 reqs
  kimi       38.44 CNY balance
  cycle: day 12/31 · resets 2026-09-01 (19d left)
```

## Subscription tracking

Nothing to configure: sage auto-detects local sessions from Claude Desktop
(its encrypted `Cookies` database and Keychain safe-storage item), Claude
Code, Codex, Gemini CLI (`~/.gemini/oauth_creds.json`), Kimi Code, or Cursor
(its `state.vscdb`), and queries the same backend endpoints those tools use.
Claude Desktop's session is preferred when present, so Claude Max does not
require a separate Claude Code login. Expiring Kimi Code access tokens are refreshed through Kimi Code's existing
local OAuth credential store (coordinated via lockfile); Gemini CLI and Codex
tokens are read-only; no tool or browser is opened. Env overrides:
`CLAUDE_CODE_OAUTH_TOKEN` (takes precedence over Claude Desktop cookies),
`CODEX_HOME`, `GEMINI_CLI_OAUTH_TOKEN`, `GEMINI_CLI_HOME`,
`GOOGLE_CLOUD_PROJECT`, `KIMI_CODE_API_KEY`, `KIMI_CODE_OAUTH_HOST` /
`KIMI_OAUTH_HOST`, `SAGE_ANTIGRAVITY_SNAPSHOT`, `ANTIGRAVITY_CLI_SETTINGS`.

You get plan name, usage windows (session/weekly/monthly/model), and reset times.
An expired session shows the provider's own recovery step instead of stale
numbers.

For **Antigravity CLI (`agy`)**, wire its documented `statusLine` hook once
(`stack_with_default: true` keeps your built-in status line untouched):

```bash
sage hook install antigravity
```

Whenever `agy` runs, `sage hook antigravity` stores only your `plan_tier` and
`quota` buckets into `~/.sage/antigravity.json` (`chmod 600`) for both the CLI
and menu bar app.

## What each API provider can report

sage never invents numbers — provider APIs differ a lot:

- **Kimi (Moonshot)**: account balance via `/v1/users/me/balance` with a regular key.
- **OpenAI**: regular key → validity only. Add an **admin key** (alone or with a
  regular key) for per-cycle spend (`/v1/organization/costs`).
- **Anthropic**: regular key → validity only. Add an **admin key**
  (`sk-ant-admin…`, alone or with a regular key) for per-cycle spend
  (`/v1/organizations/cost_report`).
- **Google Gemini**: AI Studio key → validity only (`generativelanguage.googleapis.com/v1/models`
  via `x-goog-api-key`). Add a GCP `--project` with `--adc` (gcloud Application
  Default Credentials or active `gcloud auth login` session) or
  `--service-account PATH` for Cloud Monitoring request counts and RPM/TPM/RPD
  quotas, and add `--billing-table project.dataset.table` for authoritative
  Cloud Billing BigQuery cycle spend.

API providers are also auto-discovered read-only from standard environment
variables (`OPENAI_API_KEY`, `OPENAI_ADMIN_KEY`, `ANTHROPIC_API_KEY`,
`ANTHROPIC_ADMIN_KEY`, `GEMINI_API_KEY` / `GOOGLE_API_KEY`,
`GOOGLE_CLOUD_PROJECT` / `GCLOUD_PROJECT` / `CLOUDSDK_CORE_PROJECT`,
`CLOUDSDK_CONFIG`, `GOOGLE_APPLICATION_CREDENTIALS`,
`SAGE_GEMINI_BILLING_TABLE`, `MOONSHOT_API_KEY` / `KIMI_API_KEY`) and any active
`gcloud` CLI default project; explicit entries in `~/.sage/config.json` take
precedence, and explicit `--service-account` configs keep their own project
instead of inheriting an ambient `gcloud` default.

No provider exposes your actual billing cycle via API, so sage anchors the
cycle to a monthly reset day you choose:

```bash
sage cycle --set-reset-day 15
```

## CLI commands

```
sage status [--json] [--force]     cycle + usage for keys and subscriptions (default)
sage add <provider>                add an API provider (openai, anthropic, gemini, kimi)
    [--key K] [--admin-key K]        prompts securely when flags are omitted (admin-key-only works for openai/anthropic)
    [--project P] [--billing-table P.D.T] [--service-account PATH] [--adc]
                                     Google Cloud spend & quota options for gemini
sage remove <provider>             remove an API-key provider
sage usage [name] [--json] [--force]
                                   detailed usage for one source or all of them
sage cycle [--set-reset-day N] [--json]
                                   show billing cycle, or set the monthly reset day
sage hook install antigravity [--force]
                                   wire Antigravity CLI's statusLine hook to sage
sage hook antigravity              read Antigravity statusLine JSON from stdin (hook target)
sage skill install [--project]     install the agent skill
sage help                          show help
sage version                       show version
```

`--json` output is stable and agent/script-friendly. Subscriptions are served
from `~/.sage/cache.json` within a 1–5 minute per-source interval (5m for
Claude and Gemini CLI, 1m for Codex, Kimi Code, and Cursor, 0s for Antigravity)
to avoid upstream rate limits; pass `--force` to bypass the cache.

## Local storage

- `~/.sage/config.json` — keys, optional GCP project/table/service-account path
  settings, and cycle reset day, written `chmod 600`. Shared by the CLI and the
  menu bar app (you can add providers from either). Service-account private keys
  and gcloud ADC tokens remain in their original files and are never copied.
- `~/.sage/cache.json` — last successful fetch per provider, so the menu bar
  app and offline runs still show something (marked as cached).
- `~/.sage/antigravity.json` — sanitized `planTier` and `quota` snapshot
  written `chmod 600` by `sage hook antigravity`.

## macOS menu bar app

```bash
brew install --cask thedevdavid/tap/sage-app
```

A leaf appears in your menu bar with subscription windows and per-provider
usage. Add keys directly from the app (+ button → paste, validates on save) or
from the CLI — both share `~/.sage/`. It refreshes every 15 minutes, and the
**Refresh now** button forces an immediate pull from every detected source.

## Agent skill

```bash
npx skills add thedevdavid/sage   # via skills.sh, into your agent's skill dir
```

Or via the CLI (same SKILL.md, copied to `~/.agents/skills/sage/`, or
`./.agents/skills/sage/` with `--project`):

```bash
sage skill install [--project]
```

Your coding agent then knows to run `sage status --json` when you ask about
API spend, RPM/TPM/RPD quotas, balances, subscription limits, or cycle status —
without ever reading your keys.

## Development

- Checks: `make check` runs JSON/syntax validation, CLI tests, Swift unit tests,
  Homebrew packaging layout checks, and `xcodebuild`.
- CLI: `bun cli/bin/sage.js --help` (Bun or Node ≥ 22, no dependencies, no build step).
- App: `xcodebuild -project sage.xcodeproj -scheme sage -destination 'platform=macOS' build`
  (macOS 26+, Xcode 26+). The project is kept at object format 77 (Xcode 16+)
  so hosted CI runners can build it. If Xcode offers to upgrade the project
  format, decline — a newer format makes the release workflow fail to open the
  project.
- Site: `make site` builds `site/src/styles.css` with Tailwind CSS v4 into
  `site/dist/` and serves it at `http://localhost:8080`.
- Screenshots: `scripts/build-capture-window.sh` once, then
  `build/capture-window.app/Contents/MacOS/capture-window out.png --app-name sage`
  captures the menu bar popover programmatically (ScreenCaptureKit; it opens the
  popover itself). Needs one-time Screen Recording + Accessibility permission for
  the `capture-window` app.

## Releasing

```bash
make release VERSION=0.1.9
```

That runs `make check`, bumps `cli/package.json` and `MARKETING_VERSION` in
`sage.xcodeproj/project.pbxproj`, commits, tags `v0.1.9` and pushes. The tag
triggers `.github/workflows/release.yml`, which does the rest on a macOS
runner: runs the CLI test suite and smoke tests, builds and zips the app,
creates the GitHub release, publishes to npm (trusted publishing — no token
stored), and commits the bumped formula + cask to `thedevdavid/homebrew-tap`.

The only stored credential is `TAP_TOKEN`, a fine-grained PAT limited to the
tap repo (`Contents: read and write`) — cross-repo pushes are the one thing the
built-in Actions token cannot do.

The app ships ad-hoc signed, so macOS warns on first launch. See
[SIGNING.md](SIGNING.md) to set up Developer ID signing and notarization, which
the release workflow picks up automatically once the secrets exist.

## License

MIT
