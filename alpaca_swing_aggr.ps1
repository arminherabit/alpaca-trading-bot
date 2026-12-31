# alpaca_swing_aggr.ps1 -- Swing Aggressive Mode (spec v1.1).
#
# Everything here is gated by cfg.aggr.enabled. With cfg.aggr.dry_run = $true
# this module is READ-ONLY against Alpaca (shadow book). With dry_run = $false
# it places live PAPER orders. Stock entries use client_order_id prefix AGSW_
# so they can be told apart from legacy BRKOUT/PULLBK/... fills; calls keep
# SWCALL. Legacy-held stocks do not consume aggr stock slots but still count
# toward portfolio heat. Every API call goes through Invoke-AggrApi (GET-only
# while dry-run is on).
#
# The Opus options sleeve (opus_options*.ps1) is not touched. Swing skips any
# underlying Opus holds or works (OPUS_CONFLICT).
#
# Dot-source dependencies: alpaca_client, alpaca_indicators, alpaca_swing_signals,
# alpaca_screener (memory, blocklists), alpaca_earnings, alpaca_risk.

$script:AggrSkipJournal = Join-Path $PSScriptRoot "data/journal_swing_skips.jsonl"
$script:AggrSetupsFirstShadowPath = Join-Path $PSScriptRoot "data/setups_first_shadow.jsonl"
$script:AggrOpusState   = Join-Path $PSScriptRoot "data/opus_options_state.json"
$script:AggrQuoteCaveat = "FREE indicative options feed: quotes/greeks may be delayed or modeled; fills in live trading may differ"

# ── Config helpers ───────────────────────────────────────────────────────────

function Get-AggrCfg($cfg) {
    if ($null -eq $cfg -or $null -eq $cfg.aggr) { return $null }
    return $cfg.aggr
}
function Test-AggrEnabled($cfg) { $a = Get-AggrCfg $cfg; return ($null -ne $a -and [bool]$a.enabled) }
function Test-AggrDryRun($cfg)  { $a = Get-AggrCfg $cfg; return ($null -eq $a -or $null -eq $a.dry_run -or [bool]$a.dry_run) }  # default SAFE

# The ONLY door to Alpaca for this module. Dry-run => GET only.
function Invoke-AggrApi($cfg, [string]$method, [string]$path, [hashtable]$body = $null) {
    if ((Test-AggrDryRun $cfg) -and $method.ToUpper() -ne "GET") {
        throw "AGGR DRY-RUN GUARD: refused $method $path (no order changes while aggr.dry_run=true)"
    }
    return Invoke-AlpacaApi $cfg $method $path $body
}

# ── Account drawdown control (spec 5) ────────────────────────────────────────

function Get-AggrDdState([double]$equity, $a, [bool]$alreadyHalted = $false) {
    $start = [double]$a.dd_start_equity
    $floor = [double]$a.dd_floor_equity
    $ddPct = if ($start -gt 0) { [Math]::Round((($start - $equity) / $start) * 100.0, 3) } else { 0.0 }
    $r = [ordered]@{ Halted = $false; DdPct = $ddPct; Mult = 1.0
                     MaxPositions = [int]$a.max_positions; CallsAllowed = $true; Tier = "NORMAL"; Unavailable = $false }
    if ($equity -le 0) {
        # Equity unavailable (API error reads as 0): block entries THIS scan
        # only. Never latch the sticky halt on a missing number (2026-12-07).
        $r.Halted = $true; $r.Mult = 0.0; $r.MaxPositions = 0; $r.CallsAllowed = $false
        $r.Tier = $(if ($alreadyHalted) { "HALT" } else { "EQUITY_UNAVAILABLE" }); $r.Unavailable = $true; $r.DdPct = 0.0
    } elseif ($alreadyHalted -or $equity -le $floor) {
        $r.Halted = $true; $r.Mult = 0.0; $r.MaxPositions = 0; $r.CallsAllowed = $false; $r.Tier = "HALT"
    } elseif ($ddPct -ge [double]$a.dd_throttle2_pct) {
        $r.Mult = [double]$a.dd_throttle2_mult; $r.MaxPositions = [int]$a.dd_throttle2_max_positions; $r.CallsAllowed = $false; $r.Tier = "THROTTLE2"
    } elseif ($ddPct -ge [double]$a.dd_throttle1_pct) {
        $r.Mult = [double]$a.dd_throttle1_mult; $r.MaxPositions = [int]$a.dd_throttle1_max_positions; $r.CallsAllowed = $false; $r.Tier = "THROTTLE1"
    }
    return [pscustomobject]$r
}

# ── Sizing (spec 6.1 / 6.2) ──────────────────────────────────────────────────

function Get-AggrStockSize {
    param([double]$equity, [double]$buyingPower, [double]$entry, [double]$stop, $a,
          [double]$edgeMult = 1.0, [double]$regimeMult = 1.0, [double]$ddMult = 1.0)
    $rps = [Math]::Abs($entry - $stop)
    if ($entry -le 0 -or $rps -le 0 -or $ddMult -le 0) { return [pscustomobject]@{ Shares = 0; RiskPct = 0; RiskUsd = 0; Notional = 0; CappedBy = "invalid" } }
    $riskPct = [Math]::Min([double]$a.max_risk_pct * $edgeMult * $regimeMult * $ddMult, [double]$a.max_risk_pct_cap)
    $shares  = [Math]::Floor($equity * $riskPct / 100.0 / $rps)
    $cappedBy = "risk"
    $bpDiv    = if ($null -ne $a.bp_cap_divisor -and [double]$a.bp_cap_divisor -gt 0) { [double]$a.bp_cap_divisor } else { [double]$a.max_positions }
    $slotVal  = if ($buyingPower -gt 0) { $buyingPower / $bpDiv * 0.80 } else { [double]::MaxValue }
    $maxVal   = [Math]::Min($slotVal, [double]$a.max_notional_pct / 100.0 * $equity)
    $maxByVal = [Math]::Floor($maxVal / $entry)
    if ($maxByVal -lt $shares) { $shares = $maxByVal; $cappedBy = "notional" }
    if ($shares -lt 0) { $shares = 0 }
    return [pscustomobject]@{
        Shares = [int]$shares; RiskPct = [Math]::Round($riskPct, 4)
        RiskUsd = [Math]::Round($shares * $rps, 2); Notional = [Math]::Round($shares * $entry, 2); CappedBy = $cappedBy
    }
}

# ── Average-R edge sizing (flag aggr.avg_r_sizing_enabled, default OFF) ─────
# Fixes the AGSW sizing lookup bug: closed AGSW trades land in ticker-memory
# strategy_stats under "AGSW", but entry sizing looked up the SETUP name
# (RALLYF/BRKDN/PULLBK/BRKOUT) via the legacy win-rate ladder Get-StrategyEdge,
# so shorts were always "cold-start" 0.75x and PULLBK/BRKOUT longs inherited the
# legacy bot's record. With the flag ON, the edge comes from AGSW's OWN closed
# journal rows (opened_at >= aggr.avg_r_since, the 2026-10-27 go-live; the
# journal is the ground truth), bucketed by setup + entry regime, scored by the
# AVERAGE R per trade (a win-rate ladder is wrong for a 3.5R target, whose
# breakeven win rate is ~22%).
#   bucket: setup|regime if n >= min_sample, else setup if n >= min_sample, else cold start
#           (aggr.avg_r_cold_start_mult, default 1.0x; range 0.25-1.25, invalid => 1.0x + warning)
#   ladder: avgR <= -0.30 -> 0.50x; < 0 -> 0.75x; < 0.30 -> 1.0x;
#           >= 0.30 and n >= 15 -> 1.25x (else 1.0x); hard cap 1.25x
# The effective-risk cap (max_risk_pct_cap) in Get-AggrStockSize still applies.
# Any read/parse error => the cold-start size (fail open, never throws). Flag OFF => the legacy
# Get-StrategyEdge path runs exactly as before. Rollback: avg_r_sizing_enabled=false.
function Test-AggrAvgRSizingOn($a) {
    return ($null -ne $a -and $null -ne $a.avg_r_sizing_enabled -and [bool]$a.avg_r_sizing_enabled)
}

# Cold-start multiplier (aggr.avg_r_cold_start_mult): the size used when NO bucket has
# n >= avg_r_min_sample (and on a journal read/parse error). Absent => 1.0 (exactly the
# behavior of the original avg-R sizing). Valid range 0.25-1.25 inclusive; anything else
# (out of range, non-numeric, NaN) => 1.0 with a one-time warning log. Never throws.
function Get-AggrAvgRColdStart($a) {
    if ($null -eq $a -or $null -eq $a.avg_r_cold_start_mult) { return 1.0 }
    $raw = $a.avg_r_cold_start_mult
    $v = $null
    try { $v = [double]$raw } catch {}
    if ($null -ne $v -and $v -ge 0.25 -and $v -le 1.25) { return $v }
    if ($script:AggrColdStartWarned -ne [string]$raw) {
        $script:AggrColdStartWarned = [string]$raw
        Write-Host ("  [AGGR][EDGE][WARN] avg_r_cold_start_mult '{0}' is invalid (must be a number 0.25-1.25) -- using 1.0x" -f $raw) -ForegroundColor Yellow
    }
    return 1.0
}

function Get-AggrAvgRCfg($a) {
    function _num($v, [double]$d) { if ($null -ne $v) { try { return [double]$v } catch {} }; return $d }
    $since = [datetime]::Parse("2026-10-27T00:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    if ($null -ne $a -and $null -ne $a.avg_r_since -and [string]$a.avg_r_since -ne "") {
        try { $since = _Journal-AsUtc $a.avg_r_since } catch {}
    }
    return [pscustomobject]@{
        MinSample   = [int](_num $(if ($null -ne $a) { $a.avg_r_min_sample } else { $null }) 8)
        ColdStart   = (Get-AggrAvgRColdStart $a)
        Since       = $since
        CutAt       = (_num $(if ($null -ne $a) { $a.avg_r_cut_at } else { $null }) -0.30)
        CutMult     = (_num $(if ($null -ne $a) { $a.avg_r_cut_mult } else { $null }) 0.50)
        NegMult     = (_num $(if ($null -ne $a) { $a.avg_r_neg_mult } else { $null }) 0.75)
        UpAt        = (_num $(if ($null -ne $a) { $a.avg_r_up_at } else { $null }) 0.30)
        UpMinSample = [int](_num $(if ($null -ne $a) { $a.avg_r_up_min_sample } else { $null }) 15)
        UpMult      = (_num $(if ($null -ne $a) { $a.avg_r_up_mult } else { $null }) 1.25)
        MaxMult     = (_num $(if ($null -ne $a) { $a.avg_r_max_mult } else { $null }) 1.25)
    }
}

# Pure: AGSW closed rows (since go-live, not excluded/retired, numeric r_multiple)
# grouped into "SETUP|REGIME" and "SETUP" buckets -> @{ key = @{ N; SumR; AvgR } }.
function Get-AggrAvgRBuckets($closedRows, [datetime]$since) {
    $b = @{}
    foreach ($r in @($closedRows)) {
        if ($null -eq $r -or $null -eq $r.opened_at -or $null -eq $r.r_multiple -or [string]::IsNullOrEmpty([string]$r.strategy)) { continue }
        if (($null -ne $r.excluded_from_results -and [bool]$r.excluded_from_results) -or ($null -ne $r.retired -and [bool]$r.retired)) { continue }
        $opened = _Journal-AsUtc $r.opened_at
        if ($opened -lt $since) { continue }
        $rm = [double]$r.r_multiple
        $setup = ([string]$r.strategy).ToUpperInvariant()
        $keys = @($setup)
        if (-not [string]::IsNullOrEmpty([string]$r.regime)) { $keys += ("{0}|{1}" -f $setup, ([string]$r.regime).ToUpperInvariant()) }
        foreach ($k in $keys) {
            if (-not $b.ContainsKey($k)) { $b[$k] = [pscustomobject]@{ N = 0; SumR = 0.0; AvgR = 0.0 } }
            $b[$k].N++; $b[$k].SumR += $rm; $b[$k].AvgR = [Math]::Round($b[$k].SumR / $b[$k].N, 4)
        }
    }
    return $b
}

# Pure ladder.
function Get-AggrAvgRMult([double]$avgR, [int]$n, $c) {
    $m = if ($avgR -le $c.CutAt) { $c.CutMult }
         elseif ($avgR -lt 0) { $c.NegMult }
         elseif ($avgR -ge $c.UpAt -and $n -ge $c.UpMinSample) { $c.UpMult }
         else { 1.0 }
    return [Math]::Min([double]$m, [double]$c.MaxMult)
}

# Returns @{ Mult; Bucket; N; AvgR; Reason }. $closedRows optional (defaults to the
# journal's closed rows). Never throws: any error => 1.0x "error".
function Get-AggrAvgREdge($a, [string]$setup, [string]$regime, $closedRows = $null) {
    try {
        $c = Get-AggrAvgRCfg $a
        if ($null -eq $closedRows) { $closedRows = @((Load-Journal).closed) }
        $b = Get-AggrAvgRBuckets $closedRows $c.Since
        $s = ([string]$setup).ToUpperInvariant(); $rk = "{0}|{1}" -f $s, ([string]$regime).ToUpperInvariant()
        foreach ($k in @($rk, $s)) {
            if ($b.ContainsKey($k) -and $b[$k].N -ge $c.MinSample) {
                $m = Get-AggrAvgRMult $b[$k].AvgR $b[$k].N $c
                return [pscustomobject]@{ Mult = $m; Bucket = $k; N = [int]$b[$k].N; AvgR = [Math]::Round($b[$k].AvgR, 3); Reason = "avg-R" }
            }
        }
        $n = if ($b.ContainsKey($s)) { [int]$b[$s].N } else { 0 }
        $ar = if ($b.ContainsKey($s)) { [Math]::Round($b[$s].AvgR, 3) } else { $null }
        return [pscustomobject]@{ Mult = [double]$c.ColdStart; Bucket = "cold"; N = $n; AvgR = $ar; Reason = "sample<$($c.MinSample)" }
    } catch {
        # Fail open at the cold-start size (== 1.0x unless avg_r_cold_start_mult is set): no information => same as no history.
        return [pscustomobject]@{ Mult = (Get-AggrAvgRColdStart $a); Bucket = "error"; N = 0; AvgR = $null; Reason = "error: $($_.Exception.Message)" }
    }
}

function Get-AggrCallSize([double]$equity, [double]$limitPrice, $a, [double]$ddMult = 1.0) {
    $budget = $equity * [double]$a.call_premium_pct / 100.0 * $ddMult
    $n = if ($limitPrice -gt 0) { [Math]::Floor($budget / ($limitPrice * 100.0)) } else { 0 }
    return [pscustomobject]@{ Contracts = [int]$n; Budget = [Math]::Round($budget, 2); PremiumUsd = [Math]::Round($n * $limitPrice * 100.0, 2) }
}

# Heat = sum of open risk. Items: @{ Kind='stock'; Qty; Entry; Stop } or @{ Kind='call'; MarketValue }
function Get-AggrHeat([array]$items) {
    $h = 0.0
    foreach ($i in $items) {
        if ($null -eq $i) { continue }
        if ($i.Kind -eq 'call') { $h += [Math]::Max(0.0, [double]$i.MarketValue) }
        elseif ($i.Side -eq 'short') { $h += [Math]::Abs([double]$i.Qty) * [Math]::Max(0.0, [double]$i.Stop - [double]$i.Entry) }
        else { $h += [Math]::Abs([double]$i.Qty) * [Math]::Max(0.0, [double]$i.Entry - [double]$i.Stop) }
    }
    return [Math]::Round($h, 2)
}
function Test-AggrHeatOk([double]$heatBefore, [double]$newRisk, [double]$equity, $a) {
    return (($heatBefore + $newRisk) -le ([double]$a.max_portfolio_heat_pct / 100.0 * $equity))
}

# ── Instrument choice (spec 6) ───────────────────────────────────────────────

function Test-AggrCallEligible($signal, [string]$regime, [double]$rs, $a, $dd, [int]$openCalls) {
    if (-not [bool]$a.call_enabled)                   { return "CALLS_DISABLED" }
    if (-not $dd.CallsAllowed)                         { return "DD_THROTTLE" }
    if ($regime -ne [string]$a.call_regime_required)   { return "REGIME" }
    if ($signal.Side -ne "buy")                        { return "SIDE" }
    if (@("BRKOUT","PULLBK") -notcontains $signal.Strategy) { return "SETUP" }
    if ([int]$signal.Confidence -lt [int]$a.call_min_conf)   { return "CONF" }
    if ($rs -lt [double]$a.call_min_rs)                { return "RS" }
    if ($openCalls -ge [int]$a.max_call_positions)     { return "MAX_CALLS" }
    return $null   # eligible (earnings + chain checked by caller)
}

# ── Call contract selection (spec 7) ─────────────────────────────────────────
# $chain items: @{ Occ; Expiration('yyyy-MM-dd'); Dte; Delta; Bid; Ask; Oi; Volume }

function Select-AggrCallContract([array]$chain, $a) {
    $ok = @()
    foreach ($c in $chain) {
        if ($null -eq $c) { continue }
        $bid = [double]$c.Bid; $ask = [double]$c.Ask
        if ($null -eq $c.Delta -or $bid -le 0 -or $ask -le 0 -or $ask -lt $bid) { continue }
        $dte = [int]$c.Dte; $d = [double]$c.Delta
        if ($dte -lt [int]$a.call_dte_min -or $dte -gt [int]$a.call_dte_max) { continue }
        if ($d -lt [double]$a.call_delta_min -or $d -gt [double]$a.call_delta_max) { continue }
        if ([double]$c.Oi -lt [double]$a.call_min_oi) { continue }
        if ([double]$c.Volume -lt [double]$a.call_min_volume) { continue }
        $mid = ($bid + $ask) / 2.0; $spr = $ask - $bid
        if (($spr / $mid) -gt [double]$a.call_max_spread_pct) { continue }
        if ($spr -gt [double]$a.call_max_spread_abs + 1e-9) { continue }
        $ok += [pscustomobject]@{ C = $c; DteDist = [Math]::Abs($dte - [int]$a.call_dte_target)
                                  DeltaDist = [Math]::Abs($d - [double]$a.call_delta_target); SprPct = $spr / $mid }
    }
    if ($ok.Count -eq 0) { return $null }
    return ($ok | Sort-Object DteDist, DeltaDist, SprPct | Select-Object -First 1).C
}

