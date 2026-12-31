# alpaca_earnings.ps1
# Earnings calendar -- pulls the next ~14 days of US equity earnings from
# Nasdaq's public calendar endpoint and caches to earnings_calendar.json.
# If Nasdaq fails, falls back to Yahoo Finance quote pages (no API key).
#
# Why this matters: earnings is a binary event with unpredictable direction.
# A pro never holds through it (blackout). But the 3-10 day pre-earnings
# window often shows institutional positioning ("run-up"), which is genuine
# edge worth biasing toward.
#
# Strategy plug-in points:
#   HARD REJECT:     symbol has earnings within $cfg.earnings_blackout_days
#                    OR the calendar is stale / the symbol's date is unknown
#                    inside the blackout window (fail-safe: block NEW entries)
#   SCORE BONUS:     symbol has earnings in 3..$cfg.earnings_runup_days
#
# Exports:
#   Refresh-EarningsCalendar  $cfg [forceRefresh]   -> int (events cached)
#   Get-DaysToEarnings        $symbol               -> int or $null
#   Test-EarningsBlackout     $symbol $blackoutDays -> bool
#   Test-EarningsCalendarHealthy                    -> bool
#   Write-EarningsFreshnessAlert                    -> void
#
# Cache file schema (earnings_calendar.json):
#   { last_refreshed, last_attempted, last_success, last_status, source,
#     coverage_from, coverage_through, coverage_mode,
#     events: [ { symbol, date, time } ],
#     symbols: { SYM: { next_earnings_date, status, source } } }
#
# Get-DaysToEarnings still reads the 14-day events list only, so the long-call
# earnings horizon is unchanged. Per-symbol Yahoo dates beyond that window are
# used only by the stock-entry blackout fail-safe.

$EarningsPath         = Join-Path $PSScriptRoot "earnings_calendar.json"
$EarningsOverridePath = Join-Path $PSScriptRoot "data/earnings_override.json"

# Same liquid universe the screener uses. Kept here so a Yahoo fallback refresh
# can seed next-earnings dates without a circular dot-source.
$EarningsFallbackSymbols = @(
    "AAPL","MSFT","NVDA","AMZN","META","GOOGL","TSLA","AMD","AVGO","QCOM",
    "MU","AMAT","MRVL","SMCI","ARM","LRCX","KLAC",
    "PLTR","SNOW","CRWD","PANW","NET","DDOG","ZS",
    "JPM","BAC","GS","MS","C","V","MA","BX",
    "XOM","CVX","OXY","SLB","MPC",
    "UNH","LLY","PFE","MRNA","ABBV","ISRG",
    "HD","NKE","SBUX","COST","TGT","CMG",
    "IWM","XLK","XLF","XLE","SOXX","GLD","TLT",
    "SPY","QQQ"
)

$script:YahooEarningsMemo = @{}

# ── Cache I/O ─────────────────────────────────────────────────────────────────

