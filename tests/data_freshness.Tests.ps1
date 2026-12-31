# tests/data_freshness.Tests.ps1 -- Pester 5. No network, no live state files.
# Covers the 2026-12-31 earnings fail-safe, movers request/shadow mode, and
# journal -> ticker-memory reconcile.
BeforeAll {
    $script:Root = Split-Path -Parent $PSScriptRoot
    . (Join-Path $script:Root 'alpaca_client.ps1')
    . (Join-Path $script:Root 'alpaca_journal.ps1')
    . (Join-Path $script:Root 'alpaca_earnings.ps1')
    . (Join-Path $script:Root 'alpaca_screener.ps1')

    $EarningsPath = Join-Path $TestDrive 'earnings_calendar.json'
    $EarningsOverridePath = Join-Path $TestDrive 'earnings_override.json'
    $EarningsAlertsPath = Join-Path $TestDrive 'alerts.jsonl'
    $MemoryPath = Join-Path $TestDrive 'memory.json'
    $JournalPath = Join-Path $TestDrive 'journal.json'
    $script:EarningsPersistYahoo = $true
    $script:Cfg = Get-Content (Join-Path $script:Root 'alpaca_config.json') -Raw | ConvertFrom-Json

    function script:WriteCal($obj) {
        $obj | ConvertTo-Json -Depth 8 | Set-Content $EarningsPath
    }
    function script:HealthyNasdaqCal {
        $today = (Get-Date).Date
        WriteCal @{
            last_refreshed   = (Get-Date).ToString('o')
            last_success     = (Get-Date).ToString('o')
            last_attempted   = (Get-Date).ToString('o')
            last_status      = 'ok'
            source           = 'nasdaq'
            coverage_from    = $today.ToString('yyyy-MM-dd')
            coverage_through = $today.AddDays(13).ToString('yyyy-MM-dd')
            coverage_mode    = 'nasdaq_market'
            events           = @(
                @{ symbol = 'NKE'; date = $today.AddDays(1).ToString('yyyy-MM-dd'); time = '' }
            )
            symbols          = @{}
        }
    }
    function script:StaleCal {
        WriteCal @{
            last_refreshed   = '2026-12-15T07:08:00-08:00'
            last_success     = '2026-12-15T07:08:00-08:00'
            last_attempted   = '2026-12-30T07:11:57-08:00'
            last_status      = 'failed'
            events           = @(
                @{ symbol = 'BHP'; date = '2026-12-15'; time = '' }
            )
        }
    }
}

