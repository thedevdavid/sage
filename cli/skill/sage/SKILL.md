---
name: sage
description: Check LLM API usage, spend, and billing cycle for OpenAI, Anthropic (Claude), and Kimi (Moonshot) via the sage CLI. Use when the user asks about API usage, current spend, remaining balance, or billing cycle status for these providers.
---

# sage — LLM usage & billing cycle checks

`sage` is a local-only CLI that reports the current billing cycle and API
usage/spend for OpenAI, Anthropic (Claude), and Kimi (Moonshot). All data lives
in `~/.sage/`; there is no account, server, or telemetry.

## When to use

- "How much have I spent on OpenAI this month?"
- "What's my Claude API usage / current cycle?"
- "Check my Kimi balance."
- "How much of my Claude Max / Codex / Kimi Code / Cursor subscription have I used?"
- "When does my weekly limit reset?"

## How to use

Run the CLI (never read `~/.sage/config.json` yourself — it contains API keys):

```bash
sage status --json      # { cycle, api, subscriptions } — machine-readable
sage usage openai       # one API-key provider, human-readable
sage usage codex        # one subscription, human-readable
sage cycle              # cycle boundaries and days remaining
```

If `sage` is not on PATH, use `bunx @thedevdavid/sage ...` instead.

API-key providers live under `api` in the JSON; subscriptions (Claude Max,
ChatGPT/Codex, Kimi Code — auto-detected from local desktop/CLI sessions) live
under `subscriptions`, each with `plan` and `windows[]` (`label`,
`usedPercent`, `resetsAt`). Sage reads local provider sessions and refreshes
only the provider tokens that can be safely rotated through their existing
credential stores. If Claude Desktop is present, it is preferred over the
separate Claude Code credential; if a provider still shows an expired-session
error, report the provider's actionable recovery message.

## First run / missing provider

If a provider is not configured, tell the user to run interactively (key entry
is a hidden prompt):

```bash
sage add openai      # or anthropic, kimi
```

Notes to communicate honestly:

- OpenAI and Anthropic only expose spend data with an **admin key**; with a
  regular key sage reports key validity, not spend.
- Kimi reports account balance (no per-cycle spend API exists).
- The billing cycle is anchored to a user-set monthly reset day
  (`sage cycle --set-reset-day N`, default 1); no provider exposes the
  real billing cycle via API.

If the output shows `stale`/cached data, say so — it means the fetch failed and
the last known values are being shown.
