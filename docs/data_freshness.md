# AGSW data-freshness fixes (2026-12-31)

Three silent failures. Earnings protection is active. The repaired top-movers
feed ships in shadow. Ticker memory reconciles from the journal.

## 1. Earnings calendar (active)

Nasdaq `api.nasdaq.com` times out from the trading box. The old fetch treated
that the same as "no earnings today", kept a cache whose last success was
2026-12-15, and treated an unknown date as safe.

What changed:

- Every Nasdaq failure is logged. A failed day is `$null`; an empty day is `@()`.
- The cache records `last_success`, `coverage_from`, `coverage_through`,
  `last_status`, and `source`.
- If Nasdaq fails, Yahoo Finance supplies next-earnings dates: first the
  structured v7 quote API (`earningsTimestampStart`, `quoteType`), then the
  quote-page HTML scrape. Dates beyond the existing 14-day events window
  are stored per symbol and used only by the stock-entry blackout.
- A loaded stock page/API with no date is **not** cached as `none`. After one
  retry the symbol is `unknown` and only that symbol is blocked from new
  entries. `none` is reserved for known ETFs/funds or Yahoo `quoteType`
  ETF/fund. A genuinely dateless small-cap such as ANT is `unknown`
  (conservative, per-symbol).
- A next date must be today or later to count as `dated`. Yahoo v7
  `earningsTimestampStart` sometimes still holds a last-report date
  (AMOD 2024-11-18, CRML 2025-03-19, …). Those rows used to cache as
  `dated` with `Days < 0`, and the blackout treated a negative day-count
  as clear. Rule now:
  - date today or future → `dated`
  - date 1..7 calendar days in the past → `just_reported` (Yahoo has not
    posted the next date yet). New entries are allowed; the print already
    happened. Logged once per ET day.
  - date more than 7 days in the past, and no next date → `unknown`,
    per-symbol new-entry block, counted in `EARNINGS_SYMBOL_UNKNOWN`.
- Fail-safe: a stale calendar, or an unknown date that the coverage cannot
  clear, blocks **new** entries (`EARNINGS_DATA_STALE` / `EARNINGS`). Open
  positions are managed as before. Global block still applies when the
  calendar is unhealthy.
- Refresh runs on the first cycle after the open if the cache is not fresh
  for today (ET), not only with the 10:00 ET screener. On an open session
  the refresh runs **before** the health check and before entry gating, so
  a stale overnight cache cannot print `[EARNINGS][STALE]` and then get
  repaired later in the same cycle.
- Nasdaq `api.nasdaq.com` is unreachable from the trading box. After the
  first failed Nasdaq day, the cache records `nasdaq_down_et_date` and
  later refreshes that ET day skip Nasdaq. One info line is printed:
  `Nasdaq unavailable, using Yahoo`. One `EARNINGS_SOURCE_DEGRADED` alert
  (severity info) is appended per ET day. Global block is unchanged: only
  when Yahoo also fails or coverage/staleness rules fail.
- Unknown symbols: each name is logged once per ET day with its reason.
  Every cycle that still has unknowns prints one compact line
  `[EARNINGS] blocked (unknown date): ANT, COPR`. `EARNINGS_SYMBOL_UNKNOWN`
  in `data/alerts.jsonl` is deduped per symbol per ET day, so a name that
  becomes unknown later the same day still writes an alert.
- Every cycle prints `[EARNINGS][STALE]` while the calendar is unhealthy.
  The same condition, and any held/watchlist/cached `unknown` symbol, is
  appended once per ET day to `data/alerts.jsonl` (`type`, `dedupe_key`,
  `global_block`).

The long-call earnings horizon is unchanged: `Get-DaysToEarnings` still reads
only the 14-day events list, and an unknown date still blocks a call.

## 2. Top movers (shadow)

The request sent `market_type` as a query parameter. Alpaca rejects that with
HTTP 400. The catch returned `$null` and logged nothing.

The request is now
`/v1beta1/screener/stocks/movers?top=20`. Every screener run logs
`status=ok|empty|failed` and `movers_count`.

`aggr.movers_mode` defaults to `shadow`: movers are fetched and the log lists
symbols they would have added, but the live candidate pool is unchanged.
Set `live` to feed the pool. Set `off` to skip the fetch.

## 3. Ticker memory

Hand-booked journal exits (NVDA 2026-11-25, MSFT 2026-12-08, MS 2026-12-09,
and the older MSFT BRKOUT split) never reached memory.

`Sync-TickerMemoryFromJournal` runs every cycle. On the first run it marks
journal rows already present in memory and applies the missing ones, keeping
pre-journal history. Later cycles apply any closed journal row whose key is
not yet recorded.

Dry-run the same reconcile by hand:

```
pwsh ./tools/sync_memory_from_journal.ps1
pwsh ./tools/sync_memory_from_journal.ps1 -Apply
```

The first live cycle after merge performs the one-time rebuild. This PR does
not commit a rewritten `alpaca_ticker_memory.json`, so it cannot race the
box state commits.