# attempt 0 = mid, 1 = mid + 25% spread, 2 = mid + 50% spread. Never above ask.
function Get-AggrCallLimit([double]$bid, [double]$ask, [int]$attempt) {
    $steps = @(0.0, 0.25, 0.50)
    $i = [Math]::Min([Math]::Max($attempt, 0), 2)
    $mid = ($bid + $ask) / 2.0
    return [Math]::Round([Math]::Min($ask, $mid + $steps[$i] * ($ask - $bid)), 2)
}
# Exit limit: attempt 0 = bid, 1 = bid - 25% spread, then MARKET (returns $null)
function Get-AggrCallExitLimit([double]$bid, [double]$ask, [int]$attempt) {
    if ($attempt -ge 2) { return $null }
    $px = $bid - (0.25 * $attempt) * ($ask - $bid)
    return [Math]::Round([Math]::Max(0.01, $px), 2)
}

function New-AggrCallOrderPayload([string]$occ, [int]$qty, [double]$limit, [string]$underlying, [string]$prefix, [string]$side = "buy", [string]$stamp = $null) {
    if (-not $stamp) { $stamp = (Get-Date).ToUniversalTime().ToString("yyyyMMddHHmm") }
    $body = [ordered]@{ symbol = $occ; qty = $qty.ToString(); side = $side; type = "limit"
                        time_in_force = "day"; limit_price = $limit.ToString("F2")
                        client_order_id = ("{0}_{1}_{2}" -f $prefix, $underlying, $stamp) }
    return $body
}
function New-AggrStockOrderPayload([string]$sym, [string]$side, [int]$qty, [double]$entry, [double]$stop, [double]$tpR, [string]$tag, [string]$stamp = $null) {
    if (-not $stamp) { $stamp = (Get-Date).ToString("HHmmss") }
    $r  = [Math]::Abs($entry - $stop)
    $tp = if ($side -eq "buy") { $entry + $tpR * $r } else { [Math]::Max(0.01, $entry - $tpR * $r) }
    # Prefix AGSW so live slot counting can tell aggr fills from legacy BRKOUT/PULLBK/... .
    # $tag (strategy) stays in the journal; it is not the client_order_id first segment.
    return [ordered]@{ symbol = $sym; qty = $qty.ToString(); side = $side; type = "limit"; time_in_force = "gtc"
                       limit_price = $entry.ToString("F2"); order_class = "bracket"
                       take_profit = @{ limit_price = ([Math]::Round($tp, 2)).ToString("F2") }
                       stop_loss   = @{ stop_price  = $stop.ToString("F2") }
                       client_order_id = ("AGSW_{0}_{1}" -f $sym, $stamp) }
}

# ── Exits (spec 8) ───────────────────────────────────────────────────────────

# Stock: one-time 1/3 partial at +partial_exit_r. Returns qty to sell (0 = none).
# partial_exit_r <= 0 (v1.2 Variant I) disables the partial entirely: the bracket
# take-profit at dummy_tp_r (3.5R) is the real exit target instead.
function Get-AggrStockPartialQty([double]$rMult, [int]$qty, [bool]$partialDone, $a) {
    if ($null -eq $a.partial_exit_r -or [double]$a.partial_exit_r -le 0) { return 0 }
    if ($partialDone -or $rMult -lt [double]$a.partial_exit_r) { return 0 }
    $q = [int][Math]::Floor([Math]::Abs($qty) * [double]$a.partial_exit_fraction)
    if ($q -ge [Math]::Abs($qty)) { $q = [Math]::Abs($qty) - 1 }
    return [Math]::Max(0, $q)
}

# Call exit decision. $x: UnderPx, StockStop, UnderEntry, R (per share), EntryPremium,
# Bid, Dte, DaysHeld, EarningsBeforeNextSession, PartialDone, LastClose, HighestClose, Atr, Contracts
function Get-AggrCallExitDecision($x, $a) {
    $n = [int]$x.Contracts
    if ([double]$x.UnderPx -le [double]$x.StockStop)                                      { return [pscustomobject]@{ Action = "EXIT_ALL"; Qty = $n; Reason = "UNDERLYING_STOP" } }
    if ([double]$x.Bid -le [double]$x.EntryPremium * (1.0 - [double]$a.call_premium_stop_pct)) { return [pscustomobject]@{ Action = "EXIT_ALL"; Qty = $n; Reason = "PREMIUM_STOP" } }
    if ([int]$x.Dte -le [int]$a.call_exit_dte)                                            { return [pscustomobject]@{ Action = "EXIT_ALL"; Qty = $n; Reason = "DTE" } }
    if ([int]$x.DaysHeld -ge [int]$a.hold_days_max)                                       { return [pscustomobject]@{ Action = "EXIT_ALL"; Qty = $n; Reason = "MAX_HOLD" } }
    if ([bool]$x.EarningsBeforeNextSession)                                               { return [pscustomobject]@{ Action = "EXIT_ALL"; Qty = $n; Reason = "EARNINGS" } }
    $r = [double]$x.R
    $rMult = if ($r -gt 0) { ([double]$x.UnderPx - [double]$x.UnderEntry) / $r } else { 0 }
    # No partials anywhere (approved Opus rule): call_partial_r <= 0 or absent
    # disables the call partial, mirroring partial_exit_r for stocks.
    $callPartialOn = ($null -ne $a.call_partial_r -and [double]$a.call_partial_r -gt 0)
    if ($callPartialOn -and -not [bool]$x.PartialDone -and $rMult -ge [double]$a.call_partial_r) {
        $q = [int][Math]::Max(1, [Math]::Floor($n * [double]$a.call_partial_fraction))
        $act = if ($q -ge $n) { "EXIT_ALL" } else { "SELL_PARTIAL" }
        return [pscustomobject]@{ Action = $act; Qty = $q; Reason = "PARTIAL_2R" }
    }
    if ([bool]$x.PartialDone) {
        $trail = [Math]::Max([double]$x.UnderEntry + $r, [double]$x.HighestClose - 2.0 * [double]$x.Atr)
        if ([double]$x.LastClose -lt $trail) { return [pscustomobject]@{ Action = "EXIT_ALL"; Qty = $n; Reason = "TRAIL" } }
    }
    return [pscustomobject]@{ Action = "HOLD"; Qty = 0; Reason = ("{0:F2}R" -f $rMult) }
}

# ── OCC + Opus conflict (spec 10) ────────────────────────────────────────────

function Get-OccUnderlying([string]$occ) {
    if ($occ -match '^([A-Z\.]{1,6})\d{6}[CP]\d{8}$') { return $Matches[1] }
    return $null
}
function Get-AggrOpusUnderlyings($allPositions, [string[]]$myCallPrefixes = @()) {
    $set = @{}
    foreach ($p in @($allPositions)) {
        if ($null -eq $p -or $p.asset_class -ne "us_option") { continue }
        $u = Get-OccUnderlying $p.symbol
        if ($u) { $set[$u] = $true }
    }
    if (Test-Path $script:AggrOpusState) {
        try {
            $s = Get-Content $script:AggrOpusState -Raw | ConvertFrom-Json
            foreach ($x in @($s.positions) + @($s.working_orders)) {
                if ($null -eq $x) { continue }
                $u = if ($x.underlying) { [string]$x.underlying } elseif ($x.symbol) { [string]$x.symbol } else { $null }
                if ($u) { $set[$u.ToUpper()] = $true }
            }
        } catch {}
    }
    return $set
}

# ── Skip journal (spec 9) ────────────────────────────────────────────────────

function Write-AggrSkip([hashtable]$rec) {
    $o = [ordered]@{ ts = (Get-Date).ToUniversalTime().ToString("o") }
    foreach ($k in $rec.Keys) { $o[$k] = $rec[$k] }
    $dir = Split-Path -Parent $script:AggrSkipJournal
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Add-Content -Path $script:AggrSkipJournal -Value ($o | ConvertTo-Json -Depth 8 -Compress)
}

# ── State ────────────────────────────────────────────────────────────────────

function Initialize-AggrState($state) {
    $defaults = [ordered]@{
        aggr_halted = $false; aggr_day = ""; aggr_trades_today = 0; aggr_dry_entered = @()
        aggr_watchlist = @(); aggr_migrate_logged = @(); aggr_partial_done = @(); aggr_migrated = @(); aggr_calls = @()
        aggr_partial_failed = @(); aggr_protect_restore = @()
        aggr_shadow_open = @(); aggr_shadow_closed = @(); aggr_shadow_realized = 0.0
        aggr_short_shadow_open = @(); aggr_short_shadow_closed = @()
        aggr_last_regime = $null; aggr_flip_be = $null; aggr_leveraged_shadow_day = ""
    }
    foreach ($k in $defaults.Keys) {
        if (-not (Get-Member -InputObject $state -Name $k -MemberType NoteProperty -ErrorAction SilentlyContinue)) {
            $state | Add-Member -NotePropertyName $k -NotePropertyValue $defaults[$k] -Force
        }
    }
}

# Watchlist for aggressive mode: legacy list first (unchanged), then the next
# best screener candidates up to aggr.max_watchlist. Legacy scanning is untouched.
function Get-AggrWatchlist($legacyList, $candidates, $a) {
    $out = [System.Collections.Generic.List[string]]::new()
    $dropExtra = ((Get-AggrLeveragedExtraMode $a) -eq "live")
    foreach ($s in @($legacyList)) {
        if (-not $s -or $out.Contains($s)) { continue }
        if ($dropExtra -and $LEVERAGED_BLOCKLIST_EXTRA -contains $s) { continue }
        $out.Add($s)
    }
    $ranked = @($candidates) | Where-Object { $_ } | Sort-Object @{Expression="Tier";Ascending=$true}, @{Expression="Score";Descending=$true}
    foreach ($c in $ranked) {
        if ($out.Count -ge [int]$a.max_watchlist) { break }
        if ($dropExtra -and $LEVERAGED_BLOCKLIST_EXTRA -contains $c.Symbol) { continue }
        if (-not $out.Contains($c.Symbol)) { $out.Add($c.Symbol) }
    }
    return $out.ToArray()
}

# ── Options data (free indicative feed) ──────────────────────────────────────

function Get-AggrCallChain($cfg, [string]$sym, $a) {
    $today = (Get-EasternTime).Date
    $gte = $today.AddDays([int]$a.call_dte_min).ToString("yyyy-MM-dd")
    $lte = $today.AddDays([int]$a.call_dte_max).ToString("yyyy-MM-dd")
    $ct  = Invoke-AggrApi $cfg "GET" ("/v2/options/contracts?underlying_symbols={0}&type=call&status=active&expiration_date_gte={1}&expiration_date_lte={2}&limit=1000" -f $sym, $gte, $lte)
    if ($null -eq $ct -or $null -eq $ct.option_contracts) { return @() }
    $snap = Invoke-AlpacaData $cfg ("/v1beta1/options/snapshots/{0}?feed={1}&type=call&expiration_date_gte={2}&expiration_date_lte={3}&limit=1000" -f $sym, $a.options_feed, $gte, $lte)
    $snaps = if ($null -ne $snap -and $snap.snapshots) { $snap.snapshots } else { $null }
    $out = @()
    foreach ($c in @($ct.option_contracts)) {
        $s = if ($snaps) { $snaps.($c.symbol) } else { $null }
        if ($null -eq $s) { continue }
        $exp = [datetime]::ParseExact($c.expiration_date, "yyyy-MM-dd", $null)
        $out += [pscustomobject]@{
            Occ = $c.symbol; Expiration = $c.expiration_date; Dte = [int]($exp - $today).TotalDays
            Delta = if ($s.greeks) { [double]$s.greeks.delta } else { $null }
            Bid = if ($s.latestQuote) { [double]$s.latestQuote.bp } else { 0 }
            Ask = if ($s.latestQuote) { [double]$s.latestQuote.ap } else { 0 }
            Oi = if ($c.open_interest) { [double]$c.open_interest } else { 0 }
            Volume = if ($s.dailyBar) { [double]$s.dailyBar.v } else { 0 }
        }
    }
    return $out
}

function Test-AggrEarningsBefore([string]$sym, [datetime]$until) {
    $d = Get-DaysToEarnings $sym
    if ($null -eq $d) { return $null }   # unknown
    return ((Get-Date).Date.AddDays($d) -le $until.Date)
}

# ── Stock partial at +2R with an open bracket (spec 8) ───────────────────────
# A bracket's stop and take-profit legs reserve ALL the position's shares, so a
# plain market sell of 1/3 is rejected ("insufficient qty available"). Alpaca
# can only replace a leg's price, never its qty, and cancelling one leg cancels
# the whole group. So the sequence is:
#   1. cancel every live exit order on the symbol and wait until they are gone
#   2. place protection for the REMAINING 2/3 (same kind as before: OCO stop+TP,
#      trailing stop, or plain stop; one retry, then a plain-stop fallback)
#   3. market-sell 1/3 (deterministic client_order_id => no double sell)
#   4. poll the sell; if it is rejected or only partly fills, resize the
#      protection to the actual position qty
# Protection for the kept shares goes in BEFORE the sell, so the only window
# with no stop is between the cancel confirming and step 2 (one round-trip).
# Only one protection order is ever left live: Repair-DuplicateStops keeps a
# single stop per position and would cancel a second one.

$script:AggrPollTries   = 6
$script:AggrPollDelayMs = 500
$script:AggrDeadStatus  = @("filled","canceled","cancelled","expired","rejected","done_for_day","replaced")
$script:AggrStopTypes   = @("stop","stop_limit","stop_loss","trailing_stop")

function Get-AggrOrderType($o) { if ($o.order_type) { return [string]$o.order_type } return [string]$o.type }

# Live exit-side orders for a symbol: standalone orders plus live legs of any
# parent (a filled bracket parent is a BUY with status filled; its legs are the
# live sells). Same nested query the legacy stop lookup uses.
function Get-AggrExitOrders($cfg, [string]$sym, [string]$exitSide) {
    $raw = Invoke-AggrApi $cfg "GET" "/v2/orders?status=all&nested=true&symbols=$sym&limit=200"
    $out = @(); $seen = @{}
    foreach ($o in @($raw)) {
        if ($null -eq $o) { continue }
        foreach ($x in @($o) + @($o.legs)) {
            if ($null -eq $x -or $x.symbol -ne $sym -or $x.side -ne $exitSide) { continue }
            if ($script:AggrDeadStatus -contains [string]$x.status) { continue }
            if ($seen.ContainsKey([string]$x.id)) { continue }
            $seen[[string]$x.id] = $true; $out += $x
        }
    }
    return $out
}

# What protects the position now, so the same kind can be re-placed.
function Get-AggrProtectionSnapshot([array]$orders, [string]$posSide, [double]$price) {
    $isLong = ($posSide -eq "long")
    $snap = [pscustomobject]@{ Kind = "none"; Stop = 0.0; Target = 0.0; TrailPercent = $null; TrailPrice = $null }
    $trail = @($orders | Where-Object { $_ -and (Get-AggrOrderType $_) -eq "trailing_stop" }) | Select-Object -First 1
    if ($trail) {
        $snap.Kind = "trail"; $snap.TrailPercent = $trail.trail_percent; $snap.TrailPrice = $trail.trail_price
        if ($trail.stop_price) { $snap.Stop = [double]$trail.stop_price }
        return $snap
    }
    $stops = @($orders | Where-Object { $_ -and (@("stop","stop_limit","stop_loss") -contains (Get-AggrOrderType $_)) -and [double]$_.stop_price -gt 0 })
    $tps   = @($orders | Where-Object { $_ -and (Get-AggrOrderType $_) -eq "limit" -and [double]$_.limit_price -gt 0 })
    if ($stops.Count -gt 0) {
        # Alpaca returns prices as strings: compare as numbers, never lexically.
        $sp = @($stops | ForEach-Object { [double]$_.stop_price })
        $snap.Stop = if ($isLong) { ($sp | Measure-Object -Maximum).Maximum } else { ($sp | Measure-Object -Minimum).Minimum }
        $snap.Kind = "stop"
    }
    if ($tps.Count -gt 0 -and $snap.Stop -gt 0) {
        $lp = @($tps | ForEach-Object { [double]$_.limit_price })
        $tp = if ($isLong) { ($lp | Measure-Object -Minimum).Minimum } else { ($lp | Measure-Object -Maximum).Maximum }
        # An OCO whose take-profit is already through the market is rejected; keep the stop only.
        $tpOk = if ($isLong) { $tp -gt $price } else { $tp -lt $price }
        if ($tpOk) { $snap.Target = [double]$tp; $snap.Kind = "oco" }
    }
    return $snap
}

function New-AggrProtectionPayload([string]$sym, [string]$exitSide, [int]$qty, $snap, [string]$kind, [string]$stamp) {
    $coid = "PROTECT_AGGR_{0}_{1}" -f $sym, $stamp
    $p = [ordered]@{ symbol = $sym; qty = $qty.ToString(); side = $exitSide; time_in_force = "gtc" }
    switch ($kind) {
        "oco" {
            $p.type = "limit"; $p.order_class = "oco"
            $p.take_profit = @{ limit_price = ([double]$snap.Target).ToString("F2") }
            $p.stop_loss   = @{ stop_price  = ([double]$snap.Stop).ToString("F2") }
        }
        "trail" {
            $p.type = "trailing_stop"
            if ($null -ne $snap.TrailPercent -and "$($snap.TrailPercent)" -ne "") { $p.trail_percent = [string]$snap.TrailPercent }
            else { $p.trail_price = [string]$snap.TrailPrice }
        }
        default { $p.type = "stop"; $p.stop_price = ([double]$snap.Stop).ToString("F2") }
    }
    $p.client_order_id = $coid
    return $p
}

# Primary kind twice, then a plain stop twice. Returns @{ Ok; Kind; Fallback; Order; Payload; Attempts; Error }.
function Set-AggrProtection($cfg, [string]$sym, [string]$exitSide, [int]$qty, $snap, [string]$stamp) {
    $plan = @()
    if ($snap.Kind -eq "oco" -or $snap.Kind -eq "trail") { $plan += $snap.Kind, $snap.Kind }
    if ([double]$snap.Stop -gt 0) { $plan += "stop", "stop" }
    $n = 0; $err = $null
    foreach ($k in $plan) {
        $n++
        $p = New-AggrProtectionPayload $sym $exitSide $qty $snap $k ("{0}{1}" -f $stamp, $n)
        $res = $null
        try { $res = Invoke-AggrApi $cfg "POST" "/v2/orders" ([hashtable]$p) } catch { $err = $_.Exception.Message }
        if ($res) { return [pscustomobject]@{ Ok = $true; Kind = $k; Fallback = ($k -ne $snap.Kind); Order = $res; Payload = $p; Attempts = $n; Error = $err } }
    }
    return [pscustomobject]@{ Ok = $false; Kind = $null; Fallback = $false; Order = $null; Payload = $null; Attempts = $n; Error = $err }
}

