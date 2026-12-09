# Trade journal -- the bot's self-analysis layer.
#
# Every entry writes an OPEN record (setup, regime, confidence, dollar risk);
# every exit completes it (R-multiple, hold days, outcome) and moves it to
# CLOSED. The closed journal is the ground truth for the weekly self-review
# and for regime-aware expectancy stats: the regime recorded at ENTRY is
# recovered here at exit time, which the order flow alone cannot provide.
#
# File: alpaca_journal.json  { open: [...], closed: [...] }
# Persisted to the repo by the workflow like state/memory.

$JournalPath = Join-Path $PSScriptRoot "alpaca_journal.json"

function Load-Journal {
    $j = $null
    if (Test-Path $JournalPath) {
        try { $j = Get-Content $JournalPath -Raw | ConvertFrom-Json } catch {}
    }
    if ($null -eq $j) {
        $j = [pscustomobject]@{ open = @(); closed = @() }
    }
    foreach ($prop in @("open","closed")) {
        if (-not (Get-Member -InputObject $j -Name $prop -ErrorAction SilentlyContinue)) {
            $j | Add-Member -NotePropertyName $prop -NotePropertyValue @() -Force
        }
        if ($null -eq $j.$prop) { $j.$prop = @() }
    }
    return $j
}

function Save-Journal($j) {
    $j | ConvertTo-Json -Depth 10 | Set-Content $JournalPath
}

