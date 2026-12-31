# tests/pool_liquidity_shadow.Tests.ps1 -- Pester 5. No network, no orders.
# Shadow dollar-volume pool, $10 floor kept, live $500 cap unchanged,
# earnings-cache prune live.
BeforeAll {
    $script:Root = Split-Path -Parent $PSScriptRoot
    $script:Work = Join-Path $TestDrive 'repo'
    New-Item -ItemType Directory -Path $script:Work | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $script:Work 'data') | Out-Null
    foreach ($f in @(
        'alpaca_client.ps1','alpaca_news.ps1','alpaca_earnings.ps1','alpaca_cycle_screener.ps1',
        'alpaca_journal.ps1','alpaca_screener.ps1','alpaca_indicators.ps1','alpaca_config.json','alpaca_ticker_memory.json',
        'earnings_calendar.json','alpaca_journal.json','alpaca_state.json'
    )) {
        Copy-Item (Join-Path $script:Root $f) (Join-Path $script:Work $f)
    }

    . (Join-Path $script:Work 'alpaca_client.ps1')
    . (Join-Path $script:Work 'alpaca_screener.ps1')
    . (Join-Path $script:Work 'alpaca_earnings.ps1')

    $EarningsPath = Join-Path $script:Work 'earnings_calendar.json'
    $EarningsOverridePath = Join-Path $script:Work 'data/earnings_override.json'
    $EarningsAlertsPath = Join-Path $script:Work 'data/alerts.jsonl'
    $EarningsStatePath = Join-Path $script:Work 'alpaca_state.json'
    $EarningsJournalPath = Join-Path $script:Work 'alpaca_journal.json'
    $EarningsConfigPath = Join-Path $script:Work 'alpaca_config.json'
    $MemoryPath = Join-Path $script:Work 'alpaca_ticker_memory.json'
    $script:PoolLiquidityShadowPath = Join-Path $script:Work 'data/pool_liquidity_shadow.jsonl'
    $script:EarningsPersistYahoo = $false
    $script:Cfg = Get-Content (Join-Path $script:Work 'alpaca_config.json') -Raw | ConvertFrom-Json

    function script:Snap([double]$price, [double]$prev, [double]$vol, [double]$prevVol) {
        [pscustomobject]@{
            latestTrade  = [pscustomobject]@{ p = $price }
            dailyBar     = [pscustomobject]@{ o = $price; h = $price * 1.02; l = $price * 0.98; c = $price; v = $vol }
            prevDailyBar = [pscustomobject]@{ c = $prev; v = $prevVol }
        }
    }
    function script:Bars([double]$close, [double]$volume, [int]$n = 25) {
        $out = @()
        for ($i = 0; $i -lt $n; $i++) {
            $out += [pscustomobject]@{ Time = (Get-Date).AddDays(-$n + $i); Open = $close; High = $close; Low = $close; Close = $close; Volume = $volume }
        }
        return $out
    }
}

Describe 'Shipped pool flags' {
    It 'keeps the $10 floor, defaults pool mode to shadow, and documents the live flip' {
        $script:Cfg.pool_liquidity_mode | Should -Be 'shadow'
        $script:Cfg.pool_min_price | Should -Be 10
        $script:Cfg.pool_min_dollar_volume | Should -Be 100000000
        $script:Cfg.earnings_cache_prune_days | Should -Be 7
        $script:Cfg.'//pool_liquidity_mode' | Should -Match 'pool_liquidity_mode=live'
        $script:Cfg.'//pool_liquidity_mode' | Should -Match '\$10'
    }
}