function Wait-AggrExitOrdersGone($cfg, [string]$sym, [string]$exitSide) {
    $left = @()
    for ($i = 0; $i -lt $script:AggrPollTries; $i++) {
        $left = @(Get-AggrExitOrders $cfg $sym $exitSide)
        if ($left.Count -eq 0) { return [pscustomobject]@{ Gone = $true; Left = @() } }
        if ($script:AggrPollDelayMs -gt 0) { Start-Sleep -Milliseconds $script:AggrPollDelayMs }
    }
    return [pscustomobject]@{ Gone = $false; Left = $left }
}

function Remove-AggrOrders($cfg, [array]$orders) {
    $errs = @()
    foreach ($o in @($orders)) {
        if ($null -eq $o) { continue }
        # Cancelling one leg cancels its group, so a later DELETE in the same group may 422 -- tolerated.
        try { Invoke-AggrApi $cfg "DELETE" ("/v2/orders/" + $o.id) | Out-Null } catch { $errs += ("{0}: {1}" -f $o.id, $_.Exception.Message) }
    }
    return $errs
}

# Poll an order to a final status; if it is still working after the polls,
# cancel the rest and read the final filled_qty.
function Wait-AggrOrderFinal($cfg, [string]$id) {
    $final = @("filled","canceled","cancelled","expired","rejected","done_for_day")
    $o = $null
    for ($i = 0; $i -lt $script:AggrPollTries; $i++) {
        try { $o = Invoke-AggrApi $cfg "GET" ("/v2/orders/" + $id) } catch { $o = $null }
        if ($o -and $final -contains [string]$o.status) { return $o }
        if ($script:AggrPollDelayMs -gt 0) { Start-Sleep -Milliseconds $script:AggrPollDelayMs }
    }
    try { Invoke-AggrApi $cfg "DELETE" ("/v2/orders/" + $id) | Out-Null } catch {}
    for ($i = 0; $i -lt $script:AggrPollTries; $i++) {
        try { $o = Invoke-AggrApi $cfg "GET" ("/v2/orders/" + $id) } catch {}
        if ($o -and $final -contains [string]$o.status) { return $o }
        if ($script:AggrPollDelayMs -gt 0) { Start-Sleep -Milliseconds $script:AggrPollDelayMs }
    }
    return $o
}

# Cancel whatever protects the position and re-place it on $qty shares.
function Invoke-AggrResizeProtection($cfg, [string]$sym, [string]$exitSide, [int]$qty, $snap, [string]$stamp) {
    $errs = Remove-AggrOrders $cfg @(Get-AggrExitOrders $cfg $sym $exitSide)
    $w = Wait-AggrExitOrdersGone $cfg $sym $exitSide
    if (-not $w.Gone) { return [pscustomobject]@{ Ok = $false; Stage = "CANCEL"; Errors = $errs; Protect = $null } }
    $pr = Set-AggrProtection $cfg $sym $exitSide $qty $snap $stamp
    return [pscustomobject]@{ Ok = [bool]$pr.Ok; Stage = $(if ($pr.Ok) { "DONE" } else { "PROTECT" }); Errors = $errs; Protect = $pr }
}

function Add-AggrProtectRestore($state, [string]$sym, $snap) {
    $state.aggr_protect_restore = @(@($state.aggr_protect_restore) | Where-Object { $_ -and $_.sym -ne $sym }) +
        [pscustomobject]@{ sym = $sym; kind = $snap.Kind; stop = $snap.Stop; target = $snap.Target
                           trail_percent = $snap.TrailPercent; trail_price = $snap.TrailPrice; at = (Get-Date).ToUniversalTime().ToString("o") }
}

# Start of every live manage pass: any symbol a partial left short of full
# stop coverage (cancel stuck in pending_cancel, failed re-place) is re-covered
# on its whole position before anything else happens.
function Invoke-AggrProtectRestore($cfg, $state, $myPositions) {
    if ((Test-AggrDryRun $cfg) -or @($state.aggr_protect_restore).Count -eq 0) { return }
    $keep = @()
    foreach ($e in @($state.aggr_protect_restore)) {
        if ($null -eq $e) { continue }
        $pos = @($myPositions) | Where-Object { $_ -and $_.symbol -eq $e.sym } | Select-Object -First 1
        if ($null -eq $pos) { continue }   # position closed: nothing to protect
        $qty = [int][Math]::Abs([double]$pos.qty)
        $exitSide = if ($pos.side -eq "long") { "sell" } else { "buy" }
        $live = @(Get-AggrExitOrders $cfg $e.sym $exitSide)
        $covered = 0
        foreach ($o in $live) { if ($o.status -ne "pending_cancel" -and $script:AggrStopTypes -contains (Get-AggrOrderType $o)) { $covered += [int][Math]::Abs([double]$o.qty) } }
        if ($covered -ge $qty) { Write-AggrSkip @{ sym = $e.sym; event = "PROTECT_RESTORE"; skip_reason = "PROTECT_RESTORE_COVERED"; qty = $qty }; continue }
        $snap = [pscustomobject]@{ Kind = [string]$e.kind; Stop = [double]$e.stop; Target = [double]$e.target; TrailPercent = $e.trail_percent; TrailPrice = $e.trail_price }
        $rz = Invoke-AggrResizeProtection $cfg $e.sym $exitSide $qty $snap ("R" + (Get-Date).ToUniversalTime().ToString("HHmmss"))
        if ($rz.Ok) { Write-AggrSkip @{ sym = $e.sym; event = "PROTECT_RESTORE"; skip_reason = "PROTECT_RESTORED"; qty = $qty; kind = $rz.Protect.Kind; payload = $rz.Protect.Payload } }
        else {
            $keep += $e
            Write-Host ("  [AGGR][ALERT] {0} still NOT fully protected ({1} of {2} shares covered) -- restore failed at {3}" -f $e.sym, $covered, $qty, $rz.Stage) -ForegroundColor Red
            Write-AggrSkip @{ sym = $e.sym; event = "PROTECT_RESTORE"; skip_reason = "PROTECT_RESTORE_FAILED"; qty = $qty; covered = $covered; stage = $rz.Stage }
        }
    }
    $state.aggr_protect_restore = $keep
}

function Invoke-AggrStockPartial($cfg, $state, $pos, [int]$pq, [double]$rMult) {
    $dry = Test-AggrDryRun $cfg
    $sym = [string]$pos.symbol; $qty = [int][Math]::Abs([double]$pos.qty); $keep = $qty - $pq
    $exitSide = if ($pos.side -eq "long") { "sell" } else { "buy" }
    $day = (Get-EasternTime).ToString("yyyyMMdd"); $dayKey = "{0}:{1}" -f $day, $sym
    $stamp = (Get-Date).ToUniversalTime().ToString("HHmmss")
    $base = @{ sym = $sym; event = "PARTIAL"; r_mult = [Math]::Round($rMult, 2); qty = $qty; sell_qty = $pq; keep_qty = $keep }
    $log = {
        param([string]$reason, [hashtable]$extra = @{})
        $r = @{}; foreach ($k in $base.Keys) { $r[$k] = $base[$k] }; foreach ($k in $extra.Keys) { $r[$k] = $extra[$k] }
        $r.skip_reason = $reason; Write-AggrSkip $r
    }
    $result = { param([string]$o, $extra = @{}) $r = [ordered]@{ Outcome = $o; Sym = $sym }; foreach ($k in $extra.Keys) { $r[$k] = $extra[$k] }; [pscustomobject]$r }

    if (@($state.aggr_partial_failed) -contains $dayKey) { return (& $result "SKIPPED_FAILED_TODAY") }
    if ($pq -lt 1 -or $keep -lt 1) { return (& $result "SKIPPED_QTY") }
    if (-not $dry -and -not (Test-MarketOpen $cfg)) { & $log "PARTIAL_DEFERRED" @{ note = "market closed: a queued market sell would leave shares unprotected overnight" }; return (& $result "DEFERRED") }

    $orders = @(Get-AggrExitOrders $cfg $sym $exitSide)
    $snap = Get-AggrProtectionSnapshot $orders ([string]$pos.side) ([double]$pos.current_price)
    $px = [double]$pos.current_price
    $stopBad = if ($snap.Kind -eq "trail") { $false } elseif ($pos.side -eq "long") { $snap.Stop -le 0 -or $snap.Stop -ge $px } else { $snap.Stop -le 0 -or $snap.Stop -le $px }
    $sellCoid = "PARTIAL_{0}_{1}" -f $sym, $day
    $sellPayload = [ordered]@{ symbol = $sym; qty = $pq.ToString(); side = $exitSide; type = "market"; time_in_force = "day"; client_order_id = $sellCoid }
    if ($orders.Count -eq 0 -or $snap.Kind -eq "none" -or $stopBad) {
        $why = if ($orders.Count -eq 0) { "no live exit orders (position already unprotected; legacy protective fallback owns it)" } else { "no usable stop on the live exit orders" }
        & $log $(if ($dry) { "DRYRUN_PARTIAL" } else { "PARTIAL_ABORTED_NO_STOP" }) @{ step = "ABORT"; note = $why; stop = $snap.Stop; price = $px }
        return (& $result "ABORTED_NO_STOP")
    }

    $protectPayload  = New-AggrProtectionPayload $sym $exitSide $keep $snap $snap.Kind ($stamp + "1")
    $fallbackPayload = if ($snap.Stop -gt 0) { New-AggrProtectionPayload $sym $exitSide $keep $snap "stop" ($stamp + "3") } else { $null }

    if ($dry) {
        $ids = @($orders | ForEach-Object { [ordered]@{ id = $_.id; type = (Get-AggrOrderType $_); stop_price = $_.stop_price; limit_price = $_.limit_price; qty = $_.qty } })
        & $log "DRYRUN_PARTIAL" @{ step = "CANCEL_EXITS"; seq = 1; orders = $ids; note = "DELETE each, then poll until none live" }
        & $log "DRYRUN_PARTIAL" @{ step = "PROTECT"; seq = 2; payload = $protectPayload; fallback_payload = $fallbackPayload; note = "protection for the kept shares BEFORE the sell; 1 retry, then plain-stop fallback" }
        & $log "DRYRUN_PARTIAL" @{ step = "SELL"; seq = 3; payload = $sellPayload }
        & $log "DRYRUN_PARTIAL" @{ step = "VERIFY"; seq = 4; note = "poll the sell; if rejected or partly filled, cancel protection and re-place it on the actual position qty; market hours only" }
        return (& $result "DRYRUN" @{ Protect = $protectPayload; Sell = $sellPayload })
    }

    # 1. Free the shares.
    $cancelErrs = Remove-AggrOrders $cfg $orders
    $w = Wait-AggrExitOrdersGone $cfg $sym $exitSide
    if (-not $w.Gone) {
        $pending = @($w.Left | Where-Object { $_.status -eq "pending_cancel" })
        if ($pending.Count -gt 0) { Add-AggrProtectRestore $state $sym $snap }   # will finish cancelling: re-cover next scan
        $state.aggr_partial_failed = @($state.aggr_partial_failed) + $dayKey
        Write-Host ("  [AGGR][ALERT] {0} partial aborted: exit orders did not cancel ({1})" -f $sym, (($w.Left | ForEach-Object { "$($_.id)=$($_.status)" }) -join ", ")) -ForegroundColor Red
        & $log "PARTIAL_ABORTED_CANCEL" @{ left = @($w.Left | ForEach-Object { "$($_.id)=$($_.status)" }); errors = $cancelErrs; restore_queued = ($pending.Count -gt 0) }
        return (& $result "ABORTED_CANCEL" @{ Errors = $cancelErrs })
    }

    # 2. Protect the shares we keep, before selling anything.
    $prot = Set-AggrProtection $cfg $sym $exitSide $keep $snap $stamp
    if (-not $prot.Ok) {
        $state.aggr_partial_failed = @($state.aggr_partial_failed) + $dayKey
        $full = Set-AggrProtection $cfg $sym $exitSide $qty $snap ($stamp + "F")
        if (-not $full.Ok) {
            Add-AggrProtectRestore $state $sym $snap
            Write-Host ("  [AGGR][ALERT] {0} UNPROTECTED: {1} shares have no stop -- protection re-place failed ({2})" -f $sym, $qty, $prot.Error) -ForegroundColor Red
            & $log "PARTIAL_UNPROTECTED" @{ error = $prot.Error; restore_queued = $true }
            return (& $result "UNPROTECTED")
        }
        & $log "PARTIAL_ABORTED_PROTECT" @{ error = $prot.Error; restored_kind = $full.Kind; restored_qty = $qty }
        return (& $result "ABORTED_PROTECT")
    }
    if ($prot.Fallback) {
        Write-Host ("  [AGGR][ALERT] {0} {1} re-place failed -- FELL BACK to a plain stop @ {2:F2} on {3} shares" -f $sym, $snap.Kind, $snap.Stop, $keep) -ForegroundColor Red
        & $log "PARTIAL_PROTECT_FALLBACK" @{ wanted = $snap.Kind; payload = $prot.Payload; error = $prot.Error }
    }

    # 3. Sell 1/3. The client_order_id is fixed per symbol per day, so a retry can never double-sell.
    $sell = $null; $sellErr = $null
    try { $sell = Invoke-AggrApi $cfg "POST" "/v2/orders" ([hashtable]$sellPayload) } catch { $sellErr = $_.Exception.Message }
    if ($null -eq $sell -or -not $sell.id) {
        try { $sell = Invoke-AggrApi $cfg "GET" ("/v2/orders:by_client_order_id?client_order_id=" + $sellCoid) } catch { $sell = $null }
    }
    $filled = 0; $final = $null
    if ($sell -and $sell.id) {
        $state.aggr_partial_done = @($state.aggr_partial_done) + $sym
        $final = Wait-AggrOrderFinal $cfg ([string]$sell.id)
        if ($final -and $final.filled_qty) { $filled = [int][Math]::Floor([double]$final.filled_qty) }
    } else {
        $state.aggr_partial_failed = @($state.aggr_partial_failed) + $dayKey
    }

    # 4. Anything not sold is not covered yet: resize protection to the real position.
    $leftover = $pq - $filled
    $resize = $null
    if ($leftover -gt 0) {
        $posNow = $null
        try { $posNow = Invoke-AggrApi $cfg "GET" ("/v2/positions/" + $sym) } catch {}
        $posQty = if ($posNow -and $posNow.qty) { [int][Math]::Abs([double]$posNow.qty) } else { $keep + $leftover }
        $resize = Invoke-AggrResizeProtection $cfg $sym $exitSide $posQty $snap ($stamp + "Z")
        if (-not $resize.Ok) {
            Add-AggrProtectRestore $state $sym $snap
            Write-Host ("  [AGGR][ALERT] {0} {1} unsold shares may be UNPROTECTED -- resize failed at {2}; restore queued" -f $sym, $leftover, $resize.Stage) -ForegroundColor Red
        }
        & $log $(if ($resize.Ok) { "PARTIAL_PROTECT_RESIZED" } else { "PARTIAL_RESIZE_FAILED" }) @{ position_qty = $posQty; sold = $filled; stage = $resize.Stage }
    }

    $outcome = if (-not ($sell -and $sell.id)) { "SELL_REJECTED" } elseif ($leftover -gt 0) { "PARTIAL_FILL" } else { "DONE" }
    & $log $(if ($outcome -eq "SELL_REJECTED") { "PARTIAL_SELL_REJECTED" } else { "PARTIAL_DONE" }) @{
        sold = $filled; protect_kind = $prot.Kind; protect_fallback = $prot.Fallback; sell_status = $(if ($final) { $final.status } else { $null }); error = $sellErr; payload = $sellPayload }
    return (& $result $outcome @{ Sold = $filled; Protect = $prot; Resize = $resize; Error = $sellErr })
}

# ── Position management: AI migration + partials + call exits ────────────────

function Get-AggrJournalOpen([string]$sym) {
    try { $j = Load-Journal } catch { return $null }
    return @($j.open) | Where-Object { $_.symbol -eq $sym } | Sort-Object opened_at -Descending | Select-Object -First 1
}

