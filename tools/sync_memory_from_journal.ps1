# Reconcile alpaca_ticker_memory.json from closed alpaca_journal.json rows.
# Default is dry-run: print the trades memory is missing and write nothing.
# Pass -Apply to update memory. Never writes the journal.
#
#   pwsh ./tools/sync_memory_from_journal.ps1
#   pwsh ./tools/sync_memory_from_journal.ps1 -Apply
#
# The live bot also runs Sync-TickerMemoryFromJournal every cycle, so the
# first cycle after this change lands performs the one-time rebuild.

param([switch]$Apply)

$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'alpaca_client.ps1')
. (Join-Path $root 'alpaca_news.ps1')
. (Join-Path $root 'alpaca_earnings.ps1')
. (Join-Path $root 'alpaca_cycle_screener.ps1')
. (Join-Path $root 'alpaca_journal.ps1')
. (Join-Path $root 'alpaca_screener.ps1')

$dry = -not $Apply
$r = Sync-TickerMemoryFromJournal -DryRun:$dry
Write-Host ("closed={0} bootstrap={1} marked={2} applied={3} dry_run={4}" -f `
    $r.ClosedN, $r.Bootstrap, $r.Marked, $r.AppliedN, $r.DryRun)
foreach ($a in @($r.Applied)) {
    Write-Host ("  {0} {1} setup={2} pnl={3} closed={4}" -f $a.Symbol, $a.Strategy, $a.Setup, $a.Pnl, $a.ClosedAt)
}
if ($dry) {
    Write-Host "Dry-run only. Re-run with -Apply to write alpaca_ticker_memory.json."
}