Describe 'Price floor and live band' {
    It 'still rejects penny prices' {
        (Score-Candidate 'PENNY' 5 1 2 2 1).Reason | Should -Be 'price_out_of_range'
        Test-LivePriceBand 5 $script:Cfg | Should -BeFalse
        Test-LivePriceBand 10 $script:Cfg | Should -BeTrue
    }

    It 'live shadow default still rejects prices above $500' {
        $script:PoolLiquidityMode = 'shadow'
        (Score-Candidate 'META' 600 1 2 2 1).Reason | Should -Be 'price_out_of_range'
        (Score-Candidate 'MU' 520 1 2 2 1).Reason | Should -Be 'price_out_of_range'
        Test-LivePriceBand 600 $script:Cfg | Should -BeFalse
    }

    It 'live pool mode drops the $500 cap and keeps the $10 floor' {
        $cfg = $script:Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $cfg.pool_liquidity_mode = 'live'
        $script:PoolLiquidityMode = 'live'
        Test-LivePriceBand 600 $cfg | Should -BeTrue
        Test-LivePriceBand 9 $cfg | Should -BeFalse
        $c = Score-Candidate 'META' 600 1.5 2.0 2.0 1.5
        $c.Rejected | Should -BeFalse
        $script:PoolLiquidityMode = 'shadow'
    }
}

Describe 'Dollar volume helper' {
    It 'averages close times volume over 20 sessions' {
        $bars = Bars 100 2000000 20
        Get-AvgDollarVolume $bars 20 | Should -Be 200000000
        $thin = Bars 20 100000 20
        Get-AvgDollarVolume $thin 20 | Should -Be 2000000
    }
}

Describe 'Shadow pool log does not change the live watchlist' {
    BeforeEach {
        Mock Get-EasternTime { [datetime]'2026-12-30 11:00:00' }
        Mock Get-MostActives { @() }
        Mock Get-TopMovers {
            [pscustomobject]@{
                Status = 'ok'; Count = 1
                gainers = @([pscustomobject]@{ symbol = 'PENNYM' })
                losers = @()
            }
        }
        Mock Get-NewsCatalysts { @{} }
        Mock Get-NewsRaw48h { @() }
        Mock Get-SectorMomentum { @{} }
        Mock Get-DaysToEarnings { $null }
        Mock Test-EarningsCalendarHealthy { $true }
        Mock Test-EarningsBlackout { $false }
        Mock Get-TickerScore { 1.0 }
        Mock Get-Snapshots {
            param($cfg, $symbols)
            $o = [pscustomobject]@{}
            foreach ($s in @($symbols)) {
                $bar = switch ($s) {
                    'MU'    { Snap 520 510 8000000 7000000 }
                    'META'  { Snap 610 600 9000000 8000000 }
                    'AAPL'  { Snap 190 188 4000000 3500000 }
                    'NVDA'  { Snap 140 138 8000000 7000000 }
                    'THIN'  { Snap 40 39 200000 180000 }
                    default { $null }
                }
                if ($null -ne $bar) { $o | Add-Member -NotePropertyName $s -NotePropertyValue $bar -Force }
            }
            return $o
        }
        Mock Get-DailyBars {
            param($cfg, $symbol, $daysBack)
            switch ($symbol) {
                'MU'   { return Bars 520 400000 }
                'META' { return Bars 610 500000 }
                'AAPL' { return Bars 190 5000000 }
                'NVDA' { return Bars 140 8000000 }
                'THIN' { return Bars 40 10000 }
                default { return Bars 50 3000000 }
            }
        }
        Mock Invoke-RestMethod { throw 'unexpected Invoke-RestMethod' }
        Mock Invoke-AlpacaApi { throw 'unexpected Invoke-AlpacaApi' }
        Mock Invoke-AlpacaData { throw 'unexpected Invoke-AlpacaData' }
        if (Test-Path $script:PoolLiquidityShadowPath) { Remove-Item $script:PoolLiquidityShadowPath -Force }
        $script:Cfg.pool_liquidity_mode = 'shadow'
        $script:PoolLiquidityMode = 'shadow'
    }

    It 'logs MU and META as would-add and leaves them off the live list' {
        $list = @(Get-DynamicWatchlist $script:Cfg 12)
        $list | Should -Not -Contain 'MU'
        $list | Should -Not -Contain 'META'
        Test-Path $script:PoolLiquidityShadowPath | Should -BeTrue
        $row = (Get-Content $script:PoolLiquidityShadowPath | Select-Object -Last 1) | ConvertFrom-Json
        $row.type | Should -Be 'POOL_LIQUIDITY_SHADOW'
        $row.mode | Should -Be 'shadow'
        @($row.would_add) | Should -Contain 'MU'
        @($row.would_add) | Should -Contain 'META'
        $row.note | Should -Match 'live watchlist unchanged'
    }

    It 'does not add shadow movers to the earnings lookup set' {
        Register-EarningsShadowLookupBlock @('PENNYM')
        Test-EarningsLookupAllowed 'PENNYM' | Should -BeFalse
        Test-EarningsLookupAllowed 'AAPL' | Should -BeTrue
        $info = Resolve-SymbolEarningsDate 'PENNYM'
        $info.Known | Should -BeFalse
        $info.Source | Should -Be 'lookup_skipped'
    }
}