function Invoke-AggrManage($cfg, $state, $myPositions, $allPositions) {
    $a = Get-AggrCfg $cfg; $dry = Test-AggrDryRun $cfg
    Invoke-AggrProtectRestore $cfg $state $myPositions
    foreach ($pos in @($myPositions)) {
        if ($null -eq $pos -or $pos.asset_class -eq "us_option") { continue }
        $sym = $pos.symbol; $qty = [int][Math]::Abs([double]$pos.qty)
        $jr  = Get-AggrJournalOpen $sym
        $entry = [double]$pos.avg_entry_price
        $origStop = if ($jr -and $jr.stop) { [double]$jr.stop } else { 0 }
        $r = if ($origStop -gt 0) { [Math]::Abs($entry - $origStop) } else { 0 }
        $px = [double]$pos.current_price
        $rMult = if ($r -gt 0) { if ($pos.side -eq "long") { ($px - $entry) / $r } else { ($entry - $px) / $r } } else { 0 }

        # (1) Migration: legacy bracket (3.5R TP) -> new rules (TP leg pushed to dummy 10R).
        if (@($state.aggr_migrated) -notcontains $sym -and $r -gt 0) {
            $legs = Get-LiveExitLegs $cfg $pos
            $newTp = if ($pos.side -eq "long") { [Math]::Round($entry + [double]$a.dummy_tp_r * $r, 2) } else { [Math]::Round([Math]::Max(0.01, $entry - [double]$a.dummy_tp_r * $r), 2) }
            $rec = @{ sym = $sym; event = "MIGRATE"; current_tp = $legs.target; current_stop = $legs.stop; new_tp = $newTp; r_per_share = [Math]::Round($r, 4); qty = $qty }
            if ($dry) {
                $rec.skip_reason = "DRYRUN_MIGRATE"; $rec.note = "dry run: no order modified; legacy ladder keeps managing live"
                # Not marked migrated in dry run; logged once per symbol per ET day.
                $key = (Get-EasternTime).ToString("yyyy-MM-dd") + ":" + $sym
                if (@($state.aggr_migrate_logged) -notcontains $key) {
                    Write-AggrSkip $rec
                    $state.aggr_migrate_logged = @(@($state.aggr_migrate_logged) | Where-Object { $_ -like ((Get-EasternTime).ToString("yyyy-MM-dd") + ":*") }) + $key
                }
            } else {
                $tpLeg = $null
                $raw = Invoke-AggrApi $cfg "GET" "/v2/orders?status=all&nested=true&symbols=$sym&limit=200"
                foreach ($o in @($raw)) { foreach ($l in @($o.legs)) { if ($l -and $l.status -notin @("filled","canceled","expired","replaced") -and ($l.order_type -eq "limit" -or $l.type -eq "limit")) { $tpLeg = $l } } }
                if ($tpLeg) { Invoke-AggrApi $cfg "PATCH" ("/v2/orders/" + $tpLeg.id) @{ limit_price = $newTp.ToString("F2") } | Out-Null }
                $state.aggr_migrated = @($state.aggr_migrated) + $sym
                $rec.skip_reason = "MIGRATED"; Write-AggrSkip $rec
            }
        }

        # (2) One-time 1/3 partial at +2R (stocks): cancel exits -> protect the
        # remaining 2/3 -> sell 1/3. See Invoke-AggrStockPartial.
        $pq = Get-AggrStockPartialQty $rMult $qty (@($state.aggr_partial_done) -contains $sym) $a
        if ($pq -gt 0) { $null = Invoke-AggrStockPartial $cfg $state $pos $pq $rMult }
    }
    # clean partial/migrated flags for symbols no longer held
    $held = @($myPositions | ForEach-Object { $_.symbol })
    $state.aggr_partial_done = @(@($state.aggr_partial_done) | Where-Object { $held -contains $_ })
    $state.aggr_migrated     = @(@($state.aggr_migrated) | Where-Object { $held -contains $_ })

    # (3) Call exits (only positions opened by this module, tracked in state.aggr_calls)
    foreach ($c in @($state.aggr_calls)) {
        if ($null -eq $c) { continue }
        $p = @($allPositions) | Where-Object { $_.symbol -eq $c.occ } | Select-Object -First 1
        if ($null -eq $p) { continue }
        $bars = Get-DailyBars $cfg $c.underlying
        $last = if ($bars) { [double]($bars | Select-Object -Last 1).Close } else { 0 }
        $since = @($bars | Where-Object { $_.Time -ge [datetime]$c.opened_at })
        $hi = if ($since.Count) { ($since | Measure-Object Close -Maximum).Maximum } else { $last }
        $atr = if ($bars -and $bars.Count -ge 15) { Get-ATR $bars 14 } else { 0 }
        $exp = [datetime]::ParseExact($c.expiration, "yyyy-MM-dd", $null)
        $earn = Test-AggrEarningsBefore $c.underlying ((Get-Date).Date.AddDays(1))
        $x = @{ UnderPx = $last; StockStop = [double]$c.stock_stop; UnderEntry = [double]$c.under_entry; R = [double]$c.r
                EntryPremium = [double]$c.entry_premium; Bid = [double]$p.current_price; Dte = [int]($exp - (Get-Date).Date).TotalDays
                DaysHeld = (Get-WeekdayCount ([datetime]$c.opened_at) (Get-Date)); EarningsBeforeNextSession = [bool]$earn
                PartialDone = [bool]$c.partial_done; LastClose = $last; HighestClose = $hi; Atr = $atr; Contracts = [int][Math]::Abs([double]$p.qty) }
        $d = Get-AggrCallExitDecision $x $a
        if ($d.Action -eq "HOLD") { continue }
        $q = Invoke-AlpacaData $cfg ("/v1beta1/options/snapshots?symbols={0}&feed={1}" -f $c.occ, $a.options_feed)
        $qq = if ($q -and $q.snapshots) { $q.snapshots.($c.occ).latestQuote } else { $null }
        $attempt = if ($null -ne $c.exit_attempt) { [int]$c.exit_attempt } else { 0 }
        $lim = if ($qq) { Get-AggrCallExitLimit ([double]$qq.bp) ([double]$qq.ap) $attempt } else { $null }
        if ($null -ne $lim) { $payload = New-AggrCallOrderPayload $c.occ $d.Qty $lim $c.underlying "SWCALLX" "sell" }
        else { $payload = [ordered]@{ symbol = $c.occ; qty = $d.Qty.ToString(); side = "sell"; type = "market"; time_in_force = "day"; client_order_id = ("SWCALLX_{0}_{1}" -f $c.underlying, (Get-Date).ToUniversalTime().ToString("yyyyMMddHHmm")) } }
        if ($dry) { Write-AggrSkip @{ sym = $c.underlying; event = "CALL_EXIT"; skip_reason = "DRYRUN_CALL_EXIT"; reason = $d.Reason; payload = $payload; quote_caveat = $script:AggrQuoteCaveat } }
        else {
            # Cancel our previous unfilled exit for this contract, then re-price (attempt+1).
            $open = Invoke-AggrApi $cfg "GET" ("/v2/orders?status=open&symbols={0}" -f $c.occ)
            foreach ($o in @($open)) { if ($o -and $o.client_order_id -like "SWCALLX_*") { Invoke-AggrApi $cfg "DELETE" ("/v2/orders/" + $o.id) | Out-Null } }
            $res = Invoke-AggrApi $cfg "POST" "/v2/orders" ([hashtable]$payload)
            $c | Add-Member -NotePropertyName exit_attempt -NotePropertyValue ($attempt + 1) -Force
            if ($res -and $d.Action -eq "SELL_PARTIAL") { $c.partial_done = $true; $c.exit_attempt = 0 }
            Write-AggrSkip @{ sym = $c.underlying; event = "CALL_EXIT"; skip_reason = "CALL_EXIT_SENT"; reason = $d.Reason; payload = $payload } }
    }
}

# ── Entry evaluation (shadow in dry run) ─────────────────────────────────────

# Breakout extension (logged; gated by Test-AggrExtensionGate since v1.2): same basis as Get-SwingBreakoutSignal
# -- 20-day high and ATR(14) from COMPLETED prior days, price = current bar close.
# Returns nulls instead of throwing, so it can never change an entry decision.
function Get-AggrExtension($bars) {
    $out = [ordered]@{ extension_atr = $null; pct_above_20d_high = $null }
    try {
        if ($null -eq $bars -or @($bars).Count -lt 21) { return $out }
        $split = Split-DailyBars $bars
        $hist  = @($split.History)
        if ($hist.Count -lt 20) { return $out }
        $high20 = (@($hist | Select-Object -Last 20) | Measure-Object -Property High -Maximum).Maximum
        $atr    = Get-ATR $hist 14
        $price  = [double]$split.Current.Close
        if ($atr -gt 0)    { $out.extension_atr      = [Math]::Round(($price - $high20) / $atr, 2) }
        if ($high20 -gt 0) { $out.pct_above_20d_high = [Math]::Round(($price - $high20) / $high20 * 100.0, 2) }
    } catch {}
    return $out
}
function Add-AggrExtension([hashtable]$rec, $bars) {
    if ($rec.ContainsKey('extension_atr')) { return }
    $x = Get-AggrExtension $bars
    $rec.extension_atr = $x.extension_atr; $rec.pct_above_20d_high = $x.pct_above_20d_high
}

# A gate that fails AFTER the signal was re-priced from the live quote is
# reported as STALE_SIGNAL (the original gate kept in rec.gate).
function Get-AggrGateSkip($live, [string]$gate, [hashtable]$rec) {
    if ($null -ne $live -and $live.Action -eq "REPRICED") { $rec.gate = $gate; return "STALE_SIGNAL" }
    return $gate
}

# Ownership: aggr live stock entries use client_order_id prefix AGSW_; calls use
# SWCALL. Legacy bot entries keep BRKOUT/PULLBK/... . Used so legacy-held stocks
# do not consume aggr max_stock_positions / max_positions slots.
function Test-AggrOwnedCoid([string]$coid) {
    if (-not $coid) { return $false }
    $tag = ($coid -split '_')[0]
    return ($tag -eq 'AGSW' -or $tag -eq 'SWCALL')
}
# Returns hashtable {symbol=$true} of symbols this module opened (AGSW/SWCALL
# orders in the lookback that filled, or partially filled and were then
# canceled/expired -- Test-OrderHasFill), or $null if the orders API failed.
function Get-AggrOwnedSymbols($cfg) {
    $lookback = (Get-Date).ToUniversalTime().AddDays(-20).ToString("yyyy-MM-ddTHH:mm:ssZ")
    $orders = Invoke-AggrApi $cfg "GET" "/v2/orders?status=all&after=$lookback&direction=desc&limit=500"
    if ($null -eq $orders) { return $null }
    $owned = @{}
    foreach ($o in @($orders)) {
        if ($null -eq $o -or -not (Test-OrderHasFill $o) -or -not $o.client_order_id) { continue }
        if (Test-AggrOwnedCoid $o.client_order_id) { $owned[$o.symbol] = $true }
    }
    # Held AGSW/SWCALL positions whose entry is older than the 20-day window stay aggr-owned.
    $owned = Add-OlderOwnedSymbols $cfg $owned `
        { param($coid) Test-AggrOwnedCoid $coid } `
        { param($c, $m, $p) Invoke-AggrApi $c $m $p }
    return $owned
}

# Legacy management filter: stocks the legacy ladder / time-stop / fill-repair
# may act on. Excludes us_option (SWCALL) and AGSW-owned symbols so each
# position has exactly one owner (legacy OR aggr, never both). When
# $aggrOwnedSyms is $null (orders API failed), returns @() -- existing GTC
# stops keep protecting; do not guess. AGSW/SWCALL stay in $MY_ENTRY_PREFIXES
# for journal sync, pages, and foreign-bot scoping; this filter is only for
# legacy exit/management loops.
function Select-LegacyManagedPositions($myAllPositions, $aggrOwnedSyms) {
    if ($null -eq $aggrOwnedSyms) { return @() }
    return @($myAllPositions | Where-Object {
        $_ -and $_.asset_class -ne "us_option" -and -not $aggrOwnedSyms.ContainsKey($_.symbol)
    })
}

# Slots + heat source. Dry run: shadow book only, shadow stocks booked as stock
# risk (qty x |entry - stop|), shadow calls at their premium (risk_usd).
# Live: heat from the full live book (legacy + aggr); stock/call SLOT counts
# only for aggr-owned positions. $aggrOwnedSyms: hashtable of AGSW/SWCALL
# symbols, or $null when ownership is unknown (conservative: count all stocks
# toward slots so we do not over-open on top of unresolved legacy risk).
function Get-AggrSlotBook($cfg, $state, $myPositions, [bool]$dry, $aggrOwnedSyms = $null) {
    $items = @(); $sc = 0; $cc = 0
    if ($dry) {
        foreach ($s in @($state.aggr_shadow_open)) {
            if ($null -eq $s) { continue }
            if ($s.kind -eq 'call') { $cc++; $items += @{ Kind = 'call'; MarketValue = [double]$s.risk_usd }; continue }
            $sc++
            $side = if ($s.side -eq 'sell') { 'short' } else { 'long' }
            $items += @{ Kind = 'stock'; Side = $side; Qty = [double]$s.qty; Entry = [double]$s.entry; Stop = [double]$s.stop }
        }
    } else {
        foreach ($p in @($myPositions)) {
            if ($null -eq $p) { continue }
            if ($p.asset_class -eq "us_option") {
                # myPositions options are already ownership-filtered (SWCALL in MY_ENTRY_PREFIXES).
                $cc++; $items += @{ Kind = 'call'; MarketValue = [double]$p.market_value }; continue
            }
            $legs = Get-LiveExitLegs $cfg $p
            $items += @{ Kind = 'stock'; Side = $p.side; Qty = [double]$p.qty; Entry = [double]$p.avg_entry_price; Stop = [double]$legs.stop }
            $isAggr = if ($null -eq $aggrOwnedSyms) { $true } else { [bool]$aggrOwnedSyms.ContainsKey($p.symbol) }
            if ($isAggr) { $sc++ }
        }
    }
    return [pscustomobject]@{ StockCount = $sc; CallCount = $cc; HeatItems = $items }
}

# Extension gate (v1.2): BRKOUT more than max_extension_atr ATR above the prior
# 20-day high is skipped as EXTENSION. 0/absent = off. Unknown extension = pass.
function Test-AggrExtensionGate($ext, $a) {
    if ($null -eq $a.max_extension_atr -or [double]$a.max_extension_atr -le 0) { return $true }
    if ($null -eq $ext) { return $true }
    return ([double]$ext -le [double]$a.max_extension_atr)
}

# VIX panic filter (approved by Armin 2026-11-29). When the PRIOR VIX daily close
# is >= aggr.vix_panic_threshold (default 30) and aggr.vix_panic_enabled is not
# false: (1) no new short entries; (2) in a BEAR regime long setups are evaluated
# (signal engine sees NEUTRAL) and sized at NEUTRAL half size x the existing VIX
# size cut. Every other gate is unchanged. Prior close unavailable => OFF.
# Rollback: set aggr.vix_panic_enabled = false.
function Get-AggrVixPanic($a, $regime, $priorVix) {
    $enabled = -not ($null -ne $a -and $null -ne $a.vix_panic_enabled -and -not [bool]$a.vix_panic_enabled)
    $th = if ($null -ne $a -and $null -ne $a.vix_panic_threshold -and [double]$a.vix_panic_threshold -gt 0) { [double]$a.vix_panic_threshold } else { 30.0 }
    $close = if ($null -ne $priorVix -and $null -ne $priorVix.Close) { [double]$priorVix.Close } else { $null }
    $active = ($enabled -and $null -ne $close -and $close -ge $th)
    $bear = ([string]$regime.Regime -eq "BEAR")
    $vm = if ($null -ne $regime.VixMult) { [double]$regime.VixMult } else { 1.0 }
    return [pscustomobject]@{
        Enabled = $enabled; Active = $active; Threshold = $th; PriorClose = $close
        PriorDate = $(if ($null -ne $priorVix) { $priorVix.Date } else { $null })
        SignalRegime = $(if ($active -and $bear) { "NEUTRAL" } else { [string]$regime.Regime })
        BearLongSizeMult = [Math]::Round(0.50 * $vm, 3)
        LongsInBear = ($active -and $bear)
    }
}

# Net same-direction exposure cap (approved by Armin 2026-12-01). Before a new AGSW
# STOCK entry, net exposure = (long market value - short market value) / equity, from
# the current stock book plus pending (unfilled) entry orders. A new entry may not push
# net exposure in ITS OWN direction beyond aggr.net_exposure_cap_pct (default 40) of
# equity: room = cap% x equity - side x net; shares are SIZED DOWN to fit the room and
# the entry is BLOCKED when not even one share fits (this is exactly the rule that was
# backtested as "Net-direction cap 40%"). An entry in the opposite direction (one that
# reduces |net|) has room > cap and is not limited. Existing positions are never closed
# or resized. Calls (SWCALL) are not counted or limited. Exposure unavailable => cap OFF
# (fail-open, logged). Absent/false flag => OFF, behaviour identical to before.
# Rollback: set aggr.net_exposure_cap_enabled = false.
function Get-AggrNetCapCfg($a) {
    $en  = ($null -ne $a -and $null -ne $a.net_exposure_cap_enabled -and [bool]$a.net_exposure_cap_enabled)
    $pct = if ($null -ne $a -and $null -ne $a.net_exposure_cap_pct -and [double]$a.net_exposure_cap_pct -gt 0) { [double]$a.net_exposure_cap_pct } else { 40.0 }
    return [pscustomobject]@{ Enabled = $en; CapPct = $pct }
}

# Pure. $positions: Alpaca positions (stocks counted; us_option skipped; sign from side).
# $openOrders: Alpaca open orders fetched with nested=true ($null/empty = none pending). Pending entries = top-level, non-option orders that are
# still working (new/accepted/pending_new/partially_filled), whose side does not close an
# existing position, valued at limit_price x REMAINING qty (filled part is already in the
# positions). Returns @{ Long; Short; Net; PendingLong; PendingShort } in dollars.
function Get-AggrNetExposure($positions, $openOrders) {
    $long = 0.0; $short = 0.0; $pl = 0.0; $ps = 0.0; $held = @{}
    foreach ($p in @($positions)) {
        if ($null -eq $p -or $p.asset_class -eq "us_option") { continue }
        $mv = 0.0
        if ($null -ne $p.market_value -and [double]$p.market_value -ne 0) { $mv = [Math]::Abs([double]$p.market_value) }
        elseif ($null -ne $p.qty -and $null -ne $p.current_price) { $mv = [Math]::Abs([double]$p.qty * [double]$p.current_price) }
        if ($p.side -eq "short") { $short += $mv; $held[$p.symbol] = "short" } else { $long += $mv; $held[$p.symbol] = "long" }
    }
    $working = @("new", "accepted", "pending_new", "partially_filled")
    foreach ($o in @($openOrders)) {
        if ($null -eq $o -or $o.asset_class -eq "us_option") { continue }
        if ($o.status -and ($working -notcontains [string]$o.status)) { continue }
        $side = [string]$o.side
        if ($side -ne "buy" -and $side -ne "sell") { continue }
        # an order closing an existing position is an exit, not new exposure
        if ($held.ContainsKey($o.symbol) -and (($held[$o.symbol] -eq "long" -and $side -eq "sell") -or ($held[$o.symbol] -eq "short" -and $side -eq "buy"))) { continue }
        $rem = [double]$o.qty - $(if ($null -ne $o.filled_qty) { [double]$o.filled_qty } else { 0.0 })
        if ($rem -le 0) { continue }
        $px = if ($null -ne $o.limit_price -and [double]$o.limit_price -gt 0) { [double]$o.limit_price } else { 0.0 }
        if ($px -le 0) { continue }
        if ($side -eq "buy") { $pl += $rem * $px } else { $ps += $rem * $px }
    }
    return [pscustomobject]@{ Long = [Math]::Round($long + $pl, 2); Short = [Math]::Round($short + $ps, 2)
                              Net = [Math]::Round(($long + $pl) - ($short + $ps), 2)
                              PendingLong = [Math]::Round($pl, 2); PendingShort = [Math]::Round($ps, 2) }
}

# Pure decision. $netUsd = long - short notional (signed). $side = 'buy'|'sell'.
# Action: OFF (disabled) | UNAVAILABLE (no exposure/equity => allowed, fail-open) |
#         ALLOW (fits) | SIZE_DOWN (fewer shares fit) | BLOCK (no share fits).
function Get-AggrNetCapDecision($a, $netUsd, [double]$equity, [string]$side, [double]$entry, [int]$shares) {
    $c = Get-AggrNetCapCfg $a
    $r = [ordered]@{ Action = "OFF"; Shares = $shares; CapPct = $c.CapPct; NetPct = $null; RoomUsd = $null; Side = $side }
    if (-not $c.Enabled) { return [pscustomobject]$r }
    if ($null -eq $netUsd -or $equity -le 0 -or $entry -le 0) { $r.Action = "UNAVAILABLE"; return [pscustomobject]$r }
    $net = [double]$netUsd
    $dir = if ($side -eq "buy") { 1.0 } else { -1.0 }
    $room = ($c.CapPct / 100.0) * $equity - $dir * $net
    $r.NetPct = [Math]::Round($net / $equity * 100.0, 2); $r.RoomUsd = [Math]::Round($room, 2)
    $fit = [int][Math]::Floor([Math]::Max(0.0, $room) / $entry)
    if ($fit -ge $shares) { $r.Action = "ALLOW" }
    elseif ($fit -ge 1)   { $r.Action = "SIZE_DOWN"; $r.Shares = $fit }
    else                  { $r.Action = "BLOCK"; $r.Shares = 0 }
    return [pscustomobject]$r
}

