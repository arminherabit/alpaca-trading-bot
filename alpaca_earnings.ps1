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
#   HARD REJECT:     symbol has earnings today or within the next
#                    $cfg.earnings_blackout_sessions NYSE trading sessions
#                    (weekends and NYSE holidays skipped), OR the calendar is
#                    stale / the symbol's date is unknown (fail-safe: block
#                    NEW entries). Rollback: earnings_session_blackout=false
#                    restores calendar-day counting via earnings_blackout_days.
#   SCORE BONUS:     S026 run-up bonus, default 0 (earnings_runup_bonus).
#
# Exports:
#   Refresh-EarningsCalendar  $cfg [forceRefresh]   -> int (events cached)
#   Get-DaysToEarnings        $symbol               -> int or $null
#   Get-SessionsToEarnings    $symbol               -> int or $null
#   Test-EarningsBlackout     $symbol $blackoutDays -> bool
#   Test-EarningsCalendarHealthy                    -> bool
#   Write-EarningsFreshnessAlert                    -> void
#   Test-EarningsRefreshDue                         -> bool
#   Get-EarningsPreExitDecision                     -> shadow pre-earnings exit
#
# Cache file schema (earnings_calendar.json):
#   { last_refreshed, last_attempted, last_success, last_status, source,
#     coverage_from, coverage_through, coverage_mode,
#     events: [ { symbol, date, time } ],
#     symbols: { SYM: { next_earnings_date, status, source } } }
#
# Per-symbol status:
#   dated         -- next earnings date is today or in the future
#   just_reported -- the only known date is 1..7 calendar days in the past
#                    (Yahoo has not posted the next date yet). NEW entries
#                    are allowed: the print already happened. Logged once
#                    per ET day so the grace is visible, not silent.
#   none          -- confirmed ETF/fund with no earnings, OR a structured source
#                    explicitly returned no earnings for a fund
#   unknown       -- stock page/API loaded but no usable date after retry,
#                    OR the only known date is more than 7 days in the past.
#                    NEW entries in that symbol are blocked. A genuinely
#                    dateless small-cap (ANT on 2026-12-31 showed '--') is
#                    treated as unknown: conservative, per-symbol, not a
#                    global halt. A stale past date (AMOD 2024-11-18, etc.)
#                    is unknown, not 'clear'.
#
# Get-DaysToEarnings still reads the 14-day events list only, so the long-call
# earnings horizon is unchanged. Per-symbol Yahoo dates beyond that window are
# used only by the stock-entry blackout fail-safe.
#
# Monitor: data/alerts.jsonl (one JSON object per line). Watch for
#   type=EARNINGS_DATA_STALE         -- calendar unhealthy, NEW entries blocked globally
#   type=EARNINGS_SYMBOL_UNKNOWN     -- held/watchlist name has no usable date
#   type=EARNINGS_SOURCE_DEGRADED    -- Nasdaq down for the ET day, Yahoo in use
#   type=EARNINGS_SESSION_BLACKOUT   -- NEW entry blocked: report due today or within N sessions
#   type=EARNINGS_PRE_EXIT_SHADOW    -- would close before earnings (shadow; no orders)
# Deduped via dedupe_key:
#   EARNINGS_DATA_STALE / EARNINGS_SOURCE_DEGRADED  -- once per ET day
#   EARNINGS_SYMBOL_UNKNOWN / EARNINGS_SESSION_BLACKOUT / EARNINGS_PRE_EXIT_SHADOW
#     -- once per symbol per ET day, so a later unknown name is not silent.
#
# Past-date rule: a next date must be today or later to count as dated.
# A date 1..7 days in the past is just_reported (Yahoo lag after a print).
# Older than 7 days with no next date is unknown and blocks that symbol.

$EarningsPath         = Join-Path $PSScriptRoot "earnings_calendar.json"
$EarningsOverridePath = Join-Path $PSScriptRoot "data/earnings_override.json"
$EarningsAlertsPath   = Join-Path $PSScriptRoot "data/alerts.jsonl"
$EarningsPreExitShadowPath = Join-Path $PSScriptRoot "data/earnings_pre_exit_shadow.jsonl"
$EarningsStatePath    = Join-Path $PSScriptRoot "alpaca_state.json"
$EarningsJournalPath  = Join-Path $PSScriptRoot "alpaca_journal.json"
$EarningsConfigPath   = Join-Path $PSScriptRoot "alpaca_config.json"

# Session-blackout defaults. Live once merged. Tests may override via
# $script:EarningsSessionBlackout / $script:EarningsBlackoutSessions.
$script:EarningsSessionBlackout = $true
$script:EarningsBlackoutSessions = 2
$script:EarningsRunupBonus = 0.0
$script:EarningsPreExitMode = "shadow"
$script:EarningsPreExitAtr = 2.0
$script:EarningsBlackoutLogged = @{}
$script:EarningsConfigLoaded = $false

# Live on merge: prune cache rows that are not universe / held / watchlist
# after N days, and keep the 60% health check on that keep-set only.
$script:EarningsCachePruneDays = 7
$script:EarningsShadowLookupBlock = @{}
$script:EarningsPruneLogged = $false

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
$script:EarningsNasdaqLastError = $null
$script:EarningsQuietHtml = $false

# Days after a print during which a past-only Yahoo date is treated as
# just-reported rather than unknown. Beyond this, the next date is unknown.
$EarningsPastDateGraceDays = 7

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
    $dto = Convert-YahooUnixToEtDateTime $unix
    if ($null -eq $dto) { return $null }
    return $dto.ToString("yyyy-MM-dd")
}

function Convert-YahooUnixToEtDateTime($unix) {
    if ($null -eq $unix -or [string]::IsNullOrWhiteSpace([string]$unix)) { return $null }
    try {
        $n = [int64]$unix
        if ($n -le 0) { return $null }
        $utc = [datetime]::SpecifyKind([datetime]'1970-01-01', 'Utc').AddSeconds($n)
        try   { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById("Eastern Standard Time") }
        catch { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById("America/New_York") }
        return [System.TimeZoneInfo]::ConvertTimeFromUtc($utc, $tz)
    } catch {
        return $null
    }
}

# ── NYSE trading calendar ─────────────────────────────────────────────────────
# Weekends plus published NYSE holidays. Early-close days still count as
# sessions. Used by the earnings blackout so a Friday entry cannot sit one
# session ahead of a Monday report.

function Get-WesternEasterSunday([int]$year) {
    $a = $year % 19
    $b = [int][Math]::Floor($year / 100)
    $c = $year % 100
    $d = [int][Math]::Floor($b / 4)
    $e = $b % 4
    $f = [int][Math]::Floor(($b + 8) / 25)
    $g = [int][Math]::Floor(($b - $f + 1) / 3)
    $h = (19 * $a + $b - $d - $g + 15) % 30
    $i = [int][Math]::Floor($c / 4)
    $k = $c % 4
    $l = (32 + 2 * $e + 2 * $i - $h - $k) % 7
    $m = [int][Math]::Floor(($a + 11 * $h + 22 * $l) / 451)
    $month = [int][Math]::Floor(($h + $l - 7 * $m + 114) / 31)
    $day = (($h + $l - 7 * $m + 114) % 31) + 1
    return [datetime]::new($year, $month, $day)
}

function Get-NyseObservedFixedHoliday([datetime]$date) {
    if ($date.DayOfWeek -eq [DayOfWeek]::Saturday) { return $date.AddDays(-1).Date }
    if ($date.DayOfWeek -eq [DayOfWeek]::Sunday) { return $date.AddDays(1).Date }
    return $date.Date
}