# Journal timestamps come back from ConvertFrom-Json as EITHER a string or a
# [datetime], depending on the host: PowerShell 7 (the GitHub runner) coerces
# ISO-8601 strings to DateTime, Windows PowerShell 5.1 (local) leaves them as
# strings. Code that assumed one shape threw "[System.DateTime] does not contain
# a method named 'Substring'" in CI while passing locally. Normalise once here
# and let every caller work in UTC DateTime.
function _Journal-AsUtc($value) {
    if ($value -is [datetime]) { return ([datetime]$value).ToUniversalTime() }
    return ([datetime]::Parse([string]$value, [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::RoundtripKind)).ToUniversalTime()
}

function _Journal-WeekdayCount([datetime]$from, [datetime]$to) {
    $count = 0; $d = $from.Date.AddDays(1)
    while ($d -le $to.Date) {
        if ($d.DayOfWeek -ne "Saturday" -and $d.DayOfWeek -ne "Sunday") { $count++ }
        $d = $d.AddDays(1)
    }
    return $count
}

# Called at ENTRY (order submission). Replaces any stale open record for the
# same symbol AND strategy (an orphaned record means the prior entry never
# filled or its exit escaped the sync window). Symbol-only dedupe would
# clobber the original record when a PYRA add opens on the same symbol.
function Add-JournalEntry {
    param(
        [string]$symbol, [string]$strategy, [string]$side,
        [double]$entry, [double]$stop, [int]$qty,
        [double]$riskUsd, [int]$confidence = 0,
        [string]$regime = "", [string]$reason = ""
    )
    $j = Load-Journal
    $j.open = @($j.open | Where-Object { -not ($_.symbol -eq $symbol -and $_.strategy -eq $strategy) })
    $j.open += [pscustomobject]@{
        opened_at  = (Get-Date).ToUniversalTime().ToString("o")
        symbol     = $symbol
        strategy   = $strategy
        side       = $side
        entry      = [Math]::Round($entry, 2)
        stop       = [Math]::Round($stop, 2)
        qty        = $qty
        risk_usd   = [Math]::Round($riskUsd, 2)
        confidence = $confidence
        regime     = $regime
        reason     = $reason
    }
    Save-Journal $j
    Write-Host ("  [JOURNAL] {0,-6} opened: {1} {2} conf={3} regime={4} risk=`${5}" -f `
        $symbol, $strategy, $side, $confidence, $regime, [Math]::Round($riskUsd,0)) -ForegroundColor DarkCyan
}

# Called at EXIT (Sync-ClosedTrades). Completes the open record, computes the
# R-multiple and outcome, moves it to closed. Returns the completed record
# (so the caller can recover the entry regime) or $null if no open record.
# When a symbol has two open records (original + PYRA add), the exit qty
# disambiguates which tranche closed.
#
# -openedAt picks one exact open record (multi-tranche exits are split by the
# caller, one call per tranche). -closeQty below the record's qty closes only
# that many shares: the closed row carries the closed qty and a pro-rated
# risk_usd, the open row keeps the remainder.
#
# -closedAt (optional): the real exit time (e.g. an Alpaca fill time recovered later by
# Reconcile-Journal). Default = now, exactly as before. -extra (optional): extra fields
# stamped on the closed row (e.g. correction_note / exit_source).
function Complete-JournalEntry {
    param([string]$symbol, [double]$exitPrice, [double]$pnl, [int]$qty = 0, $openedAt = $null, [int]$closeQty = 0,
          $closedAt = $null, [hashtable]$extra = $null)
    $j = Load-Journal
    $cands = @($j.open | Where-Object { $_.symbol -eq $symbol })
    if ($null -ne $openedAt -and "$openedAt" -ne "") {
        $t = _Journal-AsUtc $openedAt
        $cands = @($cands | Where-Object { (_Journal-AsUtc $_.opened_at) -eq $t })
    } elseif ($qty -gt 0) {
        $qtyMatch = @($cands | Where-Object { [int]$_.qty -eq $qty })
        if ($qtyMatch.Count -gt 0) { $cands = $qtyMatch }
    }
    $rec = $cands | Sort-Object { _Journal-AsUtc $_.opened_at } -Descending | Select-Object -First 1
    if ($null -eq $rec) { return $null }
    if ($closeQty -gt 0 -and $closeQty -lt [int]$rec.qty) {
        # Partial close: split the row. The closed part gets its share of the risk.
        $part = $rec | Select-Object *
        $frac = $closeQty / [double]$rec.qty
        $part.qty      = $closeQty
        $part.risk_usd = [Math]::Round([double]$rec.risk_usd * $frac, 2)
        $rec.risk_usd  = [Math]::Round([double]$rec.risk_usd - $part.risk_usd, 2)
        $rec.qty       = [int]$rec.qty - $closeQty
        $rec = $part
    } else {
        $j.open = @($j.open | Where-Object { $_ -ne $rec })
    }

    $rMult = if ($rec.risk_usd -gt 0) { [Math]::Round($pnl / $rec.risk_usd, 2) } else { 0.0 }
    $outcome = if ([Math]::Abs($rMult) -lt 0.15) { "SCRATCH" } elseif ($pnl -gt 0) { "WIN" } else { "LOSS" }
    $closeUtc = $null
    if ($null -ne $closedAt -and "$closedAt" -ne "") { try { $closeUtc = _Journal-AsUtc $closedAt } catch { $closeUtc = $null } }
    $holdDays = 0
    try { $holdDays = _Journal-WeekdayCount (_Journal-AsUtc $rec.opened_at) $(if ($null -ne $closeUtc) { $closeUtc } else { [datetime]::UtcNow }) } catch {}

    $closedStr = if ($null -ne $closeUtc) { $closeUtc.ToString("yyyy-MM-ddTHH:mm:ssZ") } else { (Get-Date).ToUniversalTime().ToString("o") }
    $rec | Add-Member -NotePropertyName closed_at  -NotePropertyValue $closedStr -Force
    $rec | Add-Member -NotePropertyName exit       -NotePropertyValue ([Math]::Round($exitPrice, 2)) -Force
    $rec | Add-Member -NotePropertyName pnl        -NotePropertyValue ([Math]::Round($pnl, 2)) -Force
    $rec | Add-Member -NotePropertyName r_multiple -NotePropertyValue $rMult -Force
    $rec | Add-Member -NotePropertyName hold_days  -NotePropertyValue $holdDays -Force
    $rec | Add-Member -NotePropertyName outcome    -NotePropertyValue $outcome -Force
    if ($null -ne $extra) { foreach ($k in $extra.Keys) { $rec | Add-Member -NotePropertyName $k -NotePropertyValue $extra[$k] -Force } }

    $j.closed += $rec
    Save-Journal $j
    Write-Host ("  [JOURNAL] {0,-6} closed: {1} {2}  {3:+0.00;-0.00}R  `${4:F2}  held {5}d" -f `
        $symbol, $rec.strategy, $outcome, $rMult, $pnl, $holdDays) -ForegroundColor DarkCyan
    return $rec
}

# Called when an entry order is canceled/expired with ZERO fill (Cancel-StaleEntries).
# Moves the matching open row (same symbol, opened within $windowMin minutes of the
# order's created_at) to journal.unfilled with outcome UNFILLED, so it is neither
# left "open" nor later mislabeled "orphaned". No P&L, no R, never counted in stats.
# Only touches rows matched at cancel time; existing journal rows are not migrated.
function Set-JournalUnfilled([string]$symbol, $orderCreatedAt, [string]$reason = "entry canceled unfilled", [int]$windowMin = 15) {
    $j = Load-Journal
    $t = $null; try { $t = _Journal-AsUtc $orderCreatedAt } catch {}
    $cands = @($j.open | Where-Object { $_.symbol -eq $symbol })
    if ($null -ne $t) { $cands = @($cands | Where-Object { [Math]::Abs(((_Journal-AsUtc $_.opened_at) - $t).TotalMinutes) -le $windowMin }) }
    $rec = $cands | Sort-Object { _Journal-AsUtc $_.opened_at } -Descending | Select-Object -First 1
    if ($null -eq $rec) { return $null }
    $j.open = @($j.open | Where-Object { $_ -ne $rec })
    $rec | Add-Member -NotePropertyName unfilled_at   -NotePropertyValue ((Get-Date).ToUniversalTime().ToString("o")) -Force
    $rec | Add-Member -NotePropertyName unfilled_reason -NotePropertyValue $reason -Force
    $rec | Add-Member -NotePropertyName outcome       -NotePropertyValue "UNFILLED" -Force
    if ($null -eq $j.PSObject.Properties['unfilled']) { $j | Add-Member -NotePropertyName unfilled -NotePropertyValue @() -Force }
    $j.unfilled = @($j.unfilled) + $rec
    Save-Journal $j
    Write-Host ("  [JOURNAL] {0,-6} unfilled: {1} entry never filled -- {2}" -f $symbol, $rec.strategy, $reason) -ForegroundColor DarkCyan
    return $rec
}

# An entry that filled in part and was then canceled/expired (NVDA 67 of 71,
# 2026-11-06) leaves a journal row at the PLANNED qty. Corrects the matching open
# row (same symbol, opened within $windowMin minutes of the order) to the qty that
# actually filled, scales risk_usd by the same fraction, and keeps the planned
# values. The row stays OPEN (the position is held), never orphaned. Idempotent.
function Set-JournalPartialFill([string]$symbol, [double]$filledQty, $orderCreatedAt, [int]$windowMin = 15) {
    if ($filledQty -le 0) { return $null }
    $j = Load-Journal
    $t = $null; try { $t = _Journal-AsUtc $orderCreatedAt } catch {}
    $cands = @($j.open | Where-Object { $_.symbol -eq $symbol })
    if ($null -ne $t) { $cands = @($cands | Where-Object { [Math]::Abs(((_Journal-AsUtc $_.opened_at) - $t).TotalMinutes) -le $windowMin }) }
    $rec = $cands | Sort-Object { _Journal-AsUtc $_.opened_at } -Descending | Select-Object -First 1
    if ($null -eq $rec) { return $null }
    $planned = [double]$rec.qty
    if ($planned -le 0 -or $filledQty -ge $planned) { return $null }
    $plannedRisk = [double]$rec.risk_usd
    $rec | Add-Member -NotePropertyName planned_qty      -NotePropertyValue ([int]$planned) -Force
    $rec | Add-Member -NotePropertyName planned_risk_usd -NotePropertyValue $plannedRisk -Force
    $rec | Add-Member -NotePropertyName partial_fill     -NotePropertyValue $true -Force
    $rec.qty      = [int]$filledQty
    $rec.risk_usd = [Math]::Round($plannedRisk * $filledQty / $planned, 2)
    Save-Journal $j
    Write-Host ("  [JOURNAL] {0,-6} {1} partial fill: qty {2} -> {3} (entry order ended with a partial fill)" -f $symbol, $rec.strategy, [int]$planned, [int]$filledQty) -ForegroundColor DarkCyan
    return $rec
}

# Records on the newest open row of a symbol that its entry filled away from
# plan and the stop was moved to keep the planned distance from the fill.
# entry / risk_usd stay as planned (the distance, hence the risk, is unchanged).
function Set-JournalFillFix([string]$symbol, [double]$fill, [double]$newStop) {
    $j = Load-Journal
    $rec = @($j.open | Where-Object { $_.symbol -eq $symbol -and $_.strategy -ne "PYRA" }) |
           Sort-Object { _Journal-AsUtc $_.opened_at } -Descending | Select-Object -First 1
    if ($null -eq $rec) { return }
    $rec | Add-Member -NotePropertyName fill_price -NotePropertyValue ([Math]::Round($fill, 2)) -Force
    $rec | Add-Member -NotePropertyName stop_from_fill -NotePropertyValue ([Math]::Round($newStop, 2)) -Force
    Save-Journal $j
}

# Splits ONE closing fill across the open journal tranches of a symbol, oldest
# first (FIFO). A single market sell can flatten a base trade and its PYRA add
# together (SNOW 14+7, MSFT 14+7 in Aug 2026); crediting the whole fill to the
# newest tranche priced every share off the add's entry and orphaned the base.
# Each tranche is priced off its OWN entry fill, found among $entryOrders by
# "<strategy>_<symbol>" client_order_id submitted within 10 min of opened_at
# (falls back to the journal entry). Pure: no I/O.
# Returns @( @{ OpenedAt; Strategy; Qty; Entry; Pnl; Partial } ), or @() when
# there is no matching open tranche (caller keeps its old single-entry path).
function Get-ExitAllocation($openRecords, $entryOrders, [string]$symbol, [string]$entrySide, [int]$exitQty, [double]$exitPrice) {
    $recs = @($openRecords | Where-Object { $_ -and $_.symbol -eq $symbol -and $_.side -eq $entrySide } |
              Sort-Object { _Journal-AsUtc $_.opened_at })
    if ($recs.Count -eq 0 -or $exitQty -le 0) { return @() }
    $dir = if ($entrySide -eq "buy") { 1.0 } else { -1.0 }
    $left = $exitQty; $out = @()
    foreach ($r in $recs) {
        if ($left -le 0) { break }
        $take = [Math]::Min($left, [int]$r.qty)
        if ($take -le 0) { continue }
        $t0 = _Journal-AsUtc $r.opened_at
        $ord = @($entryOrders | Where-Object {
            $_ -and $_.status -eq "filled" -and $_.filled_avg_price -and $_.submitted_at -and
            ([string]$_.client_order_id).StartsWith(("{0}_{1}_" -f $r.strategy, $symbol)) -and
            [Math]::Abs(((_Journal-AsUtc $_.submitted_at) - $t0).TotalMinutes) -le 10 }) | Select-Object -First 1
        $entry = if ($ord) { [double]$ord.filled_avg_price } else { [double]$r.entry }
        $out += [pscustomobject]@{ OpenedAt = $r.opened_at; Strategy = [string]$r.strategy; Qty = $take; Entry = $entry
                                   Pnl = [Math]::Round($dir * ($exitPrice - $entry) * $take, 2); Partial = ($take -lt [int]$r.qty) }
        $left -= $take
    }
    return $out
}

# ── Exit-fill recovery (2026-12-09) ──────────────────────────────────────────
# Root cause: a protective OCO / bracket leg that fills BETWEEN cycles never reaches
# Sync-ClosedTrades. Pass 1 only reads legs under a filled bracket ENTRY; pass 2 only
# reads top-level orders with status "filled" -- but a filled stop leg of a re-planted
# OCO (PROTECT_AGGR_*) sits under a CANCELED parent. The row then looked like "position
# not held" and Reconcile-Journal orphaned it (MSFT 2026-12-08, MS 2026-12-09), dropping
# the trade out of the closed stats that the avg-R sizing reads.
#
# Resolve-JournalExitFills: PURE. Given Alpaca orders (nested=true, any status) for the
# row's symbol, find the exit fill(s) for that row:
#   - closing side only (buy for a short row, sell for a long row), filled_qty > 0,
#     filled at/after the row's opened_at, order id not in $excludeIds (already booked);
#   - bracket / OCO legs are flattened, so a filled stop or TP leg counts;
#   - fills are taken oldest-first until they cover the row's qty, qty-weighted average
#     price (several partial fills / several orders are fine);
#   - if the fills do NOT cover the row qty exactly, nothing is booked (NotFound).
# Entry price comes from the matching filled entry order (what Sync-ClosedTrades uses),
# falling back to the journal entry. Returns @{ Status = Found | NotFound; ... }.
function Resolve-JournalExitFills($orders, $row, $excludeIds = @()) {
    $entrySide = [string]$row.side
    $exitSide  = if ($entrySide -eq "buy") { "sell" } else { "buy" }
    $opened    = _Journal-AsUtc $row.opened_at
    $rowQty    = [int]$row.qty
    $excl      = @($excludeIds | Where-Object { $_ })

    $flat = @()
    foreach ($o in @($orders)) {
        if ($null -eq $o) { continue }
        $flat += $o
        foreach ($l in @($o.legs)) { if ($null -ne $l) { $flat += $l } }
    }
    $flat = @($flat | Where-Object { -not $_.symbol -or $_.symbol -eq $row.symbol })

    # Matching entry order (closest submission to the row's opened_at, within 10 min).
    $entryOrd = $null; $best = [double]::MaxValue
    foreach ($o in $flat) {
        if ($o.side -ne $entrySide -or -not $o.filled_avg_price -or [double]$o.filled_qty -le 0) { continue }
        $ts = if ($o.submitted_at) { $o.submitted_at } else { $o.created_at }
        if (-not $ts) { continue }
        $d = [Math]::Abs(((_Journal-AsUtc $ts) - $opened).TotalMinutes)
        if ($d -le 10 -and $d -lt $best) { $best = $d; $entryOrd = $o }
    }

    $seen = @{}; $cands = @()
    foreach ($o in $flat) {
        if ($o.side -ne $exitSide) { continue }
        if (-not $o.filled_avg_price -or -not $o.filled_at) { continue }
        if ([double]$o.filled_qty -le 0) { continue }
        if ((_Journal-AsUtc $o.filled_at) -lt $opened) { continue }
        if ($o.id -and ($excl -contains $o.id)) { continue }
        if ($o.id) { if ($seen.ContainsKey($o.id)) { continue }; $seen[$o.id] = $true }
        $cands += $o
    }
    if ($cands.Count -eq 0) {
        return [pscustomobject]@{ Status = "NotFound"; Reason = "no filled $exitSide order since opened_at" }
    }
    $cands = @($cands | Sort-Object { _Journal-AsUtc $_.filled_at })

    $sumQty = 0.0; $sumVal = 0.0; $used = @(); $lastAt = $null
    foreach ($c in $cands) {
        if ($sumQty -ge $rowQty) { break }
        $take = [Math]::Min([double]$c.filled_qty, $rowQty - $sumQty)
        $sumQty += $take; $sumVal += $take * [double]$c.filled_avg_price
        $used += $c; $lastAt = $c.filled_at
    }
    if ($sumQty -lt $rowQty) {
        return [pscustomobject]@{ Status = "NotFound"; Reason = ("exit fills cover {0} of {1} shares" -f $sumQty, $rowQty) }
    }
    $labels = @($used | ForEach-Object {
        switch ([string]$_.type) {
            { $_ -in @("stop","stop_limit","trailing_stop") } { "stop leg"; break }
            "limit"  { "TP leg"; break }
            "market" { "market close"; break }
            default  { "exit order" }
        } } | Select-Object -Unique)
    $label = if ($labels.Count -eq 1) { $labels[0] } else { "multiple fills: " + ($labels -join " + ") }
    $tag = ""
    if ($entryOrd -and $entryOrd.client_order_id) { $tag = ([string]$entryOrd.client_order_id -split "_")[0] }
    return [pscustomobject]@{
        Status = "Found"; Qty = $rowQty; ExitPrice = [Math]::Round($sumVal / $sumQty, 4); FilledAt = $lastAt
        Leg = $label; OrderIds = @($used | ForEach-Object { $_.id } | Where-Object { $_ })
        EntryPrice = $(if ($entryOrd) { [double]$entryOrd.filled_avg_price } else { [double]$row.entry })
        EntryFromFill = [bool]$entryOrd; EntryTag = $tag
    }
}

# Looks the row's exit up in Alpaca and returns Resolve-JournalExitFills' result, or
# @{ Status = "Error" } when the API call failed (caller must keep the row OPEN).
function Get-JournalExitFromAlpaca($cfg, $row, $excludeIds = @()) {
    try {
        $after = (_Journal-AsUtc $row.opened_at).AddMinutes(-10).ToString("yyyy-MM-ddTHH:mm:ssZ")
        $path  = "/v2/orders?status=closed&symbols={0}&after={1}&direction=asc&limit=500&nested=true" -f [uri]::EscapeDataString([string]$row.symbol), $after
        $raw   = Invoke-AlpacaApi $cfg "GET" $path
        if (Test-AlpacaLastCallFailed) { return [pscustomobject]@{ Status = "Error"; Reason = "orders API call failed" } }
        return (Resolve-JournalExitFills @($raw | Where-Object { $_ }) $row $excludeIds)
    } catch {
        return [pscustomobject]@{ Status = "Error"; Reason = $_.Exception.Message }
    }
}

# Drops journal 'open' rows for symbols the account no longer holds.
#
# Complete-JournalEntry only fires from Sync-ClosedTrades, which works a 30-day
# lookback and skips exits already in recorded_exits. An exit that closed before
# the journal existed -- or outside that window -- leaves its 'open' row behind
# forever (SNOW, MSFT and MRNA sat there for six weeks). Those rows make the
# book look bigger than it is and skew any open-risk reading.
#
# Conservative by symbol, not by row: a symbol is only orphaned when the account
# holds NONE of it. That keeps a partially-closed campaign (PFE original still
# held after its PYRA tranche exited) intact. Orphans go to their own bucket
# rather than 'closed' -- their exit price and P&L are unrecoverable, and
# inventing them would poison expectancy stats.
#
# EXIT-FILL RECOVERY (optional $FillLookup scriptblock, row -> @{Status=Found|NotFound|Error}):
# before orphaning, look for the row's real exit fill(s) in Alpaca.
#   Found    -> book the row as CLOSED via Complete-JournalEntry (real exit price/time, pnl,
#               R from the ORIGINAL journal stop, same WIN/LOSS/SCRATCH rule), log
#               "[JOURNAL] SYM booked exit from Alpaca fill P (leg)", and queue the booking in
#               $script:ReconcileBooked so the caller can feed ticker memory / counters.
#   NotFound -> orphan exactly as before.
#   Error    -> API failure: the row stays OPEN and is retried next cycle (never orphan or
#               close on an error).
# Only a symbol with exactly ONE open row is looked up (a base + PYRA pair would need a FIFO
# split); those rows fall back to the old orphan behavior. No $FillLookup => unchanged.
#
# GRACE PERIOD is load-bearing. Add-JournalEntry runs when the entry ORDER is
# submitted, but a swing entry is a GTC bracket that may not fill for hours or
# days -- so a brand-new row legitimately has no position behind it yet. Without
# the grace window this function orphaned AMD minutes after it was journaled,
# while the trade was live and filling (2026-09-09). Only rows that have had at
# least $graceDays weekdays to fill are eligible; an entry that never fills is
# cleaned up by Cancel-StaleEntries regardless. Nothing here is urgent -- these
# rows sat around for six weeks before anyone minded.
#
# $heldSymbols = $null means "positions unknown" (API failure): orphan NOTHING.
# Pass @() only for a confirmed-flat book.
# Returns the number of rows ORPHANED; booked rows are in $script:ReconcileBooked.
function Reconcile-Journal($heldSymbols, [int]$graceDays = 2, $FillLookup = $null) {
    $script:ReconcileBooked = @()
    if ($null -eq $heldSymbols) {
        Write-Host "  [JOURNAL] held positions unknown -- skipping orphan reconcile" -ForegroundColor DarkYellow
        return 0
    }
    $heldSymbols = [string[]]@($heldSymbols)
    $j = Load-Journal
    if (-not $j.open -or @($j.open).Count -eq 0) { return 0 }

    $held    = @($heldSymbols)
    $orphans = @($j.open | Where-Object {
        if ($held -contains $_.symbol) { return $false }
        $age = 99
        try { $age = _Journal-WeekdayCount (_Journal-AsUtc $_.opened_at) ([datetime]::UtcNow) } catch {}
        $age -ge $graceDays
    })
    if ($orphans.Count -eq 0) { return 0 }

    if ($null -ne $FillLookup) {
        $keyOf = { param($r) "{0}|{1}" -f $r.symbol, (_Journal-AsUtc $r.opened_at).Ticks }
        $drop = @{}   # rows that are booked or kept open: not orphaned
        foreach ($o in $orphans) {
            if (@($j.open | Where-Object { $_.symbol -eq $o.symbol }).Count -ne 1) { continue }
            $res = $null
            try { $res = & $FillLookup $o } catch { $res = [pscustomobject]@{ Status = "Error"; Reason = $_.Exception.Message } }
            if ($null -eq $res -or $res.Status -eq "Error") {
                Write-Host ("  [JOURNAL] {0,-6} exit lookup failed ({1}) -- row kept OPEN, retry next cycle" -f `
                    $o.symbol, $(if ($res) { $res.Reason } else { "no result" })) -ForegroundColor DarkYellow
                $drop[(& $keyOf $o)] = $true; continue
            }
            if ($res.Status -ne "Found") {
                Write-Host ("  [JOURNAL] {0,-6} no matching Alpaca exit fill ({1}) -- orphaning" -f $o.symbol, $res.Reason) -ForegroundColor DarkYellow
                continue
            }
            $dir = if ([string]$o.side -eq "buy") { 1.0 } else { -1.0 }
            $pnl = [Math]::Round($dir * ([double]$res.ExitPrice - [double]$res.EntryPrice) * [int]$o.qty, 2)
            $note = "booked from Alpaca fill {0:F2} ({1}) by Reconcile-Journal; exit order(s) {2}; entry {3:F4}{4}. Stop kept at original {5} for R." -f `
                [double]$res.ExitPrice, $res.Leg, (@($res.OrderIds) -join ","), [double]$res.EntryPrice, $(if ($res.EntryFromFill) { " (entry fill)" } else { " (journal entry; no entry fill found)" }), $o.stop
            $rec = Complete-JournalEntry -symbol $o.symbol -exitPrice ([double]$res.ExitPrice) -pnl $pnl -qty ([int]$o.qty) `
                       -openedAt $o.opened_at -closedAt $res.FilledAt `
                       -extra @{ exit_source = "alpaca_fill"; exit_leg = [string]$res.Leg; exit_order_ids = @($res.OrderIds); correction_note = $note }
            if ($null -eq $rec) { continue }
            $drop[(& $keyOf $o)] = $true
            Write-Host ("  [JOURNAL] {0} booked exit from Alpaca fill {1:F2} ({2})" -f $o.symbol, [double]$res.ExitPrice, $res.Leg) -ForegroundColor DarkCyan
            $script:ReconcileBooked += [pscustomobject]@{ Row = $rec; Fill = $res; Pnl = $pnl }
        }
        if ($drop.Count -gt 0) {
            $orphans = @($orphans | Where-Object { -not $drop.ContainsKey((& $keyOf $_)) })
            $j = Load-Journal      # Complete-JournalEntry saved; never write back a stale copy
            $orphans = @($j.open | Where-Object { $o2 = $_; @($orphans | Where-Object { (& $keyOf $_) -eq (& $keyOf $o2) }).Count -gt 0 })
        }
        if ($orphans.Count -eq 0) { return 0 }
    }

    if ($null -eq $j.PSObject.Properties['orphaned']) {
        $j | Add-Member -NotePropertyName orphaned -NotePropertyValue @() -Force
    }
    foreach ($o in $orphans) {
        $o | Add-Member -NotePropertyName orphaned_at -NotePropertyValue ((Get-Date).ToUniversalTime().ToString("o")) -Force
        $o | Add-Member -NotePropertyName orphan_reason -NotePropertyValue "position not held; exit never journaled" -Force
        Write-Host ("  [JOURNAL] {0,-6} {1} orphaned -- opened {2}, no longer held" -f `
            $o.symbol, $o.strategy, (_Journal-AsUtc $o.opened_at).ToString("yyyy-MM-dd")) -ForegroundColor DarkYellow
    }
    # Rebuild 'open' by exclusion, so rows still inside the grace window stay put.
    $orphanIds = @($orphans)
    $j.orphaned = @($j.orphaned) + $orphans
    $j.open     = @($j.open | Where-Object { $orphanIds -notcontains $_ })
    Save-Journal $j
    return $orphans.Count
}

# Weekly self-review: aggregates the last N days of closed journal entries.
# Returns a stats object; Write-WeeklyReview renders it to alpaca_review.md.
function Get-JournalStats([int]$daysBack = 7) {
    $j = Load-Journal
    $cutoff = [datetime]::UtcNow.AddDays(-$daysBack)
    $rows = @($j.closed | Where-Object {
        $_.closed_at -and ((_Journal-AsUtc $_.closed_at) -ge $cutoff)
    })
    if ($rows.Count -eq 0) { return $null }

    $wins   = @($rows | Where-Object { $_.pnl -gt 0 })
    $losses = @($rows | Where-Object { $_.pnl -le 0 })
    $grossW = ($wins   | Measure-Object -Property pnl -Sum).Sum;  if ($null -eq $grossW) { $grossW = 0 }
    $grossL = [Math]::Abs((($losses | Measure-Object -Property pnl -Sum).Sum)); if ($null -eq $grossL) { $grossL = 0 }

    $byStrategy = $rows | Group-Object strategy | ForEach-Object {
        $p = ($_.Group | Measure-Object -Property pnl -Sum).Sum
        [pscustomobject]@{ Key = $_.Name; Trades = $_.Count
            Wins = @($_.Group | Where-Object { $_.pnl -gt 0 }).Count
            PnL = [Math]::Round($p, 2) }
    }
    $byRegime = $rows | Where-Object { $_.regime } | Group-Object regime | ForEach-Object {
        $p = ($_.Group | Measure-Object -Property pnl -Sum).Sum
        [pscustomobject]@{ Key = $_.Name; Trades = $_.Count
            Wins = @($_.Group | Where-Object { $_.pnl -gt 0 }).Count
            PnL = [Math]::Round($p, 2) }
    }

    return [pscustomobject]@{
        Trades       = $rows.Count
        Wins         = $wins.Count
        Losses       = $losses.Count
        WinRate      = [Math]::Round($wins.Count / $rows.Count, 3)
        TotalPnL     = [Math]::Round((($rows | Measure-Object -Property pnl -Sum).Sum), 2)
        AvgR         = [Math]::Round((($rows | Measure-Object -Property r_multiple -Average).Average), 2)
        ProfitFactor = if ($grossL -gt 0) { [Math]::Round($grossW / $grossL, 2) } elseif ($grossW -gt 0) { 99.0 } else { 0.0 }
        Expectancy   = [Math]::Round((($rows | Measure-Object -Property pnl -Average).Average), 2)
        AvgHoldDays  = [Math]::Round((($rows | Measure-Object -Property hold_days -Average).Average), 1)
        Best         = ($rows | Sort-Object pnl -Descending | Select-Object -First 1)
        Worst        = ($rows | Sort-Object pnl | Select-Object -First 1)
        ByStrategy   = $byStrategy
        ByRegime     = $byRegime
    }
}

# Renders the weekly review to console + appends a section to alpaca_review.md.
function Write-WeeklyReview {
    param([string]$weekLabel)
    $stats = Get-JournalStats 7
    $reviewPath = Join-Path $PSScriptRoot "alpaca_review.md"
    if (-not (Test-Path $reviewPath)) {
        "# Swing Bot -- Weekly Self-Review Log`n" | Set-Content $reviewPath
    }
    if ($null -eq $stats) {
        Write-Host "  [REVIEW] $weekLabel -- no closed trades in the last 7 days." -ForegroundColor DarkCyan
        Add-Content $reviewPath "`n## $weekLabel`nNo closed trades this week.`n"
        return
    }
    Write-Host ("  [REVIEW] {0}: {1} trades  W/L {2}/{3} ({4:P0})  PnL `${5}  PF {6}  avgR {7}  expectancy `${8}/trade" -f `
        $weekLabel, $stats.Trades, $stats.Wins, $stats.Losses, $stats.WinRate, $stats.TotalPnL, `
        $stats.ProfitFactor, $stats.AvgR, $stats.Expectancy) -ForegroundColor Cyan

    $md = @()
    $md += ""
    $md += "## $weekLabel"
    $md += ""
    $md += "| Metric | Value |"
    $md += "|---|---|"
    $md += "| Trades | $($stats.Trades) ($($stats.Wins)W / $($stats.Losses)L, $([Math]::Round($stats.WinRate*100))%) |"
    $md += "| Net P&L | `$$($stats.TotalPnL) |"
    $md += "| Profit factor | $($stats.ProfitFactor) |"
    $md += "| Expectancy / trade | `$$($stats.Expectancy) |"
    $md += "| Avg R | $($stats.AvgR) |"
    $md += "| Avg hold | $($stats.AvgHoldDays) days |"
    $md += "| Best | $($stats.Best.symbol) $($stats.Best.strategy) `$$($stats.Best.pnl) ($($stats.Best.r_multiple)R) |"
    $md += "| Worst | $($stats.Worst.symbol) $($stats.Worst.strategy) `$$($stats.Worst.pnl) ($($stats.Worst.r_multiple)R) |"
    $md += ""
    $md += "**By strategy:** " + (($stats.ByStrategy | ForEach-Object { "$($_.Key) $($_.Wins)/$($_.Trades) `$$($_.PnL)" }) -join " | ")
    if ($stats.ByRegime) {
        $md += ""
        $md += "**By regime:** " + (($stats.ByRegime | ForEach-Object { "$($_.Key) $($_.Wins)/$($_.Trades) `$$($_.PnL)" }) -join " | ")
    }
    $md += ""
    Add-Content $reviewPath ($md -join "`n")
}
