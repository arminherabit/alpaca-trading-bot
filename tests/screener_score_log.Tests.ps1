# tests/screener_score_log.Tests.ps1 -- Pester 5. Screener score log. No network.
# Writes only to the Pester TestDrive. Never places or cancels orders.
BeforeAll {
    $script:Root = Split-Path -Parent $PSScriptRoot
    $script:Work = Join-Path $TestDrive 'repo'
    New-Item -ItemType Directory -Path $script:Work | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $script:Work 'data') | Out-Null
    foreach ($f in @(
        'alpaca_client.ps1','alpaca_news.ps1','alpaca_earnings.ps1','alpaca_cycle_screener.ps1',
        'alpaca_journal.ps1','alpaca_screener.ps1','alpaca_indicators.ps1','alpaca_swing_signals.ps1',
        'alpaca_risk.ps1','alpaca_swing_aggr.ps1','alpaca_config.json','alpaca_ticker_memory.json',
        'earnings_calendar.json','alpaca_journal.json','alpaca_state.json'
    )) {
        Copy-Item (Join-Path $script:Root $f) (Join-Path $script:Work $f)
    }
    Copy-Item (Join-Path $script:Root 'data/journal_swing_skips.jsonl') (Join-Path $script:Work 'data/journal_swing_skips.jsonl')

    . (Join-Path $script:Work 'alpaca_client.ps1')
    . (Join-Path $script:Work 'alpaca_indicators.ps1')
    . (Join-Path $script:Work 'alpaca_swing_signals.ps1')
    . (Join-Path $script:Work 'alpaca_risk.ps1')
    . (Join-Path $script:Work 'alpaca_screener.ps1')
    . (Join-Path $script:Work 'alpaca_earnings.ps1')
    . (Join-Path $script:Work 'alpaca_journal.ps1')
    . (Join-Path $script:Work 'alpaca_swing_aggr.ps1')

    $script:Cfg = Get-Content (Join-Path $script:Work 'alpaca_config.json') -Raw | ConvertFrom-Json
    $script:LogPath = Join-Path $script:Work 'data/screener_scores.jsonl'
    $script:MemPath = Join-Path $script:Work 'alpaca_ticker_memory.json'
    $script:MemSeed = Get-Content $script:MemPath -Raw

    function script:Snap([double]$price, [double]$prev, [double]$open, [double]$high, [double]$low, [double]$vol, [double]$prevVol) {
        [pscustomobject]@{
            latestTrade  = [pscustomobject]@{ p = $price }
            dailyBar     = [pscustomobject]@{ o = $open; h = $high; l = $low; c = $price; v = $vol }
            prevDailyBar = [pscustomobject]@{ c = $prev; v = $prevVol }
        }
    }

    function script:Reset-FixtureMemory {
        Set-Content -Path $script:MemPath -Value $script:MemSeed -NoNewline
        if (Test-Path $script:LogPath) { Remove-Item $script:LogPath -Force }
        $script:ScreenerLogForceCollectError = $false
    }

    function script:Install-ScreenerMocks {
        Mock Get-EasternTime { [datetime]'2026-12-30 11:00:00' }
        Mock Get-MostActives {
            @(
                [pscustomobject]@{ symbol = 'TQQQ' }
                [pscustomobject]@{ symbol = 'PENNY' }
                [pscustomobject]@{ symbol = 'EARN' }
                [pscustomobject]@{ symbol = 'LOWR' }
                [pscustomobject]@{ symbol = 'FLAT' }
                [pscustomobject]@{ symbol = 'MISS' }
                [pscustomobject]@{ symbol = 'DOWN' }
            )
        }
        Mock Get-TopMovers {
            $script:ScreenerMoversStatus = 'ok'
            $script:ScreenerMoversCount = 2
            [pscustomobject]@{
                gainers = @([pscustomobject]@{ symbol = 'NVDA' })
                losers  = @([pscustomobject]@{ symbol = 'DOWN' })
            }
        }
        Mock Get-NewsCatalysts {
            @{
                NVDA = [pscustomobject]@{ Mentions = 4; Sentiment = 3; Lean = 'bull'; Headlines = @('NVDA beats') }
                AAPL = [pscustomobject]@{ Mentions = 2; Sentiment = -3; Lean = 'bear'; Headlines = @('AAPL miss') }
            }
        }
        Mock Get-NewsRaw48h {
            @(
                [pscustomobject]@{ symbols = @('NVDA'); headline = 'NVDA AI chip surge'; summary = 'record'; created_at = '2026-12-30T14:00:00Z' }
                [pscustomobject]@{ symbols = @('NVDA'); headline = 'NVDA partnership'; summary = 'growth'; created_at = '2026-12-30T13:00:00Z' }
                [pscustomobject]@{ symbols = @('NVDA'); headline = 'NVDA upgrade'; summary = 'strong'; created_at = '2026-12-30T12:00:00Z' }
                [pscustomobject]@{ symbols = @('NVDA'); headline = 'NVDA rally'; summary = 'bullish'; created_at = '2026-12-29T12:00:00Z' }
            )
        }
        Mock Get-SectorMomentum {
            @{ XLK = 1.5; XLF = -1.2; XLE = 0.2; XLV = 0.0; XLY = 0.1; XLP = 0.0; XLI = 0.0; XLU = 0.0; XLB = 0.0; XLRE = 0.0; XLC = 0.4 }
        }
        Mock Get-PremarketStrength {
            $script:LastPremarketStatus = 'ok'
            [pscustomobject]@{ GapPct = 3.4; Volume = 120000; Strength = 2.0 }
        }
        Mock Get-DaysToEarnings {
            param($symbol)
            if ($symbol -eq 'EARN') { return 1 }
            if ($symbol -eq 'NVDA') { return 5 }
            return $null
        }
        Mock Get-SessionsToEarnings {
            param($symbol)
            if ($symbol -eq 'EARN') { return 1 }
            if ($symbol -eq 'NVDA') { return 5 }
            return $null
        }
        # The live calendar is stale; these fixtures exercise scoring, not the fail-safe.
        Mock Test-EarningsCalendarHealthy { $true }
        Mock Test-EarningsBlackout {
            param($symbol, $blackoutDays)
            $d = Get-DaysToEarnings $symbol
            if ($null -eq $d) { return $false }
            return ([int]$d -le [int]$blackoutDays)
        }
        Mock Get-Snapshots {
            param($cfg, $symbols)
            $o = [pscustomobject]@{}
            foreach ($s in @($symbols)) {
                $bar = switch ($s) {
                    'NVDA'  { Snap 140 130 136 145 134 8000000 2000000 }
                    'AAPL'  { Snap 190 188 189 192 187 4000000 2500000 }
                    'MSFT'  { Snap 420 418 419 422 417 3000000 2800000 }
                    'JPM'   { Snap 200 198 199 203 197 2500000 2000000 }
                    'DOWN'  { Snap 90 100 98 99 88 5000000 1500000 }
                    'TQQQ'  { Snap 70 68 69 72 67 9000000 3000000 }
                    'PENNY' { Snap 5 4.8 4.9 5.2 4.7 1000000 800000 }
                    'EARN'  { Snap 50 49 49.5 51 49 2000000 1500000 }
                    'LOWR'  { Snap 40 40 40 40.2 39.9 100000 2000000 }
                    'FLAT'  { Snap 80 80 80 80.05 79.98 3000000 2800000 }
                    'MISS'  { [pscustomobject]@{ latestTrade = [pscustomobject]@{ p = 25 }; dailyBar = $null; prevDailyBar = $null } }
                    default { $null }
                }
                if ($null -ne $bar) { $o | Add-Member -NotePropertyName $s -NotePropertyValue $bar -Force }
            }
            return $o
        }
        Mock Invoke-RestMethod { throw 'unexpected Invoke-RestMethod' }
        Mock Invoke-AlpacaApi { throw 'unexpected Invoke-AlpacaApi' }
        Mock Invoke-AlpacaData { throw 'unexpected Invoke-AlpacaData' }
    }

    function script:Invoke-FixtureScreen {
        Reset-FixtureMemory
        $list = @(Get-DynamicWatchlist $script:Cfg 12)
        $cands = @(Get-LastScreenerCandidates)
        $aggr = @(Get-AggrWatchlist $list $cands (Get-AggrCfg $script:Cfg))
        return [pscustomobject]@{
            Watchlist = $list
            Aggr      = $aggr
            Candidates= $cands
        }
    }

    function script:TradingFingerprint($result) {
        $rows = @($result.Candidates | Sort-Object Symbol | ForEach-Object {
            '{0}|{1}|{2}|{3}' -f $_.Symbol, $_.Tier, $_.Score, $_.Rejected
        })
        return (@($result.Watchlist) -join ',') + '##' + (@($result.Aggr) -join ',') + '##' + ($rows -join ';')
    }
}