Describe 'Earnings fail-safe' {
    AfterEach {
        $script:EarningsNasdaqFetcher = $null
        $script:EarningsYahooFetcher = $null
        $script:EarningsYahooQuoteFetcher = $null
        $script:EarningsYahooCrumbFetcher = $null
        $script:YahooEarningsMemo = @{}
        $script:YahooQuoteCrumb = $null
        $script:YahooQuoteSession = $null
        $script:EarningsQuietHtml = $false
        $script:EarningsNasdaqLastError = $null
        if (Test-Path $EarningsAlertsPath) { Remove-Item $EarningsAlertsPath -Force }
    }

    It 'treats a Nasdaq timeout as failure, not an empty day' {
        $script:EarningsNasdaqFetcher = { param($d) $null }
        $r = _Fetch-NasdaqEarningsForDate (Get-Date)
        $r | Should -BeNullOrEmpty
    }

    It 'logs a stale calendar and blocks new entries' {
        StaleCal
        $h = Get-EarningsCalendarHealth -blackoutDays 2
        $h.Healthy | Should -BeFalse
        Test-EarningsBlackout 'AAPL' 2 | Should -BeTrue
        Test-EarningsBlackout 'GLD' 2 | Should -BeTrue
    }

    It 'on a healthy market-wide calendar, a known near date blocks and an unlisted name does not' {
        HealthyNasdaqCal
        (Get-EarningsCalendarHealth -blackoutDays 2).Healthy | Should -BeTrue
        Test-EarningsBlackout 'NKE' 2 | Should -BeTrue
        Test-EarningsBlackout 'AAPL' 2 | Should -BeFalse
    }

    It 'Get-DaysToEarnings stays on the 14-day events list (call horizon unchanged)' {
        HealthyNasdaqCal
        Get-DaysToEarnings 'NKE' | Should -Be 1
        Get-DaysToEarnings 'AAPL' | Should -BeNullOrEmpty
    }

    It 'parses a Yahoo quote page date and treats a missing ETF date as none' {
        $bac = ConvertFrom-YahooQuoteHtml (Get-Content (Join-Path $script:Root 'tests/fixtures/yahoo_bac_earnings.html') -Raw) 'BAC'
        $bac.Ok | Should -BeTrue
        $bac.Date | Should -Be '2027-01-15'
        $gld = ConvertFrom-YahooQuoteHtml (Get-Content (Join-Path $script:Root 'tests/fixtures/yahoo_gld_earnings.html') -Raw) 'GLD'
        $gld.Ok | Should -BeTrue
        $gld.None | Should -BeTrue
        $gld.Unknown | Should -BeFalse
    }

    It 'treats an unparsed stock quote page as unknown, not none' {
        $msft = ConvertFrom-YahooQuoteHtml (Get-Content (Join-Path $script:Root 'tests/fixtures/yahoo_msft_unparsed.html') -Raw) 'MSFT'
        $msft.Ok | Should -BeFalse
        $msft.None | Should -BeFalse
        $msft.Unknown | Should -BeTrue
        Test-EarningsLookupUsable $msft | Should -BeFalse
    }

    It 'falls back to Yahoo when Nasdaq fails and records coverage' {
        StaleCal
        $script:EarningsNasdaqFetcher = { param($d) $null }
        $script:EarningsYahooFetcher = {
            param($sym)
            if ($sym -eq 'GLD') { return [pscustomobject]@{ Ok = $true; Date = $null; None = $true; Error = $null } }
            if ($sym -eq 'NKE') { return [pscustomobject]@{ Ok = $true; Date = (Get-Date).Date.AddDays(1).ToString('yyyy-MM-dd'); None = $false; Error = $null } }
            return [pscustomobject]@{ Ok = $true; Date = (Get-Date).Date.AddDays(20).ToString('yyyy-MM-dd'); None = $false; Error = $null }
        }
        $cfg = [pscustomobject]@{ earnings_blackout_days = 2 }
        $null = Refresh-EarningsCalendar $cfg -Force
        $cal = Load-EarningsCalendar
        $cal.source | Should -Be 'yahoo'
        $cal.last_status | Should -Be 'fallback_ok'
        $cal.coverage_through | Should -Not -BeNullOrEmpty
        $cal.last_success | Should -Not -BeNullOrEmpty
        (Get-EarningsCalendarHealth -blackoutDays 2).Healthy | Should -BeTrue
        Test-EarningsBlackout 'NKE' 2 | Should -BeTrue
        Test-EarningsBlackout 'GLD' 2 | Should -BeFalse
        # Date 20 days out is known and outside the 2-day blackout.
        Test-EarningsBlackout 'AAPL' 2 | Should -BeFalse
        # Call horizon still sees only the 14-day events list.
        Get-DaysToEarnings 'AAPL' | Should -BeNullOrEmpty
    }

    It 'blocks when Yahoo fallback also cannot date the symbol' {
        $today = (Get-Date).Date
        WriteCal @{
            last_success     = (Get-Date).ToString('o')
            last_refreshed   = (Get-Date).ToString('o')
            last_status      = 'fallback_ok'
            source           = 'yahoo'
            coverage_from    = $today.ToString('yyyy-MM-dd')
            coverage_through = $today.AddDays(13).ToString('yyyy-MM-dd')
            coverage_mode    = 'yahoo_symbols'
            events           = @()
            symbols          = @{ GLD = @{ next_earnings_date = $null; status = 'none'; source = 'yahoo' } }
        }
        $script:EarningsYahooFetcher = { param($sym) [pscustomobject]@{ Ok = $false; Date = $null; None = $false; Error = 'timeout' } }
        Test-EarningsBlackout 'ZZZZ' 2 | Should -BeTrue
        Test-EarningsBlackout 'GLD' 2 | Should -BeFalse
    }

    It 'blocks only the unparsed stock, not the whole book, when the calendar is healthy' {
        $today = (Get-Date).Date
        WriteCal @{
            last_success     = (Get-Date).ToString('o')
            last_refreshed   = (Get-Date).ToString('o')
            last_status      = 'fallback_ok'
            source           = 'yahoo'
            coverage_from    = $today.ToString('yyyy-MM-dd')
            coverage_through = $today.AddDays(13).ToString('yyyy-MM-dd')
            coverage_mode    = 'yahoo_symbols'
            events           = @()
            symbols          = @{
                GLD  = @{ next_earnings_date = $null; status = 'none'; source = 'yahoo' }
                AAPL = @{ next_earnings_date = $today.AddDays(20).ToString('yyyy-MM-dd'); status = 'dated'; source = 'yahoo' }
            }
        }
        $script:EarningsYahooFetcher = {
            param($sym)
            if ($sym -eq 'MSFT') {
                return [pscustomobject]@{ Ok = $false; Date = $null; None = $false; Unknown = $true; Error = 'no earnings date parsed' }
            }
            return [pscustomobject]@{ Ok = $true; Date = $today.AddDays(20).ToString('yyyy-MM-dd'); None = $false; Unknown = $false; Error = $null }
        }
        (Get-EarningsCalendarHealth -blackoutDays 2).Healthy | Should -BeTrue
        Test-EarningsBlackout 'MSFT' 2 | Should -BeTrue
        Test-EarningsBlackout 'AAPL' 2 | Should -BeFalse
        Test-EarningsBlackout 'GLD' 2 | Should -BeFalse
        $cal = Load-EarningsCalendar
        $cal.symbols.MSFT.status | Should -Be 'unknown'
    }

    It 'does not trust a legacy stock none cache as clear' {
        $today = (Get-Date).Date
        WriteCal @{
            last_success     = (Get-Date).ToString('o')
            last_refreshed   = (Get-Date).ToString('o')
            last_status      = 'fallback_ok'
            source           = 'yahoo'
            coverage_from    = $today.ToString('yyyy-MM-dd')
            coverage_through = $today.AddDays(13).ToString('yyyy-MM-dd')
            coverage_mode    = 'yahoo_symbols'
            events           = @()
            symbols          = @{
                MSFT = @{ next_earnings_date = $null; status = 'none'; source = 'yahoo' }
                GLD  = @{ next_earnings_date = $null; status = 'none'; source = 'yahoo' }
            }
        }
        $script:EarningsYahooFetcher = { param($sym) [pscustomobject]@{ Ok = $false; Date = $null; None = $false; Unknown = $true; Error = 'still missing' } }
        Test-EarningsBlackout 'MSFT' 2 | Should -BeTrue
        Test-EarningsBlackout 'GLD' 2 | Should -BeFalse
    }

    It 'parses Yahoo v7 quotes with earningsTimestampStart, not earningsTimestamp' {
        $payload = Get-Content (Join-Path $script:Root 'tests/fixtures/yahoo_v7_quotes.json') -Raw | ConvertFrom-Json
        $map = ConvertFrom-YahooQuoteV7Payload $payload @('MSFT','AAPL','BAC','GLD','SOXX','ANT','AMOD')
        $map['MSFT'].Date | Should -Be '2027-01-27'
        $map['MSFT'].Date | Should -Not -Be '2026-10-28'
        $map['AAPL'].Date | Should -Be '2027-01-28'
        $map['BAC'].Date | Should -Be '2027-01-15'
        $map['GLD'].None | Should -BeTrue
        $map['SOXX'].None | Should -BeTrue
        $map['ANT'].Unknown | Should -BeTrue
        $map['ANT'].None | Should -BeFalse
        $map['AMOD'].Unknown | Should -BeTrue
        $map['AMOD'].Date | Should -Be '2024-11-18'
        Test-EarningsLookupUsable $map['ANT'] | Should -BeFalse
        Test-EarningsLookupUsable $map['AMOD'] | Should -BeFalse
        Test-EarningsLookupUsable $map['GLD'] | Should -BeTrue
        Test-EarningsLookupUsable $map['MSFT'] | Should -BeTrue
    }

    It 'uses the v7 quote source before HTML and records ETF none' {
        StaleCal
        $script:EarningsNasdaqFetcher = { param($d) $null }
        $payload = Get-Content (Join-Path $script:Root 'tests/fixtures/yahoo_v7_quotes.json') -Raw | ConvertFrom-Json
        $script:EarningsYahooQuoteFetcher = { param($syms) $payload }
        $script:EarningsYahooFetcher = {
            param($sym)
            if ($sym -in @('GLD','SOXX','IWM','XLK','XLF','XLE','TLT','SPY','QQQ')) {
                return [pscustomobject]@{ Ok = $true; Date = $null; None = $true; Unknown = $false; Error = $null }
            }
            return [pscustomobject]@{ Ok = $true; Date = (Get-Date).Date.AddDays(20).ToString('yyyy-MM-dd'); None = $false; Unknown = $false; Error = $null }
        }
        $cfg = [pscustomobject]@{ earnings_blackout_days = 2 }
        $null = Refresh-EarningsCalendar $cfg -Force
        $cal = Load-EarningsCalendar
        $cal.source | Should -Be 'yahoo'
        $cal.last_status | Should -Be 'fallback_ok'
        $cal.symbols.MSFT.next_earnings_date | Should -Be '2027-01-27'
        $cal.symbols.MSFT.source | Should -Be 'yahoo_v7'
        $cal.symbols.GLD.status | Should -Be 'none'
        (Get-EarningsCalendarHealth -blackoutDays 2).Healthy | Should -BeTrue
    }

    It 'does not count unparsed pages toward Yahoo fallback coverage' {
        StaleCal
        $script:EarningsNasdaqFetcher = { param($d) $null }
        $script:EarningsYahooFetcher = {
            param($sym)
            return [pscustomobject]@{ Ok = $false; Date = $null; None = $false; Unknown = $true; Error = 'no earnings date parsed' }
        }
        $cfg = [pscustomobject]@{ earnings_blackout_days = 2 }
        $null = Refresh-EarningsCalendar $cfg -Force
        $cal = Load-EarningsCalendar
        $cal.last_status | Should -Be 'failed'
        (Get-EarningsCalendarHealth -blackoutDays 2).Healthy | Should -BeFalse
        Test-EarningsBlackout 'AAPL' 2 | Should -BeTrue
        Test-EarningsBlackout 'GLD' 2 | Should -BeTrue
    }

    It 'globally blocks when Nasdaq and both Yahoo paths fail' {
        StaleCal
        $script:EarningsNasdaqFetcher = { param($d) $null }
        $script:EarningsYahooQuoteFetcher = { param($syms) $null }
        $script:EarningsYahooFetcher = { param($sym) [pscustomobject]@{ Ok = $false; Date = $null; None = $false; Unknown = $true; Error = 'timeout' } }
        $cfg = [pscustomobject]@{ earnings_blackout_days = 2 }
        $null = Refresh-EarningsCalendar $cfg -Force
        (Get-EarningsCalendarHealth -blackoutDays 2).Healthy | Should -BeFalse
        Test-EarningsBlackout 'AAPL' 2 | Should -BeTrue
        Test-EarningsBlackout 'GLD' 2 | Should -BeTrue
    }

    It 'treats a cache from yesterday as due even if younger than 24h' {
        $yesterday = (Get-Date).AddHours(-18)
        $cal = [pscustomobject]@{
            last_success   = $yesterday.ToString('o')
            last_refreshed = $yesterday.ToString('o')
            last_attempted = $yesterday.ToString('o')
            symbols        = [pscustomobject]@{}
        }
        # Force ET-date comparison: if the local clock is still the same ET day
        # 18h ago, skip this assertion by constructing a stamp on the prior ET date.
        $etNow = Get-EarningsEasternNow
        $priorEt = $etNow.Date.AddDays(-1).AddHours(15)
        try { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById('Eastern Standard Time') }
        catch { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById('America/New_York') }
        $priorUtc = [System.TimeZoneInfo]::ConvertTimeToUtc([datetime]::SpecifyKind($priorEt, 'Unspecified'), $tz)
        $cal.last_success = $priorUtc.ToString('o')
        $cal.last_refreshed = $cal.last_success
        Test-EarningsRefreshDue $cal | Should -BeTrue
    }

    It 'does not back off today because yesterday failed' {
        StaleCal
        $etNow = Get-EarningsEasternNow
        $priorEt = $etNow.Date.AddDays(-1).AddHours(15)
        try { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById('Eastern Standard Time') }
        catch { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById('America/New_York') }
        $priorUtc = [System.TimeZoneInfo]::ConvertTimeToUtc([datetime]::SpecifyKind($priorEt, 'Unspecified'), $tz)
        $cal = Load-EarningsCalendar
        $cal.last_attempted = $priorUtc.ToString('o')
        $cal.last_success = '2026-12-15T07:08:00-08:00'
        Save-EarningsCalendar $cal
        Test-EarningsAttemptBackoff (Load-EarningsCalendar) 2 | Should -BeFalse
        Test-EarningsRefreshDue (Load-EarningsCalendar) | Should -BeTrue
    }

    It 'writes a stale alert once per ET day' {
        StaleCal
        Write-EarningsFreshnessAlert -blackoutDays 2
        Write-EarningsFreshnessAlert -blackoutDays 2
        $lines = @(Get-Content $EarningsAlertsPath | Where-Object { $_ })
        $lines.Count | Should -Be 1
        $row = $lines[0] | ConvertFrom-Json
        $row.type | Should -Be 'EARNINGS_DATA_STALE'
        $row.global_block | Should -BeTrue
        $row.dedupe_key | Should -Match '^EARNINGS_DATA_STALE:'
    }

    It 'writes an unknown-symbol alert once per ET day for held/watchlist names' {
        $today = (Get-Date).Date
        WriteCal @{
            last_success     = (Get-Date).ToString('o')
            last_refreshed   = (Get-Date).ToString('o')
            last_status      = 'fallback_ok'
            source           = 'yahoo'
            coverage_from    = $today.ToString('yyyy-MM-dd')
            coverage_through = $today.AddDays(13).ToString('yyyy-MM-dd')
            coverage_mode    = 'yahoo_symbols'
            events           = @()
            symbols          = @{
                ANT  = @{ next_earnings_date = $null; status = 'unknown'; source = 'yahoo' }
                GLD  = @{ next_earnings_date = $null; status = 'none'; source = 'yahoo' }
                AAPL = @{ next_earnings_date = $today.AddDays(20).ToString('yyyy-MM-dd'); status = 'dated'; source = 'yahoo' }
            }
        }
        Write-EarningsFreshnessAlert -blackoutDays 2 -Symbols @('ANT','GLD','AAPL')
        Write-EarningsFreshnessAlert -blackoutDays 2 -Symbols @('ANT','GLD','AAPL')
        $lines = @(Get-Content $EarningsAlertsPath | Where-Object { $_ })
        $lines.Count | Should -Be 1
        $row = $lines[0] | ConvertFrom-Json
        $row.type | Should -Be 'EARNINGS_SYMBOL_UNKNOWN'
        $row.global_block | Should -BeFalse
        @($row.unknown_symbols) | Should -Contain 'ANT'
        @($row.unknown_symbols) | Should -Not -Contain 'GLD'
        $cal = Load-EarningsCalendar
        @($cal.log_state.unknown_detail_logged) | Should -Contain 'ANT'
    }

    It 'treats a past earnings date beyond the grace window as unknown and blocks' {
        $today = (Get-Date).Date
        WriteCal @{
            last_success     = (Get-Date).ToString('o')
            last_refreshed   = (Get-Date).ToString('o')
            last_status      = 'fallback_ok'
            source           = 'yahoo'
            coverage_from    = $today.ToString('yyyy-MM-dd')
            coverage_through = $today.AddDays(13).ToString('yyyy-MM-dd')
            coverage_mode    = 'yahoo_symbols'
            events           = @()
            symbols          = @{
                AMOD = @{ next_earnings_date = '2024-11-18'; status = 'dated'; source = 'yahoo_v7'; fetched_at = (Get-Date).ToString('o') }
                GLD  = @{ next_earnings_date = $null; status = 'none'; source = 'yahoo' }
                AAPL = @{ next_earnings_date = $today.AddDays(20).ToString('yyyy-MM-dd'); status = 'dated'; source = 'yahoo' }
            }
        }
        $script:EarningsYahooFetcher = { param($sym) [pscustomobject]@{ Ok = $false; Date = $null; None = $false; Unknown = $true; Error = 'should not be needed' } }
        (Get-EarningsCalendarHealth -blackoutDays 2).Healthy | Should -BeTrue
        Test-EarningsBlackout 'AMOD' 2 | Should -BeTrue
        Test-EarningsBlackout 'AAPL' 2 | Should -BeFalse
        Test-EarningsBlackout 'GLD' 2 | Should -BeFalse
        @(Get-EarningsUnknownSymbols -Symbols @('AMOD','AAPL','GLD')) | Should -Contain 'AMOD'
        @(Get-EarningsUnknownSymbols -Symbols @('AMOD','AAPL','GLD')) | Should -Not -Contain 'AAPL'
        @(Get-EarningsUnknownSymbols -Symbols @('AMOD','AAPL','GLD')) | Should -Not -Contain 'GLD'
        Test-EarningsRefreshDue (Load-EarningsCalendar) | Should -BeTrue
    }

    It 'caches a future Yahoo date as dated and does not block outside the window' {
        $today = (Get-Date).Date
        WriteCal @{
            last_success     = (Get-Date).ToString('o')
            last_refreshed   = (Get-Date).ToString('o')
            last_status      = 'fallback_ok'
            source           = 'yahoo'
            coverage_from    = $today.ToString('yyyy-MM-dd')
            coverage_through = $today.AddDays(13).ToString('yyyy-MM-dd')
            coverage_mode    = 'yahoo_symbols'
            events           = @()
            symbols          = @{}
        }
        $future = $today.AddDays(20).ToString('yyyy-MM-dd')
        $script:EarningsYahooFetcher = { param($sym) [pscustomobject]@{ Ok = $true; Date = $future; None = $false; Unknown = $false; Error = $null } }
        $info = Resolve-SymbolEarningsDate 'MSFT'
        $info.Known | Should -BeTrue
        $info.Date | Should -Be $future
        (Load-EarningsCalendar).symbols.MSFT.status | Should -Be 'dated'
        Test-EarningsBlackout 'MSFT' 2 | Should -BeFalse
    }

    It 'does not block a just-reported name inside the 7-day grace window' {
        $today = (Get-Date).Date
        $reported = $today.AddDays(-3).ToString('yyyy-MM-dd')
        WriteCal @{
            last_success     = (Get-Date).ToString('o')
            last_refreshed   = (Get-Date).ToString('o')
            last_status      = 'fallback_ok'
            source           = 'yahoo'
            coverage_from    = $today.ToString('yyyy-MM-dd')
            coverage_through = $today.AddDays(13).ToString('yyyy-MM-dd')
            coverage_mode    = 'yahoo_symbols'
            events           = @()
            symbols          = @{
                NKE = @{ next_earnings_date = $reported; status = 'dated'; source = 'yahoo_v7'; fetched_at = (Get-Date).ToString('o') }
                GLD = @{ next_earnings_date = $null; status = 'none'; source = 'yahoo' }
            }
        }
        Test-EarningsBlackout 'NKE' 2 | Should -BeFalse
        @(Get-EarningsUnknownSymbols -Symbols @('NKE')) | Should -Not -Contain 'NKE'
        Test-EarningsBlackout 'GLD' 2 | Should -BeFalse
    }

    It 'rewrites a v7 past date to unknown on refresh and leaves ETF none unchanged' {
        StaleCal
        $cal0 = Load-EarningsCalendar
        $cal0.symbols | Add-Member -NotePropertyName 'AMOD' -NotePropertyValue ([pscustomobject]@{
            next_earnings_date = '2024-11-18'; status = 'dated'; source = 'yahoo_v7'
        }) -Force
        Save-EarningsCalendar $cal0
        $script:EarningsNasdaqFetcher = { param($d) $null }
        $payload = Get-Content (Join-Path $script:Root 'tests/fixtures/yahoo_v7_quotes.json') -Raw | ConvertFrom-Json
        $script:EarningsYahooQuoteFetcher = { param($syms) $payload }
        $script:EarningsYahooFetcher = {
            param($sym)
            if ($sym -in @('GLD','SOXX','IWM','XLK','XLF','XLE','TLT','SPY','QQQ')) {
                return [pscustomobject]@{ Ok = $true; Date = $null; None = $true; Unknown = $false; Error = $null }
            }
            if ($sym -eq 'AMOD') {
                return [pscustomobject]@{ Ok = $false; Date = '2024-11-18'; None = $false; Unknown = $true; Error = 'earnings date 2024-11-18 is in the past and no next date is posted' }
            }
            return [pscustomobject]@{ Ok = $true; Date = (Get-Date).Date.AddDays(20).ToString('yyyy-MM-dd'); None = $false; Unknown = $false; Error = $null }
        }
        $cfg = [pscustomobject]@{ earnings_blackout_days = 2 }
        $null = Refresh-EarningsCalendar $cfg -Force
        $cal = Load-EarningsCalendar
        $cal.symbols.MSFT.status | Should -Be 'dated'
        $cal.symbols.MSFT.next_earnings_date | Should -Be '2027-01-27'
        $cal.symbols.GLD.status | Should -Be 'none'
        $cal.symbols.SOXX.status | Should -Be 'none'
        # AMOD is outside universe/held/watchlist. Refresh no longer re-fetches
        # it; a missing fetched_at is treated as stale and the row is pruned.
        $cal.symbols.PSObject.Properties.Name | Should -Not -Contain 'AMOD'
        Test-EarningsBlackout 'MSFT' 2 | Should -BeFalse
        Test-EarningsBlackout 'GLD' 2 | Should -BeFalse
    }

    It 'skips Nasdaq for the rest of the ET day after a failure and dedupes the degraded alert' {
        StaleCal
        $script:nasdaqCalls = 0
        $script:EarningsNasdaqFetcher = { param($d) $script:nasdaqCalls++; return $null }
        $script:EarningsYahooFetcher = {
            param($sym)
            if ($sym -eq 'GLD') { return [pscustomobject]@{ Ok = $true; Date = $null; None = $true; Error = $null } }
            return [pscustomobject]@{ Ok = $true; Date = (Get-Date).Date.AddDays(20).ToString('yyyy-MM-dd'); None = $false; Error = $null }
        }
        $cfg = [pscustomobject]@{ earnings_blackout_days = 2 }
        $null = Refresh-EarningsCalendar $cfg
        $script:nasdaqCalls | Should -Be 1
        $cal = Load-EarningsCalendar
        $cal.nasdaq_down_et_date | Should -Be (Get-EarningsEasternDate)
        $cal.source | Should -Be 'yahoo'
        (Get-EarningsCalendarHealth -blackoutDays 2).Healthy | Should -BeTrue

        # Make the cache due again without leaving the ET day, then refresh.
        $priorEt = (Get-EarningsEasternNow).Date.AddDays(-1).AddHours(15)
        try { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById('Eastern Standard Time') }
        catch { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById('America/New_York') }
        $priorUtc = [System.TimeZoneInfo]::ConvertTimeToUtc([datetime]::SpecifyKind($priorEt, 'Unspecified'), $tz)
        $cal.last_success = $priorUtc.ToString('o')
        $cal.last_refreshed = $cal.last_success
        Save-EarningsCalendar $cal
        $null = Refresh-EarningsCalendar $cfg
        $script:nasdaqCalls | Should -Be 1

        $rows = @(Get-Content $EarningsAlertsPath | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json })
        $degraded = @($rows | Where-Object { $_.type -eq 'EARNINGS_SOURCE_DEGRADED' })
        $degraded.Count | Should -Be 1
        $degraded[0].severity | Should -Be 'info'
        $degraded[0].global_block | Should -BeFalse
        $degraded[0].dedupe_key | Should -Match '^EARNINGS_SOURCE_DEGRADED:'
    }

    It 'logs each unknown symbol once per ET day and keeps the compact summary path' {
        $today = (Get-Date).Date
        WriteCal @{
            last_success     = (Get-Date).ToString('o')
            last_refreshed   = (Get-Date).ToString('o')
            last_status      = 'fallback_ok'
            source           = 'yahoo'
            coverage_from    = $today.ToString('yyyy-MM-dd')
            coverage_through = $today.AddDays(13).ToString('yyyy-MM-dd')
            coverage_mode    = 'yahoo_symbols'
            events           = @()
            symbols          = @{
                ANT  = @{ next_earnings_date = $null; status = 'unknown'; source = 'yahoo'; reason = 'no earningsTimestampStart' }
                COPR = @{ next_earnings_date = $null; status = 'unknown'; source = 'yahoo_html'; reason = 'no earnings date parsed' }
                GLD  = @{ next_earnings_date = $null; status = 'none'; source = 'yahoo' }
            }
        }
        Write-EarningsFreshnessAlert -blackoutDays 2 -Symbols @('ANT','COPR','GLD')
        Write-EarningsFreshnessAlert -blackoutDays 2 -Symbols @('ANT','COPR','GLD')
        $cal = Load-EarningsCalendar
        @($cal.log_state.unknown_detail_logged) | Should -Contain 'ANT'
        @($cal.log_state.unknown_detail_logged) | Should -Contain 'COPR'
        @($cal.log_state.unknown_detail_logged).Count | Should -Be 2
        $lines = @(Get-Content $EarningsAlertsPath | Where-Object { $_ })
        $unknownRows = @($lines | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.type -eq 'EARNINGS_SYMBOL_UNKNOWN' })
        $unknownRows.Count | Should -Be 2
        $alerted = @($unknownRows | ForEach-Object { @($_.unknown_symbols) } )
        $alerted | Should -Contain 'ANT'
        $alerted | Should -Contain 'COPR'
        @($unknownRows | ForEach-Object { $_.dedupe_key }) | Should -Contain ('EARNINGS_SYMBOL_UNKNOWN:{0}:ANT' -f (Get-EarningsEasternDate))
    }

    It 'alerts a symbol that becomes unknown later the same ET day and does not repeat it' {
        $today = (Get-Date).Date
        $et = Get-EarningsEasternDate
        # Legacy morning alert listed only ANT. Later names must still alert.
        $legacy = [ordered]@{
            ts = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            et_date = $et
            type = 'EARNINGS_SYMBOL_UNKNOWN'
            severity = 'warning'
            global_block = $false
            dedupe_key = "EARNINGS_SYMBOL_UNKNOWN:$et"
            unknown_symbols = @('ANT')
        }
        ($legacy | ConvertTo-Json -Compress) | Set-Content $EarningsAlertsPath
        WriteCal @{
            last_success     = (Get-Date).ToString('o')
            last_refreshed   = (Get-Date).ToString('o')
            last_status      = 'fallback_ok'
            source           = 'yahoo'
            coverage_from    = $today.ToString('yyyy-MM-dd')
            coverage_through = $today.AddDays(13).ToString('yyyy-MM-dd')
            coverage_mode    = 'yahoo_symbols'
            events           = @()
            symbols          = @{
                ANT  = @{ next_earnings_date = $null; status = 'unknown'; source = 'yahoo'; reason = 'no earningsTimestampStart' }
                AMOD = @{ next_earnings_date = '2024-11-18'; status = 'unknown'; source = 'yahoo_v7'; reason = 'earnings date 2024-11-18 is in the past and no next date is posted' }
                GLD  = @{ next_earnings_date = $null; status = 'none'; source = 'yahoo' }
            }
        }
        Write-EarningsFreshnessAlert -blackoutDays 2 -Symbols @('ANT','AMOD','GLD')
        Write-EarningsFreshnessAlert -blackoutDays 2 -Symbols @('ANT','AMOD','GLD')
        $rows = @(Get-Content $EarningsAlertsPath | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.type -eq 'EARNINGS_SYMBOL_UNKNOWN' })
        $rows.Count | Should -Be 2
        @($rows | Where-Object { $_.dedupe_key -eq "EARNINGS_SYMBOL_UNKNOWN:$et" }).Count | Should -Be 1
        $amod = @($rows | Where-Object { $_.dedupe_key -eq "EARNINGS_SYMBOL_UNKNOWN:${et}:AMOD" })
        $amod.Count | Should -Be 1
        @($amod[0].unknown_symbols) | Should -Contain 'AMOD'
        @($rows | Where-Object { @($_.unknown_symbols) -contains 'ANT' -and $_.dedupe_key -like '*:ANT' }).Count | Should -Be 0
    }

    It 'refreshes earnings before the open-session health check and entry gating' {
        $bot = Get-Content (Join-Path $script:Root 'alpaca_bot.ps1') -Raw
        $runIdx = $bot.IndexOf('function Run-Scan')
        $runIdx | Should -BeGreaterThan -1
        $scan = $bot.Substring($runIdx)
        $closedIdx = $scan.IndexOf('Market closed -- waiting.')
        $closedIdx | Should -BeGreaterThan -1
        $beforeClosed = $scan.Substring(0, $closedIdx)
        $beforeClosed | Should -Not -Match 'Write-EarningsFreshnessAlert'
        $openIdx = $scan.IndexOf('First cycle after the open')
        $openIdx | Should -BeGreaterThan $closedIdx
        $open = $scan.Substring($openIdx)
        $refreshIdx = $open.IndexOf('Refresh-EarningsCalendar $cfg | Out-Null')
        $refreshIdx | Should -BeGreaterThan -1
        $healthIdx = $open.IndexOf('Write-EarningsFreshnessAlert')
        $healthIdx | Should -BeGreaterThan $refreshIdx
        $laterAlert = $open.IndexOf('Write-EarningsFreshnessAlert -blackoutDays $boAlert')
        $laterAlert | Should -BeGreaterThan $refreshIdx
    }
}