function Get-NthWeekdayOfMonth([int]$year, [int]$month, [DayOfWeek]$dow, [int]$n) {
    $d = [datetime]::new($year, $month, 1)
    while ($d.DayOfWeek -ne $dow) { $d = $d.AddDays(1) }
    return $d.AddDays(7 * ($n - 1)).Date
}

function Get-LastWeekdayOfMonth([int]$year, [int]$month, [DayOfWeek]$dow) {
    $d = [datetime]::new($year, $month, [datetime]::DaysInMonth($year, $month))
    while ($d.DayOfWeek -ne $dow) { $d = $d.AddDays(-1) }
    return $d.Date
}

function Get-NyseHolidayDates([int]$year) {
    $out = New-Object 'System.Collections.Generic.HashSet[string]'
    $add = {
        param($dt)
        if ($null -eq $dt) { return }
        [void]$out.Add(([datetime]$dt).ToString("yyyy-MM-dd"))
    }
    # New Year's Day. Saturday -> prior Friday (which may fall in year-1).
    & $add (Get-NyseObservedFixedHoliday ([datetime]::new($year, 1, 1)))
    & $add (Get-NthWeekdayOfMonth $year 1 ([DayOfWeek]::Monday) 3)          # MLK
    & $add (Get-NthWeekdayOfMonth $year 2 ([DayOfWeek]::Monday) 3)          # Presidents
    & $add ((Get-WesternEasterSunday $year).AddDays(-2).Date)               # Good Friday
    & $add (Get-LastWeekdayOfMonth $year 5 ([DayOfWeek]::Monday))           # Memorial
    if ($year -ge 2022) {
        & $add (Get-NyseObservedFixedHoliday ([datetime]::new($year, 6, 19)))  # Juneteenth
    }
    & $add (Get-NyseObservedFixedHoliday ([datetime]::new($year, 7, 4)))
    & $add (Get-NthWeekdayOfMonth $year 9 ([DayOfWeek]::Monday) 1)          # Labor
    & $add (Get-NthWeekdayOfMonth $year 11 ([DayOfWeek]::Thursday) 4)       # Thanksgiving
    & $add (Get-NyseObservedFixedHoliday ([datetime]::new($year, 12, 25)))
    # Next year's New Year's observed on Dec 31 of this year.
    $nyNext = Get-NyseObservedFixedHoliday ([datetime]::new($year + 1, 1, 1))
    if ($nyNext.Year -eq $year) { & $add $nyNext }
    return $out
}

function Test-NyseHoliday([datetime]$date) {
    $d = $date.Date
    $want = $d.ToString("yyyy-MM-dd")
    foreach ($h in @(Get-NyseHolidayDates $d.Year)) {
        if ([string]$h -eq $want) { return $true }
    }
    return $false
}

function Test-NyseSession([datetime]$date) {
    $d = $date.Date
    if ($d.DayOfWeek -eq [DayOfWeek]::Saturday -or $d.DayOfWeek -eq [DayOfWeek]::Sunday) { return $false }
    return -not (Test-NyseHoliday $d)
}

function Get-NyseNextSession([datetime]$date) {
    $d = $date.Date.AddDays(1)
    for ($i = 0; $i -lt 15; $i++) {
        if (Test-NyseSession $d) { return $d }
        $d = $d.AddDays(1)
    }
    return $d
}

function Get-NysePrevSession([datetime]$date) {
    $d = $date.Date.AddDays(-1)
    for ($i = 0; $i -lt 15; $i++) {
        if (Test-NyseSession $d) { return $d }
        $d = $d.AddDays(-1)
    }
    return $d
}

function Get-NyseSessionOnOrAfter([datetime]$date) {
    $d = $date.Date
    if (Test-NyseSession $d) { return $d }
    return Get-NyseNextSession $d
}

function Get-NyseDateAfterSessions([datetime]$from, [int]$n) {
    $d = $from.Date
    $left = [Math]::Max(0, $n)
    while ($left -gt 0) {
        $d = Get-NyseNextSession $d
        $left--
    }
    return $d
}

# Trading sessions from $from to $to.
# Same session date -> 0. Friday -> Monday = 1. Holiday/weekend report dates
# map forward to the next session (conservative: first session that can gap).
function Get-NyseSessionsUntil([datetime]$from, [datetime]$to) {
    $a = $from.Date
    $b = Get-NyseSessionOnOrAfter $to.Date
    if ($b -lt $a) { return -1 }
    if ($b -eq $a) { return 0 }
    $n = 0
    $d = $a
    while ($d -lt $b) {
        $d = $d.AddDays(1)
        if (Test-NyseSession $d) { $n++ }
        if ($n -gt 400) { break }
    }
    return $n
}

function Get-EarningsTiming([string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return "unknown" }
    $t = $raw.Trim().ToLowerInvariant()
    if ($t -match 'pre-market|premarket|before.?open|bmo|time-pre') { return "before_open" }
    if ($t -match 'after-hours|after.?close|amc|time-after|post-market|postmarket') { return "after_close" }
    return "unknown"
}

function Get-EarningsTimingFromEtDateTime($dto) {
    if ($null -eq $dto) { return "unknown" }
    $h = [int]$dto.Hour
    $m = [int]$dto.Minute
    # Midnight is a placeholder stamp, not a real before-open print.
    if ($h -eq 0 -and $m -eq 0) { return "unknown" }
    if ($h -lt 9 -or ($h -eq 9 -and $m -lt 30)) { return "before_open" }
    if ($h -ge 16) { return "after_close" }
    return "unknown"
}

# Last session whose close is still ahead of the report gap.
# after_close: the report date's session (gap is the next open).
# before_open / unknown: the prior session (conservative).
function Get-LastCloseAheadOfEarnings([datetime]$reportDate, [string]$timing) {
    $session = Get-NyseSessionOnOrAfter $reportDate.Date
    $t = if ($timing) { $timing } else { "unknown" }
    if ($t -eq "after_close") { return $session }
    return Get-NysePrevSession $session
}

function Import-EarningsRuntimeConfig {
    if ($script:EarningsConfigLoaded) { return }
    $script:EarningsConfigLoaded = $true
    if (-not (Test-Path $EarningsConfigPath)) { return }
    try {
        $cfg = Get-Content $EarningsConfigPath -Raw | ConvertFrom-Json
        if ($null -ne $cfg.earnings_session_blackout) {
            $script:EarningsSessionBlackout = [bool]$cfg.earnings_session_blackout
        }
        if ($null -ne $cfg.earnings_blackout_sessions) {
            $script:EarningsBlackoutSessions = [int]$cfg.earnings_blackout_sessions
        } elseif ($null -ne $cfg.earnings_blackout_days) {
            $script:EarningsBlackoutSessions = [int]$cfg.earnings_blackout_days
        }
        if ($null -ne $cfg.earnings_runup_bonus) {
            $script:EarningsRunupBonus = [double]$cfg.earnings_runup_bonus
        }
        if ($cfg.earnings_pre_exit_mode) {
            $m = ([string]$cfg.earnings_pre_exit_mode).Trim().ToLower()
            if ($m -in @("off", "shadow")) { $script:EarningsPreExitMode = $m }
            else { $script:EarningsPreExitMode = "shadow" }
        }
        if ($null -ne $cfg.earnings_pre_exit_atr) {
            $script:EarningsPreExitAtr = [double]$cfg.earnings_pre_exit_atr
        }
    } catch {}
}

function Test-EarningsSessionBlackoutOn {
    Import-EarningsRuntimeConfig
    return [bool]$script:EarningsSessionBlackout
}