Describe 'Score-Candidate points' {
    BeforeEach {
        Mock Get-TickerScore { 1.0 }
    }

    It 'records per-rule points that sum to the unrounded score path and keeps Score' {
        $news = [pscustomobject]@{ Mentions = 3; Lean = 'bull' }
        $ctx = [pscustomobject]@{
            Acceleration = [pscustomobject]@{ IsAccelerating = $true; Lean = 'bull'; Mentions24h = 4; Mentions48h = 1 }
            Premarket    = [pscustomobject]@{ Strength = 2.0; GapPct = 3.2 }
            SectorHeat   = 1.4
            Sector       = 'XLK'
            Theme        = [pscustomobject]@{ Matches = $true; Themes = @('AI') }
            Technical    = [pscustomobject]@{ NearAth = $true; VolumeDryUp = $true }
        }
        $c = Score-Candidate 'NVDA' 140 5.5 4.2 3.5 3.5 1.0 $news 5 2 10 $ctx
        $c.Rejected | Should -BeFalse
        $sum = 0.0
        foreach ($k in @($c.Points.Keys)) { $sum += [double]$c.Points[$k] }
        [Math]::Abs($sum - [double]$c.Score) | Should -BeLessOrEqual 0.01
        $c.Points.S020 | Should -Be 0.5
        $c.Points.S021 | Should -Be 3.0
        $c.Points.S022 | Should -Be 2.0
        $c.Points.S023 | Should -Be 1.5
        $c.Points.S024 | Should -Be 0.8
        $c.Points.S025_base | Should -Be 1.5
        $c.Points.S025_lean | Should -Be 0.5
        $c.Points.S026 | Should -Be 0.0
        $c.Points.S027_base | Should -Be 2.5
        $c.Points.S027_lean | Should -Be 1.0
        $c.Points.S028 | Should -Be 2.0
        $c.Points.S029 | Should -Be 2.0
        $c.Points.S030 | Should -Be 1.5
        $c.Points.S031 | Should -Be 2.2
        $c.Points.S032 | Should -Be 0.3
    }

    It 'records penalty branches for news lean, accel lean, weak sector, and poor memory' {
        Mock Get-TickerScore { 0.4 }
        $news = [pscustomobject]@{ Mentions = 2; Lean = 'bear' }
        $ctx = [pscustomobject]@{
            Acceleration = [pscustomobject]@{ IsAccelerating = $true; Lean = 'bear'; Mentions24h = 4; Mentions48h = 1 }
            Premarket    = $null
            SectorHeat   = -1.5
            Sector       = 'XLF'
            Theme        = [pscustomobject]@{ Matches = $false; Themes = @() }
            Technical    = $null
        }
        $c = Score-Candidate 'JPM' 200 -2.2 2.6 1.6 2.2 1.0 $news -1 2 10 $ctx
        $c.Rejected | Should -BeFalse
        $sum = 0.0
        foreach ($k in @($c.Points.Keys)) { $sum += [double]$c.Points[$k] }
        [Math]::Abs($sum - [double]$c.Score) | Should -BeLessOrEqual 0.01
        [Math]::Abs([double]$c.Points.S025_lean - (-0.5)) | Should -BeLessOrEqual 0.001
        [Math]::Abs([double]$c.Points.S027_lean - (-0.5)) | Should -BeLessOrEqual 0.001
        [Math]::Abs([double]$c.Points.S029 - (-1.0)) | Should -BeLessOrEqual 0.001
        [Math]::Abs([double]$c.Points.S032 - (-0.8)) | Should -BeLessOrEqual 0.001
    }

    It 'covers remaining bonus ladders so every score branch still adds up' {
        Mock Get-TickerScore { 1.6 }
        $c1 = Score-Candidate 'AAPL' 25 0.9 1.6 0.6 0.2 0.2 $null -1 2 10 $null
        $sum1 = 0.0; foreach ($k in @($c1.Points.Keys)) { $sum1 += [double]$c1.Points[$k] }
        [Math]::Abs($sum1 - [double]$c1.Score) | Should -BeLessOrEqual 0.01
        $c1.Points.S021 | Should -Be 1.0
        $c1.Points.S022 | Should -Be 0.5
        $c1.Points.S032 | Should -Be 1.0

        $c2 = Score-Candidate 'AAPL' 25 2.1 2.6 1.6 0.2 1.0 $null -1 2 10 $null
        $sum2 = 0.0; foreach ($k in @($c2.Points.Keys)) { $sum2 += [double]$c2.Points[$k] }
        [Math]::Abs($sum2 - [double]$c2.Score) | Should -BeLessOrEqual 0.01
        $c2.Points.S021 | Should -Be 2.0
        $c2.Points.S022 | Should -Be 1.2
        $c2.Points.S023 | Should -Be 1.0
    }

    It 'hard rejects keep their reasons and do not throw' {
        (Score-Candidate 'TQQQ' 70 1 2 2 1).Reason | Should -Be 'leveraged_etf_blocked'
        (Score-Candidate 'PENNY' 5 1 2 2 1).Reason | Should -Be 'price_out_of_range'
        (Score-Candidate 'EARN' 50 1 2 2 1 1 $null 1 2 10).Reason | Should -Be 'earnings_blackout'
        (Score-Candidate 'LOWR' 40 0 0.5 2 0).Reason | Should -Match '^low_rvol_'
        (Score-Candidate 'FLAT' 80 0 2 0.01 0 0.2).Reason | Should -Match '^flat_range_'
    }
}