Describe 'Top movers request and shadow mode' {
    It 'ships movers_mode = shadow' {
        $Cfg.aggr.movers_mode | Should -Be 'shadow'
        $Cfg.aggr.'//movers_mode' | Should -Not -BeNullOrEmpty
        Get-MoversMode $Cfg | Should -Be 'shadow'
        Get-MoversMode ([pscustomobject]@{}) | Should -Be 'shadow'
        Get-MoversMode ([pscustomobject]@{ aggr = [pscustomobject]@{ movers_mode = 'LIVE' } }) | Should -Be 'live'
    }

    It 'does not send market_type as a query parameter' {
        $uri = Get-TopMoversUri 20
        $uri | Should -Be 'https://data.alpaca.markets/v1beta1/screener/stocks/movers?top=20'
        $uri | Should -Not -Match 'market_type='
    }

    It 'returns failed and does not throw when the request errors' {
        Mock Invoke-RestMethod { throw 'unexpected query parameter(s): market_type' }
        $r = Get-TopMovers ([pscustomobject]@{ api_key = 'k'; api_secret = 's' }) 20
        $r.Status | Should -Be 'failed'
        $r.Count | Should -Be 0
        $r.Error | Should -Match 'market_type'
    }

    It 'counts gainers and losers on success' {
        Mock Invoke-RestMethod {
            [pscustomobject]@{
                gainers = @([pscustomobject]@{ symbol = 'AAA' }, [pscustomobject]@{ symbol = 'BBB' })
                losers  = @([pscustomobject]@{ symbol = 'CCC' })
            }
        }
        $r = Get-TopMovers ([pscustomobject]@{ api_key = 'k'; api_secret = 's' }) 20
        $r.Status | Should -Be 'ok'
        $r.Count | Should -Be 3
        @(Get-MoverSymbols $r) | Should -Be @('AAA','BBB','CCC')
    }

    It 'shadow mode is the default and live is opt-in' {
        Get-MoversMode ([pscustomobject]@{ aggr = [pscustomobject]@{ movers_mode = 'shadow' } }) | Should -Be 'shadow'
        Get-MoversMode ([pscustomobject]@{ aggr = [pscustomobject]@{ movers_mode = 'off' } }) | Should -Be 'off'
    }
}

