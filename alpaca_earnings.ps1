# alpaca_earnings.ps1
# Earnings calendar -- pulls the next ~14 days of US equity earnings from
# Nasdaq's public calendar endpoint and caches to earnings_calendar.json.
# If Nasdaq fails, falls back to Yahoo Finance:
#   1. structured v7 quote API (cookie + crumb, earningsTimestampStart)
#   2. quote-page HTML scrape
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
#   Test-EarningsRefreshDue                         -> bool
#
# Cache file schema (earnings_calendar.json):
#   { last_refreshed, last_attempted, last_success, last_status, source,
#     coverage_from, coverage_through, coverage_mode,
#     events: [ { symbol, date, time } ],
#     symbols: { SYM: { next_earnings_date, status, source } } }
#
# Per-symbol status:
#   dated   -- next (or last listed) earnings date is known
#   none    -- confirmed ETF/fund with no earnings, OR a structured source
#              explicitly returned no earnings for a fund
#   unknown -- stock page/API loaded but no usable date after retry.
#              NEW entries in that symbol are blocked. A genuinely dateless
#              small-cap (ANT on 2026-12-31 showed '--') is treated as
#              unknown: conservative, per-symbol, not a global halt.
#
# Get-DaysToEarnings still reads the 14-day events list only, so the long-call
# earnings horizon is unchanged. Per-symbol Yahoo dates beyond that window are
# used only by the stock-entry blackout fail-safe.
#
# Monitor: data/alerts.jsonl (one JSON object per line). Watch for
#   type=EARNINGS_DATA_STALE     -- calendar unhealthy, NEW entries blocked globally
#   type=EARNINGS_SYMBOL_UNKNOWN -- held/watchlist name has no usable date
# Deduped per ET day via dedupe_key.

$EarningsPath         = Join-Path $PSScriptRoot "earnings_calendar.json"
$EarningsOverridePath = Join-Path $PSScriptRoot "data/earnings_override.json"
$EarningsAlertsPath   = Join-Path $PSScriptRoot "data/alerts.jsonl"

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

# Known ETFs/funds. A missing earnings date is treated as 'none' only for these
# names, or when Yahoo quoteType says ETF/fund. Stocks never inherit 'none'
# from an unparsed page.
$EarningsKnownFunds = @(
    "SPY","QQQ","IWM","DIA","MDY","VOO","IVV","VTI",
    "XLK","XLF","XLE","XLV","XLY","XLP","XLI","XLU","XLB","XLRE","XLC",
    "SOXX","SMH","GLD","SLV","TLT","IEF","HYG","LQD","UNG","USO",
    "IBIT","BITO","ETHE",
    "TQQQ","SQQQ","SPXL","SPXS","UPRO","SDS","SH","UVXY","SVXY",
    "SOXL","SOXS","LABU","LABD","TNA","TZA","FNGU","FNGD","NUGT","DUST",
    "JNUG","JDST","NVDL","TSLL","MUU","SPDN","MSTX","ANTD"
)

$script:YahooEarningsMemo = @{}
$script:YahooQuoteSession = $null
$script:YahooQuoteCrumb   = $null
$script:YahooQuoteBatchMemo = @{}

# ── Time helpers ──────────────────────────────────────────────────────────────

function Get-EarningsEasternNow {
    if (Get-Command Get-EasternTime -ErrorAction SilentlyContinue) {
        return Get-EasternTime
    }
    try   { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById("Eastern Standard Time") }
    catch { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById("America/New_York") }
    return [System.TimeZoneInfo]::ConvertTimeFromUtc([datetime]::UtcNow, $tz)
}

function Get-EarningsEasternDate {
    return (Get-EarningsEasternNow).ToString("yyyy-MM-dd")
}

function ConvertTo-EarningsEasternDate([string]$stamp) {
    if ([string]::IsNullOrWhiteSpace($stamp)) { return $null }
    try {
        $dto = [datetime]::Parse($stamp)
        if ($dto.Kind -eq [DateTimeKind]::Utc) {
            try   { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById("Eastern Standard Time") }
            catch { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById("America/New_York") }
            return [System.TimeZoneInfo]::ConvertTimeFromUtc($dto, $tz).ToString("yyyy-MM-dd")
        }
        # Cache stamps are local/offset ISO; compare the calendar date they carry
        # after converting to ET when an offset is present.
        try {
            $utc = $dto.ToUniversalTime()
            try   { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById("Eastern Standard Time") }
            catch { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById("America/New_York") }
            return [System.TimeZoneInfo]::ConvertTimeFromUtc($utc, $tz).ToString("yyyy-MM-dd")
        } catch {
            return $dto.ToString("yyyy-MM-dd")
        }
    } catch {
        return $null
    }
}

