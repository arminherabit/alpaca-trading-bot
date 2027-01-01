# alpaca_regime.ps1
# Market regime detector -- classifies the current SPY 5-min state and returns
# a recommended position-size multiplier.
#
# A seasoned trader never trades every setup the same way. The same ORB
# breakout that's gold in a calm uptrend is a trap in a VIX spike. This module
# is the gate that tells the bot:
#   - HOW to size today (multiplier)
#   - WHETHER to take longs at all (BEAR_TREND blocks them)
#   - WHICH strategies fit the tape (RANGING favours mean-reversion, TREND
#     favours breakouts; the bot uses this hint downstream).
#
# Output regime decisions:
#   BULL_TREND  close>9EMA>20EMA AND 60-min move >  +0.20 %    size 1.00x
#   BEAR_TREND  close<9EMA<20EMA AND 60-min move <  -0.20 %    size 0.00x (skip)
#   VOLATILE    ATR% of price > 0.25  (regardless of trend)    size 0.50x
#   RANGING     |60-min move| < 0.15 % AND mixed EMAs          size 0.75x
#   NEUTRAL     everything else (transitional)                 size 0.85x

. (Join-Path $PSScriptRoot "alpaca_client.ps1")
. (Join-Path $PSScriptRoot "alpaca_indicators.ps1")

# ── VIX fetch (external fear gauge) ───────────────────────────────────────────
# VIX is a CBOE index, not an equity. Free Alpaca paper accounts don't serve
# it via /v2/stocks/snapshots, so we use Yahoo Finance's unofficial chart API
# (same pattern as our Nasdaq earnings fetch -- no key required, free, public).
#
# If Yahoo blocks us or errors, we return $null and the regime detector falls
# back to its existing intraday ATR%-based volatility measure. Nothing breaks.