function Get-EarningsBlackoutLimit([int]$blackoutDays = 2) {
    Import-EarningsRuntimeConfig
    if (Test-EarningsSessionBlackoutOn) {
        if ($script:EarningsBlackoutSessions -gt 0) { return [int]$script:EarningsBlackoutSessions }
        return [Math]::Max(0, $blackoutDays)
    }
    return [Math]::Max(0, $blackoutDays)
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
        [bool]$JustReported = $false,
        [string]$Error = $null,
        [string]$Source = "",
        [string]$QuoteType = "",
        [string]$Time = ""
    )
    return [pscustomobject]@{
        Ok           = $Ok
        Date         = $Date
        None         = $None
        Unknown      = $Unknown
        JustReported = $JustReported
        Error        = $Error
        Source       = $Source
        QuoteType    = $QuoteType
        Time         = $Time
        Timing       = (Get-EarningsTiming $Time)
    }
}

function Get-EarningsDateAgeDays([string]$dateStr) {
    if ([string]::IsNullOrWhiteSpace($dateStr)) { return $null }
    try {
        $dt = [datetime]::Parse($dateStr).Date
        return [int](($dt - (Get-Date).Date).TotalDays)
    } catch {
        return $null
    }
}

function Get-EarningsDateDisposition([string]$dateStr) {
    $days = Get-EarningsDateAgeDays $dateStr
    if ($null -eq $days) { return "missing" }
    if ($days -ge 0) { return "upcoming" }
    if ($days -ge (-1 * [int]$EarningsPastDateGraceDays)) { return "just_reported" }
    return "expired"
}

function ConvertTo-NormalizedEarningsLookup($info) {
    if ($null -eq $info) {
        return New-EarningsLookupResult -Ok $false -Unknown $true -Error "empty lookup"
    }
    $src = if ($info.Source) { [string]$info.Source } else { "" }
    $qt  = if ($info.QuoteType) { [string]$info.QuoteType } else { "" }
    $tm  = ""
    if ($info.Time) { $tm = [string]$info.Time }
    elseif ($info.Timing -and [string]$info.Timing -ne "unknown") { $tm = [string]$info.Timing }
    if ($info.None -and -not $info.Unknown) {
        return New-EarningsLookupResult -Ok $true -Date $null -None $true -Unknown $false -Source $src -QuoteType $qt -Time $tm
    }
    if (-not $info.Date) {
        return New-EarningsLookupResult -Ok ([bool]$info.Ok) -Date $null -None ([bool]$info.None) `
            -Unknown ([bool]$info.Unknown -or -not $info.Ok) -Error $info.Error -Source $src -QuoteType $qt -Time $tm
    }
    $disp = Get-EarningsDateDisposition ([string]$info.Date)
    if ($disp -eq "upcoming") {
        return New-EarningsLookupResult -Ok $true -Date ([string]$info.Date) -None $false -Unknown $false `
            -JustReported $false -Source $src -QuoteType $qt -Time $tm
    }
    if ($disp -eq "just_reported") {
        return New-EarningsLookupResult -Ok $true -Date ([string]$info.Date) -None $false -Unknown $false `
            -JustReported $true -Source $src -QuoteType $qt -Time $tm
    }
    return New-EarningsLookupResult -Ok $false -Date ([string]$info.Date) -None $false -Unknown $true `
        -JustReported $false -Error ("earnings date {0} is in the past and no next date is posted" -f $info.Date) `
        -Source $src -QuoteType $qt -Time $tm
}

function Test-EarningsLookupUsable($info) {
    # Dated / just-reported stocks and confirmed fund 'none' count as coverage.
    # Unparsed stock pages and expired past dates (unknown) do not.
    if ($null -eq $info) { return $false }
    $n = ConvertTo-NormalizedEarningsLookup $info
    if ($n.Unknown) { return $false }
    if (-not $n.Ok) { return $false }
    if ($n.Date) { return $true }
    if ($n.None) { return $true }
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
        @{ N = "coverage_mode";    V = "" },
        @{ N = "nasdaq_down_et_date"; V = "" },
        @{ N = "nasdaq_down_reason";  V = "" }
    )) {
        if (-not (Get-Member -InputObject $cal -Name $pair.N -MemberType NoteProperty -ErrorAction SilentlyContinue)) {
            $cal | Add-Member -NotePropertyName $pair.N -NotePropertyValue $pair.V -Force
        }
    }
    if (-not (Get-Member -InputObject $cal -Name "log_state" -MemberType NoteProperty -ErrorAction SilentlyContinue) -or $null -eq $cal.log_state) {
        $cal | Add-Member -NotePropertyName "log_state" -NotePropertyValue ([pscustomobject]@{
            et_date = ""
            nasdaq_unavailable_logged = $false
            unknown_detail_logged = @()
            just_reported_logged = @()
        }) -Force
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

function Import-EarningsPruneConfig {
    if (-not (Test-Path $EarningsConfigPath)) { return }
    try {
        $cfg = Get-Content $EarningsConfigPath -Raw | ConvertFrom-Json
        if ($null -ne $cfg.earnings_cache_prune_days) {
            $script:EarningsCachePruneDays = [int]$cfg.earnings_cache_prune_days
        }
    } catch {}
}

function Get-EarningsHeldAndWatchSymbols {
    $out = New-Object 'System.Collections.Generic.HashSet[string]'
    $add = {
        param($s)
        if ([string]::IsNullOrWhiteSpace([string]$s)) { return }
        [void]$out.Add(([string]$s).ToUpper())
    }
    if (Test-Path $EarningsStatePath) {
        try {
            $st = Get-Content $EarningsStatePath -Raw | ConvertFrom-Json
            foreach ($s in @($st.active_watchlist)) { & $add $s }
            foreach ($s in @($st.aggr_watchlist)) { & $add $s }
        } catch {}
    }
    if (Test-Path $EarningsJournalPath) {
        try {
            $j = Get-Content $EarningsJournalPath -Raw | ConvertFrom-Json
            foreach ($row in @($j.open)) { if ($row -and $row.symbol) { & $add $row.symbol } }
        } catch {}
    }
    return $out
}

function Get-EarningsKeepSymbols {
    Import-EarningsPruneConfig
    $keep = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($s in @($EarningsFallbackSymbols)) { [void]$keep.Add($s.ToUpper()) }
    foreach ($s in @("SPY", "QQQ")) { [void]$keep.Add($s) }
    foreach ($s in @(Get-EarningsHeldAndWatchSymbols)) { [void]$keep.Add([string]$s) }
    if (Test-Path $EarningsOverridePath) {
        try {
            $ovr = Get-Content $EarningsOverridePath -Raw | ConvertFrom-Json
            if ($ovr -and $ovr.symbols) {
                foreach ($n in @($ovr.symbols | Get-Member -MemberType NoteProperty | ForEach-Object { $_.Name })) {
                    [void]$keep.Add($n.ToUpper())
                }
            }
        } catch {}
    }
    return @($keep)
}

function Test-EarningsSymbolInKeepSet([string]$symbol) {
    if ([string]::IsNullOrWhiteSpace($symbol)) { return $false }
    return (@(Get-EarningsKeepSymbols) -contains $symbol.ToUpper())
}

function Register-EarningsShadowLookupBlock([string[]]$symbols) {
    $script:EarningsShadowLookupBlock = @{}
    foreach ($s in @($symbols)) {
        if ([string]::IsNullOrWhiteSpace($s)) { continue }
        $script:EarningsShadowLookupBlock[$s.ToUpper()] = $true
    }
}

function Test-EarningsLookupAllowed([string]$symbol) {
    if ([string]::IsNullOrWhiteSpace($symbol)) { return $false }
    $sym = $symbol.ToUpper()
    if ($script:EarningsShadowLookupBlock.ContainsKey($sym) -and -not (Test-EarningsSymbolInKeepSet $sym)) {
        return $false
    }
    return $true
}

function Remove-StaleEarningsCacheSymbols($cal) {
    Import-EarningsPruneConfig
    if ($null -eq $cal -or $null -eq $cal.symbols) { return @() }
    $keep = Get-EarningsKeepSymbols
    $cutoff = (Get-Date).AddDays(-1 * [Math]::Max(0, [int]$script:EarningsCachePruneDays))
    $removed = @()
    $names = @($cal.symbols | Get-Member -MemberType NoteProperty | ForEach-Object { $_.Name })
    foreach ($sym in $names) {
        $u = $sym.ToUpper()
        if (@($keep) -contains $u) { continue }
        $row = $cal.symbols.$sym
        $fetched = $null
        if ($row -and $row.fetched_at) {
            try { $fetched = [datetime]::Parse([string]$row.fetched_at) } catch { $fetched = $null }
        }
        if ($null -eq $fetched -or $fetched -lt $cutoff) {
            $cal.symbols.PSObject.Properties.Remove($sym)
            $removed += $u
        }
    }
    if ($removed.Count -gt 0) {
        Write-Host ("  [EARNINGS] pruned {0} cache symbol(s) outside universe/held/watchlist after {1}d: {2}" -f `
            $removed.Count, $script:EarningsCachePruneDays, (($removed | Select-Object -First 20) -join ", ")) -ForegroundColor DarkGray
    }
    return @($removed)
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
    $limit = Get-EarningsBlackoutLimit $blackoutDays
    if (Test-EarningsSessionBlackoutOn) {
        $needThrough = Get-NyseDateAfterSessions $today $limit
    } else {
        $needThrough = $today.AddDays([Math]::Max(0, $blackoutDays))
    }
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
        if ($status -eq "none" -and -not (Test-EarningsKnownFund $sym)) { $unknown += $sym; continue }
        # Past date stored as 'dated' (Yahoo v7 earningsTimestampStart lag).
        if ($cached.next_earnings_date -and -not (Test-EarningsKnownFund $sym)) {
            $disp = Get-EarningsDateDisposition ([string]$cached.next_earnings_date)
            if ($disp -eq "expired") { $unknown += $sym }
        }
    }
    return @($unknown | Select-Object -Unique)
}