# Dry run: exposure from the SHADOW book only (same isolation rule as slots/heat).
function Get-AggrShadowNetExposure($state) {
    $long = 0.0; $short = 0.0
    foreach ($s in @($state.aggr_shadow_open)) {
        if ($null -eq $s -or $s.kind -eq 'call') { continue }
        $v = [Math]::Abs([double]$s.qty * [double]$s.entry)
        if ($s.side -eq 'sell') { $short += $v } else { $long += $v }
    }
    return [pscustomobject]@{ Long = [Math]::Round($long, 2); Short = [Math]::Round($short, 2); Net = [Math]::Round($long - $short, 2) }
}

function Get-AggrSetupsFirstMode($a) {
    $raw = $null
    if ($null -ne $a -and $null -ne $a.setups_first_mode) { $raw = [string]$a.setups_first_mode }
    $m = if ($raw) { $raw.Trim().ToLower() } else { "shadow" }
    if ($m -in @("off", "shadow")) { return $m }
    return "shadow"
}

function Get-SimpleSetupScore($cand) {
    # Drop the double-counted activity points (RVOL, gap, change, premarket).
    if ($null -eq $cand) { return 0.0 }
    $score = 0.0
    if ($null -ne $cand.Score) { $score = [double]$cand.Score }
    if ($cand.Points) {
        foreach ($k in @("S021", "S022", "S024", "S028")) {
            if ($cand.Points.$k) { $score -= [double]$cand.Points.$k }
            elseif ($cand.Points[$k]) { $score -= [double]$cand.Points[$k] }
        }
    }
    return [Math]::Round($score, 2)
}

function Select-SetupsFirstPick($validRows) {
    $rows = @($validRows | Where-Object { $_ })
    if ($rows.Count -eq 0) { return $null }
    return @($rows | Sort-Object @{Expression="Tier";Ascending=$true}, @{Expression="Score";Descending=$true}, @{Expression="Sym";Ascending=$true})[0]
}

function Select-LiveOrderPick($watch, $validBySym) {
    foreach ($sym in @($watch)) {
        if ($sym -and $validBySym.ContainsKey($sym)) { return $validBySym[$sym] }
    }
    return $null
}

function Select-RandomSetupPick($validRows, [string]$seed) {
    $rows = @($validRows | Where-Object { $_ } | Sort-Object Sym)
    if ($rows.Count -eq 0) { return $null }
    $h = 0
    foreach ($ch in ([string]$seed).ToCharArray()) { $h = (($h * 33) + [int]$ch) -band 0x7fffffff }
    return $rows[$h % $rows.Count]
}

function Write-AggrSetupsFirstShadow($rec) {
    $path = $script:AggrSetupsFirstShadowPath
    $dir = Split-Path -Parent $path
    if ($dir -and -not (Test-Path $dir)) {
        try { New-Item -ItemType Directory -Path $dir -Force | Out-Null } catch { return }
    }
    try {
        ($rec | ConvertTo-Json -Compress -Depth 8) | Add-Content -Path $path -Encoding utf8
    } catch {
        Write-Host ("  [AGGR][SETUPS-FIRST][SHADOW] could not write shadow file: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
    }
}

# Shadow only. Checks valid setups on every eligible screener name, ranks those
# setups, and logs the pick versus the live watchlist order. Does not change
# $watch, scores, or orders.
function Invoke-AggrSetupsFirstShadow($cfg, $state, $regime, $spyDaily, $watch) {
    $a = Get-AggrCfg $cfg
    $mode = Get-AggrSetupsFirstMode $a
    if ($mode -eq "off") { return $null }
    $etToday = (Get-EasternTime).ToString("yyyy-MM-dd")
    $confFloor = if ($regime.Regime -eq "BULL") { [int]$a.conf_floor_bull } else { [int]$a.conf_floor_neutral }
    $cands = @()
    if (Get-Command Get-LastScreenerCandidates -ErrorAction SilentlyContinue) {
        try { $cands = @(Get-LastScreenerCandidates) } catch { $cands = @() }
    }
    $bySym = @{}
    foreach ($c in $cands) { if ($c -and $c.Symbol) { $bySym[[string]$c.Symbol] = $c } }
    $eligible = [System.Collections.Generic.List[string]]::new()
    foreach ($c in $cands) {
        if ($c -and $c.Symbol -and -not $eligible.Contains([string]$c.Symbol)) { $eligible.Add([string]$c.Symbol) }
    }
    foreach ($sym in @($watch)) {
        if ($sym -and -not $eligible.Contains($sym)) { $eligible.Add($sym) }
    }

    $valid = @()
    $validBySym = @{}
    foreach ($sym in $eligible) {
        if ($INDEX_ANCHORS -contains $sym) { continue }
        if ($LEVERAGED_BLOCKLIST -contains $sym) { continue }
        $bars = $null
        try { $bars = Get-DailyBars $cfg $sym } catch { $bars = $null }
        if ($null -eq $bars -or @($bars).Count -lt 60) { continue }
        $sig = $null
        try { $sig = Get-SwingBestSignal $cfg $sym $bars ([string]$regime.Regime) $spyDaily } catch { $sig = $null }
        if ($null -eq $sig) { continue }
        if ([int]$sig.Confidence -lt $confFloor) { continue }
        $cand = $bySym[$sym]
        $row = [pscustomobject]@{
            Sym = $sym
            Tier = $(if ($cand -and $cand.Tier) { [int]$cand.Tier } else { 3 })
            Score = $(if ($cand -and $null -ne $cand.Score) { [double]$cand.Score } else { 0.0 })
            SimpleScore = (Get-SimpleSetupScore $cand)
            Setup = [string]$sig.Strategy
            Conf = [int]$sig.Confidence
            Side = [string]$sig.Side
        }
        $valid += $row
        $validBySym[$sym] = $row
    }

    $livePick = Select-LiveOrderPick $watch $validBySym
    $setupsPick = Select-SetupsFirstPick $valid
    $simplePick = $null
    if (@($valid).Count -gt 0) {
        $simplePick = @($valid | Sort-Object @{Expression="SimpleScore";Descending=$true}, @{Expression="Sym";Ascending=$true})[0]
    }
    $randPick = Select-RandomSetupPick $valid $etToday
    $liveSym = if ($livePick) { $livePick.Sym } else { "" }
    $setupSym = if ($setupsPick) { $setupsPick.Sym } else { "" }
    Write-Host ("  [AGGR][SETUPS-FIRST][SHADOW] live={0} setups_first={1} simple={2} random={3} valid={4} -- live selection unchanged" -f `
        $(if ($liveSym) { $liveSym } else { "-" }),
        $(if ($setupSym) { $setupSym } else { "-" }),
        $(if ($simplePick) { $simplePick.Sym } else { "-" }),
        $(if ($randPick) { $randPick.Sym } else { "-" }),
        @($valid).Count) -ForegroundColor DarkCyan

    $rec = [ordered]@{
        ts = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        et_date = $etToday
        type = "SETUPS_FIRST_SHADOW"
        mode = $mode
        regime = [string]$regime.Regime
        live_pick = $liveSym
        setups_first_pick = $setupSym
        simple_score_pick = $(if ($simplePick) { $simplePick.Sym } else { "" })
        random_pick = $(if ($randPick) { $randPick.Sym } else { "" })
        differed = ($liveSym -ne $setupSym)
        valid = @($valid | ForEach-Object {
            [ordered]@{ sym = $_.Sym; tier = $_.Tier; score = $_.Score; simple_score = $_.SimpleScore; setup = $_.Setup; conf = $_.Conf; side = $_.Side }
        })
        note = "shadow only: live watchlist order and entries unchanged"
    }
    Write-AggrSetupsFirstShadow $rec
    return [pscustomobject]$rec
}

function Invoke-AggrEntries($cfg, $state, $regime, $spyDaily, [double]$equity, [double]$bp, $myPositions, $allPositions, $workingOrderSyms) {
    $a = Get-AggrCfg $cfg; $dry = Test-AggrDryRun $cfg
    $etToday = (Get-EasternTime).ToString("yyyy-MM-dd")
    if ($state.aggr_day -ne $etToday) { $state.aggr_day = $etToday; $state.aggr_trades_today = 0 }

    $dd = Get-AggrDdState $equity $a ([bool]$state.aggr_halted)
    if ($dd.Unavailable -and -not $state.aggr_halted) { Write-Host "  [AGGR][DD] equity unavailable -- no entries this scan (halt NOT latched)" -ForegroundColor Yellow }
    if ($dd.Halted -and -not $dd.Unavailable -and -not $state.aggr_halted) { $state.aggr_halted = $true; Write-Host "  [AGGR][HALT] equity <= floor -- no new aggressive entries until manual reset" -ForegroundColor Red }

    # Heat from live book (+ simulated dry-run entries today)
    $heatItems = @()
    $stockCount = 0; $callCount = 0
    # FIX v1.2: in dry run, slots and heat come from the SHADOW book only.
    # Live (v1.2 go-live): heat includes legacy-held stocks; stock slots count
    # only AGSW/SWCALL-owned positions so legacy does not eat the 10 slots.
    $aggrOwned = $null
    if (-not $dry) {
        $aggrOwned = Get-AggrOwnedSymbols $cfg
        # $null (orders API failed) => Get-AggrSlotBook counts all stocks (conservative).
    }
    $book = Get-AggrSlotBook $cfg $state $myPositions $dry $aggrOwned
    $stockCount = $book.StockCount; $callCount = $book.CallCount
    $heat = Get-AggrHeat $book.HeatItems

    $opusSyms = Get-AggrOpusUnderlyings $allPositions
    $watch = if (@($state.aggr_watchlist).Count -gt 0) { @($state.aggr_watchlist) } else { @($state.active_watchlist) }
    try { $null = Invoke-AggrSetupsFirstShadow $cfg $state $regime $spyDaily $watch }
    catch { Write-Host ("  [AGGR][SETUPS-FIRST][SHADOW] error: {0} -- live selection unchanged" -f $_.Exception.Message) -ForegroundColor Yellow }
    $confFloor = if ($regime.Regime -eq "BULL") { [int]$a.conf_floor_bull } else { [int]$a.conf_floor_neutral }
    $priorVix = $null
    if ($null -eq $a.vix_panic_enabled -or [bool]$a.vix_panic_enabled) {
        if (Get-Command Get-VIXPriorClose -ErrorAction SilentlyContinue) { try { $priorVix = Get-VIXPriorClose } catch { $priorVix = $null } }
    }
    $panic = Get-AggrVixPanic $a $regime $priorVix
    $sigRegime = $panic.SignalRegime
    if ($panic.Active) {
        $what = if ($panic.LongsInBear) { "longs allowed in BEAR at {0}x (NEUTRAL 0.50 x VIX cut)" -f $panic.BearLongSizeMult } else { "longs follow normal {0} rules" -f $regime.Regime }
        Write-Host ("  [AGGR][VIX-PANIC] ACTIVE: prior VIX close {0:F2} ({1}) >= {2} -- new shorts BLOCKED; {3}" -f $panic.PriorClose, $panic.PriorDate, $panic.Threshold, $what) -ForegroundColor Yellow
    } elseif ($panic.Enabled -and $null -eq $panic.PriorClose) {
        Write-Host "  [AGGR][VIX-PANIC] prior VIX close unavailable -- filter OFF (normal rules)" -ForegroundColor DarkGray
    }
    # Net exposure cap: one exposure snapshot per scan (live: positions + open orders; dry run: shadow book).
    $netCap = Get-AggrNetCapCfg $a
    $netUsd = $null
    if ($netCap.Enabled) {
        try {
            if ($dry) { $netUsd = (Get-AggrShadowNetExposure $state).Net }
            else {
                # NB: Invoke-AlpacaApi returns $null for BOTH an API error and an empty list, so a $null here is
                # read as "no pending entry orders" (the common case); a thrown error => unavailable (fail-open).
                $ooNet = Invoke-AggrApi $cfg "GET" "/v2/orders?status=open&nested=true&limit=500"
                $netUsd = (Get-AggrNetExposure $allPositions $ooNet).Net
            }
        } catch { $netUsd = $null }
        if ($null -eq $netUsd -or $equity -le 0) {
            $netUsd = $null
            Write-Host "  [AGGR][NET-CAP] exposure unavailable -- cap OFF this scan (normal rules)" -ForegroundColor DarkGray
        } else {
            Write-Host ("  [AGGR][NET-CAP] net exposure {0:+0.0;-0.0}% of equity (cap {1}% same-direction){2}" -f ($netUsd / $equity * 100.0), $netCap.CapPct,
                $(if ($netUsd / $equity * 100.0 -le -$netCap.CapPct) { " -- new SHORTS blocked until net short < cap" } elseif ($netUsd / $equity * 100.0 -ge $netCap.CapPct) { " -- new LONGS blocked until net long < cap" } else { "" })) -ForegroundColor Yellow
        }
    }
    $entered = $false
    $allSyms = @{}; foreach ($p in @($allPositions)) { if ($p) { $allSyms[$p.symbol] = $true } }
    $dryEnteredSyms = @(@($state.aggr_shadow_open) | ForEach-Object { $_.sym })

    foreach ($sym in $watch) {
        $rec = @{ sym = $sym; regime = $regime.Regime; dd_pct = $dd.DdPct; dd_tier = $dd.Tier; heat_before = $heat; dry_run = $dry }
        if ($panic.Active) { $rec.vix_panic = $true; $rec.vix_prior_close = $panic.PriorClose }
        $skip = $null
        if ($dd.Halted)                                  { $skip = "HALT" }
        elseif ($INDEX_ANCHORS -contains $sym)           { $skip = "INDEX_ANCHOR" }
        elseif ($LEVERAGED_BLOCKLIST -contains $sym)     { $skip = "LEVERAGED" }
        elseif ((Get-AggrLeveragedExtraMode $a) -eq "live" -and $LEVERAGED_BLOCKLIST_EXTRA -contains $sym) { $skip = "LEVERAGED" }
        elseif ($opusSyms.ContainsKey($sym))             { $skip = "OPUS_CONFLICT" }
        elseif ($allSyms.ContainsKey($sym) -or $workingOrderSyms.ContainsKey($sym) -or $dryEnteredSyms -contains $sym) { $skip = "HELD_OR_WORKING" }
        elseif ($entered)                                { $skip = "ONE_PER_SCAN" }
        elseif ([int]$state.aggr_trades_today -ge [int]$a.max_trades_per_day) { $skip = "TRADES_PER_DAY" }
        elseif ([int]$state.losses -ge [int]$a.max_losses_per_day) { $skip = "DAILY_LOSS_CAP" }
        elseif ([double]$state.equity_at_open -gt 0 -and ((($equity - [double]$state.equity_at_open) / [double]$state.equity_at_open) * 100.0) -le [double]$a.max_daily_drawdown_pct) { $skip = "DAILY_DD" }
        elseif (($stockCount + $callCount) -ge [Math]::Min([int]$a.max_positions, $dd.MaxPositions)) { $skip = "MAX_POS" }
        if ($null -eq $skip) {
            $mem = Get-TickerMemoryInfo $sym
            if ($mem -and [int]$mem.trades -ge 5 -and [double]$mem.score -le 0.3) { $skip = "MEMORY" }
            elseif ($mem -and [int]$mem.consecutive_losses -ge 1 -and $mem.last_trade -and (Get-WeekdayCount ([datetime]::Parse($mem.last_trade).ToUniversalTime()) ([datetime]::UtcNow)) -lt 5) { $skip = "COOLDOWN" }
            elseif ($cfg.earnings_enabled -and (Test-EarningsBlackout $sym ([int]$cfg.earnings_blackout_days))) {
                $skip = if (-not (Test-EarningsCalendarHealthy ([int]$cfg.earnings_blackout_days))) { "EARNINGS_DATA_STALE" } else { "EARNINGS" }
            }
        }
        $sig = $null; $bars = $null; $rs = $null
        if ($null -eq $skip) {
            $bars = Get-DailyBars $cfg $sym
            if ($null -eq $bars -or $bars.Count -lt 60) { $skip = "NO_DATA" }
            else {
                $sig = Get-SwingBestSignal $cfg $sym $bars $sigRegime $spyDaily
                if ($panic.Active -and $null -ne $sig -and $sig.Side -eq "sell") { $rec.setup = $sig.Strategy; $rec.conf = $sig.Confidence; $sig = $null; $skip = "VIX_PANIC_NO_SHORT" }
                elseif ($panic.LongsInBear -and $null -eq $sig) {
                    # Log the short the BEAR engine would have taken (the filter's block), else NO_SETUP.
                    $bs = Get-SwingBestSignal $cfg $sym $bars $regime.Regime $spyDaily
                    if ($null -ne $bs -and $bs.Side -eq "sell") { $rec.setup = $bs.Strategy; $rec.conf = $bs.Confidence; $skip = "VIX_PANIC_NO_SHORT" }
                }
                if ($null -eq $sig) { if ($null -eq $skip) { $skip = "NO_SETUP" } }
                else {
                    $rs = Get-RelativeStrength $bars $spyDaily 20
                    $rec.setup = $sig.Strategy; $rec.conf = $sig.Confidence; $rec.rs = [Math]::Round([double]$rs, 2)
                    if ($sig.Strategy -eq "BRKOUT") { Add-AggrExtension $rec $bars }   # every BRKOUT line from here on
                    if ([int]$sig.Confidence -lt $confFloor) { $skip = "CONF_FLOOR" }
                    elseif ($sig.Strategy -eq "BRKOUT" -and -not (Test-AggrExtensionGate $rec.extension_atr $a)) { $skip = "EXTENSION" }
                }
            }
        }
        if ($null -ne $skip) { $rec.skip_reason = $skip; Write-AggrSkip $rec; continue }

        # Stale-signal guard (same as legacy): re-price from the live quote (GET only).
        $live = Update-SignalForLivePrice $cfg $sym $bars $sigRegime $spyDaily $sig
        $rec.live_check = $live.Action; $rec.live_mid = $live.Mid; $rec.drift_pct = $live.DriftPct
        $rec.quote_spread_pct = $live.SpreadPct; $rec.quote_age_sec = $live.AgeSec
        if ($live.Action -eq "STALE_SIGNAL") { $rec.skip_reason = "STALE_SIGNAL"; $rec.stale_reason = $live.Reason; Write-AggrSkip $rec; continue }
        if ($live.Action -eq "REPRICED") {
            $rec.signal_entry = $sig.Entry; $sig = $live.Signal
            $rec.conf = $sig.Confidence
            if ([int]$sig.Confidence -lt $confFloor) {
                $rec.skip_reason = "STALE_SIGNAL"; $rec.stale_reason = "repriced conf {0} < floor {1}" -f $sig.Confidence, $confFloor
                Write-AggrSkip $rec; continue
            }
        }

        # Instrument
        $edge = 1.0
        if (Test-AggrAvgRSizingOn $a) {
            $er = Get-AggrAvgREdge $a $sig.Strategy ([string]$regime.Regime)
            $edge = [double]$er.Mult
            $rec.edge = @{ bucket = $er.Bucket; n = $er.N; avg_r = $er.AvgR; mult = $edge }
            Write-Host ("  [AGGR][EDGE] {0,-6} {1} {2} bucket={3} n={4} avgR={5} mult={6}" -f $sym, $sig.Strategy, [string]$regime.Regime, $er.Bucket, $er.N, $(if ($null -ne $er.AvgR) { "{0:+0.00;-0.00}" -f [double]$er.AvgR } else { "n/a" }), $edge) -ForegroundColor DarkGray
        }
        elseif ($cfg.adaptive_sizing) { try { $edge = (Get-StrategyEdge $sig.Strategy ([string]$regime.Regime)).Mult } catch {} }
        $instrument = "stock"; $callReason = Test-AggrCallEligible $sig $regime.Regime ([double]$rs) $a $dd $callCount
        $pick = $null; $callSize = $null; $limit = 0
        if ($null -eq $callReason) {
            $chain = Get-AggrCallChain $cfg $sym $a
            $pick = Select-AggrCallContract $chain $a
            if ($null -eq $pick) { $callReason = "NO_LIQUID_CALL" }
            else {
                $earn = Test-AggrEarningsBefore $sym ([datetime]::ParseExact($pick.Expiration, "yyyy-MM-dd", $null))
                if ($null -eq $earn -or $earn) { $callReason = "EARNINGS_BEFORE_EXPIRY_OR_UNKNOWN" }
                else {
                    $limit = Get-AggrCallLimit $pick.Bid $pick.Ask 0
                    $callSize = Get-AggrCallSize $equity $limit $a $dd.Mult
                    if ($callSize.Contracts -lt 1) { $callReason = "CALL_TOO_EXPENSIVE" } else { $instrument = "call" }
                }
            }
        }
        $rec.instrument = $instrument; if ($callReason) { $rec.call_skip = $callReason }

        if ($instrument -eq "call") {
            $risk = $callSize.PremiumUsd
            if (-not (Test-AggrHeatOk $heat $risk $equity $a)) { $rec.skip_reason = (Get-AggrGateSkip $live "HEAT" $rec); Write-AggrSkip $rec; continue }
            $payload = New-AggrCallOrderPayload $pick.Occ $callSize.Contracts $limit $sym ([string]$a.call_entry_prefix)
            $rec.call_contract = @{ occ = $pick.Occ; dte = $pick.Dte; delta = $pick.Delta; bid = $pick.Bid; ask = $pick.Ask; oi = $pick.Oi; volume = $pick.Volume }
            $rec.quote_caveat = $script:AggrQuoteCaveat; $rec.feed = $a.options_feed
        } else {
            if ($stockCount -ge [int]$a.max_stock_positions) { $rec.skip_reason = "STOCK_SLOTS_FULL"; Write-AggrSkip $rec; continue }
            $regimeMult = [double]$regime.SizeMult
            if ($panic.LongsInBear -and $sig.Side -eq "buy") { $regimeMult = [double]$panic.BearLongSizeMult; $rec.vix_panic_long = $true; $rec.regime_mult = $regimeMult }
            $sz = Get-AggrStockSize -equity $equity -buyingPower $bp -entry $sig.Entry -stop $sig.Stop -a $a -edgeMult $edge -regimeMult $regimeMult -ddMult $dd.Mult
            if ($sz.Shares -lt 1) { $rec.skip_reason = (Get-AggrGateSkip $live "SIZE_ZERO" $rec); Write-AggrSkip $rec; continue }
            if ($netCap.Enabled -and $null -ne $netUsd) {
                $nc = Get-AggrNetCapDecision $a $netUsd $equity ([string]$sig.Side) ([double]$sig.Entry) ([int]$sz.Shares)
                $rec.net_cap = @{ action = $nc.Action; net_pct = $nc.NetPct; cap_pct = $nc.CapPct; room_usd = $nc.RoomUsd; shares_before = [int]$sz.Shares; shares_after = [int]$nc.Shares }
                Write-Host ("  [AGGR][NET-CAP] {0,-6} {1} {2}: {3} (net {4:+0.0;-0.0}% cap {5}% room `${6:N0} shares {7}->{8})" -f $sym, $sig.Side, $sig.Strategy, $nc.Action, $nc.NetPct, $nc.CapPct, $nc.RoomUsd, [int]$sz.Shares, $nc.Shares) -ForegroundColor $(if ($nc.Action -eq "ALLOW") { "DarkGray" } else { "Yellow" })
                if ($nc.Action -eq "BLOCK") { $rec.skip_reason = "NET_CAP"; Write-AggrSkip $rec; continue }
                if ($nc.Action -eq "SIZE_DOWN") {
                    $rps = [Math]::Abs([double]$sig.Entry - [double]$sig.Stop)
                    $sz = [pscustomobject]@{ Shares = [int]$nc.Shares; RiskPct = $sz.RiskPct; RiskUsd = [Math]::Round($nc.Shares * $rps, 2)
                                             Notional = [Math]::Round($nc.Shares * [double]$sig.Entry, 2); CappedBy = "net_cap" }
                }
            }
            $risk = $sz.RiskUsd
            if (-not (Test-AggrHeatOk $heat $risk $equity $a)) { $rec.skip_reason = (Get-AggrGateSkip $live "HEAT" $rec); $rec.risk_usd = $risk; Write-AggrSkip $rec; continue }
            $payload = New-AggrStockOrderPayload $sym $sig.Side $sz.Shares $sig.Entry $sig.Stop ([double]$a.dummy_tp_r) $sig.Strategy
            $rec.riskPct = $sz.RiskPct
        }
        if ($sig.Side -eq "buy" -and [string]$regime.Regime -eq "RANGING" -and (Get-AggrRangingLongMode $a) -eq "live") {
            # LIVE block (opt-in via aggr.ranging_long_block_mode="live"): skip the entry, place no order.
            # Placed after every other gate so it only fires for an entry that would otherwise have been placed.
            $rec.skip_reason = "RANGING_LONG_BLOCK"; $rec.instrument = $instrument
            Write-Host ("  [AGGR][RANGING-LONG] blocked {0} {1}" -f $sym, $sig.Strategy) -ForegroundColor Yellow
            Write-AggrSkip $rec; continue
        }
        if ($sig.Side -eq "buy" -and [string]$regime.Regime -eq "RANGING" -and (Get-AggrRangingLongMode $a) -eq "shadow") {
            # Shadow only (2026-12-08): log what a RANGING-long block would do; the entry proceeds unchanged.
            $rec.shadow_ranging_block = $true
            Write-Host ("  [AGGR][RANGING-LONG][SHADOW] would block {0} {1} (conf {2}) -- shadow only, entering as normal" -f $sym, $sig.Strategy, $sig.Confidence) -ForegroundColor Yellow
            Write-AggrSkip @{ sym = $sym; event = "RANGING_LONG_SHADOW"; skip_reason = "SHADOW_RANGING_LONG_BLOCK"; regime = $regime.Regime; setup = $sig.Strategy; conf = $sig.Confidence; instrument = $instrument; dry_run = $dry }
        }
        if ($sig.Side -eq "sell" -and (Get-AggrShortEntryMode $a) -eq "shadow") {
            # After every other gate (same place as S086). Log the short that would have
            # been placed, track it separately, and do not consume slots/heat/daily limit.
            $tpSh = if ($payload.take_profit) { [double]$payload.take_profit.limit_price } else { $null }
            $qtySh = if ($instrument -eq "call") { 0 } else { [int]$payload.qty }
            $openedAt = (Get-Date).ToUniversalTime().ToString("o")
            $rec.skip_reason = "SHADOW_SHORT_ENTRY"
            $rec.entry = [double]$sig.Entry; $rec.stop = [double]$sig.Stop; $rec.target = $tpSh
            $rec.qty = $qtySh; $rec.size = $qtySh; $rec.risk_usd = $risk; $rec.payload = $payload
            $rec.time = $openedAt; $rec.setup = $sig.Strategy
            Write-Host ("  [AGGR][SHORT-ENTRY][SHADOW] would place {0} {1} entry {2} stop {3} target {4} size {5} regime {6} -- no order" -f $sym, $sig.Strategy, $sig.Entry, $sig.Stop, $tpSh, $qtySh, $regime.Regime) -ForegroundColor Yellow
            Write-AggrSkip $rec
            $already = @(@($state.aggr_short_shadow_open) | Where-Object { $_ -and $_.sym -eq $sym }).Count -gt 0
            if (-not $already) {
                $state.aggr_short_shadow_open = @($state.aggr_short_shadow_open) + (New-AggrShadow $sym "stock" "sell" ([double]$sig.Entry) ([double]$sig.Stop) $tpSh $qtySh $risk $openedAt)
            }
            continue
        }
        $rec.risk_usd = $risk; $rec.heat_after = [Math]::Round($heat + $risk, 2); $rec.payload = $payload
        if ($dry) {
            $rec.skip_reason = "DRYRUN_ENTERED"
            Add-AggrExtension $rec $bars   # every dry-run entry, whatever the setup
            $tpSh = if ($payload.take_profit) { [double]$payload.take_profit.limit_price } else { $null }
            $state.aggr_shadow_open = @($state.aggr_shadow_open) + (New-AggrShadow $sym $instrument $sig.Side ([double]$sig.Entry) ([double]$sig.Stop) $tpSh ([int]$payload.qty) $risk ((Get-Date).ToUniversalTime().ToString("o")))
        } else {
            $res = Invoke-AggrApi $cfg "POST" "/v2/orders" ([hashtable]$payload)
            $rec.skip_reason = if ($res) { "ENTERED" } else { "ORDER_FAILED" }
            if ($res) {
                Add-JournalEntry -symbol $sym -strategy $(if ($instrument -eq "call") { [string]$a.call_entry_prefix } else { $sig.Strategy }) -side $sig.Side `
                    -entry $sig.Entry -stop $sig.Stop -qty $(if ($instrument -eq "call") { $callSize.Contracts } else { [int]$payload.qty }) `
                    -riskUsd $risk -confidence $sig.Confidence -regime $regime.Regime -reason $(if ($rec.vix_panic_long) { "{0} [VIX panic: prior close {1:F2} >= {2}, BEAR long at {3}x]" -f $sig.Reason, $panic.PriorClose, $panic.Threshold, $rec.regime_mult } else { $sig.Reason })
                if ($rec.shadow_ranging_block) { $null = Set-AggrJournalShadowTag $sym $(if ($instrument -eq "call") { [string]$a.call_entry_prefix } else { $sig.Strategy }) "shadow_ranging_block" }
                if ($instrument -eq "call") {
                    $state.aggr_calls = @($state.aggr_calls) + [pscustomobject]@{ occ = $pick.Occ; underlying = $sym; expiration = $pick.Expiration
                        opened_at = (Get-Date).ToString("o"); under_entry = $sig.Entry; stock_stop = $sig.Stop; r = [Math]::Abs($sig.Entry - $sig.Stop)
                        entry_premium = $limit; partial_done = $false }
                }
            }
        }
        Write-AggrSkip $rec
        $state.aggr_trades_today = [int]$state.aggr_trades_today + 1
        $heat = $heat + $risk; if ($instrument -eq "call") { $callCount++ } else { $stockCount++ }
        if ($instrument -ne "call" -and $null -ne $netUsd -and $null -ne $sz) { $netUsd = $netUsd + $(if ($sig.Side -eq "buy") { 1.0 } else { -1.0 }) * $sz.Shares * [double]$sig.Entry }
        $entered = $true
    }
}