Describe 'Ticker memory reconcile from journal' {
    BeforeEach {
        @{
            tickers = @{
                NVDA = @{
                    trades = 3; wins = 1; losses = 2; total_pnl = 215.56; avg_pnl = 71.85
                    win_rate = 0.333; score = 0.75; consecutive_losses = 1
                    best_strategy = ''; strategy_wins = @{ PULLBK = 0 }; strategy_trades = @{ PULLBK = 1 }
                    last_trade = '2026-10-12T07:20:24'; added_count = 1
                }
                MSFT = @{
                    trades = 2; wins = 1; losses = 1; total_pnl = 302.87; avg_pnl = 151.44
                    win_rate = 0.5; score = 1.3; consecutive_losses = 0
                    best_strategy = ''; strategy_wins = @{ PULLBK = 1; PYRA = 0 }; strategy_trades = @{ PULLBK = 1; PYRA = 1 }
                    last_trade = '2026-10-13T07:00:22'; added_count = 1
                }
            }
            last_updated = ''; last_screened = ''; total_trades = 5
            strategy_stats = @{}; hour_stats = @{}; regime_stats = @{}; strategy_regime_stats = @{}
            journal_sync_keys = @(); journal_sync_ready = $false
        } | ConvertTo-Json -Depth 8 | Set-Content $MemoryPath

        @{
            open = @(); orphaned = @()
            closed = @(
                @{ opened_at = '2026-09-28T14:01:08Z'; closed_at = '2026-10-12T14:20:24Z'; symbol = 'NVDA'; strategy = 'PULLBK'; pnl = -349.41; regime = 'BULL' }
                @{ opened_at = '2026-09-25T13:50:24Z'; closed_at = '2026-10-13T14:00:22Z'; symbol = 'MSFT'; strategy = 'PULLBK'; pnl = 561.8; regime = 'BULL' }
                @{ opened_at = '2026-08-04T14:10:41Z'; closed_at = '2026-08-20T13:36:13Z'; symbol = 'MSFT'; strategy = 'PYRA'; pnl = -86.31; regime = '' }
                @{ opened_at = '2026-07-31T13:50:30Z'; closed_at = '2026-08-20T13:36:13Z'; symbol = 'MSFT'; strategy = 'BRKOUT'; pnl = 305.06; regime = 'NEUTRAL' }
                @{ opened_at = '2026-11-05T15:01:28Z'; closed_at = '2026-11-25T14:35:15Z'; symbol = 'NVDA'; strategy = 'BRKDN'; pnl = 3297.59; regime = 'BEAR' }
            )
        } | ConvertTo-Json -Depth 8 | Set-Content $JournalPath
    }

    It 'dry-run reports the missing MSFT BRKOUT and NVDA AGSW rows and writes nothing' {
        $before = Get-Content $MemoryPath -Raw
        $r = Sync-TickerMemoryFromJournal -DryRun
        $r.AppliedN | Should -Be 2
        @($r.Applied | ForEach-Object { $_.Symbol }) | Should -Contain 'NVDA'
        @($r.Applied | ForEach-Object { $_.Symbol }) | Should -Contain 'MSFT'
        Get-Content $MemoryPath -Raw | Should -Be $before
    }

    It 'apply adds the missing rows once and a second run is a no-op' {
        $r1 = Sync-TickerMemoryFromJournal
        $r1.AppliedN | Should -Be 2
        $mem = Load-TickerMemory
        $mem.tickers.NVDA.trades | Should -Be 4
        $mem.tickers.MSFT.trades | Should -Be 3
        $mem.strategy_stats.AGSW.trades | Should -Be 1
        $mem.journal_sync_ready | Should -BeTrue
        $r2 = Sync-TickerMemoryFromJournal
        $r2.AppliedN | Should -Be 0
        (Load-TickerMemory).tickers.NVDA.trades | Should -Be 4
    }
}