function Convert-YahooUnixToEtDate($unix) {
    if ($null -eq $unix -or [string]::IsNullOrWhiteSpace([string]$unix)) { return $null }
    try {
        $n = [int64]$unix
        if ($n -le 0) { return $null }
        $utc = [datetime]::SpecifyKind([datetime]'1970-01-01', 'Utc').AddSeconds($n)
        try   { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById("Eastern Standard Time") }
        catch { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById("America/New_York") }
        return [System.TimeZoneInfo]::ConvertTimeFromUtc($utc, $tz).ToString("yyyy-MM-dd")
    } catch {
        return $null
    }
}

# ── Fund / ETF classification ─────────────────────────────────────────────────

function Test-EarningsFundQuoteType([string]$quoteType) {
    if ([string]::IsNullOrWhiteSpace($quoteType)) { return $false }
    $t = $quoteType.Trim().ToUpperInvariant()
    return @("ETF","MUTUALFUND","INDEX","MONEYMARKET") -contains $t
}

function Test-EarningsKnownFund([string]$symbol) {
    if ([string]::IsNullOrWhiteSpace($symbol)) { return $false }
    return $EarningsKnownFunds -contains $symbol.ToUpper()
}

function Get-YahooHtmlQuoteType([string]$html) {
    if ([string]::IsNullOrWhiteSpace($html)) { return "" }
    $m = [regex]::Match($html, 'quoteType\\":\\"([A-Za-z]+)\\"')
    if (-not $m.Success) { $m = [regex]::Match($html, '"quoteType"\s*:\s*"([A-Za-z]+)"') }
    if ($m.Success) { return $m.Groups[1].Value }
    return ""
}

function New-EarningsLookupResult {
    param(
        [bool]$Ok = $false,
        [string]$Date = $null,
        [bool]$None = $false,
        [bool]$Unknown = $false,
        [string]$Error = $null,
        [string]$Source = "",
        [string]$QuoteType = ""
    )
    return [pscustomobject]@{
        Ok        = $Ok
        Date      = $Date
        None      = $None
        Unknown   = $Unknown
        Error     = $Error
        Source    = $Source
        QuoteType = $QuoteType
    }
}

function Test-EarningsLookupUsable($info) {
    # Dated stocks and confirmed fund 'none' count as coverage. Unparsed
    # stock pages (unknown) do not.
    if ($null -eq $info) { return $false }
    if ($info.Unknown) { return $false }
    if (-not $info.Ok) { return $false }
    if ($info.Date) { return $true }
    if ($info.None) { return $true }
    return $false
}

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

function Get-EarningsUnknownSymbols {
    param([string[]]$Symbols)
    $cal = Load-EarningsCalendar
    $want = @()
    if ($Symbols -and @($Symbols).Count -gt 0) {
        $want = @($Symbols | Where-Object { $_ } | ForEach-Object { $_.ToString().ToUpper() } | Select-Object -Unique)
    } else {
        if ($cal.symbols) {
            $want = @($cal.symbols | Get-Member -MemberType NoteProperty | ForEach-Object { $_.Name })
        }
    }
    $unknown = @()
    foreach ($sym in $want) {
        $cached = Get-CachedSymbolEarnings $cal $sym
        if ($null -eq $cached) { continue }
        $status = [string]$cached.status
        if ($status -eq "unknown") { $unknown += $sym; continue }
        # Legacy bug: stocks cached as 'none' after an unparsed HTML page.
        if ($status -eq "none" -and -not (Test-EarningsKnownFund $sym)) { $unknown += $sym }
    }
    return @($unknown | Select-Object -Unique)
}