function Get-EarningsUnknownReason($cal, [string]$symbol) {
    $cached = Get-CachedSymbolEarnings $cal $symbol
    if ($null -eq $cached) { return "no cached earnings row" }
    if ($cached.reason) { return [string]$cached.reason }
    $status = [string]$cached.status
    if ($status -eq "none" -and -not (Test-EarningsKnownFund $symbol)) {
        return "legacy stock cache status none"
    }
    if ($cached.next_earnings_date) {
        $disp = Get-EarningsDateDisposition ([string]$cached.next_earnings_date)
        if ($disp -eq "expired") {
            return ("earnings date {0} is in the past and no next date is posted" -f $cached.next_earnings_date)
        }
    }
    if ($status -eq "unknown") { return "no usable earnings date" }
    return "no usable earnings date"
}

function Get-EarningsLogState($cal) {
    $todayEt = Get-EarningsEasternDate
    if ($null -eq $cal.log_state) {
        $cal | Add-Member -NotePropertyName "log_state" -NotePropertyValue ([pscustomobject]@{
            et_date = $todayEt
            nasdaq_unavailable_logged = $false
            unknown_detail_logged = @()
            just_reported_logged = @()
        }) -Force
    }
    if ([string]$cal.log_state.et_date -ne $todayEt) {
        $cal.log_state.et_date = $todayEt
        $cal.log_state.nasdaq_unavailable_logged = $false
        $cal.log_state.unknown_detail_logged = @()
        $cal.log_state.just_reported_logged = @()
    }
    if ($null -eq $cal.log_state.unknown_detail_logged) { $cal.log_state.unknown_detail_logged = @() }
    if ($null -eq $cal.log_state.just_reported_logged) { $cal.log_state.just_reported_logged = @() }
    return $cal.log_state
}

function Test-EarningsNasdaqDownToday($cal) {
    if ($null -eq $cal) { $cal = Load-EarningsCalendar }
    $down = [string]$cal.nasdaq_down_et_date
    if ([string]::IsNullOrWhiteSpace($down)) { return $false }
    return ($down -eq (Get-EarningsEasternDate))
}

function Set-EarningsNasdaqDown($cal, [string]$reason) {
    $cal.nasdaq_down_et_date = Get-EarningsEasternDate
    $cal.nasdaq_down_reason = $(if ($reason) { $reason } else { "Nasdaq fetch failed" })
}

function Clear-EarningsNasdaqDown($cal) {
    $cal.nasdaq_down_et_date = ""
    $cal.nasdaq_down_reason = ""
}

