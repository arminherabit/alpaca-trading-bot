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
- If Nasdaq fails, Yahoo Finance quote pages supply next-earnings dates for the
  liquid universe (no API key). Dates beyond the existing 14-day events window
  are stored per symbol and used only by the stock-entry blackout.
- Fail-safe: a stale calendar, or an unknown date that the coverage cannot
  clear, blocks **new** entries (`EARNINGS_DATA_STALE` / `EARNINGS`). Open
  positions are managed as before.
- Every cycle prints `[EARNINGS][STALE]` while the calendar is unhealthy.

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
