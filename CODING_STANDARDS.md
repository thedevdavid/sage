# Coding Standards (Review Reference)

Deterministic checks (JSON syntax, `node --check`, `sqlite3 -readonly`, `objectVersion = 77`, version sync, no force-unwrapped `URLComponents(string:)!`, Swift concurrency warnings) are enforced by `scripts/check.sh` (`make check`). Review focuses on the judgement calls below.

## 1. Shared `~/.sage/cache.json` contract

- Persist only the last **successful** fetch per API provider and subscription (`ok: true`, no `error`, no `stale`).
- On transient or offline fetch failures, keep cached data visible in memory and display it with `· cached`; on auth/session failures (401/403, expired token, missing credentials), hide stale numbers and display the recovery step.
- Treat `~/.sage/config.json` and `~/.sage/cache.json` as strict cross-runtime schemas shared between Node/Bun (`cli/`) and Swift `JSONDecoder` (`sage/`).

## 2. Never invent numbers

- Preserve `null` / `nil` whenever a percentage, limit, remaining count, or spend cannot be derived or parsed.
- Render count-only rows when `usedPercent` is absent rather than substituting `0%` used / `100% left`.
- Throw on malformed non-null upstream numbers (e.g., BigQuery spend cells) instead of coalescing to `0`.

## 3. Cross-surface parity

- Keep provider capabilities, GCP auto-discovery precedence, subscription parsers, cycle math, reset-duration formatting, and CLI flags aligned across `cli/`, `sage/`, `skills/sage/SKILL.md`, `README.md`, and `site/index.html`.
- Keep all credentials local-only and read-only (with Kimi Code's lockfile-coordinated token refresh as the sole documented exception); write private JSON atomically (`0700` dir, `0600` file) through `writePrivateJson` (CLI) / `writePrivateFile` (Swift).

## 4. Test discipline

- Write tests around real parser, flag-validation, cycle-math, crypto, and disk-persistence invariants (`cli/test/`, `scripts/test-swift.swift`).
- Skip mock-echo tests that merely assert stubbed return values back to themselves.