function Get-VIXLevel {
    $uri = "https://query1.finance.yahoo.com/v8/finance/chart/%5EVIX?interval=1d&range=1d"
    $headers = @{
        "User-Agent" = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
        "Accept"     = "application/json"
    }
    try {
        $r = Invoke-RestMethod -Uri $uri -Method GET -Headers $headers -UseBasicParsing -TimeoutSec 5
        if ($null -ne $r -and $null -ne $r.chart -and $null -ne $r.chart.result -and `
            $r.chart.result.Count -gt 0 -and $null -ne $r.chart.result[0].meta) {
            $vix = [double]$r.chart.result[0].meta.regularMarketPrice
            if ($vix -gt 0) { return [Math]::Round($vix, 2) }
        }
    } catch {}
    return $null
}

# Prior completed VIX DAILY close (VIX panic filter, Opus AGSW). Same Yahoo
# source as Get-VIXLevel. Today's (still forming) session bar is excluded, so
# this is the last official close before today. Any failure -> $null, and the
# caller leaves the filter OFF (behaviour unchanged).
function ConvertFrom-VixDailyChart($r, [string]$etToday) {
    try {
        $res = $r.chart.result[0]
        $ts = @($res.timestamp); $cl = @($res.indicators.quote[0].close)
        try   { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById("Eastern Standard Time") }
        catch { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById("America/New_York") }
        for ($i = [Math]::Min($ts.Count, $cl.Count) - 1; $i -ge 0; $i--) {
            if ($null -eq $cl[$i] -or [double]$cl[$i] -le 0) { continue }
            $d = [System.TimeZoneInfo]::ConvertTimeFromUtc([DateTimeOffset]::FromUnixTimeSeconds([long]$ts[$i]).UtcDateTime, $tz).ToString("yyyy-MM-dd")
            if ($d -ge $etToday) { continue }   # today's partial bar (or clock skew)
            return [pscustomobject]@{ Close = [Math]::Round([double]$cl[$i], 2); Date = $d }
        }
    } catch {}
    return $null
}

function Get-VIXPriorClose {
    $uri = "https://query1.finance.yahoo.com/v8/finance/chart/%5EVIX?interval=1d&range=10d"
    $headers = @{
        "User-Agent" = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
        "Accept"     = "application/json"
    }
    try {
        try   { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById("Eastern Standard Time") }
        catch { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById("America/New_York") }
        $etToday = [System.TimeZoneInfo]::ConvertTimeFromUtc([datetime]::UtcNow, $tz).ToString("yyyy-MM-dd")
        $r = Invoke-RestMethod -Uri $uri -Method GET -Headers $headers -UseBasicParsing -TimeoutSec 5
        return (ConvertFrom-VixDailyChart $r $etToday)
    } catch {}
    return $null
}

function Get-MarketRegime($cfg) {
    $default = [pscustomobject]@{
        Regime         = "NEUTRAL"
        Volatility     = 0.0
        TrendStrength  = 0.0
        SizeMult       = 0.75
        Reason         = "Insufficient SPY data"
        PreferTrend    = $false
        PreferReversion= $false
        VIX            = $null
        HighVol        = $false
    }

    $spyBars = Get-IntradayBars $cfg "SPY" "5Min"
    # 21 bars = ~105 min after open (10:15 AM ET). Below this, 9/20 EMA isn't
    # meaningful so we return NEUTRAL with a cautious default size mult.
    if ($null -eq $spyBars -or $spyBars.Count -lt 21) { return $default }

    [double[]]$closes = $spyBars | ForEach-Object { $_.Close }
    $ema9  = Get-EMA $closes 9
    $ema20 = Get-EMA $closes 20
    $atr   = Get-ATR $spyBars 14
    if ($null -eq $ema9 -or $null -eq $ema20 -or $null -eq $atr) { return $default }

    $last = $closes[$closes.Count - 1]

    # Volatility regime -- ATR as % of price (intraday VIX proxy)
    $volPct = [Math]::Round(($atr / $last) * 100, 3)

    # Trend strength -- % move over the last hour (12 bars of 5-min)
    $startIdx   = [Math]::Max(0, $closes.Count - 12)
    $startPrice = $closes[$startIdx]
    $hourMove   = if ($startPrice -gt 0) {
        [Math]::Round((($last - $startPrice) / $startPrice) * 100, 3)
    } else { 0.0 }

    $bullAligned = ($last -gt $ema9 -and $ema9 -gt $ema20)
    $bearAligned = ($last -lt $ema9 -and $ema9 -lt $ema20)

    $regime = "NEUTRAL"; $sizeMult = 0.85; $reason = ""
    $preferTrend = $false; $preferReversion = $false

    if ($volPct -gt 0.25) {
        $regime = "VOLATILE"; $sizeMult = 0.5
        $reason = "ATR=$volPct% -- VIX-like spike, halve size"
    }
    elseif ($bearAligned -and $hourMove -lt -0.2) {
        $regime = "BEAR_TREND"; $sizeMult = 1.0
        $reason = "SPY < 9EMA < 20EMA AND -$([Math]::Abs($hourMove))%/hr -- shorts enabled, longs blocked by HTF gate"
    }
    elseif ($bullAligned -and $hourMove -gt 0.2) {
        $regime = "BULL_TREND"; $sizeMult = 1.0; $preferTrend = $true
        $reason = "SPY > 9EMA > 20EMA AND +$hourMove%/hr -- full size, prefer breakouts"
    }
    elseif ([Math]::Abs($hourMove) -lt 0.15 -and -not ($bullAligned -or $bearAligned)) {
        $regime = "RANGING"; $sizeMult = 0.75; $preferReversion = $true
        $reason = "Flat tape ($hourMove%/hr) -- favour mean-reversion, reduce size"
    }
    else {
        $regime = "NEUTRAL"; $sizeMult = 0.85
        $reason = "Mixed signals (move=$hourMove%, EMAs not aligned)"
    }

    # ── VIX overlay: external fear gauge layered on top of intraday regime ──
    # VIX measures S&P 500 30-day implied vol; spikes signal institutional
    # hedging / panic. We REDUCE size on top of the regime's own multiplier
    # whenever VIX is elevated. The HighVol flag is exposed so downstream
    # consumers (validators, dashboards) can branch on it without re-fetching.
    $vix     = Get-VIXLevel
    $highVol = $false
    if ($null -ne $vix) {
        $vixStr = "{0:F1}" -f $vix
        if ($vix -gt 40) {
            $sizeMult *= 0.25; $highVol = $true
            $reason  += " | VIX=$vixStr PANIC -- size x0.25"
        } elseif ($vix -gt 30) {
            $sizeMult *= 0.40; $highVol = $true
            $reason  += " | VIX=$vixStr HIGH -- size x0.40"
        } elseif ($vix -gt 25) {
            $sizeMult *= 0.60; $highVol = $true
            $reason  += " | VIX=$vixStr elevated -- size x0.60"
        } elseif ($vix -lt 13) {
            # Very-low VIX = complacency, often precedes a vol spike. No size
            # change, just a note in the reason so the log is honest about it.
            $reason  += " | VIX=$vixStr complacent (watch for spike)"
        } else {
            $reason  += " | VIX=$vixStr normal"
        }
        $sizeMult = [Math]::Round($sizeMult, 3)
    } else {
        $reason += " | VIX unavailable"
    }

    return [pscustomobject]@{
        Regime          = $regime
        Volatility      = $volPct
        TrendStrength   = $hourMove
        SizeMult        = $sizeMult
        Reason          = $reason
        PreferTrend     = $preferTrend
        PreferReversion = $preferReversion
        VIX             = $vix
        HighVol         = $highVol
    }
}

# ── Swing regime: SPY DAILY trend + VIX ──────────────────────────────────────
# The 5-min regime above answers "what is the tape doing this hour?" --
# irrelevant for 2-10 day holds. Swing mode asks "what is the PRIMARY trend?"
# using daily EMA20/EMA50 alignment, the same frame the swing strategies
# trade on.
#
#   BULL     close > EMA20 > EMA50           longs on, full size
#   NEUTRAL  close > EMA50, EMAs mixed       longs on, HALF size (x0.50, approved Opus rule)
#   BEAR     close < EMA20 < EMA50           shorts on, longs off
#   RANGING  everything else                 reduced size, both sides weak
#
# VIX overlay stacks the same way as intraday mode. $spyDaily is passed in
# so the bot fetches SPY dailies once and shares them with the RS calc.

function Get-SwingRegime($cfg, $spyDaily) {
    $default = [pscustomobject]@{
        Regime   = "NEUTRAL"; SizeMult = 0.50   # NEUTRAL = half size (approved Opus rule)
        Reason   = "Insufficient SPY daily data"
        VIX      = $null;     HighVol  = $false
    }
    if ($null -eq $spyDaily -or $spyDaily.Count -lt 60) { return $default }

    [double[]]$closes = $spyDaily | ForEach-Object { $_.Close }
    $ema20 = Get-EMA $closes 20
    $ema50 = Get-EMA $closes 50
    if ($null -eq $ema20 -or $null -eq $ema50) { return $default }
    $last = $closes[$closes.Count - 1]

    # Size multipliers may be overlaid by the AGSW learner. Classification
    # thresholds and the VIX panic level stay at the shipped values.
    $sizeBull = 1.0; $sizeBear = 0.75; $sizeNeutral = 0.50; $sizeRanging = 0.60
    $vixElev = 0.60; $vixHigh = 0.40; $vixPanic = 0.25
    if ($null -ne $cfg -and $null -ne $cfg.aggr) {
        if ($null -ne $cfg.aggr.regime_size_bull) { try { $sizeBull = [double]$cfg.aggr.regime_size_bull } catch {} }
        if ($null -ne $cfg.aggr.regime_size_bear) { try { $sizeBear = [double]$cfg.aggr.regime_size_bear } catch {} }
        if ($null -ne $cfg.aggr.regime_size_neutral) { try { $sizeNeutral = [double]$cfg.aggr.regime_size_neutral } catch {} }
        if ($null -ne $cfg.aggr.regime_size_ranging) { try { $sizeRanging = [double]$cfg.aggr.regime_size_ranging } catch {} }
        if ($null -ne $cfg.aggr.vix_size_elevated) { try { $vixElev = [double]$cfg.aggr.vix_size_elevated } catch {} }
        if ($null -ne $cfg.aggr.vix_size_high) { try { $vixHigh = [double]$cfg.aggr.vix_size_high } catch {} }
        if ($null -ne $cfg.aggr.vix_size_panic) { try { $vixPanic = [double]$cfg.aggr.vix_size_panic } catch {} }
    }

    $regime = "RANGING"; $sizeMult = $sizeRanging; $reason = ""
    if ($last -gt $ema20 -and $ema20 -gt $ema50) {
        $regime = "BULL"; $sizeMult = $sizeBull
        $reason = "SPY daily: close > EMA20 > EMA50 -- primary uptrend"
    } elseif ($last -lt $ema20 -and $ema20 -lt $ema50) {
        $regime = "BEAR"; $sizeMult = $sizeBear
        $reason = "SPY daily: close < EMA20 < EMA50 -- primary downtrend, shorts only"
    } elseif ($last -gt $ema50) {
        $regime = "NEUTRAL"; $sizeMult = $sizeNeutral   # approved Opus rule: half size in NEUTRAL
        $reason = "SPY daily: above EMA50, EMAs mixed -- cautious longs"
    } else {
        $reason = "SPY daily: chopping around EMA50 -- no primary trend"
    }

    $vix = Get-VIXLevel
    $highVol = $false; $vixMult = 1.0
    if ($null -ne $vix) {
        $vixStr = "{0:F1}" -f $vix
        if     ($vix -gt 40) { $vixMult = $vixPanic; $sizeMult *= $vixPanic; $highVol = $true; $reason += " | VIX=$vixStr PANIC x$vixPanic" }
        elseif ($vix -gt 30) { $vixMult = $vixHigh; $sizeMult *= $vixHigh; $highVol = $true; $reason += " | VIX=$vixStr HIGH x$vixHigh" }
        elseif ($vix -gt 25) { $vixMult = $vixElev; $sizeMult *= $vixElev; $highVol = $true; $reason += " | VIX=$vixStr elevated x$vixElev" }
        else                 { $reason += " | VIX=$vixStr normal" }
        $sizeMult = [Math]::Round($sizeMult, 3)
    } else { $reason += " | VIX unavailable" }

    return [pscustomobject]@{
        Regime = $regime; SizeMult = $sizeMult
        Reason = $reason; VIX = $vix; HighVol = $highVol
        VixMult = $vixMult   # VIX size cut alone (VIX panic filter sizes BEAR longs at 0.50 x VixMult)
    }
}
