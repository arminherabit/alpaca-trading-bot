# Alpaca REST API Client
# Covers: account, positions, orders, market data (bars + quotes)
# Set $cfg before dot-sourcing, or call Load-AlpacaConfig first.

function Load-AlpacaConfig {
    $path = Join-Path $PSScriptRoot "alpaca_config.json"
    $c    = Get-Content $path | ConvertFrom-Json
    if ($c.api_key           -eq "FROM_ENV") { $c.api_key           = "$env:ALPACA_API_KEY".Trim()    }
    if ($c.api_secret        -eq "FROM_ENV") { $c.api_secret        = "$env:ALPACA_API_SECRET".Trim() }
    if ($c.anthropic_api_key -eq "FROM_ENV") { $c.anthropic_api_key = "$env:ANTHROPIC_API_KEY".Trim() }
    # Learned AGSW parameters live in data/agsw_learned_params.json. Applied only
    # when the learner module is loaded and learning_mode=live on paper.
    if (Get-Command Apply-LearningOverlay -ErrorAction SilentlyContinue) {
        $c = Apply-LearningOverlay $c
    }
    return $c
}

# ── Internal helpers ──────────────────────────────────────────────────────────

function Get-AlpacaBaseUrl($cfg) {
    if ($cfg.paper_trading) { return $cfg.base_url_paper } else { return $cfg.base_url_live }
}

# API error vs empty result. Invoke-AlpacaApi returns $null BOTH when a call
# fails (SSL/timeout/HTTP error) AND when an endpoint returns an empty list
# (Invoke-RestMethod unrolls "[]" to nothing). Callers that must not mistake an
# outage for "no positions"/"not owned" check Test-AlpacaLastCallFailed right
# after the call (2026-12-07: SSL errors read as equity $0 / zero positions ->
# brackets canceled, journal orphaned, DD halt latched).
$script:AlpacaLastCallFailed = $false
$script:AlpacaLastError      = $null
function Test-AlpacaLastCallFailed { return [bool]$script:AlpacaLastCallFailed }
function Get-AlpacaLastError { return $script:AlpacaLastError }

