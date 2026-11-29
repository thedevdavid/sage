---
name: sage
description: Check LLM API usage, spend, quotas, balances, billing cycles, and subscription limits via the sage CLI for OpenAI, Anthropic (Claude), Google Gemini, Antigravity, Kimi (Moonshot), and Cursor. Use when the user asks about API spend, RPM/TPM/RPD quotas, remaining balance, billing-cycle status, or Claude Max, Codex, Antigravity, Gemini CLI (Google AI Pro/Ultra), Kimi Code, or Cursor subscription windows.
---

# sage — LLM usage, quota & billing-cycle checks

`sage` is a local-only CLI that reports billing-cycle spend, quotas, balances,
and subscription limits for OpenAI, Anthropic (Claude), Google Gemini, Kimi
(Moonshot), and Cursor. All state lives in `~/.sage/` with no account, server,
or telemetry.

## When to use

- "How much have I spent on OpenAI / Anthropic / Gemini this month?"
- "What are my Gemini API RPM/TPM quotas or cycle request counts?"
- "Check my Kimi balance or billing cycle reset date."
- "How much of my Claude Max / Codex / Gemini CLI (Google AI Pro/Ultra) / Kimi Code / Cursor subscription is left?"
- "When does my weekly or model quota reset?"

## Run the CLI

Query usage through the CLI and keep `~/.sage/config.json` unread (it stores API keys):

```bash
sage status --json      # { cycle, api, subscriptions } — machine-readable
sage usage gemini       # one API provider (openai, anthropic, gemini, kimi)
sage usage gemini-cli   # one subscription (claude, codex, antigravity, gemini-cli, kimi-code, cursor)
sage cycle              # cycle boundaries and days remaining
```

If `sage` is not on `PATH`, run `bunx @thedevdavid/sage ...`.

### Output contract

- `api` holds configured API providers (`usage.spent`, `usage.balance`,
  `usage.requests`, `quotas[]`, and `note`).
- `subscriptions` holds auto-detected local desktop/CLI sessions (`plan`,
  `windows[]` with `label`, `usedPercent`, `resetsAt`, optional `category`,
  `limit`, `remaining`, `unit`).
- Claude Desktop is preferred over Claude Code when both exist. Codex and
  Gemini CLI tokens are read-only; if a provider reports an expired-session or
  project-access error, relay its exact recovery command.
- Whenever a provider includes `stale: true`, tell the user the live fetch
  failed and the numbers are cached.

## Missing provider setup

When a provider is not configured, direct the user to run `sage add` interactively
so secrets stay hidden:

```bash
sage add openai      # or anthropic, gemini, kimi
```

For Google Gemini spend and quotas, users can also pass GCP flags:

```bash
sage add gemini --project PROJECT_ID --adc --billing-table PROJECT.DATASET.TABLE
```

## Provider capability bounds

Communicate these limits honestly instead of guessing:

- **OpenAI & Anthropic**: regular API keys report validity only; an admin key
  unlocks per-cycle spend.
- **Google Gemini**: an AI Studio API key reports validity only; a GCP
  `--project` with ADC (`gcloud auth application-default login`), an active
  `gcloud auth login` session, or `--service-account PATH` unlocks Cloud
  Monitoring cycle request counts and RPM/TPM/RPD quotas;
  `--billing-table project.dataset.table` unlocks authoritative Cloud Billing
  BigQuery cycle spend. `sage` also auto-discovers standard API env vars
  (`OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `GEMINI_API_KEY` / `GOOGLE_API_KEY`,
  `MOONSHOT_API_KEY`, `GOOGLE_CLOUD_PROJECT`) and active `gcloud` default
  projects read-only when present.
- **Kimi (Moonshot)**: reports account balance (no per-cycle spend API exists).
- **Antigravity (`agy`)**: reads `~/.sage/antigravity.json`, passively updated
  by Antigravity CLI's documented `statusLine` hook (`sage hook install antigravity`).
- **Billing cycle**: anchored to a user-chosen monthly reset day via
  `sage cycle --set-reset-day N` (default `1`); no provider exposes your real
  billing cycle over API.
