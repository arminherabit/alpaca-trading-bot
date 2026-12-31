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
    $MemoryPath = Join-Path $TestDrive 'memory.json'
    $JournalPath = Join-Path $TestDrive 'journal.json'
    $script:EarningsPersistYahoo = $false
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
        $script:YahooEarningsMemo = @{}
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

    It 'parses a Yahoo quote page date and treats a missing date as none' {
        $bac = ConvertFrom-YahooQuoteHtml (Get-Content (Join-Path $script:Root 'tests/fixtures/yahoo_bac_earnings.html') -Raw) 'BAC'
        $bac.Ok | Should -BeTrue
        $bac.Date | Should -Be '2027-01-15'
        $gld = ConvertFrom-YahooQuoteHtml (Get-Content (Join-Path $script:Root 'tests/fixtures/yahoo_gld_earnings.html') -Raw) 'GLD'
        $gld.Ok | Should -BeTrue
        $gld.None | Should -BeTrue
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