function Write-EarningsAlertRecord {
    param(
        [string]$Type,
        [string]$Severity,
        [bool]$GlobalBlock,
        [string[]]$Reasons,
        [string[]]$UnknownSymbols,
        [int]$BlackoutDays = 2
    )
    $etDate = Get-EarningsEasternDate
    $dedupe = "{0}:{1}" -f $Type, $etDate
    $path = $EarningsAlertsPath
    if ([string]::IsNullOrWhiteSpace($path)) { return }
    $dir = Split-Path -Parent $path
    if ($dir -and -not (Test-Path $dir)) {
        try { New-Item -ItemType Directory -Path $dir -Force | Out-Null } catch { return }
    }
    if (Test-Path $path) {
        try {
            foreach ($line in @(Get-Content $path -ErrorAction SilentlyContinue)) {
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                try {
                    $row = $line | ConvertFrom-Json
                    if ([string]$row.dedupe_key -eq $dedupe) { return }
                } catch {}
            }
        } catch {}
    }
    $h = Get-EarningsCalendarHealth -blackoutDays $BlackoutDays
    $rec = [ordered]@{
        ts               = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        et_date          = $etDate
        type             = $Type
        severity         = $Severity
        global_block     = $GlobalBlock
        dedupe_key       = $dedupe
        last_success     = [string]$h.LastSuccess
        last_status      = [string]$h.LastStatus
        source           = [string]$h.Source
        coverage_through = [string]$h.CoverageThrough
        reasons          = @($Reasons)
        unknown_symbols  = @($UnknownSymbols)
        watch            = "data/alerts.jsonl field type=$Type (dedupe_key=$dedupe)"
    }
    try {
        ($rec | ConvertTo-Json -Compress -Depth 6) | Add-Content -Path $path -Encoding utf8
    } catch {
        Write-Host ("  [EARNINGS][WARN] could not write alert file: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
    }
}

function Write-EarningsFreshnessAlert {
    param(
        [int]$blackoutDays = 2,
        [string[]]$Symbols
    )
    $h = Get-EarningsCalendarHealth -blackoutDays $blackoutDays
    # Unknown-symbol alerts are scoped to held/watchlist names when the caller
    # supplies that list. A bare freshness print still records a global stale alert.
    $unknown = @()
    if ($Symbols -and @($Symbols).Count -gt 0) {
        $unknown = @(Get-EarningsUnknownSymbols -Symbols $Symbols)
    }
    if ($h.Healthy) {
        Write-Host ("  [EARNINGS] calendar healthy (source={0}, last_success={1}, coverage_through={2}, events={3})" -f `
            $(if ($h.Source) { $h.Source } else { "nasdaq" }), $h.LastSuccess, $h.CoverageThrough, $h.EventCount) -ForegroundColor DarkGray
    } else {
        Write-Host ("  [EARNINGS][STALE] calendar unhealthy -- blocking NEW entries. last_success={0} coverage_through={1} need_through={2} status={3} reasons={4}" -f `
            $(if ($h.LastSuccess) { $h.LastSuccess } else { "never" }),
            $(if ($h.CoverageThrough) { $h.CoverageThrough } else { "none" }),
            $h.NeedThrough,
            $(if ($h.LastStatus) { $h.LastStatus } else { "unknown" }),
            ($h.Reasons -join "; ")) -ForegroundColor Red
        Write-EarningsAlertRecord -Type "EARNINGS_DATA_STALE" -Severity "critical" -GlobalBlock $true `
            -Reasons @($h.Reasons) -UnknownSymbols $unknown -BlackoutDays $blackoutDays
    }
    if ($unknown.Count -gt 0) {
        Write-Host ("  [EARNINGS][UNKNOWN] no usable date for {0} -- blocking NEW entries in those symbols only" -f ($unknown -join ",")) -ForegroundColor DarkYellow
        Write-EarningsAlertRecord -Type "EARNINGS_SYMBOL_UNKNOWN" -Severity "warning" -GlobalBlock $false `
            -Reasons @("held/watchlist or cached symbol has unknown earnings date") -UnknownSymbols $unknown -BlackoutDays $blackoutDays
    }
}

# ── Refresh scheduling ────────────────────────────────────────────────────────

function Test-EarningsCacheHasLegacyNone($cal) {
    if ($null -eq $cal -or $null -eq $cal.symbols) { return $false }
    foreach ($p in @($cal.symbols | Get-Member -MemberType NoteProperty)) {
        $row = $cal.symbols.($p.Name)
        if ($null -eq $row) { continue }
        if ([string]$row.status -eq "none" -and -not (Test-EarningsKnownFund $p.Name)) { return $true }
    }
    return $false
}

function Test-EarningsRefreshDue {
    param($cal, [switch]$Force)
    if ($Force) { return $true }
    if ($null -eq $cal) { $cal = Load-EarningsCalendar }
    if (Test-EarningsCacheHasLegacyNone $cal) { return $true }
    $successStamp = if ($cal.last_success) { [string]$cal.last_success } else { [string]$cal.last_refreshed }
    if ([string]::IsNullOrWhiteSpace($successStamp)) { return $true }
    $successEt = ConvertTo-EarningsEasternDate $successStamp
    $todayEt = Get-EarningsEasternDate
    if ($successEt -ne $todayEt) { return $true }
    try {
        $age = (Get-Date) - [datetime]::Parse($successStamp)
        if ($age.TotalHours -ge 24) { return $true }
    } catch {
        return $true
    }
    return $false
}

function Test-EarningsAttemptBackoff {
    param($cal, [int]$blackoutDays = 2)
    if ($null -eq $cal) { $cal = Load-EarningsCalendar }
    if ([string]::IsNullOrWhiteSpace([string]$cal.last_attempted)) { return $false }
    try {
        $attemptAge = (Get-Date) - [datetime]::Parse([string]$cal.last_attempted)
        $attemptEt = ConvertTo-EarningsEasternDate ([string]$cal.last_attempted)
        $todayEt = Get-EarningsEasternDate
        # Yesterday's failed attempt must not delay today's first refresh.
        if ($attemptEt -ne $todayEt) { return $false }
        $healthy = Test-EarningsCalendarHealthy -blackoutDays $blackoutDays
        if ($attemptAge.TotalHours -lt 4 -and -not $healthy) { return $true }
    } catch {}
    return $false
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

# ── Yahoo Finance structured quote API (cookie + crumb) ───────────────────────
# Flow verified 2026-12-31: GET https://fc.yahoo.com (sets cookie; body may 404)
# -> GET https://query2.finance.yahoo.com/v1/test/getcrumb
# -> GET https://query2.finance.yahoo.com/v7/finance/quote?symbols=...&crumb=...
# Use earningsTimestampStart (next report). earningsTimestamp is the LAST
# report for names such as MSFT/AAPL.

function Get-YahooEarningsUserAgent {
    return "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
}

function Initialize-YahooQuoteSession {
    if ($script:EarningsYahooCrumbFetcher) {
        $crumb = & $script:EarningsYahooCrumbFetcher
        if ([string]::IsNullOrWhiteSpace([string]$crumb)) { return $null }
        $script:YahooQuoteCrumb = [string]$crumb
        return $script:YahooQuoteCrumb
    }
    if ($script:YahooQuoteCrumb -and $script:YahooQuoteSession) { return $script:YahooQuoteCrumb }

    $ua = Get-YahooEarningsUserAgent
    $session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
    try {
        $null = Invoke-WebRequest -Uri "https://fc.yahoo.com" -Method GET -WebSession $session `
            -UserAgent $ua -UseBasicParsing -TimeoutSec 8 -MaximumRedirection 5 -SkipHttpErrorCheck
    } catch {
        Write-Host ("  [EARNINGS][WARN] Yahoo cookie bootstrap failed: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
        return $null
    }
    try {
        $crumbResp = Invoke-WebRequest -Uri "https://query2.finance.yahoo.com/v1/test/getcrumb" -Method GET `
            -WebSession $session -UserAgent $ua -UseBasicParsing -TimeoutSec 8 -SkipHttpErrorCheck
        $crumb = [string]$crumbResp.Content
        if ($crumbResp.StatusCode -ge 400 -or [string]::IsNullOrWhiteSpace($crumb) -or $crumb.Length -gt 80 -or $crumb -match '<') {
            Write-Host ("  [EARNINGS][WARN] Yahoo crumb failed (HTTP {0})" -f $crumbResp.StatusCode) -ForegroundColor Yellow
            return $null
        }
        $script:YahooQuoteSession = $session
        $script:YahooQuoteCrumb = $crumb.Trim()
        return $script:YahooQuoteCrumb
    } catch {
        Write-Host ("  [EARNINGS][WARN] Yahoo crumb request failed: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
        return $null
    }
}

function ConvertFrom-YahooQuoteV7Result($quote) {
    if ($null -eq $quote) {
        return New-EarningsLookupResult -Ok $false -Unknown $true -Error "empty quote" -Source "yahoo_v7"
    }
    $sym = if ($quote.symbol) { ([string]$quote.symbol).ToUpper() } else { "" }
    $qt = if ($quote.quoteType) { [string]$quote.quoteType } else { "" }
    $isFund = (Test-EarningsFundQuoteType $qt) -or (Test-EarningsKnownFund $sym)

    # Next report window. Do NOT use earningsTimestamp -- that is the last
    # report for several liquid names (MSFT last=2026-10-28, next=2027-01-27).
    $start = $null
    if ($null -ne $quote.earningsTimestampStart) { $start = Convert-YahooUnixToEtDate $quote.earningsTimestampStart }
    if (-not $start -and $null -ne $quote.earningsTimestampEnd) { $start = Convert-YahooUnixToEtDate $quote.earningsTimestampEnd }

    if ($start) {
        return New-EarningsLookupResult -Ok $true -Date $start -None $false -Unknown $false -Source "yahoo_v7" -QuoteType $qt
    }
    if ($isFund) {
        return New-EarningsLookupResult -Ok $true -Date $null -None $true -Unknown $false -Source "yahoo_v7" -QuoteType $qt
    }
    # Equity present but no next-earnings timestamp: not a confirmed "no earnings".
    return New-EarningsLookupResult -Ok $false -Date $null -None $false -Unknown $true -Error "no earningsTimestampStart" -Source "yahoo_v7" -QuoteType $qt
}

function ConvertFrom-YahooQuoteV7Payload($payload, [string[]]$symbols) {
    $map = @{}
    $wanted = @($symbols | ForEach-Object { $_.ToUpper() })
    foreach ($s in $wanted) { $map[$s] = New-EarningsLookupResult -Ok $false -Unknown $true -Error "missing from v7 payload" -Source "yahoo_v7" }
    if ($null -eq $payload) { return $map }
    $result = $null
    if ($payload.quoteResponse -and $payload.quoteResponse.result) { $result = $payload.quoteResponse.result }
    elseif ($payload.result) { $result = $payload.result }
    foreach ($q in @($result)) {
        if ($null -eq $q -or -not $q.symbol) { continue }
        $sym = ([string]$q.symbol).ToUpper()
        $map[$sym] = ConvertFrom-YahooQuoteV7Result $q
    }
    return $map
}

function Invoke-YahooQuoteBatch([string[]]$symbols) {
    $wanted = @($symbols | Where-Object { $_ } | ForEach-Object { $_.ToUpper() } | Select-Object -Unique)
    $map = @{}
    if ($wanted.Count -eq 0) { return $map }

    if ($script:EarningsYahooQuoteFetcher) {
        $payload = & $script:EarningsYahooQuoteFetcher $wanted
        return ConvertFrom-YahooQuoteV7Payload $payload $wanted
    }

    $crumb = Initialize-YahooQuoteSession
    if (-not $crumb) {
        foreach ($s in $wanted) { $map[$s] = New-EarningsLookupResult -Ok $false -Unknown $true -Error "crumb unavailable" -Source "yahoo_v7" }
        return $map
    }

    $ua = Get-YahooEarningsUserAgent
    $chunkSize = 40
    for ($i = 0; $i -lt $wanted.Count; $i += $chunkSize) {
        $chunk = @($wanted[$i..([Math]::Min($i + $chunkSize - 1, $wanted.Count - 1))])
        $joined = ($chunk -join ",")
        $uri = "https://query2.finance.yahoo.com/v7/finance/quote?symbols=$joined&crumb=$([uri]::EscapeDataString($crumb))"
        try {
            $resp = Invoke-WebRequest -Uri $uri -Method GET -WebSession $script:YahooQuoteSession `
                -UserAgent $ua -Headers @{ Accept = "application/json" } -UseBasicParsing -TimeoutSec 12 -SkipHttpErrorCheck
            if ($resp.StatusCode -eq 401) {
                $script:YahooQuoteCrumb = $null
                $script:YahooQuoteSession = $null
                $crumb = Initialize-YahooQuoteSession
                if (-not $crumb) { throw "crumb refresh failed after 401" }
                $uri = "https://query2.finance.yahoo.com/v7/finance/quote?symbols=$joined&crumb=$([uri]::EscapeDataString($crumb))"
                $resp = Invoke-WebRequest -Uri $uri -Method GET -WebSession $script:YahooQuoteSession `
                    -UserAgent $ua -Headers @{ Accept = "application/json" } -UseBasicParsing -TimeoutSec 12 -SkipHttpErrorCheck
            }
            if ($resp.StatusCode -ge 400) { throw ("HTTP {0}" -f $resp.StatusCode) }
            $payload = $resp.Content | ConvertFrom-Json
            $part = ConvertFrom-YahooQuoteV7Payload $payload $chunk
            foreach ($k in $part.Keys) { $map[$k] = $part[$k] }
        } catch {
            Write-Host ("  [EARNINGS][WARN] Yahoo v7 quote batch failed: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
            foreach ($s in $chunk) {
                if (-not $map.ContainsKey($s)) {
                    $map[$s] = New-EarningsLookupResult -Ok $false -Unknown $true -Error $_.Exception.Message -Source "yahoo_v7"
                }
            }
        }
        if (-not $script:EarningsYahooQuoteFetcher) { Start-Sleep -Milliseconds 80 }
    }
    return $map
}

# ── Yahoo Finance HTML fallback (no API key) ──────────────────────────────────
# Quote pages embed calendarEvents.earningsDate. A loaded page with no date is
# 'none' only for ETFs/funds. Stocks without a date are unknown after one retry.

function ConvertFrom-YahooQuoteHtml([string]$html, [string]$symbol) {
    if ([string]::IsNullOrWhiteSpace($html)) {
        return New-EarningsLookupResult -Ok $false -Unknown $true -Error "empty body" -Source "yahoo_html"
    }
    $sym = $symbol.ToUpper()
    $looksLikeQuote = ($html -match [regex]::Escape($sym)) -or ($html -match 'quoteSummary') -or ($html -match 'Earnings Date')
    if (-not $looksLikeQuote) {
        return New-EarningsLookupResult -Ok $false -Unknown $true -Error "response is not a quote page" -Source "yahoo_html"
    }
    $qt = Get-YahooHtmlQuoteType $html
    $m = [regex]::Match($html, 'earningsDate\\":\[\{\\"raw\\":\d+,\\"fmt\\":\\"(\d{4}-\d{2}-\d{2})\\"\}')
    if (-not $m.Success) {
        $m = [regex]::Match($html, '"earningsDate"\s*:\s*\[\s*\{\s*"raw"\s*:\s*\d+\s*,\s*"fmt"\s*:\s*"(\d{4}-\d{2}-\d{2})"')
    }
    if ($m.Success) {
        return New-EarningsLookupResult -Ok $true -Date $m.Groups[1].Value -None $false -Unknown $false -Source "yahoo_html" -QuoteType $qt
    }
    $isFund = (Test-EarningsFundQuoteType $qt) -or (Test-EarningsKnownFund $sym)
    if ($isFund) {
        return New-EarningsLookupResult -Ok $true -Date $null -None $true -Unknown $false -Source "yahoo_html" -QuoteType $qt
    }
    # Valid stock quote page with no earningsDate: do not treat as clear.
    return New-EarningsLookupResult -Ok $false -Date $null -None $false -Unknown $true -Error "no earnings date parsed" -Source "yahoo_html" -QuoteType $qt
}

function _Fetch-YahooEarningsHtmlOnce([string]$symbol) {
    $sym = $symbol.ToUpper()
    if ($script:EarningsYahooFetcher) {
        return & $script:EarningsYahooFetcher $sym
    }
    $uri = "https://finance.yahoo.com/quote/$sym/"
    $headers = @{
        "User-Agent"      = (Get-YahooEarningsUserAgent)
        "Accept"          = "text/html,application/xhtml+xml"
        "Accept-Language" = "en-US,en;q=0.9"
    }
    try {
        $resp = Invoke-WebRequest -Uri $uri -Method GET -Headers $headers -UseBasicParsing -TimeoutSec 15
        $parsed = ConvertFrom-YahooQuoteHtml ([string]$resp.Content) $sym
        if (-not $parsed.Ok) {
            Write-Host ("  [EARNINGS][WARN] Yahoo HTML parse incomplete for {0}: {1}" -f $sym, $parsed.Error) -ForegroundColor Yellow
        }
        return $parsed
    } catch {
        Write-Host ("  [EARNINGS][WARN] Yahoo HTML fetch failed for {0}: {1}" -f $sym, $_.Exception.Message) -ForegroundColor Yellow
        return New-EarningsLookupResult -Ok $false -Unknown $true -Error $_.Exception.Message -Source "yahoo_html"
    }
}

function _Fetch-YahooEarningsForSymbol([string]$symbol) {
    $sym = $symbol.ToUpper()
    if ($script:YahooEarningsMemo.ContainsKey($sym)) { return $script:YahooEarningsMemo[$sym] }

    $parsed = _Fetch-YahooEarningsHtmlOnce $sym
    # Retry once when a stock page loaded without a date (AMZN was intermittently
    # cached 'none' on 2026-12-30, then later showed 2027-02-04).
    if ($parsed -and $parsed.Unknown -and -not (Test-EarningsKnownFund $sym)) {
        if (-not $script:EarningsYahooFetcher) { Start-Sleep -Milliseconds 200 }
        $retry = _Fetch-YahooEarningsHtmlOnce $sym
        if (Test-EarningsLookupUsable $retry) { $parsed = $retry }
        elseif ($retry) { $parsed = $retry }
    }
    $script:YahooEarningsMemo[$sym] = $parsed
    return $parsed
}

function Resolve-YahooEarningsForSymbol([string]$symbol) {
    # Prefer structured v7, then HTML. Used by fallback misses and on-demand lookup.
    $sym = $symbol.ToUpper()
    $quoteMap = $null
    if ($script:EarningsYahooQuoteFetcher -or (-not $script:EarningsYahooFetcher)) {
        $quoteMap = Invoke-YahooQuoteBatch @($sym)
        if ($quoteMap.ContainsKey($sym) -and (Test-EarningsLookupUsable $quoteMap[$sym])) {
            return $quoteMap[$sym]
        }
    }
    $html = _Fetch-YahooEarningsForSymbol $sym
    if (Test-EarningsLookupUsable $html) { return $html }
    if ($quoteMap -and $quoteMap.ContainsKey($sym) -and $quoteMap[$sym].Unknown) { return $quoteMap[$sym] }
    if ($html) { return $html }
    return New-EarningsLookupResult -Ok $false -Unknown $true -Error "yahoo sources failed" -Source "yahoo"
}

function Get-CachedSymbolEarnings($cal, [string]$symbol) {
    $sym = $symbol.ToUpper()
    if ($null -eq $cal.symbols) { return $null }
    if (-not (Get-Member -InputObject $cal.symbols -Name $sym -ErrorAction SilentlyContinue)) { return $null }
    return $cal.symbols.$sym
}

function Set-CachedSymbolEarnings($cal, [string]$symbol, $info) {
    $sym = $symbol.ToUpper()
    $status = "unknown"
    if ($info.None -and -not $info.Unknown) { $status = "none" }
    elseif ($info.Date) { $status = "dated" }
    elseif ($info.Unknown -or -not $info.Ok) { $status = "unknown" }
    $src = if ($info.Source) { [string]$info.Source } else { "yahoo" }
    $row = [pscustomobject]@{
        next_earnings_date = $(if ($info.Date) { $info.Date } else { $null })
        status             = $status
        source             = $src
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
        $status = [string]$cached.status
        if ($status -eq "none") {
            if (Test-EarningsKnownFund $sym) {
                return [pscustomobject]@{ Known = $true; Date = $null; Days = $null; Source = "yahoo_none" }
            }
            # Legacy stock 'none' is not trusted.
        } elseif ($status -eq "unknown") {
            # fall through to live lookup once; if that fails, stay unknown
        } elseif ($cached.next_earnings_date) {
            try {
                $dt = [datetime]::Parse([string]$cached.next_earnings_date).Date
                return [pscustomobject]@{ Known = $true; Date = $dt.ToString("yyyy-MM-dd"); Days = [int](($dt - $today).TotalDays); Source = "yahoo" }
            } catch {}
        }
    }

    # On-demand Yahoo lookup when the 14-day events list has no row for this name.
    $live = Resolve-YahooEarningsForSymbol $sym
    if ($live) {
        try {
            Set-CachedSymbolEarnings $cal $sym $live
            if ($script:EarningsPersistYahoo -ne $false) { Save-EarningsCalendar $cal }
        } catch {
            Write-Host ("  [EARNINGS][WARN] could not persist Yahoo date for {0}: {1}" -f $sym, $_.Exception.Message) -ForegroundColor Yellow
        }
        if ($live.None -and -not $live.Unknown) {
            return [pscustomobject]@{ Known = $true; Date = $null; Days = $null; Source = "yahoo_none" }
        }
        if ($live.Date) {
            $dt = [datetime]::Parse($live.Date).Date
            return [pscustomobject]@{ Known = $true; Date = $live.Date; Days = [int](($dt - $today).TotalDays); Source = $(if ($live.Source) { $live.Source } else { "yahoo" }) }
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

    # Fresh = last success is from today (ET) and younger than 24h, and the
    # cache is not carrying legacy stock 'none' rows from the HTML parse bug.
    if (-not $Force -and -not (Test-EarningsRefreshDue $cal)) {
        Write-Host ("  [EARNINGS] cache fresh for today ({0} events)" -f @($cal.events).Count) -ForegroundColor DarkGray
        Write-EarningsFreshnessAlert -blackoutDays $blackoutDays
        return @($cal.events).Count
    }

    # Back off attempts too: if we tried <4h ago today and failed, don't retry yet.
    # A failed attempt yesterday does not delay today's first refresh.
    if (-not $Force -and (Test-EarningsAttemptBackoff $cal $blackoutDays)) {
        try {
            $attemptAge = (Get-Date) - [datetime]::Parse($cal.last_attempted)
            Write-Host ("  [EARNINGS] last attempt {0:F1}h ago failed -- backing off (cached events: {1})" -f `
                $attemptAge.TotalHours, @($cal.events).Count) -ForegroundColor DarkYellow
        } catch {
            Write-Host "  [EARNINGS] last attempt failed -- backing off" -ForegroundColor DarkYellow
        }
        Write-EarningsFreshnessAlert -blackoutDays $blackoutDays
        return @($cal.events).Count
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
        Write-EarningsFreshnessAlert -blackoutDays $blackoutDays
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
        Write-EarningsFreshnessAlert -blackoutDays $blackoutDays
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
    # Also refresh names already in the per-symbol cache (watchlist/on-demand).
    if ($cal.symbols) {
        $symbols += @($cal.symbols | Get-Member -MemberType NoteProperty | ForEach-Object { $_.Name })
    }
    $symbols = @($symbols | ForEach-Object { $_.ToUpper() } | Select-Object -Unique)

    Write-Host ("  [EARNINGS] Yahoo fallback: fetching next earnings for {0} symbols..." -f $symbols.Count) -ForegroundColor Cyan

    # Structured v7 first, unless a legacy HTML-only test mock is installed.
    $quoteMap = @{}
    $tryQuote = $script:EarningsYahooQuoteFetcher -or (-not $script:EarningsYahooFetcher)
    if ($tryQuote) {
        Write-Host "  [EARNINGS] Yahoo v7 quote API (earningsTimestampStart)..." -ForegroundColor Cyan
        $quoteMap = Invoke-YahooQuoteBatch $symbols
    }

    $ok = 0; $fail = 0
    $events = @()
    foreach ($sym in $symbols) {
        $info = $null
        if ($quoteMap -and $quoteMap.ContainsKey($sym) -and (Test-EarningsLookupUsable $quoteMap[$sym])) {
            $info = $quoteMap[$sym]
        } else {
            $info = _Fetch-YahooEarningsForSymbol $sym
            if (-not (Test-EarningsLookupUsable $info) -and $quoteMap.ContainsKey($sym) -and $quoteMap[$sym].Unknown) {
                # Keep unknown rather than inventing 'none'.
                if (-not $info -or -not $info.Unknown) { $info = $quoteMap[$sym] }
            }
        }
        if (-not (Test-EarningsLookupUsable $info)) {
            $fail++
            if ($info) { Set-CachedSymbolEarnings $cal $sym $info }
            continue
        }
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
        if (-not $script:EarningsYahooFetcher -and -not $script:EarningsYahooQuoteFetcher) { Start-Sleep -Milliseconds 40 }
    }

    Write-Host ("  [EARNINGS] Yahoo fallback result: {0} ok, {1} failed" -f $ok, $fail) -ForegroundColor $(if ($fail -gt 0) { "Yellow" } else { "Green" })
    # Need a usable majority; unparsed/unknown pages do not count as OK.
    # A handful of misses can be filled on demand later and stay per-symbol blocked.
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

    # Per-symbol coverage (Yahoo fallback): unknown date => BLOCK that symbol.
    $info = Resolve-SymbolEarningsDate $symbol
    if (-not $info.Known) { return $true }
    if ($null -eq $info.Days) { return $false }
    if ([int]$info.Days -lt 0) { return $false }
    return ([int]$info.Days -le $blackoutDays)
}
