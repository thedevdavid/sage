# 🌿 sage

Know your LLM API billing cycle and usage. Nothing else.

sage is a tiny, open-source, **local-only** toolkit that shows your current
billing cycle and spend/balance for **OpenAI**, **Anthropic (Claude)**, and
**Kimi (Moonshot)** API keys. No signup, no server, no database, no telemetry —
everything lives in `~/.sage/` on your machine.

Three ways to use it, one shared local store:

| Piece | What it is |
| --- | --- |
| **CLI** (`cli/`) | Zero-dependency CLI (runs on Bun or Node): `bunx @thedevdavid/sage status` |
| **macOS app** (`sage/`) | Menu bar app built from the included Xcode project |
| **Agent skill** (`cli/skill/sage/`) | Teaches coding agents to answer usage questions via the CLI |
| **Website** (`site/`) | This product's single-page static site |

## Quick start

```bash
bunx @thedevdavid/sage add openai      # or anthropic, kimi — prompts securely for your key
bunx @thedevdavid/sage status
```

```
cycle: day 12/31 · resets 2026-09-01 (19d left)
openai     $14.20 spent this cycle
anthropic  key valid · admin key needed for spend
kimi       38.44 CNY balance
```

## What each provider can report

sage never invents numbers — provider APIs differ a lot:

- **Kimi (Moonshot)**: account balance via `/v1/users/me/balance` with a regular key.
- **OpenAI**: regular key → validity only. Add an **admin key** for per-cycle
  spend (`/v1/organization/costs`).
- **Anthropic**: regular key → validity only. Add an **admin key**
  (`sk-ant-admin…`) for per-cycle spend (`/v1/organizations/cost_report`).

No provider exposes your actual billing cycle via API, so sage anchors the
cycle to a monthly reset day you choose:

```bash
sage cycle --set-reset-day 15
```

## Subscription tracking

Separate from API keys, sage tracks **subscription** usage — Claude Max,
ChatGPT (Codex), Kimi Code, and Cursor — plan name, session/weekly/monthly
usage windows, and reset times:

```
● claude · Max (20x)
  Session (5h) ░░░░░░░░░░░░░░░░ 100% left
  Weekly       ████████████████  0% left · 11h 22m
● cursor · Pro
  Monthly  ███████████████░  3% left · 2026-08-06
```

Nothing to configure: sage auto-detects local sessions from Claude Desktop
(its encrypted `Cookies` database and Keychain safe-storage item), Claude
Code, Codex, Kimi Code, or Cursor. It queries the same backend endpoints those
tools use. Claude Desktop is preferred when it is running, so Claude Max does
not require a separate Claude Code login. Expiring Kimi Code access tokens are
refreshed through Kimi Code's existing local OAuth credential store; no tool or
browser is opened. Env overrides: `CLAUDE_CODE_OAUTH_TOKEN`, `CODEX_HOME`,
`KIMI_CODE_API_KEY`.

## CLI commands

```
sage status [--json]               cycle + usage for all providers
sage add <provider> [--key K] [--admin-key K]
sage remove <provider>
sage usage [provider] [--json]
sage cycle [--set-reset-day N]
sage skill install [--project]     install the agent skill
```

`--json` output is stable and agent/script-friendly.

## Local storage

- `~/.sage/config.json` — keys + cycle reset day, written `chmod 600`. Shared by
  the CLI and the menu bar app (you can add keys from either).
- `~/.sage/cache.json` — last successful fetch per provider, so the menu bar
  app and offline runs still show something (marked as cached).
- The web tool stores the same data in your browser's `localStorage` instead
  (`sage:config` / `sage:cache`) — it never touches the filesystem.

## macOS menu bar app

```bash
open sage.xcodeproj   # build & run (macOS 26+, Xcode 26+)
```

A leaf appears in your menu bar with cycle progress and per-provider usage.
Add keys directly from the app ("Add key" → paste, validates on save) or from
the CLI — both share `~/.sage/`. It refreshes every 15 minutes, and the
**Refresh now** button forces an immediate pull from every detected source.

## Agent skill

```bash
bunx @thedevdavid/sage skill install            # → ~/.agents/skills/sage/SKILL.md
bunx @thedevdavid/sage skill install --project  # → ./.agents/skills/sage/SKILL.md
```

Your coding agent then knows to run `sage status --json` when you ask
about API spend or cycle status — without ever reading your keys.

## Development

- CLI: `bun cli/bin/sage.js --help` (Bun or Node ≥ 18, no dependencies, no build step).
- App: `xcodebuild -project sage.xcodeproj -scheme sage -destination 'platform=macOS' build`
  The project is kept at object format 77 (Xcode 16+) so hosted CI runners can
  build it. If Xcode offers to upgrade the project format, decline — a newer
  format makes the release workflow fail to open the project.
- Site: `python3 -m http.server 8080 -d site` — one static `index.html`, no build step.
- Screenshots: `scripts/build-capture-window.sh` once, then
  `build/capture-window.app/Contents/MacOS/capture-window out.png --app-name sage`
  captures the menu bar popover programmatically (ScreenCaptureKit; it opens the
  popover itself). Needs one-time Screen Recording + Accessibility permission for
  the `capture-window` app.

## Releasing

```bash
make release VERSION=0.1.5
```

That bumps `cli/package.json`, commits, tags `v0.1.5` and pushes. The tag
triggers `.github/workflows/release.yml`, which does the rest on a macOS
runner: smoke-tests the CLI, builds and zips the app, creates the GitHub
release, publishes to npm (trusted publishing — no token stored), and commits
the bumped formula + cask to `thedevdavid/homebrew-tap`.

The only stored credential is `TAP_TOKEN`, a fine-grained PAT limited to the
tap repo (`Contents: read and write`) — cross-repo pushes are the one thing the
built-in Actions token cannot do.

The app ships ad-hoc signed, so macOS warns on first launch. See
[SIGNING.md](SIGNING.md) to set up Developer ID signing and notarization, which
the release workflow picks up automatically once the secrets exist.

## License

MIT
