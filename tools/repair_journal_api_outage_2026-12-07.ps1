# tools/repair_journal_api_outage_2026-12-07.ps1 -- ONE-TIME journal repair. NOT run by the bot.
#
# 2026-12-07 Alpaca SSL errors made Run-Scan see zero positions / non-owned
# symbols, so Reconcile-Journal moved HELD positions to 'orphaned'
# ("position not held; exit never journaled"): OXY at 17:38Z, then GLD, SOXX,
# GOOGL, UNH, RKT, ABBV, BAC, MSFT at 18:03Z. RKT was then market-sold by the
# protective pass (530 @ 15.09, 2026-12-07T18:18:03Z) and that exit was never
# booked to 'closed'.
#
# This tool:
#   1. Moves orphaned rows back to 'open' when the symbol is STILL HELD at
#      Alpaca, the row was orphaned on 2026-12-07 with the reconcile reason,
#      and no matching open row exists. orphaned_at/orphan_reason are removed.
#   2. Books RKT's exit into 'closed' (same shape Complete-JournalEntry writes),
#      using the Alpaca FILL activity when credentials are available, else the
#      known fill (530 @ 15.09, 2026-12-07T18:18:03Z).
#
#   pwsh ./tools/repair_journal_api_outage_2026-12-07.ps1            # preview only (default)
#   pwsh ./tools/repair_journal_api_outage_2026-12-07.ps1 -Apply     # write alpaca_journal.json
#   -JournalFile <path> runs against a copy. -NoAlpaca -HeldSymbols GLD,OXY,... skips Alpaca (GET only otherwise).
#   Idempotent: rows already restored/booked are skipped.
param([switch]$Apply, [string]$JournalFile, [switch]$NoAlpaca, [string[]]$HeldSymbols)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'alpaca_journal.ps1')
. (Join-Path $root 'alpaca_client.ps1')
if ($JournalFile) { $JournalPath = $JournalFile }

$OrphanDay    = '2026-12-07'
$OrphanReason = 'position not held; exit never journaled'
$Rkt = @{ Symbol = 'RKT'; OpenedAt = '2026-12-02T15:01:51Z'; Qty = 530; ExitPrice = 15.09; ClosedAt = '2026-12-07T18:18:03Z' }

function Get-RepairAlpacaCfg {
    if ($NoAlpaca) { return $null }
    if (-not $env:ALPACA_API_SECRET -and $env:ALPACA_SECRET_KEY) { $env:ALPACA_API_SECRET = $env:ALPACA_SECRET_KEY }
    if (-not $env:ALPACA_API_KEY -or -not $env:ALPACA_API_SECRET) { return $null }
    $c = Load-AlpacaConfig
    if (-not $c.paper_trading) { throw "alpaca_config.json is not paper -- refusing" }
    return $c
}

# Pure: which orphaned rows go back to open.
function Get-RestoreRows($j, [string[]]$held) {
    @($j.orphaned | Where-Object {
        $_ -and $held -contains $_.symbol -and [string]$_.orphan_reason -eq $OrphanReason -and
        (_Journal-AsUtc $_.orphaned_at).ToString('yyyy-MM-dd') -eq $OrphanDay
    })
}

# Pure: the closed row for RKT, same fields Complete-JournalEntry writes.
function New-RktClosedRow($row, [double]$exitPrice, [int]$qty, [string]$closedAt) {
    $sign = if ([string]$row.side -eq 'sell') { -1 } else { 1 }
    $pnl  = [Math]::Round($sign * ($exitPrice - [double]$row.entry) * $qty, 2)
    $r    = if ([double]$row.risk_usd -gt 0) { [Math]::Round($pnl / [double]$row.risk_usd, 2) } else { 0.0 }
    $out  = if ([Math]::Abs($r) -lt 0.15) { 'SCRATCH' } elseif ($pnl -gt 0) { 'WIN' } else { 'LOSS' }
    $c = $row | Select-Object * -ExcludeProperty orphaned_at, orphan_reason
    $c | Add-Member -NotePropertyName closed_at  -NotePropertyValue ((_Journal-AsUtc $closedAt).ToString('o')) -Force
    $c | Add-Member -NotePropertyName exit       -NotePropertyValue ([Math]::Round($exitPrice, 2)) -Force
    $c | Add-Member -NotePropertyName pnl        -NotePropertyValue $pnl -Force
    $c | Add-Member -NotePropertyName r_multiple -NotePropertyValue $r -Force
    $c | Add-Member -NotePropertyName hold_days  -NotePropertyValue (_Journal-WeekdayCount (_Journal-AsUtc $row.opened_at) (_Journal-AsUtc $closedAt)) -Force
    $c | Add-Member -NotePropertyName outcome    -NotePropertyValue $out -Force
    $c | Add-Member -NotePropertyName correction_note -NotePropertyValue 'booked by repair tool: protective market close during the 2026-12-07 API outage (exit was never journaled)' -Force
    return $c
}