# ── FLIP_BE (shorts) + RANGING-long shadow (drafted 2026-12-08, Armin approved PR) ──
# FLIP_BE: when the SPY swing regime flips OUT of BEAR (BEAR -> BULL/NEUTRAL/RANGING),
# move the stop of every AGSW-owned SHORT to breakeven (= the position's average entry
# fill), and only if that TIGHTENS risk (current stop above entry). Never loosens.
# Matches the replica rule tested in /workspace/opus-improvements-backtest/sim.py
# (FLIP_BE(shorts)): the flip is judged on CONFIRMED daily closes only (the regime of
# the last completed SPY daily bar vs the one before it), and acted on in the next
# session. Today's in-progress bar is ignored, so intraday wobbles never count.
# Modes (aggr.flip_be_mode): "off" = nothing at all (no logs, no state);
# "shadow" = log [AGGR][FLIP_BE][SHADOW] + skip-journal record, NO order calls;
# "live" = PATCH the live stop leg's stop_price to entry, log [AGGR][FLIP_BE].
# aggr.dry_run=true forces shadow. Unknown/absent value => "off".
# Fail-safe (PR #16 rules): SPY bars missing => no check and aggr_last_regime is NOT
# updated; ownership read failed => no action and aggr_last_regime NOT updated (the
# flip is re-detected next scan). Acts once per flip event: symbols already handled
# are kept in state.aggr_flip_be.done; failed/uncertain symbols are retried on later
# scans the same ET day only. A short whose price is already at/above entry is NOT
# touched (a buy stop below the market would fill/reject at once) -- logged as
# FLIP_BE_UNDERWATER; its existing stop keeps protecting it.
# Rollback: aggr.flip_be_mode = "off".

function Get-AggrFlipBeMode($a) {
    $m = if ($null -ne $a -and $null -ne $a.flip_be_mode) { ([string]$a.flip_be_mode).Trim().ToLower() } else { "off" }
    if (@("off", "shadow", "live") -contains $m) { return $m }
    return "off"
}

# New short entries: live | shadow. Absent/unknown => "shadow" (approved default).
#   shadow: after every other gate, log the would-be short and track it; no order;
#           no slots, heat, daily entry limit, daily loss, cooldown or ticker memory.
#   live:   place the short exactly as before this switch existed.
function Get-AggrShortEntryMode($a) {
    $m = if ($null -ne $a -and $null -ne $a.short_entry_mode) { ([string]$a.short_entry_mode).Trim().ToLower() } else { "shadow" }
    if ($m -eq "live") { return "live" }
    return "shadow"
}

# Extra S010 names NVDL/TSLL/MUU: live | shadow. Absent/unknown => "shadow".
#   shadow: keep them on the list; log would_block_leveraged + replacement names.
#   live:   drop them from the lists and skip entries, same as $LEVERAGED_BLOCKLIST.
function Get-AggrLeveragedExtraMode($a) {
    $m = if ($null -ne $a -and $null -ne $a.leveraged_block_extra_mode) { ([string]$a.leveraged_block_extra_mode).Trim().ToLower() } else { "shadow" }
    if ($m -eq "live") { return "live" }
    return "shadow"
}

# Hypothetical aggr watchlist with the extra S010 names removed. Used only to
# name the replacements in shadow logs; never written back to state in shadow.
function Get-AggrWatchlistWithoutLeveragedExtra($legacyList, $candidates, $a) {
    $legacy2 = @($legacyList | Where-Object { $_ -and $LEVERAGED_BLOCKLIST_EXTRA -notcontains $_ })
    $cands2 = @($candidates | Where-Object { $_ -and $LEVERAGED_BLOCKLIST_EXTRA -notcontains $_.Symbol })
    $a2 = $a | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $a2 | Add-Member -NotePropertyName leveraged_block_extra_mode -NotePropertyValue "shadow" -Force
    return Get-AggrWatchlist $legacy2 $cands2 $a2
}

function Write-AggrLeveragedExtraShadow($cfg, $state) {
    $a = Get-AggrCfg $cfg
    if ((Get-AggrLeveragedExtraMode $a) -ne "shadow") { return }
    $etToday = (Get-EasternTime).ToString("yyyy-MM-dd")
    if ([string]$state.aggr_leveraged_shadow_day -eq $etToday) { return }
    $watch = if (@($state.aggr_watchlist).Count -gt 0) { @($state.aggr_watchlist) } else { @($state.active_watchlist) }
    $blocked = @($watch | Where-Object { $LEVERAGED_BLOCKLIST_EXTRA -contains $_ })
    if ($blocked.Count -eq 0) { $state.aggr_leveraged_shadow_day = $etToday; return }
    $cands = @()
    if (Get-Command Get-LastScreenerCandidates -ErrorAction SilentlyContinue) { $cands = @(Get-LastScreenerCandidates) }
    $legacy = @($state.active_watchlist)
    $hyp = @(Get-AggrWatchlistWithoutLeveragedExtra $legacy $cands $a)
    $replacements = @($hyp | Where-Object { $watch -notcontains $_ })
    foreach ($sym in $blocked) {
        Write-Host ("  [AGGR][S010][SHADOW] would_block_leveraged {0} -- replacements: {1}" -f $sym, $(if ($replacements.Count) { $replacements -join "," } else { "(none)" })) -ForegroundColor Yellow
        Write-AggrSkip @{
            sym = $sym; event = "LEVERAGED_EXTRA_SHADOW"; skip_reason = "would_block_leveraged"
            replacements = $replacements; watchlist = $watch; watchlist_if_blocked = $hyp
            mode = "shadow"; dry_run = (Test-AggrDryRun $cfg)
        }
    }
    $state.aggr_leveraged_shadow_day = $etToday
}

# RANGING-long block modes: off | shadow | live. Absent/unknown => "off".
#   shadow: log [AGGR][RANGING-LONG][SHADOW] + skip record + journal tag, entry proceeds unchanged.
#   live:   a long entry (stock, or call -- calls are BULL-only today so they never reach RANGING)
#           in regime RANGING is skipped: skip_reason RANGING_LONG_BLOCK, [AGGR][RANGING-LONG] blocked,
#           skip-journal record, NO order. Never touches shorts or BULL/NEUTRAL/BEAR (incl. VIX-panic BEAR longs).
function Get-AggrRangingLongMode($a) {
    $m = if ($null -ne $a -and $null -ne $a.ranging_long_block_mode) { ([string]$a.ranging_long_block_mode).Trim().ToLower() } else { "off" }
    if ($m -eq "shadow" -or $m -eq "live") { return $m }
    return "off"
}

# Pure: same classification as Get-SwingRegime / the replica (prep.py), no VIX overlay.
function Get-AggrRegimeLabel([double[]]$closes) {
    if ($null -eq $closes -or $closes.Count -lt 60) { return $null }
    $e20 = Get-EMA $closes 20; $e50 = Get-EMA $closes 50
    if ($null -eq $e20 -or $null -eq $e50) { return $null }
    $c = $closes[$closes.Count - 1]
    if ($c -gt $e20 -and $e20 -gt $e50) { return "BULL" }
    if ($c -lt $e20 -and $e20 -lt $e50) { return "BEAR" }
    if ($c -gt $e50) { return "NEUTRAL" }
    return "RANGING"
}