Describe 'Get-DynamicWatchlist score log' {
    BeforeEach {
        Install-ScreenerMocks
        Reset-FixtureMemory
        Remove-Item Env:ATB_SCREENER_LOG -ErrorAction SilentlyContinue
        $script:ScreenerScoreLogPath = $script:LogPath
    }

    It 'logging on and off produce byte-identical watchlists, aggr lists, scores and tiers' {
        $env:ATB_SCREENER_LOG = '0'
        $off = Invoke-FixtureScreen
        Write-ScreenerScoreLog ([pscustomobject]@{ Regime = 'BEAR' }) $off.Watchlist $off.Aggr
        Test-Path $script:LogPath | Should -BeFalse

        Remove-Item Env:ATB_SCREENER_LOG -ErrorAction SilentlyContinue
        $on = Invoke-FixtureScreen
        Write-ScreenerScoreLog ([pscustomobject]@{ Regime = 'BEAR' }) $on.Watchlist $on.Aggr
        (TradingFingerprint $on) | Should -Be (TradingFingerprint $off)
        Test-Path $script:LogPath | Should -BeTrue
    }

    It 'writes one run row plus candidate and reject rows that share run_id' {
        $screen = Invoke-FixtureScreen
        $loggedAggr = @('SPY','QQQ','NVDA','AAPL')
        Write-ScreenerScoreLog ([pscustomobject]@{ Regime = 'BEAR' }) $screen.Watchlist $loggedAggr
        $rows = @(Get-Content $script:LogPath | ForEach-Object { $_ | ConvertFrom-Json })
        $run = @($rows | Where-Object { $_.type -eq 'run' })
        $run.Count | Should -Be 1
        $cands = @($rows | Where-Object { $_.type -eq 'candidate' })
        $rejects = @($rows | Where-Object { $_.type -eq 'reject' })
        $cands.Count | Should -Be ([int]$run[0].scored_count)
        $cands.Count | Should -BeGreaterThan 0
        $rejects.Count | Should -BeGreaterThan 0
        @($rows | ForEach-Object { $_.run_id } | Select-Object -Unique).Count | Should -Be 1
        $run[0].regime | Should -Be 'BEAR'
        $run[0].movers_status | Should -Be 'ok'
        $run[0].PSObject.Properties.Name | Should -Contain 'earnings_covered_through'
        $run[0].PSObject.Properties.Name | Should -Contain 'news_headline_count'

        $reasons = @($rejects | ForEach-Object { $_.reason })
        $reasons | Should -Contain 'leveraged_etf_blocked'
        $reasons | Should -Contain 'price_out_of_range'
        $reasons | Should -Contain 'earnings_blackout'
        ($reasons | Where-Object { $_ -like 'low_rvol_*' }).Count | Should -BeGreaterThan 0
        ($reasons | Where-Object { $_ -like 'flat_range_*' }).Count | Should -BeGreaterThan 0
        $reasons | Should -Contain 'missing_bars'

        $down = $cands | Where-Object { $_.sym -eq 'DOWN' }
        [double]$down.change_pct | Should -BeLessThan 0
        foreach ($c in $cands) {
            $sum = 0.0
            foreach ($p in $c.points.PSObject.Properties) { $sum += [double]$p.Value }
            [Math]::Abs($sum - [double]$c.score) | Should -BeLessOrEqual 0.01
        }
        $nvda = $cands | Where-Object { $_.sym -eq 'NVDA' }
        $nvda.aggr_position | Should -Be 3
        $screen.Watchlist | Should -Contain 'NVDA'
        $raw = Get-Content $script:LogPath -Raw
        $raw | Should -Not -Match 'api_key|api_secret|FROM_ENV'
        $raw | Should -Match '\d+\.\d+'
    }

    It 'write failure warns and leaves lists unchanged' {
        $blocker = Join-Path $TestDrive 'notadir'
        Set-Content -Path $blocker -Value 'x'
        $script:ScreenerScoreLogPath = Join-Path $blocker 'screener_scores.jsonl'
        $before = Invoke-FixtureScreen
        $warn = @()
        Write-ScreenerScoreLog ([pscustomobject]@{ Regime = 'NEUTRAL' }) $before.Watchlist $before.Aggr *>&1 |
            ForEach-Object { $warn += "$_" }
        ($warn -join "`n") | Should -Match 'SCREENER-LOG'
        $after = Invoke-FixtureScreen
        Write-ScreenerScoreLog ([pscustomobject]@{ Regime = 'NEUTRAL' }) $after.Watchlist $after.Aggr
        (TradingFingerprint $after) | Should -Be (TradingFingerprint $before)
    }

    It 'collection failure still scores and lists the candidate' {
        $script:ScreenerLogForceCollectError = $true
        $result = Invoke-FixtureScreen
        $script:ScreenerLogForceCollectError = $false
        @($result.Candidates | Where-Object { $_.Symbol -eq 'NVDA' }).Count | Should -Be 1
        $result.Watchlist | Should -Contain 'NVDA'
        $clean = Invoke-FixtureScreen
        (TradingFingerprint $result) | Should -Be (TradingFingerprint $clean)
    }

    It 'ATB_SCREENER_LOG=0 creates no file and does not change lists' {
        $on = Invoke-FixtureScreen
        Write-ScreenerScoreLog ([pscustomobject]@{ Regime = 'BULL' }) $on.Watchlist $on.Aggr
        Test-Path $script:LogPath | Should -BeTrue
        Remove-Item $script:LogPath -Force
        $env:ATB_SCREENER_LOG = '0'
        $off = Invoke-FixtureScreen
        Test-Path $script:LogPath | Should -BeFalse
        Write-ScreenerScoreLog ([pscustomobject]@{ Regime = 'BULL' }) $off.Watchlist $off.Aggr
        Test-Path $script:LogPath | Should -BeFalse
        (TradingFingerprint $off) | Should -Be (TradingFingerprint $on)
    }

    It 'does not change config, state, journal, or skip-journal bytes' {
        $files = @(
            (Join-Path $script:Work 'alpaca_config.json'),
            (Join-Path $script:Work 'alpaca_state.json'),
            (Join-Path $script:Work 'alpaca_journal.json'),
            (Join-Path $script:Work 'data/journal_swing_skips.jsonl')
        )
        $before = @{}
        foreach ($f in $files) { $before[$f] = (Get-FileHash $f -Algorithm SHA256).Hash }
        $real = @(
            (Join-Path $script:Root 'alpaca_config.json'),
            (Join-Path $script:Root 'alpaca_state.json'),
            (Join-Path $script:Root 'alpaca_journal.json'),
            (Join-Path $script:Root 'data/journal_swing_skips.jsonl'),
            (Join-Path $script:Root 'alpaca_ticker_memory.json'),
            (Join-Path $script:Root 'data/screener_scores.jsonl')
        )
        $realBefore = @{}
        foreach ($f in $real) {
            if (Test-Path $f) { $realBefore[$f] = (Get-FileHash $f -Algorithm SHA256).Hash }
        }

        $null = Invoke-FixtureScreen
        Write-ScreenerScoreLog ([pscustomobject]@{ Regime = 'BEAR' }) @('SPY') @('SPY')

        foreach ($f in $files) { (Get-FileHash $f -Algorithm SHA256).Hash | Should -Be $before[$f] }
        foreach ($f in $real) {
            if ($realBefore.ContainsKey($f)) {
                (Get-FileHash $f -Algorithm SHA256).Hash | Should -Be $realBefore[$f]
            } else {
                Test-Path $f | Should -BeFalse
            }
        }
    }

    It 'makes no extra API calls with logging on versus off' {
        $script:ApiCalls = 0
        Mock Get-Snapshots { param($cfg,$symbols) $script:ApiCalls++; 
            $o = [pscustomobject]@{}
            foreach ($s in @($symbols)) {
                if ($s -eq 'NVDA') { $o | Add-Member NVDA (Snap 140 130 136 145 134 8000000 2000000) -Force }
            }
            return $o
        }
        Mock Get-MostActives { $script:ApiCalls++; @() }
        Mock Get-TopMovers { $script:ApiCalls++; $script:ScreenerMoversStatus = 'empty'; $script:ScreenerMoversCount = 0; $null }
        Mock Get-NewsCatalysts { $script:ApiCalls++; @{} }
        Mock Get-NewsRaw48h { $script:ApiCalls++; @() }
        Mock Get-SectorMomentum { $script:ApiCalls++; @{} }
        Mock Get-PremarketStrength { $script:ApiCalls++; $null }

        $env:ATB_SCREENER_LOG = '0'
        Reset-FixtureMemory
        $null = Get-DynamicWatchlist $script:Cfg 12
        $offCalls = $script:ApiCalls

        $script:ApiCalls = 0
        Remove-Item Env:ATB_SCREENER_LOG -ErrorAction SilentlyContinue
        Reset-FixtureMemory
        $null = Get-DynamicWatchlist $script:Cfg 12
        $script:ApiCalls | Should -Be $offCalls
    }
}