function Write-EarningsNasdaqUnavailable {
    param($cal, [string]$Reason, [int]$BlackoutDays = 2)
    if ($null -eq $cal) { $cal = Load-EarningsCalendar }
    $state = Get-EarningsLogState $cal
    $why = if ($Reason) { $Reason } elseif ($cal.nasdaq_down_reason) { [string]$cal.nasdaq_down_reason } else { "Nasdaq fetch failed" }
    if (-not [bool]$state.nasdaq_unavailable_logged) {
        Write-Host ("  [EARNINGS] Nasdaq unavailable, using Yahoo ({0})" -f $why) -ForegroundColor DarkYellow
        $state.nasdaq_unavailable_logged = $true
        $cal.log_state = $state
        try { Save-EarningsCalendar $cal } catch {}
    }
    Write-EarningsAlertRecord -Type "EARNINGS_SOURCE_DEGRADED" -Severity "info" -GlobalBlock $false `
        -Reasons @("Nasdaq unavailable, using Yahoo", $why) -UnknownSymbols @() -BlackoutDays $BlackoutDays
}

function Test-EarningsAlertPerSymbol([string]$Type) {
    return @("EARNINGS_SYMBOL_UNKNOWN", "EARNINGS_SESSION_BLACKOUT", "EARNINGS_PRE_EXIT_SHADOW") -contains $Type
}

function Test-EarningsAlertAlreadyWritten([string]$path, [string]$Type, [string]$etDate, [string]$symbol) {
    if (-not (Test-Path $path)) { return $false }
    $dayKey = "{0}:{1}" -f $Type, $etDate
    $symKey = $null
    if ($symbol) { $symKey = "{0}:{1}:{2}" -f $Type, $etDate, $symbol.ToUpper() }
    try {
        foreach ($line in @(Get-Content $path -ErrorAction SilentlyContinue)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try {
                $row = $line | ConvertFrom-Json
                $key = [string]$row.dedupe_key
                if ($symKey -and $key -eq $symKey) { return $true }
                if (-not (Test-EarningsAlertPerSymbol $Type)) {
                    if ($key -eq $dayKey) { return $true }
                    continue
                }
                # Legacy day-level unknown alert: it covers only the symbols it listed.
                # A name that became unknown later that day must still alert.
                if ($key -eq $dayKey -and $symbol) {
                    $listed = @($row.unknown_symbols | ForEach-Object { ([string]$_).ToUpper() })
                    if ($listed -contains $symbol.ToUpper()) { return $true }
                }
            } catch {}
        }
    } catch {}
    return $false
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
    $path = $EarningsAlertsPath
    if ([string]::IsNullOrWhiteSpace($path)) { return }
    $dir = Split-Path -Parent $path
    if ($dir -and -not (Test-Path $dir)) {
        try { New-Item -ItemType Directory -Path $dir -Force | Out-Null } catch { return }
    }

    $targets = @("")
    if (Test-EarningsAlertPerSymbol $Type) {
        $targets = @($UnknownSymbols | Where-Object { $_ } | ForEach-Object { ([string]$_).ToUpper() } | Select-Object -Unique)
        if ($targets.Count -eq 0) { return }
    }

    $h = Get-EarningsCalendarHealth -blackoutDays $BlackoutDays
    foreach ($sym in $targets) {
        if (Test-EarningsAlertAlreadyWritten $path $Type $etDate $sym) { continue }
        $dedupe = if ($sym) { "{0}:{1}:{2}" -f $Type, $etDate, $sym } else { "{0}:{1}" -f $Type, $etDate }
        $listed = if ($sym) { @($sym) } else { @($UnknownSymbols) }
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
            unknown_symbols  = @($listed)
            watch            = "data/alerts.jsonl field type=$Type (dedupe_key=$dedupe)"
        }
        try {
            ($rec | ConvertTo-Json -Compress -Depth 6) | Add-Content -Path $path -Encoding utf8
        } catch {
            Write-Host ("  [EARNINGS][WARN] could not write alert file: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
        }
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
        $calLog = Load-EarningsCalendar
        $logState = Get-EarningsLogState $calLog
        $already = @($logState.unknown_detail_logged | ForEach-Object { [string]$_ })
        $dirty = $false
        foreach ($sym in $unknown) {
            if ($already -contains $sym) { continue }
            $reason = Get-EarningsUnknownReason $calLog $sym
            Write-Host ("  [EARNINGS][UNKNOWN] {0} -- {1} -- blocking NEW entries in this symbol only" -f $sym, $reason) -ForegroundColor DarkYellow
            $already += $sym
            $dirty = $true
        }
        if ($dirty) {
            $logState.unknown_detail_logged = @($already | Select-Object -Unique)
            $calLog.log_state = $logState
            try { Save-EarningsCalendar $calLog } catch {}
        }
        Write-Host ("  [EARNINGS] blocked (unknown date): {0}" -f ($unknown -join ", ")) -ForegroundColor DarkYellow
        Write-EarningsAlertRecord -Type "EARNINGS_SYMBOL_UNKNOWN" -Severity "warning" -GlobalBlock $false `
            -Reasons @("held/watchlist or cached symbol has unknown earnings date") -UnknownSymbols $unknown -BlackoutDays $blackoutDays
    }

    # just_reported is not a block, but the grace must still be visible once per day.
    $jr = @()
    $calJr = Load-EarningsCalendar
    $scan = @()
    if ($Symbols -and @($Symbols).Count -gt 0) {
        $scan = @($Symbols | Where-Object { $_ } | ForEach-Object { $_.ToString().ToUpper() } | Select-Object -Unique)
    }
    foreach ($sym in $scan) {
        $cached = Get-CachedSymbolEarnings $calJr $sym
        if ($null -eq $cached) { continue }
        if ([string]$cached.status -eq "just_reported") { $jr += $sym; continue }
        if ($cached.next_earnings_date -and -not (Test-EarningsKnownFund $sym)) {
            if ((Get-EarningsDateDisposition ([string]$cached.next_earnings_date)) -eq "just_reported") { $jr += $sym }
        }
    }
    $jr = @($jr | Select-Object -Unique)
    if ($jr.Count -gt 0) {
        $logState = Get-EarningsLogState $calJr
        $alreadyJr = @($logState.just_reported_logged | ForEach-Object { [string]$_ })
        $dirtyJr = $false
        foreach ($sym in $jr) {
            if ($alreadyJr -contains $sym) { continue }
            $cached = Get-CachedSymbolEarnings $calJr $sym
            $when = if ($cached -and $cached.next_earnings_date) { [string]$cached.next_earnings_date } else { "recent" }
            Write-Host ("  [EARNINGS] {0} just reported ({1}); next date not posted yet -- grace {2}d, not blocking" -f `
                $sym, $when, $EarningsPastDateGraceDays) -ForegroundColor DarkGray
            $alreadyJr += $sym
            $dirtyJr = $true
        }
        if ($dirtyJr) {
            $logState.just_reported_logged = @($alreadyJr | Select-Object -Unique)
            $calJr.log_state = $logState
            try { Save-EarningsCalendar $calJr } catch {}
        }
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

function Test-EarningsCacheHasExpiredDated($cal) {
    # Yesterday's (or today's) cache may still store a past Yahoo date as
    # 'dated'. That row is not a usable next date; refresh so the cache
    # itself is rewritten to unknown / just_reported.
    if ($null -eq $cal -or $null -eq $cal.symbols) { return $false }
    foreach ($p in @($cal.symbols | Get-Member -MemberType NoteProperty)) {
        $row = $cal.symbols.($p.Name)
        if ($null -eq $row) { continue }
        if (Test-EarningsKnownFund $p.Name) { continue }
        if (-not $row.next_earnings_date) { continue }
        $disp = Get-EarningsDateDisposition ([string]$row.next_earnings_date)
        if ($disp -eq "expired" -and [string]$row.status -ne "unknown") { return $true }
        if ($disp -eq "just_reported" -and [string]$row.status -eq "dated") { return $true }
    }
    return $false
}

function Test-EarningsRefreshDue {
    param($cal, [switch]$Force)
    if ($Force) { return $true }
    if ($null -eq $cal) { $cal = Load-EarningsCalendar }
    if (Test-EarningsCacheHasLegacyNone $cal) { return $true }
    if (Test-EarningsCacheHasExpiredDated $cal) { return $true }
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
        # One daily degraded line is emitted by Refresh-EarningsCalendar.
        # Do not WARN per date: Nasdaq is unreachable from this box.
        $script:EarningsNasdaqLastError = $_.Exception.Message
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
    $startDto = $null
    if ($null -ne $quote.earningsTimestampStart) { $startDto = Convert-YahooUnixToEtDateTime $quote.earningsTimestampStart }
    if ($null -eq $startDto -and $null -ne $quote.earningsTimestampEnd) { $startDto = Convert-YahooUnixToEtDateTime $quote.earningsTimestampEnd }
    if ($null -ne $startDto) { $start = $startDto.ToString("yyyy-MM-dd") }
    $tm = ""
    if ($null -ne $startDto) {
        $guess = Get-EarningsTimingFromEtDateTime $startDto
        if ($guess -ne "unknown") { $tm = $guess }
    }

    if ($start) {
        return ConvertTo-NormalizedEarningsLookup (New-EarningsLookupResult -Ok $true -Date $start -None $false -Unknown $false -Source "yahoo_v7" -QuoteType $qt -Time $tm)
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
        return ConvertTo-NormalizedEarningsLookup (New-EarningsLookupResult -Ok $true -Date $m.Groups[1].Value -None $false -Unknown $false -Source "yahoo_html" -QuoteType $qt)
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
        if (-not $parsed.Ok -and -not $script:EarningsQuietHtml) {
            Write-Host ("  [EARNINGS] Yahoo HTML parse incomplete for {0}: {1}" -f $sym, $parsed.Error) -ForegroundColor DarkGray
        }
        return $parsed
    } catch {
        Write-Host ("  [EARNINGS] Yahoo HTML fetch failed for {0}: {1}" -f $sym, $_.Exception.Message) -ForegroundColor DarkYellow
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
    $n = ConvertTo-NormalizedEarningsLookup $info
    $status = "unknown"
    if ($n.None -and -not $n.Unknown) { $status = "none" }
    elseif ($n.JustReported) { $status = "just_reported" }
    elseif ($n.Date -and -not $n.Unknown) { $status = "dated" }
    elseif ($n.Unknown -or -not $n.Ok) { $status = "unknown" }
    $src = if ($n.Source) { [string]$n.Source } else { "yahoo" }
    $reason = $null
    if ($status -eq "unknown") {
        if ($n.Error) { $reason = [string]$n.Error }
        elseif ($n.Date) { $reason = ("earnings date {0} is in the past and no next date is posted" -f $n.Date) }
        else { $reason = "no usable earnings date" }
    } elseif ($status -eq "just_reported") {
        $reason = ("reported {0}; next date not posted yet" -f $n.Date)
    }
    $tm = ""
    if ($n.Time) { $tm = [string]$n.Time }
    elseif ($n.Timing) { $tm = [string]$n.Timing }
    $row = [pscustomobject]@{
        next_earnings_date = $(if ($n.Date) { $n.Date } else { $null })
        status             = $status
        source             = $src
        reason             = $reason
        time               = $tm
        timing             = (Get-EarningsTiming $tm)
        fetched_at         = (Get-Date).ToString("o")
    }
    $cal.symbols | Add-Member -NotePropertyName $sym -NotePropertyValue $row -Force
}

function Get-EarningsEventTiming([string]$symbol, [string]$date) {
    $cal = Load-EarningsCalendar
    $sym = $symbol.ToUpper()
    foreach ($e in @($cal.events)) {
        if ($null -eq $e) { continue }
        if ([string]$e.symbol -ne $sym) { continue }
        if ($date -and [string]$e.date -ne $date) { continue }
        if ($e.time) { return Get-EarningsTiming ([string]$e.time) }
        if ($e.timing) { return Get-EarningsTiming ([string]$e.timing) }
    }
    $cached = Get-CachedSymbolEarnings $cal $sym
    if ($null -ne $cached) {
        if ($cached.timing) { return Get-EarningsTiming ([string]$cached.timing) }
        if ($cached.time) { return Get-EarningsTiming ([string]$cached.time) }
    }
    return "unknown"
}

function New-ResolvedEarningsDate {
    param($Known, $Date, $Days, $Source, $Timing = "unknown")
    $sessions = $null
    if ($Known -and $Date) {
        try {
            $sessions = Get-NyseSessionsUntil (Get-Date).Date ([datetime]::Parse([string]$Date).Date)
        } catch { $sessions = $null }
    }
    return [pscustomobject]@{
        Known    = [bool]$Known
        Date     = $Date
        Days     = $Days
        Sessions = $sessions
        Timing   = $(if ($Timing) { $Timing } else { "unknown" })
        Source   = $Source
    }
}

function Resolve-SymbolEarningsDate([string]$symbol) {
    # Returns @{ Known; Date; Days; Sessions; Timing; Source } for the stock blackout.
    # Does not change Get-DaysToEarnings / call-horizon behaviour.
    $sym = $symbol.ToUpper()
    $today = (Get-Date).Date
    $ovr = Get-EarningsOverrideDate $sym
    if ($ovr) {
        try {
            $dt = [datetime]::Parse($ovr).Date
            $disp = Get-EarningsDateDisposition ($dt.ToString("yyyy-MM-dd"))
            if ($disp -eq "expired") {
                return New-ResolvedEarningsDate -Known $false -Date $dt.ToString("yyyy-MM-dd") -Days $null -Source "override_expired"
            }
            $tm = "unknown"
            try {
                $ovrObj = Get-Content $EarningsOverridePath -Raw | ConvertFrom-Json
                $row = $ovrObj.symbols.$sym
                if ($row -and $row.time) { $tm = Get-EarningsTiming ([string]$row.time) }
                elseif ($row -and $row.timing) { $tm = Get-EarningsTiming ([string]$row.timing) }
            } catch {}
            return New-ResolvedEarningsDate -Known $true -Date $dt.ToString("yyyy-MM-dd") -Days ([int](($dt - $today).TotalDays)) -Source "override" -Timing $tm
        } catch {}
    }

    $d = Get-DaysToEarnings $sym
    if ($null -ne $d) {
        $dtStr = $today.AddDays([int]$d).ToString("yyyy-MM-dd")
        return New-ResolvedEarningsDate -Known $true -Date $dtStr -Days ([int]$d) -Source "calendar" -Timing (Get-EarningsEventTiming $sym $dtStr)
    }

    $cal = Load-EarningsCalendar
    $cached = Get-CachedSymbolEarnings $cal $sym
    if ($null -ne $cached) {
        $status = [string]$cached.status
        if ($status -eq "none") {
            if (Test-EarningsKnownFund $sym) {
                return New-ResolvedEarningsDate -Known $true -Date $null -Days $null -Source "yahoo_none"
            }
            # Legacy stock 'none' is not trusted.
        } elseif ($status -eq "unknown") {
            # Already unknown. If we fetched today, do not live-lookup again
            # this cycle (each bot cycle is a new process). Next refresh retries.
            $fetchedEt = ConvertTo-EarningsEasternDate ([string]$cached.fetched_at)
            if ($fetchedEt -eq (Get-EarningsEasternDate)) {
                return New-ResolvedEarningsDate -Known $false -Date $null -Days $null -Source "unknown"
            }
        } elseif ($cached.next_earnings_date) {
            try {
                $dt = [datetime]::Parse([string]$cached.next_earnings_date).Date
                $disp = Get-EarningsDateDisposition ($dt.ToString("yyyy-MM-dd"))
                $tm = "unknown"
                if ($cached.timing) { $tm = Get-EarningsTiming ([string]$cached.timing) }
                elseif ($cached.time) { $tm = Get-EarningsTiming ([string]$cached.time) }
                if ($disp -eq "expired") {
                    $fetchedEt = ConvertTo-EarningsEasternDate ([string]$cached.fetched_at)
                    if ($fetchedEt -eq (Get-EarningsEasternDate) -and [string]$cached.status -eq "unknown") {
                        return New-ResolvedEarningsDate -Known $false -Date $dt.ToString("yyyy-MM-dd") -Days $null -Source "unknown"
                    }
                    # Past date beyond grace: treat as unknown. Fall through to
                    # a live lookup unless we already tried today.
                    if ($fetchedEt -eq (Get-EarningsEasternDate)) {
                        return New-ResolvedEarningsDate -Known $false -Date $dt.ToString("yyyy-MM-dd") -Days $null -Source "unknown"
                    }
                } else {
                    $src = $(if ($status -eq "just_reported" -or $disp -eq "just_reported") { "yahoo_just_reported" } else { "yahoo" })
                    return New-ResolvedEarningsDate -Known $true -Date $dt.ToString("yyyy-MM-dd") -Days ([int](($dt - $today).TotalDays)) -Source $src -Timing $tm
                }
            } catch {}
        }
    }

    # Shadow movers and names outside the keep-set must not grow the cache.
    if (-not (Test-EarningsLookupAllowed $sym)) {
        return [pscustomobject]@{ Known = $false; Date = $null; Days = $null; Source = "lookup_skipped" }
    }

    # On-demand Yahoo lookup when the 14-day events list has no row for this name.
    $live = ConvertTo-NormalizedEarningsLookup (Resolve-YahooEarningsForSymbol $sym)
    if ($live) {
        try {
            Set-CachedSymbolEarnings $cal $sym $live
            if ($script:EarningsPersistYahoo -ne $false) { Save-EarningsCalendar $cal }
        } catch {
            Write-Host ("  [EARNINGS][WARN] could not persist Yahoo date for {0}: {1}" -f $sym, $_.Exception.Message) -ForegroundColor Yellow
        }
        if ($live.None -and -not $live.Unknown) {
            return New-ResolvedEarningsDate -Known $true -Date $null -Days $null -Source "yahoo_none"
        }
        if ($live.Date -and -not $live.Unknown) {
            $dt = [datetime]::Parse($live.Date).Date
            $src = $(if ($live.JustReported) { "yahoo_just_reported" } elseif ($live.Source) { $live.Source } else { "yahoo" })
            $tm = if ($live.Timing) { [string]$live.Timing } elseif ($live.Time) { Get-EarningsTiming ([string]$live.Time) } else { "unknown" }
            return New-ResolvedEarningsDate -Known $true -Date $live.Date -Days ([int](($dt - $today).TotalDays)) -Source $src -Timing $tm
        }
    }
    return New-ResolvedEarningsDate -Known $false -Date $null -Days $null -Source "unknown"
}

# ── Refresh ───────────────────────────────────────────────────────────────────

function Refresh-EarningsCalendar {
    param($cfg, [switch]$Force, [int]$lookaheadDays = 14)

    $cal = Load-EarningsCalendar
    $pruned = @(Remove-StaleEarningsCacheSymbols $cal)
    if ($pruned.Count -gt 0) { try { Save-EarningsCalendar $cal } catch {} }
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

    $all = @()
    $today = (Get-Date).Date
    $nasdaqFailed = $false
    $daysOk = 0
    $skipNasdaq = (-not $Force) -and (Test-EarningsNasdaqDownToday $cal)

    if ($skipNasdaq) {
        $nasdaqFailed = $true
        Write-EarningsNasdaqUnavailable -cal $cal -Reason ([string]$cal.nasdaq_down_reason) -BlackoutDays $blackoutDays
        $cal = Load-EarningsCalendar
    } else {
        Write-Host ("  [EARNINGS] refreshing from Nasdaq ({0} days forward, 5s timeout)..." -f $lookaheadDays) -ForegroundColor Cyan
        $script:EarningsNasdaqLastError = $null
        for ($d = 0; $d -lt $lookaheadDays; $d++) {
            $day = $today.AddDays($d)
            $dayEvents = _Fetch-NasdaqEarningsForDate $day
            if ($null -eq $dayEvents) {
                $nasdaqFailed = $true
                # First failed day is enough: this box cannot reach api.nasdaq.com.
                # Remaining days would only add timeouts.
                break
            } else {
                $daysOk++
                if (@($dayEvents).Count -gt 0) { $all += $dayEvents }
            }
            if (-not $script:EarningsNasdaqFetcher) { Start-Sleep -Milliseconds 250 }
        }
        if ($nasdaqFailed) {
            $why = if ($script:EarningsNasdaqLastError) { [string]$script:EarningsNasdaqLastError } else { "Nasdaq returned no usable response" }
            Set-EarningsNasdaqDown $cal $why
            Save-EarningsCalendar $cal
            Write-EarningsNasdaqUnavailable -cal $cal -Reason $why -BlackoutDays $blackoutDays
            $cal = Load-EarningsCalendar
        }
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
        Clear-EarningsNasdaqDown $cal
        Save-EarningsCalendar $cal
        Write-Host ("  [EARNINGS] cached {0} events covering {1} .. {2} (nasdaq)" -f `
            $all.Count, $cal.coverage_from, $cal.coverage_through) -ForegroundColor Green
        Write-EarningsFreshnessAlert -blackoutDays $blackoutDays
        return $all.Count
    }

    if (-not $nasdaqFailed -and $all.Count -eq 0) {
        Write-Host "  [EARNINGS] Nasdaq returned no rows -- trying Yahoo Finance fallback" -ForegroundColor DarkYellow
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
    Write-Host "  [EARNINGS] refresh failed on Nasdaq and Yahoo -- keeping previous cache" -ForegroundColor DarkYellow
    Write-EarningsFreshnessAlert -blackoutDays $blackoutDays
    return @($cal.events).Count
}

function Invoke-YahooEarningsFallback($cal, [int]$lookaheadDays) {
    $today = (Get-Date).Date
    $through = $today.AddDays($lookaheadDays - 1)
    $null = Remove-StaleEarningsCacheSymbols $cal
    $keep = @(Get-EarningsKeepSymbols)
    $symbols = @($keep)
    # Refresh cached keep-set names (held/watchlist) but do not re-fetch pruned pennies.
    if ($cal.symbols) {
        foreach ($n in @($cal.symbols | Get-Member -MemberType NoteProperty | ForEach-Object { $_.Name })) {
            if ($keep -contains $n.ToUpper()) { $symbols += $n.ToUpper() }
        }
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
    $unknowns = @()
    $events = @()
    $script:EarningsQuietHtml = $true
    try {
    foreach ($sym in $symbols) {
        $info = $null
        if ($quoteMap -and $quoteMap.ContainsKey($sym) -and (Test-EarningsLookupUsable $quoteMap[$sym])) {
            $info = $quoteMap[$sym]
        } else {
            $info = _Fetch-YahooEarningsForSymbol $sym
            if (-not (Test-EarningsLookupUsable $info) -and $quoteMap.ContainsKey($sym) -and $quoteMap[$sym].Unknown) {
                # Keep unknown rather than inventing 'none'. Prefer the
                # expired-date reason when v7 returned a stale past date.
                if (-not $info -or -not $info.Unknown) { $info = $quoteMap[$sym] }
                elseif ($quoteMap[$sym].Date -and -not $info.Date) { $info = $quoteMap[$sym] }
            }
        }
        $info = ConvertTo-NormalizedEarningsLookup $info
        if (-not (Test-EarningsLookupUsable $info)) {
            $fail++
            $unknowns += $sym
            if ($info) { Set-CachedSymbolEarnings $cal $sym $info }
            continue
        }
        $ok++
        Set-CachedSymbolEarnings $cal $sym $info
        if ($info.Date -and -not $info.JustReported) {
            try {
                $dt = [datetime]::Parse($info.Date).Date
                if ($dt -ge $today -and $dt -le $through) {
                    $tm = ""
                    if ($info.Time) { $tm = [string]$info.Time }
                    elseif ($info.Timing) { $tm = [string]$info.Timing }
                    $events += [pscustomobject]@{ symbol = $sym; date = $info.Date; time = $tm }
                }
            } catch {}
        }
        if (-not $script:EarningsYahooFetcher -and -not $script:EarningsYahooQuoteFetcher) { Start-Sleep -Milliseconds 40 }
    }
    } finally {
        $script:EarningsQuietHtml = $false
    }

    Write-Host ("  [EARNINGS] Yahoo fallback result: {0} usable, {1} unknown (per-symbol block)" -f $ok, $fail) -ForegroundColor $(if ($fail -gt 0) { "DarkYellow" } else { "Green" })
    if ($unknowns.Count -gt 0) {
        Write-Host ("  [EARNINGS] unknown after refresh: {0}" -f (($unknowns | Select-Object -Unique) -join ", ")) -ForegroundColor DarkYellow
    }
    # Need a usable majority; unparsed/unknown pages do not count as OK.
    # A handful of misses can be filled on demand later and stay per-symbol blocked.
    # 60% health uses the keep-set (universe + held + watchlist), not every
    # cached penny name. Unknown pennies must not block the whole book.
    $healthNames = @($symbols | Where-Object { $keep -contains $_ })
    if ($healthNames.Count -eq 0) { $healthNames = @($symbols) }
    $healthOk = 0
    foreach ($hs in $healthNames) {
        $row = Get-CachedSymbolEarnings $cal $hs
        if ($null -eq $row) { continue }
        $st = [string]$row.status
        if ($st -eq "dated" -or $st -eq "just_reported") { $healthOk++; continue }
        if ($st -eq "none" -and (Test-EarningsKnownFund $hs)) { $healthOk++ }
    }
    if ($healthOk -lt [Math]::Max(5, [int]($healthNames.Count * 0.6))) {
        Write-Host "  [EARNINGS] Yahoo fallback coverage too thin -- calendar stays unhealthy" -ForegroundColor DarkYellow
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

function Get-SessionsToEarnings {
    param([string]$symbol)
    $info = Resolve-SymbolEarningsDate $symbol
    if ($null -eq $info -or -not $info.Known) { return $null }
    if ($null -eq $info.Sessions) { return $null }
    return [int]$info.Sessions
}

function Test-EarningsInBlackoutWindow($info, [int]$blackoutDays = 2) {
    if ($null -eq $info -or -not $info.Known) { return $true }
    if ($null -eq $info.Days) { return $false }
    if ([int]$info.Days -lt 0) { return $false }
    $limit = Get-EarningsBlackoutLimit $blackoutDays
    if (Test-EarningsSessionBlackoutOn) {
        $sessions = $info.Sessions
        if ($null -eq $sessions -and $info.Date) {
            try { $sessions = Get-NyseSessionsUntil (Get-Date).Date ([datetime]::Parse([string]$info.Date).Date) } catch { $sessions = $null }
        }
        if ($null -eq $sessions) { return $true }
        return ([int]$sessions -ge 0 -and [int]$sessions -le $limit)
    }
    return ([int]$info.Days -le $blackoutDays)
}

function Write-EarningsSessionBlackoutLog([string]$symbol, $info, [int]$limit) {
    $sym = $symbol.ToUpper()
    $et = Get-EarningsEasternDate
    $key = "{0}:{1}" -f $et, $sym
    if ($script:EarningsBlackoutLogged.ContainsKey($key)) { return }
    $script:EarningsBlackoutLogged[$key] = $true
    $sessions = if ($null -ne $info.Sessions) { [string]$info.Sessions } else { "?" }
    $date = if ($info.Date) { [string]$info.Date } else { "unknown" }
    $timing = if ($info.Timing) { [string]$info.Timing } else { "unknown" }
    Write-Host ("  [EARNINGS][BLACKOUT] {0} report {1} in {2} trading session(s) (limit {3}, timing {4}) -- blocking NEW entries" -f `
        $sym, $date, $sessions, $limit, $timing) -ForegroundColor DarkYellow
    try {
        Write-EarningsAlertRecord -Type "EARNINGS_SESSION_BLACKOUT" -Severity "warning" -GlobalBlock $false `
            -Reasons @("report due today or within session blackout") -UnknownSymbols @($sym) -BlackoutDays $limit
    } catch {}
}

function Test-EarningsBlackout {
    param([string]$symbol, [int]$blackoutDays = 2)

    # Fail-safe: a stale or short calendar cannot prove a name is clear.
    # Blocks NEW entries only; callers must not use this to manage exits.
    $health = Get-EarningsCalendarHealth -blackoutDays $blackoutDays
    if (-not $health.Healthy) { return $true }

    $limit = Get-EarningsBlackoutLimit $blackoutDays
    $d = Get-DaysToEarnings $symbol
    if ($null -ne $d) {
        $today = (Get-Date).Date
        $dt = $today.AddDays([int]$d)
        $info = New-ResolvedEarningsDate -Known $true -Date $dt.ToString("yyyy-MM-dd") -Days ([int]$d) -Source "calendar" -Timing (Get-EarningsEventTiming $symbol $dt.ToString("yyyy-MM-dd"))
        $hit = Test-EarningsInBlackoutWindow $info $blackoutDays
        if ($hit) { Write-EarningsSessionBlackoutLog $symbol $info $limit }
        return $hit
    }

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
    # just_reported: Days is negative but within the grace window. The print
    # already happened, so this is not a blackout. Expired past dates never
    # reach here: Resolve-SymbolEarningsDate returns Known=$false for those.
    if ([int]$info.Days -lt 0) { return $false }
    $hit = Test-EarningsInBlackoutWindow $info $blackoutDays
    if ($hit) { Write-EarningsSessionBlackoutLog $symbol $info $limit }
    return $hit
}

# Pure decision for the shadow pre-earnings exit. Never places orders.
# WouldClose = last close ahead of the report AND price is within $atrMult ATR of the stop.
function Get-EarningsPreExitDecision {
    param(
        [string]$symbol,
        [datetime]$asOf,
        [double]$price,
        [double]$stop,
        [double]$atr,
        [string]$side = "long",
        $info = $null,
        [double]$atrMult = 2.0
    )
    $r = [ordered]@{
        Symbol = $symbol; AsOf = $asOf.ToString("yyyy-MM-dd"); WouldClose = $false
        Reason = ""; ReportDate = $null; Timing = "unknown"; LastCloseAhead = $null
        Price = $price; Stop = $stop; Atr = $atr; RoomAtr = $null; Side = $side
    }
    if ($null -eq $info) { $info = Resolve-SymbolEarningsDate $symbol }
    if ($null -eq $info -or -not $info.Known -or -not $info.Date) {
        $r.Reason = "no_report_date"; return [pscustomobject]$r
    }
    $r.ReportDate = [string]$info.Date
    $r.Timing = if ($info.Timing) { [string]$info.Timing } else { "unknown" }
    $last = Get-LastCloseAheadOfEarnings ([datetime]::Parse([string]$info.Date).Date) $r.Timing
    $r.LastCloseAhead = $last.ToString("yyyy-MM-dd")
    if ($asOf.Date -ne $last) {
        $r.Reason = "not_last_close_ahead"; return [pscustomobject]$r
    }
    if ($atr -le 0 -or $price -le 0 -or $stop -le 0) {
        $r.Reason = "atr_or_price_unavailable"; return [pscustomobject]$r
    }
    $room = [Math]::Abs($price - $stop) / $atr
    $r.RoomAtr = [Math]::Round($room, 3)
    if ($room -le $atrMult) {
        $r.WouldClose = $true
        $r.Reason = "would_close_before_earnings"
    } else {
        $r.Reason = "room_above_atr_limit"
    }
    return [pscustomobject]$r
}

function Write-EarningsPreExitShadowRecord($rec) {
    $path = $EarningsPreExitShadowPath
    $dir = Split-Path -Parent $path
    if ($dir -and -not (Test-Path $dir)) {
        try { New-Item -ItemType Directory -Path $dir -Force | Out-Null } catch { return }
    }
    $row = [ordered]@{
        ts = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        et_date = Get-EarningsEasternDate
        type = "EARNINGS_PRE_EXIT_SHADOW"
        symbol = $rec.Symbol
        as_of = $rec.AsOf
        would_close = [bool]$rec.WouldClose
        reason = $rec.Reason
        report_date = $rec.ReportDate
        timing = $rec.Timing
        last_close_ahead = $rec.LastCloseAhead
        price = $rec.Price
        stop = $rec.Stop
        atr = $rec.Atr
        room_atr = $rec.RoomAtr
        side = $rec.Side
        outcome = "pending"
        note = "shadow only: no orders placed. Later rows record closed-before vs held."
    }
    try {
        ($row | ConvertTo-Json -Compress -Depth 6) | Add-Content -Path $path -Encoding utf8
    } catch {
        Write-Host ("  [EARNINGS][WARN] could not write pre-exit shadow file: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
    }
}

function Write-EarningsPreExitFollowup {
    param([string]$symbol, [string]$reportDate, [double]$price, [string]$heldOrClosed, [double]$pnl = 0, [double]$rMultiple = 0)
    $path = $EarningsPreExitShadowPath
    $dir = Split-Path -Parent $path
    if ($dir -and -not (Test-Path $dir)) {
        try { New-Item -ItemType Directory -Path $dir -Force | Out-Null } catch { return }
    }
    $row = [ordered]@{
        ts = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        et_date = Get-EarningsEasternDate
        type = "EARNINGS_PRE_EXIT_EVAL"
        symbol = $symbol
        report_date = $reportDate
        price = $price
        outcome = $heldOrClosed
        pnl = $pnl
        r_multiple = $rMultiple
        note = "closed-before vs held evaluation; shadow only"
    }
    try {
        ($row | ConvertTo-Json -Compress -Depth 6) | Add-Content -Path $path -Encoding utf8
    } catch {}
}