function Invoke-AlpacaApi($cfg, [string]$method, [string]$path, [hashtable]$body = $null) {
    $script:AlpacaLastCallFailed = $false
    $script:AlpacaLastError      = $null
    $base    = Get-AlpacaBaseUrl $cfg
    $uri     = $base + $path
    $headers = @{
        "APCA-API-KEY-ID"     = $cfg.api_key
        "APCA-API-SECRET-KEY" = $cfg.api_secret
        "Accept"              = "application/json"
    }
    try {
        if ($null -ne $body) {
            $json = $body | ConvertTo-Json -Depth 5
            return Invoke-RestMethod -Uri $uri -Method $method -Headers $headers `
                -Body $json -ContentType "application/json" -UseBasicParsing
        } else {
            return Invoke-RestMethod -Uri $uri -Method $method -Headers $headers -UseBasicParsing
        }
    } catch {
        $msg = $_.Exception.Message
        try { $msg = ($_.ErrorDetails.Message | ConvertFrom-Json).message } catch {}
        $status = $null
        try { if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode } } catch {}
        $script:AlpacaLastCallFailed = $true
        $script:AlpacaLastError = [pscustomobject]@{ Method = $method; Path = $path; Status = $status; Message = $msg }
        Write-Host ("  [API ERROR] {0} {1} -> {2}" -f $method, $path, $msg) -ForegroundColor Red
        return $null
    }
}

function Invoke-AlpacaData($cfg, [string]$path) {
    $uri     = $cfg.data_url + $path
    $headers = @{
        "APCA-API-KEY-ID"     = $cfg.api_key
        "APCA-API-SECRET-KEY" = $cfg.api_secret
        "Accept"              = "application/json"
    }
    try {
        return Invoke-RestMethod -Uri $uri -Method GET -Headers $headers -UseBasicParsing
    } catch {
        $msg = $_.Exception.Message
        try { $msg = ($_.ErrorDetails.Message | ConvertFrom-Json).message } catch {}
        Write-Host ("  [DATA ERROR] {0} -> {1}" -f $path, $msg) -ForegroundColor Red
        return $null
    }
}

# ── Account ───────────────────────────────────────────────────────────────────

function Get-Account($cfg) {
    return Invoke-AlpacaApi $cfg "GET" "/v2/account"
}

# Account read that says whether it is trustworthy. Ok = $false when the call
# failed or equity is not positive (Alpaca never reports equity <= 0 for a live
# account; a 0 here means "unavailable", not "wiped out").
function Get-AccountSnapshot($cfg) {
    $a = Get-Account $cfg
    $failed = Test-AlpacaLastCallFailed
    $eq = 0.0; $bp = 0.0
    if ($null -ne $a) { try { $eq = [double]$a.equity } catch {}; try { $bp = [double]$a.buying_power } catch {} }
    $ok = ($null -ne $a) -and (-not $failed) -and ($eq -gt 0)
    $why = if ($ok) { "" } elseif ($failed -or $null -eq $a) { "account API call failed" } else { "equity <= 0 reported" }
    return [pscustomobject]@{ Ok = $ok; Equity = $eq; BuyingPower = $bp; Reason = $why }
}

function Get-BuyingPower($cfg) {
    $a = Get-Account $cfg
    if ($null -ne $a) { return [double]$a.buying_power } else { return 0.0 }
}

function Get-Equity($cfg) {
    $a = Get-Account $cfg
    if ($null -ne $a) { return [double]$a.equity } else { return 0.0 }
}

# ── Positions ─────────────────────────────────────────────────────────────────

function Get-Positions($cfg) {
    $raw = Invoke-AlpacaApi $cfg "GET" "/v2/positions"
    if ($null -eq $raw) { return @() }
    return $raw
}

# Like Get-Positions, but returns $null when the call FAILED (vs @() for a
# genuinely flat account). Destructive callers must use this one.
function Get-PositionsChecked($cfg) {
    $raw = Invoke-AlpacaApi $cfg "GET" "/v2/positions"
    if (Test-AlpacaLastCallFailed) { return $null }
    if ($null -eq $raw) { return ,@() }
    return ,@($raw)
}

function Get-Position($cfg, [string]$symbol) {
    return Invoke-AlpacaApi $cfg "GET" ("/v2/positions/" + $symbol)
}

function Get-PositionCount($cfg) {
    return (Get-Positions $cfg).Count
}

# ── Orders ────────────────────────────────────────────────────────────────────

function Get-Orders($cfg, [string]$status = "open") {
    $raw = Invoke-AlpacaApi $cfg "GET" ("/v2/orders?status=" + $status + "&limit=50")
    if ($null -eq $raw) { return @() }
    return $raw
}

# Returns the LIVE protective stop / target legs for a position, or $null.
#
# Must query status=all&nested=true: a bracket's stop child is exposed ONLY as a
# leg of its parent, and once the entry fills the parent has status=filled, so
# status=open never returns it. The old code filtered `order_class -eq bracket`
# over a non-nested list, never matched, and silently fell back to a FABRICATED
# stop at entry*0.99 -- so the dashboard displayed invented protection levels
# that had nothing to do with the real orders. Show nothing rather than a lie.
function Get-LiveExitLegs($cfg, $position) {
    $sym          = $position.symbol
    $expectedSide = if ($position.side -eq "long") { "sell" } else { "buy" }
    $stopTypes    = @("stop","stop_limit","trailing_stop","stop_loss")
    $deadStatus   = @("filled","canceled","cancelled","expired","rejected","done_for_day","replaced")

    $raw = Invoke-AlpacaApi $cfg "GET" "/v2/orders?status=all&nested=true&symbols=$sym&limit=200"
    if ($null -eq $raw) { return @{ stop = 0.0; target = 0.0 } }
    $arr = if ($raw -is [System.Array]) { $raw } else { @($raw) }

    $stopPrice = 0.0; $targetPrice = 0.0
    foreach ($order in $arr) {
        if ($null -eq $order -or $order.symbol -ne $sym) { continue }
        $candidates = @($order)
        if ($order.legs -and $order.legs.Count -gt 0) { $candidates += @($order.legs) }
        foreach ($o in $candidates) {
            if ($null -eq $o -or $o.side -ne $expectedSide) { continue }
            if ($deadStatus -contains $o.status) { continue }
            $t = if ($o.order_type) { $o.order_type } else { $o.type }
            if ($stopPrice -eq 0.0 -and ($stopTypes -contains $t)) {
                if ($o.stop_price)      { $stopPrice = [double]$o.stop_price }
                elseif ($o.hwm)         { $stopPrice = [double]$o.hwm }
            }
            elseif ($targetPrice -eq 0.0 -and $t -eq "limit" -and $o.limit_price) {
                $targetPrice = [double]$o.limit_price
            }
        }
    }
    return @{ stop = $stopPrice; target = $targetPrice }
}

function Submit-MarketOrder($cfg, [string]$symbol, [string]$side, [int]$qty) {
    if ($cfg.paper_trading) {
        Write-Host ("  [PAPER] {0} {1} x {2} MARKET" -f $side.ToUpper(), $qty, $symbol) -ForegroundColor Cyan
    }
    $body = @{
        symbol        = $symbol
        qty           = $qty.ToString()
        side          = $side.ToLower()
        type          = "market"
        time_in_force = "day"
    }
    return Invoke-AlpacaApi $cfg "POST" "/v2/orders" $body
}

function Submit-LimitOrder($cfg, [string]$symbol, [string]$side, [int]$qty, [double]$limitPrice) {
    if ($cfg.paper_trading) {
        Write-Host ("  [PAPER] {0} {1} x {2} LIMIT @ `${3}" -f $side.ToUpper(), $qty, $symbol, $limitPrice) -ForegroundColor Cyan
    }
    $body = @{
        symbol        = $symbol
        qty           = $qty.ToString()
        side          = $side.ToLower()
        type          = "limit"
        time_in_force = "day"
        limit_price   = $limitPrice.ToString("F2")
    }
    return Invoke-AlpacaApi $cfg "POST" "/v2/orders" $body
}

function Submit-BracketOrder($cfg, [string]$symbol, [string]$side, [int]$qty,
                             [double]$limitPrice, [double]$takeProfit, [double]$stopLoss,
                             [string]$strategyTag = "", [string]$timeInForce = "day") {
    if ($cfg.paper_trading) {
        Write-Host ("  [PAPER] BRACKET {0} {1} x {2} entry=`${3} tp=`${4} sl=`${5} tif={6}" -f `
            $side.ToUpper(), $qty, $symbol, $limitPrice, $takeProfit, $stopLoss, $timeInForce) -ForegroundColor Cyan
    }
    # Embed strategy name in client_order_id so memory can track per-strategy win rates
    $tag = if ($strategyTag -ne "") { $strategyTag } else { "UNKNOWN" }
    $clientId = "{0}_{1}_{2}" -f $tag, $symbol, (Get-Date -Format "HHmmss")
    $body = @{
        symbol              = $symbol
        qty                 = $qty.ToString()
        side                = $side.ToLower()
        type                = "limit"
        time_in_force       = $timeInForce
        limit_price         = $limitPrice.ToString("F2")
        order_class         = "bracket"
        take_profit         = @{ limit_price = $takeProfit.ToString("F2") }
        stop_loss           = @{ stop_price  = $stopLoss.ToString("F2") }
        client_order_id     = $clientId
    }
    return Invoke-AlpacaApi $cfg "POST" "/v2/orders" $body
}

function Cancel-Order($cfg, [string]$orderId) {
    return Invoke-AlpacaApi $cfg "DELETE" ("/v2/orders/" + $orderId)
}

# PATCH a child stop-loss leg's stop_price. Used for break-even stop moves
# while the parent bracket is still active. Alpaca allows partial updates
# of stop_price on stop orders without canceling the whole bracket.
function Update-OrderStop($cfg, [string]$orderId, [double]$newStopPrice) {
    $body = @{ stop_price = $newStopPrice.ToString("F2") }
    return Invoke-AlpacaApi $cfg "PATCH" ("/v2/orders/" + $orderId) $body
}

function Cancel-AllOrders($cfg) {
    return Invoke-AlpacaApi $cfg "DELETE" "/v2/orders"
}

function Close-Position($cfg, [string]$symbol) {
    return Invoke-AlpacaApi $cfg "DELETE" ("/v2/positions/" + $symbol)
}

# ── Market Data ───────────────────────────────────────────────────────────────

function Get-Bars($cfg, [string]$symbol, [string]$timeframe, [int]$limit = 100) {
    # timeframe: "1Min", "5Min", "15Min", "1Hour", "1Day"
    # feed=iex is REQUIRED on free paper accounts -- omitting it defaults to
    # SIP which returns "subscription does not permit" and kills all bar reads.
    # For ETFs like SPY/QQQ, IEX prints are sparse but sufficient for indicators.
    $path = "/v2/stocks/{0}/bars?timeframe={1}&limit={2}&adjustment=raw&feed=iex" -f $symbol, $timeframe, $limit
    $r    = Invoke-AlpacaData $cfg $path
    if ($null -eq $r -or $null -eq $r.bars) { return @() }
    return $r.bars | ForEach-Object {
        [pscustomobject]@{
            Time   = [datetime]$_.t
            Open   = [double]$_.o
            High   = [double]$_.h
            Low    = [double]$_.l
            Close  = [double]$_.c
            Volume = [double]$_.v
            VWAP   = if ($null -ne $_.vw) { [double]$_.vw } else { [double]$_.c }
        }
    }
}

function Get-IntradayBars($cfg, [string]$symbol, [string]$timeframe = "1Min") {
    # Fetch today's bars from market open — dynamically resolve ET offset (EDT=-04, EST=-05)
    try   { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById("Eastern Standard Time") }
    catch { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById("America/New_York") }
    $etNow  = [System.TimeZoneInfo]::ConvertTimeFromUtc([datetime]::UtcNow, $tz)
    $offset = $tz.GetUtcOffset($etNow)
    $sign   = if ($offset.Hours -ge 0) { "+" } else { "-" }
    $offStr = "{0}{1:D2}:00" -f $sign, [Math]::Abs($offset.Hours)
    $today  = $etNow.ToString("yyyy-MM-dd")
    $start  = $today + "T09:30:00" + $offStr
    # feed=iex required -- free paper accounts get HTTP error on SIP default
    $path   = "/v2/stocks/{0}/bars?timeframe={1}&start={2}&limit=400&adjustment=raw&feed=iex" -f $symbol, $timeframe, $start
    $r     = Invoke-AlpacaData $cfg $path
    if ($null -eq $r -or $null -eq $r.bars) { return @() }
    return $r.bars | ForEach-Object {
        [pscustomobject]@{
            Time   = [datetime]$_.t
            Open   = [double]$_.o
            High   = [double]$_.h
            Low    = [double]$_.l
            Close  = [double]$_.c
            Volume = [double]$_.v
            VWAP   = if ($null -ne $_.vw) { [double]$_.vw } else { [double]$_.c }
        }
    }
}

# Daily bars for swing-mode signals. ~250 calendar days back gives ~170
# trading bars -- enough for EMA50 + 20-day-high lookbacks with margin.
# The LAST bar may be today's PARTIAL bar during market hours; swing
# strategies must treat it as in-progress (use it for breakout detection,
# exclude it from lookback ranges).
function Get-DailyBars($cfg, [string]$symbol, [int]$daysBack = 250) {
    $start = (Get-Date).ToUniversalTime().AddDays(-$daysBack).ToString("yyyy-MM-dd")
    # feed=iex required -- free paper accounts get HTTP error on SIP default
    $path  = "/v2/stocks/{0}/bars?timeframe=1Day&start={1}&limit=400&adjustment=split&feed=iex" -f $symbol, $start
    $r     = Invoke-AlpacaData $cfg $path
    if ($null -eq $r -or $null -eq $r.bars) { return @() }
    return $r.bars | ForEach-Object {
        [pscustomobject]@{
            Time   = [datetime]$_.t
            Open   = [double]$_.o
            High   = [double]$_.h
            Low    = [double]$_.l
            Close  = [double]$_.c
            Volume = [double]$_.v
            VWAP   = if ($null -ne $_.vw) { [double]$_.vw } else { [double]$_.c }
        }
    }
}

function Get-Quote($cfg, [string]$symbol) {
    $path = "/v2/stocks/{0}/quotes/latest?feed=iex" -f $symbol
    $r    = Invoke-AlpacaData $cfg $path
    if ($null -eq $r -or $null -eq $r.quote) { return $null }
    return [pscustomobject]@{
        Symbol  = $symbol
        BidPrice = [double]$r.quote.bp
        AskPrice = [double]$r.quote.ap
        MidPrice = ([double]$r.quote.bp + [double]$r.quote.ap) / 2.0
        # Quote timestamp (UTC). An IEX quote can be minutes old on a thin or
        # halted name (AEHL 2026-10-14: 5 min old, 12.9% wide at entry time).
        Time     = ConvertTo-UtcTime $r.quote.t
    }
}

# PowerShell 7 turns ISO-8601 JSON strings into [datetime]; 5.1 leaves strings.
function ConvertTo-UtcTime($v) {
    if ($null -eq $v -or "$v" -eq "") { return $null }
    if ($v -is [datetime]) {
        if ($v.Kind -eq [System.DateTimeKind]::Unspecified) { return [datetime]::SpecifyKind($v, [System.DateTimeKind]::Utc) }
        return $v.ToUniversalTime()
    }
    try {
        return [datetime]::Parse([string]$v, [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal)
    } catch { return $null }
}

function Get-LatestTrade($cfg, [string]$symbol) {
    $path = "/v2/stocks/{0}/trades/latest?feed=iex" -f $symbol
    $r    = Invoke-AlpacaData $cfg $path
    if ($null -eq $r -or $null -eq $r.trade) { return $null }
    return [double]$r.trade.p
}

function Get-Snapshot($cfg, [string[]]$symbols) {
    $sym  = $symbols -join ","
    $path = "/v2/stocks/snapshots?symbols={0}" -f $sym
    return Invoke-AlpacaData $cfg $path
}

# ── Market Clock ──────────────────────────────────────────────────────────────

function Get-MarketClock($cfg) {
    return Invoke-AlpacaApi $cfg "GET" "/v2/clock"
}

function Test-MarketOpen($cfg) {
    $clock = Get-MarketClock $cfg
    return ($null -ne $clock -and $clock.is_open -eq $true)
}

function Get-EasternTime {
    # Cross-platform: Windows uses "Eastern Standard Time", Linux uses "America/New_York"
    try   { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById("Eastern Standard Time") }
    catch { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById("America/New_York") }
    return [System.TimeZoneInfo]::ConvertTimeFromUtc([datetime]::UtcNow, $tz)
}

function Test-TradingWindow($cfg) {
    $etNow          = Get-EasternTime
    $noTradeBeforeT = [datetime]::ParseExact($cfg.no_trade_before, "HH:mm", $null)
    $noTradeAfterT  = [datetime]::ParseExact($cfg.no_trade_after,  "HH:mm", $null)
    $noBeforeToday  = $etNow.Date.Add($noTradeBeforeT.TimeOfDay)
    $noAfterToday   = $etNow.Date.Add($noTradeAfterT.TimeOfDay)

    if ($etNow -lt $noBeforeToday -or $etNow -gt $noAfterToday) { return $false }

    # Midday pause — low volume chop, not worth trading
    if ($cfg.midday_pause_start -and $cfg.midday_pause_end) {
        $pauseStartT = [datetime]::ParseExact($cfg.midday_pause_start, "HH:mm", $null)
        $pauseEndT   = [datetime]::ParseExact($cfg.midday_pause_end,   "HH:mm", $null)
        $pauseStart  = $etNow.Date.Add($pauseStartT.TimeOfDay)
        $pauseEnd    = $etNow.Date.Add($pauseEndT.TimeOfDay)
        if ($etNow -ge $pauseStart -and $etNow -le $pauseEnd) { return $false }
    }

    return $true
}