Describe 'Earnings cache prune and health keep-set' {
    BeforeEach {
        $EarningsPath = Join-Path $script:Work 'earnings_calendar.json'
        if (Test-Path $EarningsAlertsPath) { Remove-Item $EarningsAlertsPath -Force }
    }

    It 'prunes a stale penny row that is not universe, held, or watchlist' {
        $old = (Get-Date).AddDays(-10).ToString('o')
        $cal = [pscustomobject]@{
            last_success = (Get-Date).ToString('o')
            symbols = [pscustomobject]@{
                AAPL = [pscustomobject]@{ status = 'dated'; next_earnings_date = '2027-01-28'; fetched_at = (Get-Date).ToString('o') }
                PENNYX = [pscustomobject]@{ status = 'unknown'; next_earnings_date = $null; fetched_at = $old }
            }
        }
        $removed = @(Remove-StaleEarningsCacheSymbols $cal)
        $removed | Should -Contain 'PENNYX'
        $cal.symbols.PSObject.Properties.Name | Should -Contain 'AAPL'
        $cal.symbols.PSObject.Properties.Name | Should -Not -Contain 'PENNYX'
    }

    It 'keeps a recent outside name until the prune window expires' {
        $cal = [pscustomobject]@{
            symbols = [pscustomobject]@{
                PENNYX = [pscustomobject]@{ status = 'unknown'; fetched_at = (Get-Date).ToString('o') }
            }
        }
        $removed = @(Remove-StaleEarningsCacheSymbols $cal)
        $removed | Should -Not -Contain 'PENNYX'
        $cal.symbols.PSObject.Properties.Name | Should -Contain 'PENNYX'
    }

    It '60 fake unknown symbols outside the keep-set do not fail the 60 percent health count' {
        $today = (Get-Date).Date
        $symbols = @{}
        foreach ($s in @($EarningsFallbackSymbols)) {
            $symbols[$s] = @{ status = $(if ($s -in @('GLD','SOXX','IWM','XLK','XLF','XLE','TLT','SPY','QQQ')) { 'none' } else { 'dated' }); next_earnings_date = $today.AddDays(20).ToString('yyyy-MM-dd'); fetched_at = (Get-Date).ToString('o') }
        }
        1..60 | ForEach-Object {
            $symbols["ZZ$_"] = @{ status = 'unknown'; next_earnings_date = $null; fetched_at = (Get-Date).ToString('o') }
        }
        $calObj = @{
            last_success = (Get-Date).ToString('o')
            last_refreshed = (Get-Date).ToString('o')
            last_status = 'fallback_ok'
            source = 'yahoo'
            coverage_from = $today.ToString('yyyy-MM-dd')
            coverage_through = $today.AddDays(13).ToString('yyyy-MM-dd')
            coverage_mode = 'yahoo_symbols'
            events = @()
            symbols = $symbols
        }
        $calObj | ConvertTo-Json -Depth 8 | Set-Content $EarningsPath
        $keep = @(Get-EarningsKeepSymbols)
        $healthOk = 0
        foreach ($hs in $keep) {
            $row = $symbols[$hs]
            if ($null -eq $row) { continue }
            if ($row.status -eq 'dated' -or $row.status -eq 'none') { $healthOk++ }
        }
        $healthOk | Should -BeGreaterOrEqual ([Math]::Max(5, [int]($keep.Count * 0.6)))
        (Get-EarningsCalendarHealth -blackoutDays 2).Healthy | Should -BeTrue
    }
}