function Load-EarningsCalendar {
    $cal = $null
    if (Test-Path $EarningsPath) {
        try { $cal = Get-Content $EarningsPath -Raw | ConvertFrom-Json } catch {
            Write-Host ("  [EARNINGS][WARN] cache unreadable: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
        }
    }
    if ($null -eq $cal) {
        $cal = [pscustomobject]@{
            last_refreshed   = ""
            last_attempted   = ""
            last_success     = ""
            last_status      = ""
            source           = ""
            coverage_from    = ""
            coverage_through = ""
            coverage_mode    = ""
            events           = @()
            symbols          = [pscustomobject]@{}
        }
    }
    foreach ($pair in @(
        @{ N = "last_attempted";   V = "" },
        @{ N = "last_success";     V = "" },
        @{ N = "last_status";      V = "" },
        @{ N = "source";           V = "" },
        @{ N = "coverage_from";    V = "" },
        @{ N = "coverage_through"; V = "" },
        @{ N = "coverage_mode";    V = "" }
    )) {
        if (-not (Get-Member -InputObject $cal -Name $pair.N -MemberType NoteProperty -ErrorAction SilentlyContinue)) {
            $cal | Add-Member -NotePropertyName $pair.N -NotePropertyValue $pair.V -Force
        }
    }
    if (-not (Get-Member -InputObject $cal -Name "events" -MemberType NoteProperty -ErrorAction SilentlyContinue) -or $null -eq $cal.events) {
        $cal | Add-Member -NotePropertyName "events" -NotePropertyValue @() -Force
    }
    if (-not (Get-Member -InputObject $cal -Name "symbols" -MemberType NoteProperty -ErrorAction SilentlyContinue) -or $null -eq $cal.symbols) {
        $cal | Add-Member -NotePropertyName "symbols" -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    # Old caches never stored last_success; a non-empty last_refreshed was the success stamp.
    if ([string]::IsNullOrWhiteSpace([string]$cal.last_success) -and -not [string]::IsNullOrWhiteSpace([string]$cal.last_refreshed)) {
        $cal.last_success = [string]$cal.last_refreshed
    }
    return $cal
}

function Save-EarningsCalendar($cal) {
    $cal | ConvertTo-Json -Depth 8 | Set-Content $EarningsPath
}

function Get-EarningsOverrideDate([string]$symbol) {
    if (-not (Test-Path $EarningsOverridePath)) { return $null }
    try {
        $ovr = Get-Content $EarningsOverridePath -Raw | ConvertFrom-Json
        if ($null -eq $ovr -or $null -eq $ovr.symbols) { return $null }
        $sym = $symbol.ToUpper()
        if (-not (Get-Member -InputObject $ovr.symbols -Name $sym -ErrorAction SilentlyContinue)) { return $null }
        $row = $ovr.symbols.$sym
        $d = $null
        if ($row -is [string]) { $d = $row }
        elseif ($null -ne $row.next_earnings_date) { $d = [string]$row.next_earnings_date }
        elseif ($null -ne $row.date) { $d = [string]$row.date }
        if ([string]::IsNullOrWhiteSpace($d)) { return $null }
        return $d
    } catch {
        Write-Host ("  [EARNINGS][WARN] override unreadable: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
        return $null
    }
}

# ── Health / coverage ─────────────────────────────────────────────────────────

function Get-EarningsEventHorizon($cal) {
    $dates = @()
    foreach ($e in @($cal.events)) {
        if ($null -eq $e -or -not $e.date) { continue }
        try { $dates += [datetime]::Parse([string]$e.date).Date } catch {}
    }
    if ($dates.Count -eq 0) { return $null }
    return ($dates | Measure-Object -Maximum).Maximum
}

function Get-EarningsCalendarHealth {
    param([int]$blackoutDays = 2, [int]$maxAgeHours = 48)
    $cal = Load-EarningsCalendar
    $today = (Get-Date).Date
    $needThrough = $today.AddDays([Math]::Max(0, $blackoutDays))
    $reasons = @()

    $successStamp = if ($cal.last_success) { [string]$cal.last_success } else { [string]$cal.last_refreshed }
    $ageHours = $null
    if ([string]::IsNullOrWhiteSpace($successStamp)) {
        $reasons += "never refreshed"
    } else {
        try {
            $ageHours = ((Get-Date) - [datetime]::Parse($successStamp)).TotalHours
            if ($ageHours -gt $maxAgeHours) { $reasons += ("last success {0:F1}h ago" -f $ageHours) }
        } catch {
            $reasons += "last success unreadable"
        }
    }

    $coverageThrough = $null
    if ($cal.coverage_through) {
        try { $coverageThrough = [datetime]::Parse([string]$cal.coverage_through).Date } catch { $coverageThrough = $null }
    }
    if ($null -eq $coverageThrough) { $coverageThrough = Get-EarningsEventHorizon $cal }
    if ($null -eq $coverageThrough) {
        $reasons += "no coverage horizon"
    } elseif ($coverageThrough -lt $needThrough) {
        $reasons += ("coverage_through {0} < needed {1}" -f $coverageThrough.ToString("yyyy-MM-dd"), $needThrough.ToString("yyyy-MM-dd"))
    }

    if (@($cal.events).Count -eq 0 -and [string]$cal.coverage_mode -ne "yahoo_symbols") {
        $reasons += "no cached events"
    }

    return [pscustomobject]@{
        Healthy          = ($reasons.Count -eq 0)
        Reasons          = $reasons
        LastSuccess      = $successStamp
        AgeHours         = $ageHours
        CoverageThrough  = if ($coverageThrough) { $coverageThrough.ToString("yyyy-MM-dd") } else { "" }
        CoverageMode     = [string]$cal.coverage_mode
        Source           = [string]$cal.source
        LastStatus       = [string]$cal.last_status
        EventCount       = @($cal.events).Count
        NeedThrough      = $needThrough.ToString("yyyy-MM-dd")
    }
}

function Test-EarningsCalendarHealthy {
    param([int]$blackoutDays = 2)
    return [bool](Get-EarningsCalendarHealth -blackoutDays $blackoutDays).Healthy
}

function Write-EarningsFreshnessAlert {
    param([int]$blackoutDays = 2)
    $h = Get-EarningsCalendarHealth -blackoutDays $blackoutDays
    if ($h.Healthy) {
        Write-Host ("  [EARNINGS] calendar healthy (source={0}, last_success={1}, coverage_through={2}, events={3})" -f `
            $(if ($h.Source) { $h.Source } else { "nasdaq" }), $h.LastSuccess, $h.CoverageThrough, $h.EventCount) -ForegroundColor DarkGray
        return
    }
    Write-Host ("  [EARNINGS][STALE] calendar unhealthy -- blocking NEW entries. last_success={0} coverage_through={1} need_through={2} status={3} reasons={4}" -f `
        $(if ($h.LastSuccess) { $h.LastSuccess } else { "never" }),
        $(if ($h.CoverageThrough) { $h.CoverageThrough } else { "none" }),
        $h.NeedThrough,
        $(if ($h.LastStatus) { $h.LastStatus } else { "unknown" }),
        ($h.Reasons -join "; ")) -ForegroundColor Red
}

# ── Nasdaq fetch ──────────────────────────────────────────────────────────────
# Nasdaq's calendar endpoint serves a single day; we walk forward two weeks.
# Returns $null on request failure, @() when the day is genuinely empty.

function _Fetch-NasdaqEarningsForDate([datetime]$date) {
    $dateStr = $date.ToString("yyyy-MM-dd")
    if ($script:EarningsNasdaqFetcher) {
        return & $script:EarningsNasdaqFetcher $date
    }
    $uri = "https://api.nasdaq.com/api/calendar/earnings?date=$dateStr"
    # Realistic browser UA -- Nasdaq blocks generic bot agents from data center IPs
    $headers = @{
        "User-Agent"      = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
        "Accept"          = "application/json, text/plain, */*"
        "Accept-Language" = "en-US,en;q=0.9"
        "Origin"          = "https://www.nasdaq.com"
        "Referer"         = "https://www.nasdaq.com/market-activity/earnings"
    }
    try {
        $r = Invoke-RestMethod -Uri $uri -Method GET -Headers $headers -UseBasicParsing -TimeoutSec 5
        if ($null -eq $r -or $null -eq $r.data -or $null -eq $r.data.rows) { return @() }
        $out = @()
        foreach ($row in $r.data.rows) {
            if ($null -eq $row.symbol -or [string]::IsNullOrWhiteSpace([string]$row.symbol)) { continue }
            $sym = ([string]$row.symbol).Trim().ToUpper()
            if ($sym.Length -gt 5 -or $sym -match '[^A-Z]') { continue }
            $out += [pscustomobject]@{
                symbol = $sym
                date   = $dateStr
                time   = if ($row.time) { [string]$row.time } else { "" }
            }
        }
        return $out
    } catch {
        Write-Host ("  [EARNINGS][WARN] Nasdaq fetch failed for {0}: {1}" -f $dateStr, $_.Exception.Message) -ForegroundColor Yellow
        return $null
    }
}

# ── Yahoo Finance fallback (no API key) ───────────────────────────────────────
# Quote pages embed calendarEvents.earningsDate. Verified from this environment
# on 2026-12-31: BAC/UNH 2027-01-15, MSFT 2027-01-27, AAPL 2027-01-28, GLD none.
# query1/query2 quoteSummary needs a crumb and returns 401 without one.

function ConvertFrom-YahooQuoteHtml([string]$html, [string]$symbol) {
    if ([string]::IsNullOrWhiteSpace($html)) {
        return [pscustomobject]@{ Ok = $false; Date = $null; None = $false; Error = "empty body" }
    }
    $sym = $symbol.ToUpper()
    $looksLikeQuote = ($html -match [regex]::Escape($sym)) -or ($html -match 'quoteSummary') -or ($html -match 'Earnings Date')
    if (-not $looksLikeQuote) {
        return [pscustomobject]@{ Ok = $false; Date = $null; None = $false; Error = "response is not a quote page" }
    }
    $m = [regex]::Match($html, 'earningsDate\\":\[\{\\"raw\\":\d+,\\"fmt\\":\\"(\d{4}-\d{2}-\d{2})\\"\}')
    if (-not $m.Success) {
        $m = [regex]::Match($html, '"earningsDate"\s*:\s*\[\s*\{\s*"raw"\s*:\s*\d+\s*,\s*"fmt"\s*:\s*"(\d{4}-\d{2}-\d{2})"')
    }
    if ($m.Success) {
        return [pscustomobject]@{ Ok = $true; Date = $m.Groups[1].Value; None = $false; Error = $null }
    }
    # Valid quote page with no earningsDate: ETF or name with no listed report.
    return [pscustomobject]@{ Ok = $true; Date = $null; None = $true; Error = $null }
}

function _Fetch-YahooEarningsForSymbol([string]$symbol) {
    $sym = $symbol.ToUpper()
    if ($script:YahooEarningsMemo.ContainsKey($sym)) { return $script:YahooEarningsMemo[$sym] }
    if ($script:EarningsYahooFetcher) {
        $r = & $script:EarningsYahooFetcher $sym
        $script:YahooEarningsMemo[$sym] = $r
        return $r
    }
    $uri = "https://finance.yahoo.com/quote/$sym/"
    $headers = @{
        "User-Agent"      = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
        "Accept"          = "text/html,application/xhtml+xml"
        "Accept-Language" = "en-US,en;q=0.9"
    }
    try {
        $resp = Invoke-WebRequest -Uri $uri -Method GET -Headers $headers -UseBasicParsing -TimeoutSec 15
        $parsed = ConvertFrom-YahooQuoteHtml ([string]$resp.Content) $sym
        if (-not $parsed.Ok) {
            Write-Host ("  [EARNINGS][WARN] Yahoo parse failed for {0}: {1}" -f $sym, $parsed.Error) -ForegroundColor Yellow
        }
        $script:YahooEarningsMemo[$sym] = $parsed
        return $parsed
    } catch {
        Write-Host ("  [EARNINGS][WARN] Yahoo fetch failed for {0}: {1}" -f $sym, $_.Exception.Message) -ForegroundColor Yellow
        $fail = [pscustomobject]@{ Ok = $false; Date = $null; None = $false; Error = $_.Exception.Message }
        $script:YahooEarningsMemo[$sym] = $fail
        return $fail
    }
}

function Get-CachedSymbolEarnings($cal, [string]$symbol) {
    $sym = $symbol.ToUpper()
    if ($null -eq $cal.symbols) { return $null }
    if (-not (Get-Member -InputObject $cal.symbols -Name $sym -ErrorAction SilentlyContinue)) { return $null }
    return $cal.symbols.$sym
}

function Set-CachedSymbolEarnings($cal, [string]$symbol, $info) {
    $sym = $symbol.ToUpper()
    $row = [pscustomobject]@{
        next_earnings_date = $info.Date
        status             = $(if ($info.None) { "none" } elseif ($info.Date) { "dated" } else { "unknown" })
        source             = "yahoo"
        fetched_at         = (Get-Date).ToString("o")
    }
    $cal.symbols | Add-Member -NotePropertyName $sym -NotePropertyValue $row -Force
}

function Resolve-SymbolEarningsDate([string]$symbol) {
    # Returns @{ Known; Date; Days; Source } for the stock blackout.
    # Does not change Get-DaysToEarnings / call-horizon behaviour.
    $sym = $symbol.ToUpper()
    $today = (Get-Date).Date
    $ovr = Get-EarningsOverrideDate $sym
    if ($ovr) {
        try {
            $dt = [datetime]::Parse($ovr).Date
            return [pscustomobject]@{ Known = $true; Date = $dt.ToString("yyyy-MM-dd"); Days = [int](($dt - $today).TotalDays); Source = "override" }
        } catch {}
    }

    $d = Get-DaysToEarnings $sym
    if ($null -ne $d) {
        return [pscustomobject]@{ Known = $true; Date = $today.AddDays([int]$d).ToString("yyyy-MM-dd"); Days = [int]$d; Source = "calendar" }
    }

    $cal = Load-EarningsCalendar
    $cached = Get-CachedSymbolEarnings $cal $sym
    if ($null -ne $cached) {
        if ([string]$cached.status -eq "none") {
            return [pscustomobject]@{ Known = $true; Date = $null; Days = $null; Source = "yahoo_none" }
        }
        if ($cached.next_earnings_date) {
            try {
                $dt = [datetime]::Parse([string]$cached.next_earnings_date).Date
                return [pscustomobject]@{ Known = $true; Date = $dt.ToString("yyyy-MM-dd"); Days = [int](($dt - $today).TotalDays); Source = "yahoo" }
            } catch {}
        }
    }

    # On-demand Yahoo lookup when the 14-day events list has no row for this name.
    $live = _Fetch-YahooEarningsForSymbol $sym
    if ($live.Ok) {
        try {
            Set-CachedSymbolEarnings $cal $sym $live
            if ($script:EarningsPersistYahoo -ne $false) { Save-EarningsCalendar $cal }
        } catch {
            Write-Host ("  [EARNINGS][WARN] could not persist Yahoo date for {0}: {1}" -f $sym, $_.Exception.Message) -ForegroundColor Yellow
        }
        if ($live.None) {
            return [pscustomobject]@{ Known = $true; Date = $null; Days = $null; Source = "yahoo_none" }
        }
        if ($live.Date) {
            $dt = [datetime]::Parse($live.Date).Date
            return [pscustomobject]@{ Known = $true; Date = $live.Date; Days = [int](($dt - $today).TotalDays); Source = "yahoo" }
        }
    }
    return [pscustomobject]@{ Known = $false; Date = $null; Days = $null; Source = "unknown" }
}

# ── Refresh ───────────────────────────────────────────────────────────────────

function Refresh-EarningsCalendar {
    param($cfg, [switch]$Force, [int]$lookaheadDays = 14)

    $cal = Load-EarningsCalendar
    $blackoutDays = 2
    if ($cfg -and $cfg.earnings_blackout_days) { $blackoutDays = [int]$cfg.earnings_blackout_days }

    # Skip if cache is fresh (<24h old) unless forced
    if (-not $Force -and $cal.last_refreshed -ne "") {
        try {
            $age = (Get-Date) - [datetime]::Parse($cal.last_refreshed)
            if ($age.TotalHours -lt 24) {
                Write-Host ("  [EARNINGS] cache fresh ({0:F1}h old, {1} events)" -f `
                    $age.TotalHours, @($cal.events).Count) -ForegroundColor DarkGray
                Write-EarningsFreshnessAlert -blackoutDays $blackoutDays
                return @($cal.events).Count
            }
        } catch {}
    }

    # Back off attempts too: if we tried <4h ago and failed, don't retry yet.
    # Without this, every 10-min screener run hammers Nasdaq for 70s.
    if (-not $Force -and $cal.last_attempted -ne "") {
        try {
            $attemptAge = (Get-Date) - [datetime]::Parse($cal.last_attempted)
            $healthy = Test-EarningsCalendarHealthy -blackoutDays $blackoutDays
            if ($attemptAge.TotalHours -lt 4 -and -not $healthy) {
                Write-Host ("  [EARNINGS] last attempt {0:F1}h ago failed -- backing off (cached events: {1})" -f `
                    $attemptAge.TotalHours, @($cal.events).Count) -ForegroundColor DarkYellow
                Write-EarningsFreshnessAlert -blackoutDays $blackoutDays
                return @($cal.events).Count
            }
        } catch {}
    }

    Write-Host ("  [EARNINGS] refreshing from Nasdaq ({0} days forward, 5s timeout)..." -f $lookaheadDays) -ForegroundColor Cyan
    $all = @()
    $today = (Get-Date).Date
    $consecutiveFail = 0
    $nasdaqFailed = $false
    $daysOk = 0
    for ($d = 0; $d -lt $lookaheadDays; $d++) {
        $day = $today.AddDays($d)
        $dayEvents = _Fetch-NasdaqEarningsForDate $day
        if ($null -eq $dayEvents) {
            $nasdaqFailed = $true
            $consecutiveFail++
            Write-Host ("  [EARNINGS][WARN] Nasdaq returned no usable response for {0}" -f $day.ToString("yyyy-MM-dd")) -ForegroundColor Yellow
        } else {
            $daysOk++
            $consecutiveFail = 0
            if (@($dayEvents).Count -gt 0) { $all += $dayEvents }
        }
        # Abort early: 3 failed days in a row means Nasdaq is broken or blocking us.
        if ($consecutiveFail -ge 3 -and $all.Count -eq 0) {
            Write-Host "  [EARNINGS][WARN] 3 Nasdaq dates failed in a row -- aborting Nasdaq walk" -ForegroundColor DarkYellow
            break
        }
        if (-not $script:EarningsNasdaqFetcher) { Start-Sleep -Milliseconds 250 }
    }

    $cal.last_attempted = (Get-Date).ToString("o")

    if (-not $nasdaqFailed -and $daysOk -eq $lookaheadDays -and $all.Count -gt 0) {
        $cal.events           = $all
        $cal.last_refreshed   = (Get-Date).ToString("o")
        $cal.last_success     = $cal.last_refreshed
        $cal.last_status      = "ok"
        $cal.source           = "nasdaq"
        $cal.coverage_from    = $today.ToString("yyyy-MM-dd")
        $cal.coverage_through = $today.AddDays($lookaheadDays - 1).ToString("yyyy-MM-dd")
        $cal.coverage_mode    = "nasdaq_market"
        Save-EarningsCalendar $cal
        Write-Host ("  [EARNINGS] cached {0} events covering {1} .. {2} (nasdaq)" -f `
            $all.Count, $cal.coverage_from, $cal.coverage_through) -ForegroundColor Green
        return $all.Count
    }

    if ($nasdaqFailed -or $all.Count -eq 0) {
        Write-Host "  [EARNINGS][WARN] Nasdaq refresh failed or returned no rows -- trying Yahoo Finance fallback" -ForegroundColor Yellow
    }

    $yahoo = Invoke-YahooEarningsFallback $cal $lookaheadDays
    if ($yahoo.Ok) {
        Save-EarningsCalendar $cal
        Write-Host ("  [EARNINGS] Yahoo fallback cached {0} near-term events, {1} symbols, coverage {2} .. {3}" -f `
            @($cal.events).Count, $yahoo.Fetched, $cal.coverage_from, $cal.coverage_through) -ForegroundColor Green
        return @($cal.events).Count
    }

    $cal.last_status = "failed"
    Save-EarningsCalendar $cal
    Write-Host "  [EARNINGS][WARN] refresh failed on Nasdaq and Yahoo -- keeping previous cache" -ForegroundColor Yellow
    Write-EarningsFreshnessAlert -blackoutDays $blackoutDays
    return @($cal.events).Count
}

function Invoke-YahooEarningsFallback($cal, [int]$lookaheadDays) {
    $today = (Get-Date).Date
    $through = $today.AddDays($lookaheadDays - 1)
    $symbols = @($EarningsFallbackSymbols)
    if (Test-Path $EarningsOverridePath) {
        try {
            $ovr = Get-Content $EarningsOverridePath -Raw | ConvertFrom-Json
            if ($ovr -and $ovr.symbols) {
                $symbols += @($ovr.symbols | Get-Member -MemberType NoteProperty | ForEach-Object { $_.Name })
            }
        } catch {}
    }
    $symbols = @($symbols | ForEach-Object { $_.ToUpper() } | Select-Object -Unique)

    Write-Host ("  [EARNINGS] Yahoo fallback: fetching next earnings for {0} symbols..." -f $symbols.Count) -ForegroundColor Cyan
    $ok = 0; $fail = 0
    $events = @()
    foreach ($sym in $symbols) {
        $info = _Fetch-YahooEarningsForSymbol $sym
        if (-not $info.Ok) { $fail++; continue }
        $ok++
        Set-CachedSymbolEarnings $cal $sym $info
        if ($info.Date) {
            try {
                $dt = [datetime]::Parse($info.Date).Date
                if ($dt -ge $today -and $dt -le $through) {
                    $events += [pscustomobject]@{ symbol = $sym; date = $info.Date; time = "" }
                }
            } catch {}
        }
        if (-not $script:EarningsYahooFetcher) { Start-Sleep -Milliseconds 120 }
    }

    Write-Host ("  [EARNINGS] Yahoo fallback result: {0} ok, {1} failed" -f $ok, $fail) -ForegroundColor $(if ($fail -gt 0) { "Yellow" } else { "Green" })
    # Need a usable majority; a handful of misses can be filled on demand later.
    if ($ok -lt [Math]::Max(5, [int]($symbols.Count * 0.6))) {
        Write-Host "  [EARNINGS][WARN] Yahoo fallback coverage too thin" -ForegroundColor Yellow
        return [pscustomobject]@{ Ok = $false; Fetched = $ok; Failed = $fail }
    }

    $cal.events           = $events
    $cal.last_refreshed   = (Get-Date).ToString("o")
    $cal.last_success     = $cal.last_refreshed
    $cal.last_status      = "fallback_ok"
    $cal.source           = "yahoo"
    $cal.coverage_from    = $today.ToString("yyyy-MM-dd")
    $cal.coverage_through = $through.ToString("yyyy-MM-dd")
    $cal.coverage_mode    = "yahoo_symbols"
    return [pscustomobject]@{ Ok = $true; Fetched = $ok; Failed = $fail }
}

# ── Lookups ───────────────────────────────────────────────────────────────────

function Get-DaysToEarnings {
    param([string]$symbol)
    # 14-day events list only. Callers that gate long calls rely on $null =
    # unknown, so this function does not consult Yahoo or dates beyond the
    # cached window. The long-call earnings horizon is unchanged.
    $cal = Load-EarningsCalendar
    if ($null -eq $cal.events -or @($cal.events).Count -eq 0) { return $null }

    $today = (Get-Date).Date
    $sym   = $symbol.ToUpper()
    $upcoming = @($cal.events) | Where-Object { $_.symbol -eq $sym -and ([datetime]$_.date) -ge $today }
    if (@($upcoming).Count -eq 0) { return $null }
    $next = $upcoming | Sort-Object { [datetime]$_.date } | Select-Object -First 1
    return [int](([datetime]$next.date - $today).TotalDays)
}

function Test-EarningsBlackout {
    param([string]$symbol, [int]$blackoutDays = 2)

    # Fail-safe: a stale or short calendar cannot prove a name is clear.
    # Blocks NEW entries only; callers must not use this to manage exits.
    $health = Get-EarningsCalendarHealth -blackoutDays $blackoutDays
    if (-not $health.Healthy) { return $true }

    $d = Get-DaysToEarnings $symbol
    if ($null -ne $d) { return ([int]$d -le $blackoutDays) }

    # Healthy market-wide coverage through the blackout window, and this
    # symbol is not listed: no report inside the window.
    $cal = Load-EarningsCalendar
    $mode = [string]$cal.coverage_mode
    if ([string]::IsNullOrWhiteSpace($mode) -and @($cal.events).Count -gt 0) { $mode = "nasdaq_market" }
    if ($mode -eq "nasdaq_market") { return $false }

    # Per-symbol coverage (Yahoo fallback): unknown date => BLOCK.
    $info = Resolve-SymbolEarningsDate $symbol
    if (-not $info.Known) { return $true }
    if ($null -eq $info.Days) { return $false }
    if ([int]$info.Days -lt 0) { return $false }
    return ([int]$info.Days -le $blackoutDays)
}