function Get-AggrBarEtDate($t) {
    $u = ConvertTo-UtcTime $t
    if ($null -eq $u) { return $null }
    return [System.TimeZoneInfo]::ConvertTimeFromUtc($u, (Get-AggrEtZone)).Date
}

# Regime of the LAST COMPLETED SPY daily bar (bars dated before today's ET date).
# Returns @{ Date = 'yyyy-MM-dd'; Regime } or $null when data is missing/short.
function Get-AggrConfirmedRegime($spyDaily, [datetime]$etNow) {
    if ($null -eq $spyDaily) { return $null }
    $done = @($spyDaily | Where-Object { $_ -and $null -ne $_.Time -and $null -ne $_.Close -and (Get-AggrBarEtDate $_.Time) -lt $etNow.Date })
    if ($done.Count -lt 60) { return $null }
    [double[]]$closes = $done | ForEach-Object { [double]$_.Close }
    $lab = Get-AggrRegimeLabel $closes
    if ($null -eq $lab) { return $null }
    return [pscustomobject]@{ Date = (Get-AggrBarEtDate $done[-1].Time).ToString("yyyy-MM-dd"); Regime = $lab }
}

# Breakeven buy-stop for a short, on Alpaca's tick grid (>= $1: cents; < $1: 4 dp),
# rounded DOWN so the new stop is never above the entry fill.
function Get-AggrFlipBePrice([double]$entry) {
    $m = if ($entry -ge 1.0) { 100.0 } else { 10000.0 }
    return [Math]::Floor($entry * $m + 1e-9) / $m
}
function Format-AggrStopPrice([double]$p) { if ($p -ge 1.0) { return $p.ToString("F2", [cultureinfo]::InvariantCulture) } return $p.ToString("F4", [cultureinfo]::InvariantCulture) }

function Invoke-AggrFlipBe($cfg, $state, $spyDaily, $myPositions) {
    $a = Get-AggrCfg $cfg
    $mode = Get-AggrFlipBeMode $a
    $res = [ordered]@{ Mode = $mode; Action = "OFF"; Flip = $null; Results = @() }
    if ($mode -eq "off") { return [pscustomobject]$res }
    if ($mode -eq "live" -and (Test-AggrDryRun $cfg)) { $mode = "shadow"; $res.Mode = "shadow" }
    $etNow = Get-EasternTime; $etToday = $etNow.ToString("yyyy-MM-dd")
    foreach ($k in @("aggr_last_regime", "aggr_flip_be")) {
        if ($null -eq $state.PSObject.Properties[$k]) { $state | Add-Member -NotePropertyName $k -NotePropertyValue $null -Force }
    }

    $cur = Get-AggrConfirmedRegime $spyDaily $etNow
    if ($null -eq $cur) {
        Write-Host "  [AGGR][FLIP_BE] SPY daily bars unavailable -- no flip check this scan (last regime kept)" -ForegroundColor DarkGray
        $res.Action = "NO_DATA"; return [pscustomobject]$res
    }
    $newLast = [pscustomobject]@{ date = $cur.Date; regime = $cur.Regime }
    $prev = $state.aggr_last_regime
    if ($null -eq $prev -or -not [string]$prev.regime -or -not [string]$prev.date) {
        $state.aggr_last_regime = $newLast          # first run: remember, never a flip
        $res.Action = "FIRST_RUN"; return [pscustomobject]$res
    }
    $isNewClose = ([string]::CompareOrdinal($cur.Date, [string]$prev.date) -gt 0)
    if ($isNewClose -and [string]$prev.regime -eq "BEAR" -and $cur.Regime -ne "BEAR") {
        $ev0 = $state.aggr_flip_be
        if ($null -eq $ev0 -or [string]$ev0.event -ne $cur.Date) {
            $state.aggr_flip_be = [pscustomobject]@{ event = $cur.Date; from = [string]$prev.regime; to = $cur.Regime; day = $etToday; done = @() }
            Write-Host ("  [AGGR][FLIP_BE]{0} regime flip BEAR -> {1} confirmed on the {2} close (prior close {3})" -f $(if ($mode -eq "shadow") { "[SHADOW]" } else { "" }), $cur.Regime, $cur.Date, $prev.date) -ForegroundColor Yellow
        }
    }
    $ev = $state.aggr_flip_be
    if ($null -eq $ev -or [string]$ev.day -ne $etToday) {
        if ($isNewClose) { $state.aggr_last_regime = $newLast }
        $res.Action = "NO_FLIP"; return [pscustomobject]$res
    }
    $res.Flip = [string]$ev.event

    $owned = Get-AggrOwnedSymbols $cfg
    if ($null -eq $owned) {
        Write-Host "  [AGGR][FLIP_BE] ownership unavailable (orders API) -- no action this scan, retry next scan (last regime kept)" -ForegroundColor Yellow
        $res.Action = "OWNERSHIP_UNAVAILABLE"; return [pscustomobject]$res
    }
    $done = @(@($ev.done) | Where-Object { $_ })
    $out = @()
    foreach ($pos in @($myPositions)) {
        if ($null -eq $pos -or $pos.asset_class -eq "us_option" -or [string]$pos.side -ne "short") { continue }
        $sym = [string]$pos.symbol
        if (-not $owned.ContainsKey($sym) -or $done -contains $sym) { continue }
        $entry = [double]$pos.avg_entry_price; $px = [double]$pos.current_price
        if ($entry -le 0) { continue }
        $be = Get-AggrFlipBePrice $entry
        $rec = @{ sym = $sym; event = "FLIP_BE"; flip = [string]$ev.event; from = [string]$ev.from; to = [string]$ev.to; mode = $mode
                  entry = $entry; be_stop = $be; price = $px; qty = [int][Math]::Abs([double]$pos.qty) }
        $stops = @(@(Get-AggrExitOrders $cfg $sym "buy") | Where-Object { $_ -and (@("stop", "stop_limit", "stop_loss") -contains (Get-AggrOrderType $_)) -and [double]$_.stop_price -gt 0 })
        if ($stops.Count -eq 0) {
            # Uncertain (Invoke-AlpacaApi returns $null on errors AND empty lists): do nothing, retry next scan.
            Write-Host ("  [AGGR][FLIP_BE] {0,-6} no live stop leg found -- not touched (retry next scan)" -f $sym) -ForegroundColor DarkGray
            $out += [pscustomobject]@{ Sym = $sym; Outcome = "NO_STOP" }; continue
        }
        $curStop = (@($stops | ForEach-Object { [double]$_.stop_price }) | Measure-Object -Minimum).Minimum
        $rec.current_stop = $curStop
        if ($curStop -le $be) { $done += $sym; $out += [pscustomobject]@{ Sym = $sym; Outcome = "ALREADY_TIGHT" }; continue }
        if ($px -gt 0 -and $px -ge $be) {
            $rec.skip_reason = "FLIP_BE_UNDERWATER"; Write-AggrSkip $rec
            Write-Host ("  [AGGR][FLIP_BE]{0} {1,-6} price {2} >= entry {3} -- stop NOT moved (kept at {4})" -f $(if ($mode -eq "shadow") { "[SHADOW]" } else { "" }), $sym, $px, $be, $curStop) -ForegroundColor Yellow
            $done += $sym; $out += [pscustomobject]@{ Sym = $sym; Outcome = "UNDERWATER" }; continue
        }
        $targets = @($stops | Where-Object { [double]$_.stop_price -gt $be })
        if ($mode -eq "shadow") {
            $rec.skip_reason = "SHADOW_FLIP_BE"; $rec.order_ids = @($targets | ForEach-Object { [string]$_.id }); Write-AggrSkip $rec
            Write-Host ("  [AGGR][FLIP_BE][SHADOW] {0} entry {1} stop {2}->{3} (no order sent)" -f $sym, $entry, $curStop, (Format-AggrStopPrice $be)) -ForegroundColor Yellow
            $done += $sym; $out += [pscustomobject]@{ Sym = $sym; Outcome = "SHADOW" }; continue
        }
        $ok = $true; $err = $null; $newIds = @()
        foreach ($t in $targets) {
            $r = $null
            try { $r = Invoke-AggrApi $cfg "PATCH" ("/v2/orders/" + $t.id) @{ stop_price = (Format-AggrStopPrice $be) } } catch { $err = $_.Exception.Message }
            if ($r) { $newIds += [string]$r.id } else { $ok = $false }
        }
        $rec.order_ids = @($targets | ForEach-Object { [string]$_.id }); $rec.new_order_ids = $newIds
        if ($ok) {
            $rec.skip_reason = "FLIP_BE_MOVED"; Write-AggrSkip $rec
            Write-Host ("  [AGGR][FLIP_BE] {0} entry {1} stop {2}->{3}" -f $sym, $entry, $curStop, (Format-AggrStopPrice $be)) -ForegroundColor Yellow
            $done += $sym; $out += [pscustomobject]@{ Sym = $sym; Outcome = "MOVED" }
        } else {
            $rec.skip_reason = "FLIP_BE_PATCH_FAILED"; $rec.error = $err; Write-AggrSkip $rec
            Write-Host ("  [AGGR][FLIP_BE] {0,-6} stop PATCH failed ({1}) -- existing stop kept, retry next scan" -f $sym, $(if ($err) { $err } else { "no response" })) -ForegroundColor Red
            $out += [pscustomobject]@{ Sym = $sym; Outcome = "PATCH_FAILED" }
        }
    }
    $state.aggr_flip_be.done = @($done)
    $state.aggr_last_regime = $newLast
    $res.Action = "FLIP"; $res.Results = $out
    return [pscustomobject]$res
}

# Tag the journal row of an entry the RANGING-long shadow rule would have blocked.
function Set-AggrJournalShadowTag([string]$sym, [string]$strategy, [string]$field) {
    try {
        $j = Load-Journal
        $row = @($j.open) | Where-Object { $_ -and $_.symbol -eq $sym -and $_.strategy -eq $strategy } | Sort-Object opened_at -Descending | Select-Object -First 1
        if ($null -eq $row) { return $false }
        $row | Add-Member -NotePropertyName $field -NotePropertyValue $true -Force
        Save-Journal $j; return $true
    } catch { return $false }
}

# ── Shadow book (dry run): hypothetical positions + exits ────────────────────
# ROOT-CAUSE FIX (2026-10-14, AEHL): shadow entries used to live in
# state.aggr_dry_entered = {sym,kind,risk_usd} with no entry/stop/target and
# NO exit logic -- the only "exit" was the wipe at the next ET day roll. So a
# shadow name stayed "held" (slot + heat + HELD_OR_WORKING) all day after the
# market had already taken out its stop, and multi-day holds vanished at the
# day roll. Now every scan reconciles each open shadow against bars and live
# Alpaca closed orders (GET only) and books a hypothetical exit.

function New-AggrShadow([string]$sym, [string]$kind, [string]$side, [double]$entry, [double]$stop, $tp, [int]$qty, [double]$risk, [string]$openedAt) {
    # entry = the LIMIT until a bar trades through it; then entry = the simulated fill.
    return [pscustomobject]@{ sym = $sym; kind = $kind; side = $side; entry = $entry; stop = $stop
                              tp = $(if ($null -ne $tp) { [double]$tp } else { $null }); qty = $qty; risk_usd = $risk; opened_at = $openedAt
                              limit = $entry; filled = $false; filled_at = $null }
}

# Pure: when does a shadow LIMIT entry fill, and at what price. A resting limit
# only fills on a bar that trades through it; a marketable one fills at the
# market, not at the limit (AEHL: limit 29.00, real fill 26.84). So: the first
# bar strictly after opened_at whose range reaches the limit fills at
# min(limit, bar open) for a long, max(limit, bar open) for a short.
# Returns @{ Price; Time } or $null (still working).
function Get-AggrShadowFill($sh, $bars) {
    $t0 = ConvertTo-UtcTime $sh.opened_at   # zone-safe: unzoned => UTC
    $lim = if ($null -ne $sh.limit) { [double]$sh.limit } else { [double]$sh.entry }
    $long = ($sh.side -ne "sell")
    foreach ($b in @($bars | Where-Object { $_ -and (ConvertTo-UtcTime $_.Time) -gt $t0 } | Sort-Object Time)) {
        if ($long -and [double]$b.Low -le $lim)       { return [pscustomobject]@{ Price = [Math]::Min($lim, [double]$b.Open); Time = $b.Time } }
        if (-not $long -and [double]$b.High -ge $lim) { return [pscustomobject]@{ Price = [Math]::Max($lim, [double]$b.Open); Time = $b.Time } }
    }
    return $null
}

# Pure: live evidence of the entry fill -- a filled ENTRY-side order on the same
# symbol after the shadow opened, at or through the limit (AEHL: the live
# bracket limit 29.00 filled at 26.84). Preferred over the bar model, which can
# miss thin names (IEX bars skip odd-lot prints). Returns @{ Price; Time } or $null.
function Get-AggrShadowLiveFill($sh, $closedOrders) {
    $t0 = ConvertTo-UtcTime $sh.opened_at   # zone-safe: unzoned => UTC
    $lim = if ($null -ne $sh.limit) { [double]$sh.limit } else { [double]$sh.entry }
    $entrySide = if ($sh.side -eq "sell") { "sell" } else { "buy" }
    $fills = @($closedOrders | Where-Object { $_ -and $_.symbol -eq $sh.sym -and $_.status -eq "filled" -and $_.side -eq $entrySide -and $_.filled_at -and
                                               $_.filled_avg_price -and ((ConvertTo-UtcTime $_.filled_at) -gt $t0) } |
               Sort-Object { ConvertTo-UtcTime $_.filled_at })
    foreach ($f in $fills) {
        $px = [double]$f.filled_avg_price
        if ($entrySide -eq "buy" -and $px -le $lim)  { return [pscustomobject]@{ Price = $px; Time = $f.filled_at } }
        if ($entrySide -eq "sell" -and $px -ge $lim) { return [pscustomobject]@{ Price = $px; Time = $f.filled_at } }
    }
    return $null
}

# Pure: first bar strictly after opened_at that hits stop or target. Gap-aware:
# a bar opening through the stop fills at the open. Stop and target in the same
# bar => stop (conservative).
function Get-AggrShadowBarExit($sh, $bars) {
    $t0 = (ConvertTo-UtcTime $sh.opened_at)
    $long = ($sh.side -ne "sell")
    $stop = [double]$sh.stop; $tp = $sh.tp
    foreach ($b in @($bars | Where-Object { $_ -and (ConvertTo-UtcTime $_.Time) -gt $t0 } | Sort-Object Time)) {
        if ($long) {
            if ([double]$b.Low -le $stop) { return [pscustomobject]@{ Reason = "STOP"; Price = [Math]::Min($stop, [double]$b.Open); Time = $b.Time } }
            if ($null -ne $tp -and [double]$b.High -ge [double]$tp) { return [pscustomobject]@{ Reason = "TARGET"; Price = [Math]::Max([double]$tp, [double]$b.Open); Time = $b.Time } }
        } else {
            if ([double]$b.High -ge $stop) { return [pscustomobject]@{ Reason = "STOP"; Price = [Math]::Max($stop, [double]$b.Open); Time = $b.Time } }
            if ($null -ne $tp -and [double]$b.Low -le [double]$tp) { return [pscustomobject]@{ Reason = "TARGET"; Price = [Math]::Min([double]$tp, [double]$b.Open); Time = $b.Time } }
        }
    }
    return $null
}

# Pure: a filled closing order on the live account for the same symbol after the
# shadow opened, at a price at/through the shadow stop, is market evidence the
# stop traded (with real slippage). Returns @{Price;Time;OrderId} or $null.
function Get-AggrShadowLiveExit($sh, $closedOrders) {
    $t0 = (ConvertTo-UtcTime $sh.opened_at)
    $closeSide = if ($sh.side -eq "sell") { "buy" } else { "sell" }
    $fills = @($closedOrders | Where-Object { $_ -and $_.symbol -eq $sh.sym -and $_.status -eq "filled" -and $_.side -eq $closeSide -and $_.filled_at -and
                                               ((ConvertTo-UtcTime $_.filled_at) -gt $t0) } |
               Sort-Object { (ConvertTo-UtcTime $_.filled_at) })
    foreach ($f in $fills) {
        $px = [double]$f.filled_avg_price
        $through = if ($closeSide -eq "sell") { $px -le [double]$sh.stop } else { $px -ge [double]$sh.stop }
        if ($through) { return [pscustomobject]@{ Price = $px; Time = $f.filled_at; OrderId = $f.id } }
    }
    return $null
}

# Pure: decide the exit for one shadow. Live fill (real slippage) wins over the
# bar-model price when both show the stop traded; time stop after hold_days_max.
function Resolve-AggrShadowExit($sh, $bars, $closedOrders, [int]$weekdaysHeld, $a) {
    $bar  = Get-AggrShadowBarExit $sh $bars
    $live = Get-AggrShadowLiveExit $sh $closedOrders
    if ($null -ne $live -and ($null -eq $bar -or $bar.Reason -eq "STOP")) {
        return [pscustomobject]@{ Reason = "STOP"; Price = $live.Price; Source = "LIVE_FILL"; Time = $live.Time; BarPrice = $(if ($bar) { $bar.Price } else { $null }) }
    }
    if ($null -ne $bar) { return [pscustomobject]@{ Reason = $bar.Reason; Price = $bar.Price; Source = "BARS"; Time = $bar.Time; BarPrice = $bar.Price } }
    if ($weekdaysHeld -ge [int]$a.hold_days_max) {
        $last = @($bars | Sort-Object Time) | Select-Object -Last 1
        if ($last) { return [pscustomobject]@{ Reason = "TIME"; Price = [double]$last.Close; Source = "BARS"; Time = $last.Time; BarPrice = [double]$last.Close } }
    }
    return $null
}

function Get-AggrShadowPlannedR($sh) {
    if ($null -ne $sh.PSObject.Properties['limit'] -and $null -ne $sh.limit -and [double]$sh.limit -gt 0) {
        $d = [Math]::Abs([double]$sh.limit - [double]$sh.stop); if ($d -gt 0) { return $d } }
    if ([double]$sh.qty -gt 0 -and [double]$sh.risk_usd -gt 0 -and $sh.kind -ne 'call') { return [double]$sh.risk_usd / [double]$sh.qty }
    return [Math]::Abs([double]$sh.entry - [double]$sh.stop)
}