$j = Load-Journal
if ($null -eq $j.PSObject.Properties['orphaned']) { $j | Add-Member -NotePropertyName orphaned -NotePropertyValue @() -Force }
$acfg = Get-RepairAlpacaCfg
"Mode: {0} | source: {1} | journal: {2}" -f $(if ($Apply) { 'APPLY' } else { 'PREVIEW' }), $(if ($acfg) { 'Alpaca (GET only)' } else { 'manual -HeldSymbols' }), $JournalPath

# Held symbols
if ($acfg) {
    $pos = Get-PositionsChecked $acfg
    if ($null -eq $pos) { throw "Alpaca positions unavailable -- not touching anything" }
    $held = @($pos | Where-Object { $_ -and $_.asset_class -ne 'us_option' } | ForEach-Object { [string]$_.symbol })
} else {
    if (-not $HeldSymbols) { throw "No Alpaca credentials: pass -HeldSymbols (or set ALPACA_API_KEY/ALPACA_API_SECRET)" }
    $held = @($HeldSymbols | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim().ToUpper() } | Where-Object { $_ })
}
"Held: {0}" -f ($held -join ',')

$changed = 0
foreach ($r in (Get-RestoreRows $j $held)) {
    $dup = @($j.open | Where-Object { $_.symbol -eq $r.symbol -and $_.strategy -eq $r.strategy -and (_Journal-AsUtc $_.opened_at) -eq (_Journal-AsUtc $r.opened_at) })
    if ($dup.Count -gt 0) { "SKIP  {0}: already open" -f $r.symbol; $j.orphaned = @($j.orphaned | Where-Object { $_ -ne $r }); continue }
    "OPEN  {0,-5} {1} {2} opened {3} qty {4} @ {5} stop {6}: orphaned -> open" -f $r.symbol, $r.strategy, $r.side, $r.opened_at, $r.qty, $r.entry, $r.stop
    $j.orphaned = @($j.orphaned | Where-Object { $_ -ne $r })
    $r.PSObject.Properties.Remove('orphaned_at'); $r.PSObject.Properties.Remove('orphan_reason')
    $j.open = @($j.open) + $r
    $changed++
}

# RKT exit
$rktU = _Journal-AsUtc $Rkt.OpenedAt
$isRkt = { param($x) $x -and $x.symbol -eq $Rkt.Symbol -and [Math]::Abs(((_Journal-AsUtc $x.opened_at) - $rktU).TotalSeconds) -le 60 }
if (@($j.closed | Where-Object { & $isRkt $_ }).Count -gt 0) { "SKIP  RKT: exit already in 'closed'" }
elseif ($held -contains $Rkt.Symbol) { "SKIP  RKT: still held -- not booking an exit" }
else {
    $rows = @($j.orphaned | Where-Object { & $isRkt $_ }) + @($j.open | Where-Object { & $isRkt $_ })
    if ($rows.Count -ne 1) { throw ("RKT: expected exactly 1 orphaned/open row, found {0} -- not touching anything" -f $rows.Count) }
    $px = $Rkt.ExitPrice; $qty = $Rkt.Qty; $at = $Rkt.ClosedAt; $src = 'known fill'
    if ($acfg) {
        $fills = Invoke-AlpacaApi $acfg 'GET' "/v2/account/activities/FILL?date=$OrphanDay"
        if (Test-AlpacaLastCallFailed) { throw "Alpaca fills unavailable -- rerun, or pass -NoAlpaca" }
        $f = @($fills | Where-Object { $_ -and $_.symbol -eq 'RKT' -and $_.side -eq 'sell' })
        if ($f.Count -gt 0) {
            $q = ($f | Measure-Object -Property qty -Sum).Sum
            $px = [Math]::Round((($f | ForEach-Object { [double]$_.qty * [double]$_.price } | Measure-Object -Sum).Sum) / $q, 4)
            $t = $f[-1].transaction_time   # Invoke-RestMethod may hand back a local-kind DateTime
            $at = if ($t -is [datetime]) { $t.ToUniversalTime().ToString('o') } else { [string]$t }
            $qty = [int]$q; $src = 'Alpaca FILL activity'
        }
    }
    $c = New-RktClosedRow $rows[0] $px $qty $at
    "CLOSE RKT   {0} qty {1}: entry {2} -> exit {3} on {4}  pnl {5}  {6}R  {7}  [{8}]" -f $c.strategy, $qty, $c.entry, $c.exit, $c.closed_at, $c.pnl, $c.r_multiple, $c.outcome, $src
    $j.orphaned = @($j.orphaned | Where-Object { $_ -ne $rows[0] })
    $j.open     = @($j.open | Where-Object { $_ -ne $rows[0] })
    $j.closed   = @($j.closed) + $c
    $changed++
}

"Result: {0} change(s). open={1} closed={2} orphaned={3} (after)" -f $changed, @($j.open).Count, @($j.closed).Count, @($j.orphaned).Count
if ($Apply -and $changed -gt 0) { Save-Journal $j; "WRITTEN: $JournalPath" } elseif ($changed -gt 0) { "PREVIEW ONLY -- nothing written. Rerun with -Apply." }