function Get-AggrShadowPnl($sh, [double]$exitPx) {
    $dir = if ($sh.side -eq "sell") { -1.0 } else { 1.0 }
    $pnl = $dir * ($exitPx - [double]$sh.entry) * [double]$sh.qty
    # R from the PLANNED stop distance (limit - stop), not fill - stop: a fill far
    # through the limit left AEHL 1c above its stop and logged -119.9R (true -0.55R).
    $r = Get-AggrShadowPlannedR $sh
    $rm = if ($r -gt 0) { $dir * ($exitPx - [double]$sh.entry) / $r } else { 0 }
    return [pscustomobject]@{ Pnl = [Math]::Round($pnl, 2); R = [Math]::Round($rm, 2) }
}

# Rebuild full shadow records for legacy {sym,kind,risk_usd} entries from the
# DRYRUN_ENTERED payloads in the skip journal.
function Convert-AggrLegacyDryEntered($state) {
    $old = @($state.aggr_dry_entered | Where-Object { $_ })
    if ($old.Count -eq 0) { return }
    $lines = @()
    if (Test-Path $script:AggrSkipJournal) {
        $lines = @(Get-Content $script:AggrSkipJournal | Where-Object { $_ -match 'DRYRUN_ENTERED' } | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ })
    }
    foreach ($o in $old) {
        if (@($state.aggr_shadow_open | Where-Object { $_.sym -eq $o.sym }).Count -gt 0) { continue }
        $l = $lines | Where-Object { $_.sym -eq $o.sym -and $_.skip_reason -eq 'DRYRUN_ENTERED' } | Select-Object -Last 1
        if ($null -eq $l -or $null -eq $l.payload) { continue }
        $p = $l.payload
        if ($o.kind -eq 'call' -or $null -eq $p.stop_loss) { continue }   # call shadows had no stock geometry recorded
        $tp = if ($p.take_profit) { [double]$p.take_profit.limit_price } else { $null }
        $state.aggr_shadow_open = @($state.aggr_shadow_open) + (New-AggrShadow $o.sym 'stock' ([string]$p.side) ([double]$p.limit_price) ([double]$p.stop_loss.stop_price) $tp ([int]$p.qty) ([double]$o.risk_usd) ([string]$l.ts))
    }
    $state.aggr_dry_entered = @()
}

# Shadows created before fill tracking carry no 'filled' flag: they were booked
# at the limit, so they are re-evaluated as working orders (limit = entry).
function Test-AggrShadowFilled($sh) { return ($null -ne $sh.PSObject.Properties['filled'] -and [bool]$sh.filled) }
function Get-AggrEtZone {
    try { return [System.TimeZoneInfo]::FindSystemTimeZoneById("Eastern Standard Time") }
    catch { return [System.TimeZoneInfo]::FindSystemTimeZoneById("America/New_York") }
}

function Update-AggrShadowBook($cfg, $state, $allPositions) {
    $a = Get-AggrCfg $cfg
    Initialize-AggrState $state
    Convert-AggrLegacyDryEntered $state
    $still = @()
    foreach ($sh in @($state.aggr_shadow_open)) {
        if ($null -eq $sh) { continue }
        $bars = @(Get-Bars $cfg $sh.sym "5Min" 1000)
        # nested=true: a bracket's stop leg is only visible under its parent; flatten.
        # No 'after' filter: legs carry the PARENT's submit time; filled_at is checked instead.
        $raw = Invoke-AggrApi $cfg "GET" ("/v2/orders?status=closed&nested=true&symbols={0}&direction=desc&limit=100" -f $sh.sym)
        $co = @(); foreach ($o in @($raw)) { if ($o) { $co += $o; foreach ($l in @($o.legs)) { if ($l) { $co += $l } } } }
        # Entry first: a shadow limit is a working order until the market trades through it.
        if (-not (Test-AggrShadowFilled $sh)) {
            if ($null -eq $sh.PSObject.Properties['limit'] -or $null -eq $sh.limit) { $sh | Add-Member -NotePropertyName limit -NotePropertyValue ([double]$sh.entry) -Force }
            $f = Get-AggrShadowLiveFill $sh $co
            $fillSrc = "LIVE_FILL"
            if ($null -eq $f) { $f = Get-AggrShadowFill $sh $bars; $fillSrc = "BARS" }
            if ($null -eq $f) {
                # Legacy cancels an unfilled entry the next ET day (Cancel-StaleEntries); so does the shadow.
                $openedEt = [System.TimeZoneInfo]::ConvertTimeFromUtc((ConvertTo-UtcTime $sh.opened_at), (Get-AggrEtZone)).ToString("yyyy-MM-dd")
                if ($openedEt -lt (Get-EasternTime).ToString("yyyy-MM-dd")) {
                    Write-AggrSkip @{ sym = $sh.sym; event = "SHADOW_EXIT"; skip_reason = "DRYRUN_EXIT"; dry_run = $true; exit_reason = "UNFILLED"
                                      limit = $sh.limit; qty = $sh.qty; pnl = 0.0; opened_at = $sh.opened_at; kind = $sh.kind }
                    continue
                }
                $still += $sh; continue
            }
            $sh | Add-Member -NotePropertyName entry -NotePropertyValue ([double]$f.Price) -Force
            $sh | Add-Member -NotePropertyName filled -NotePropertyValue $true -Force
            $sh | Add-Member -NotePropertyName filled_at -NotePropertyValue ((ConvertTo-UtcTime $f.Time).ToString("o")) -Force
            $sh | Add-Member -NotePropertyName fill_source -NotePropertyValue $fillSrc -Force
        }
        $held = Get-WeekdayCount ((ConvertTo-UtcTime $sh.opened_at)) ([datetime]::UtcNow)
        # Exits are only possible from the fill bar on.
        $shx = $sh | Select-Object *
        if ($sh.filled_at) { $shx.opened_at = (ConvertTo-UtcTime $sh.filled_at).AddSeconds(-1).ToString("o") }
        $x = Resolve-AggrShadowExit $shx $bars $co $held $a
        if ($null -eq $x) { $still += $sh; continue }
        $pp = Get-AggrShadowPnl $sh ([double]$x.Price)
        $liveHeld = @($allPositions | Where-Object { $_ -and $_.symbol -eq $sh.sym }).Count -gt 0
        Write-AggrSkip @{ sym = $sh.sym; event = "SHADOW_EXIT"; skip_reason = "DRYRUN_EXIT"; dry_run = $true; exit_reason = $x.Reason
                          source = $x.Source; limit = $sh.limit; entry = $sh.entry; filled_at = $sh.filled_at; fill_source = $sh.fill_source; stop = $sh.stop; tp = $sh.tp; qty = $sh.qty; exit_price = $x.Price
                          bar_model_price = $x.BarPrice; exit_time = [string]$x.Time; pnl = $pp.Pnl; r_multiple = $pp.R
                          kind = $sh.kind; opened_at = $sh.opened_at; live_position_still_open = $liveHeld
                          note = $(if ($sh.kind -eq 'call') { "call shadow: P&L is the stock-equivalent, not option premium" } else { $null }) }
        $closed = $sh | Select-Object *; $closed | Add-Member -NotePropertyName exit -NotePropertyValue ([double]$x.Price) -Force
        $closed | Add-Member -NotePropertyName exit_reason -NotePropertyValue $x.Reason -Force
        $closed | Add-Member -NotePropertyName pnl -NotePropertyValue $pp.Pnl -Force
        $state.aggr_shadow_closed = @(@($state.aggr_shadow_closed) + $closed | Select-Object -Last 100)
        $state.aggr_shadow_realized = [Math]::Round([double]$state.aggr_shadow_realized + $pp.Pnl, 2)
    }
    $state.aggr_shadow_open = @($still)
}

# Isolated short-shadow book: bar fill + stop/target/time only. Never reads live
# fills (no order was sent), never touches aggr_shadow_*, journal, ticker memory,
# daily loss, slots or heat.
function Update-AggrShortShadowBook($cfg, $state) {
    $a = Get-AggrCfg $cfg
    Initialize-AggrState $state
    $still = @()
    foreach ($sh in @($state.aggr_short_shadow_open)) {
        if ($null -eq $sh) { continue }
        $bars = @(Get-Bars $cfg $sh.sym "5Min" 1000)
        if (-not (Test-AggrShadowFilled $sh)) {
            if ($null -eq $sh.PSObject.Properties['limit'] -or $null -eq $sh.limit) { $sh | Add-Member -NotePropertyName limit -NotePropertyValue ([double]$sh.entry) -Force }
            $f = Get-AggrShadowFill $sh $bars
            if ($null -eq $f) {
                $openedEt = [System.TimeZoneInfo]::ConvertTimeFromUtc((ConvertTo-UtcTime $sh.opened_at), (Get-AggrEtZone)).ToString("yyyy-MM-dd")
                if ($openedEt -lt (Get-EasternTime).ToString("yyyy-MM-dd")) {
                    Write-AggrSkip @{ sym = $sh.sym; event = "SHADOW_SHORT_EXIT"; skip_reason = "SHADOW_SHORT_EXIT"; exit_reason = "UNFILLED"
                                      limit = $sh.limit; qty = $sh.qty; pnl = 0.0; opened_at = $sh.opened_at; setup_shadow = $true }
                    $closed = $sh | Select-Object *; $closed | Add-Member -NotePropertyName exit_reason -NotePropertyValue "UNFILLED" -Force
                    $closed | Add-Member -NotePropertyName pnl -NotePropertyValue 0.0 -Force
                    $state.aggr_short_shadow_closed = @(@($state.aggr_short_shadow_closed) + $closed | Select-Object -Last 100)
                    continue
                }
                $still += $sh; continue
            }
            $sh | Add-Member -NotePropertyName entry -NotePropertyValue ([double]$f.Price) -Force
            $sh | Add-Member -NotePropertyName filled -NotePropertyValue $true -Force
            $sh | Add-Member -NotePropertyName filled_at -NotePropertyValue ((ConvertTo-UtcTime $f.Time).ToString("o")) -Force
            $sh | Add-Member -NotePropertyName fill_source -NotePropertyValue "BARS" -Force
        }
        $held = 0
        if (Get-Command Get-WeekdayCount -ErrorAction SilentlyContinue) {
            $held = Get-WeekdayCount ((ConvertTo-UtcTime $sh.opened_at)) ([datetime]::UtcNow)
        }
        $shx = $sh | Select-Object *
        if ($sh.filled_at) { $shx.opened_at = (ConvertTo-UtcTime $sh.filled_at).AddSeconds(-1).ToString("o") }
        $x = Resolve-AggrShadowExit $shx $bars @() $held $a
        if ($null -eq $x) { $still += $sh; continue }
        $pp = Get-AggrShadowPnl $sh ([double]$x.Price)
        Write-AggrSkip @{ sym = $sh.sym; event = "SHADOW_SHORT_EXIT"; skip_reason = "SHADOW_SHORT_EXIT"; exit_reason = $x.Reason
                          source = $x.Source; limit = $sh.limit; entry = $sh.entry; filled_at = $sh.filled_at; fill_source = $sh.fill_source
                          stop = $sh.stop; tp = $sh.tp; qty = $sh.qty; exit_price = $x.Price
                          bar_model_price = $x.BarPrice; exit_time = [string]$x.Time; pnl = $pp.Pnl; r_multiple = $pp.R
                          opened_at = $sh.opened_at; setup_shadow = $true }
        $closed = $sh | Select-Object *; $closed | Add-Member -NotePropertyName exit -NotePropertyValue ([double]$x.Price) -Force
        $closed | Add-Member -NotePropertyName exit_reason -NotePropertyValue $x.Reason -Force
        $closed | Add-Member -NotePropertyName pnl -NotePropertyValue $pp.Pnl -Force
        $closed | Add-Member -NotePropertyName r_multiple -NotePropertyValue $pp.R -Force
        $state.aggr_short_shadow_closed = @(@($state.aggr_short_shadow_closed) + $closed | Select-Object -Last 100)
    }
    $state.aggr_short_shadow_open = @($still)
}

# Shadow pre-earnings exit. Never places, modifies, or cancels orders.
# On the last close ahead of a report, if price is within N ATR of the stop,
# log 'would close before earnings' once and write the shadow record.
function Invoke-AggrEarningsPreExitShadow($cfg, $state, $myPositions) {
    Import-EarningsRuntimeConfig
    $mode = [string]$script:EarningsPreExitMode
    if ($cfg -and $cfg.earnings_pre_exit_mode) {
        $mode = ([string]$cfg.earnings_pre_exit_mode).Trim().ToLower()
    }
    if ($mode -eq "off") { return }
    $atrMult = 2.0
    if ($null -ne $script:EarningsPreExitAtr) { $atrMult = [double]$script:EarningsPreExitAtr }
    if ($cfg -and $null -ne $cfg.earnings_pre_exit_atr) { $atrMult = [double]$cfg.earnings_pre_exit_atr }

    $etToday = (Get-EasternTime).Date
    if (-not (Get-Member -InputObject $state -Name "aggr_earn_exit_logged" -MemberType NoteProperty -ErrorAction SilentlyContinue)) {
        $state | Add-Member -NotePropertyName "aggr_earn_exit_logged" -NotePropertyValue @() -Force
    }
    $logged = @(@($state.aggr_earn_exit_logged) | Where-Object { $_ -like ($etToday.ToString("yyyy-MM-dd") + ":*") })

    foreach ($pos in @($myPositions)) {
        if ($null -eq $pos -or $pos.asset_class -eq "us_option") { continue }
        $sym = [string]$pos.symbol
        $key = $etToday.ToString("yyyy-MM-dd") + ":" + $sym
        $px = [double]$pos.current_price
        $jr = Get-AggrJournalOpen $sym
        $stop = 0.0
        if ($jr -and $jr.stop) { $stop = [double]$jr.stop }
        if ($stop -le 0) {
            try {
                $legs = Get-LiveExitLegs $cfg $pos
                if ($legs -and $legs.stop) { $stop = [double]$legs.stop }
            } catch {}
        }
        $bars = @()
        try { $bars = @(Get-DailyBars $cfg $sym) } catch { $bars = @() }
        $atr = 0.0
        if ($bars.Count -ge 15) {
            $a = Get-ATR $bars 14
            if ($null -ne $a) { $atr = [double]$a }
        }
        $side = if ([string]$pos.side -eq "short") { "short" } else { "long" }
        $info = $null
        try { $info = Resolve-SymbolEarningsDate $sym } catch { $info = $null }
        $dec = Get-EarningsPreExitDecision -symbol $sym -asOf $etToday -price $px -stop $stop -atr $atr -side $side -info $info -atrMult $atrMult

        # Follow-up after the report: record held vs closed-before for later evaluation.
        if ($info -and $info.Known -and $info.Date) {
            try {
                $rpt = [datetime]::Parse([string]$info.Date).Date
                if ($etToday -gt $rpt) {
                    $evalKey = "eval:" + $sym + ":" + $info.Date
                    if ($logged -notcontains $evalKey) {
                        Write-EarningsPreExitFollowup -symbol $sym -reportDate ([string]$info.Date) -price $px -heldOrClosed "held"
                        $logged += $evalKey
                        Write-Host ("  [AGGR][EARN-EXIT][SHADOW] {0} held through report {1} -- evaluation row written (no orders)" -f $sym, $info.Date) -ForegroundColor DarkCyan
                    }
                }
            } catch {}
        }

        if ($logged -contains $key) { continue }
        if ($dec.Reason -eq "not_last_close_ahead" -or $dec.Reason -eq "no_report_date") { continue }

        $logged += $key
        Write-EarningsPreExitShadowRecord $dec
        if ($dec.WouldClose) {
            Write-Host ("  [AGGR][EARN-EXIT][SHADOW] would close before earnings {0} {1} report {2} timing {3} room {4} ATR (limit {5}) -- shadow only, no orders" -f `
                $sym, $side, $dec.ReportDate, $dec.Timing, $dec.RoomAtr, $atrMult) -ForegroundColor Yellow
            try {
                Write-EarningsAlertRecord -Type "EARNINGS_PRE_EXIT_SHADOW" -Severity "info" -GlobalBlock $false `
                    -Reasons @("would close before earnings") -UnknownSymbols @($sym) -BlackoutDays 2
            } catch {}
            Write-AggrSkip @{ sym = $sym; event = "EARNINGS_PRE_EXIT_SHADOW"; skip_reason = "SHADOW_WOULD_CLOSE_BEFORE_EARNINGS"
                              report_date = $dec.ReportDate; timing = $dec.Timing; room_atr = $dec.RoomAtr; price = $px; stop = $stop; atr = $atr }
        } else {
            Write-Host ("  [AGGR][EARN-EXIT][SHADOW] {0} last close ahead of report {1}: {2} (room {3} ATR) -- holding, no orders" -f `
                $sym, $dec.ReportDate, $dec.Reason, $dec.RoomAtr) -ForegroundColor DarkGray
        }
    }
    $state.aggr_earn_exit_logged = @($logged | Select-Object -Unique)
}

# Single entry point called from Run-Scan.
function Invoke-AggrCycle($cfg, $state, $regime, $spyDaily, [double]$equity, [double]$bp, $myPositions, $allPositions, $workingOrderSyms, [bool]$inEntryWindow) {
    if (-not (Test-AggrEnabled $cfg)) { return }
    Initialize-AggrState $state
    $mode = if (Test-AggrDryRun $cfg) { "DRY-RUN (read-only)" } else { "LIVE (paper)" }
    Write-Host ("  [AGGR] Swing aggressive v1.1 -- {0}" -f $mode) -ForegroundColor Magenta
    if (Test-AggrDryRun $cfg) { Update-AggrShadowBook $cfg $state $allPositions }
    try { Update-AggrShortShadowBook $cfg $state }
    catch { Write-Host ("  [AGGR][SHORT-ENTRY][SHADOW] track error: {0}" -f $_.Exception.Message) -ForegroundColor Red }
    try { Write-AggrLeveragedExtraShadow $cfg $state }
    catch { Write-Host ("  [AGGR][S010][SHADOW] log error: {0}" -f $_.Exception.Message) -ForegroundColor Red }
    Invoke-AggrManage $cfg $state $myPositions $allPositions
    try { Invoke-AggrEarningsPreExitShadow $cfg $state $myPositions }
    catch { Write-Host ("  [AGGR][EARN-EXIT][SHADOW] error: {0} -- no action" -f $_.Exception.Message) -ForegroundColor Red }
    try { $null = Invoke-AggrFlipBe $cfg $state $spyDaily $myPositions }
    catch { Write-Host ("  [AGGR][FLIP_BE] error: {0} -- no action" -f $_.Exception.Message) -ForegroundColor Red }
    if ($inEntryWindow) {
        Invoke-AggrEntries $cfg $state $regime $spyDaily $equity $bp $myPositions $allPositions $workingOrderSyms
    }
}
