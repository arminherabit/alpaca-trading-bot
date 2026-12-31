# tests/setups_first_shadow.Tests.ps1 -- Pester 5. No network, no orders.
# Setups-first ranking is shadow only and must not change live picks.
BeforeAll {
    $script:Root = Split-Path -Parent $PSScriptRoot
    . (Join-Path $script:Root 'alpaca_client.ps1')
    . (Join-Path $script:Root 'alpaca_indicators.ps1')
    . (Join-Path $script:Root 'alpaca_swing_signals.ps1')
    . (Join-Path $script:Root 'alpaca_screener.ps1')
    . (Join-Path $script:Root 'alpaca_earnings.ps1')
    . (Join-Path $script:Root 'alpaca_journal.ps1')
    . (Join-Path $script:Root 'alpaca_swing_aggr.ps1')

    $script:AggrSetupsFirstShadowPath = Join-Path $TestDrive 'setups_first_shadow.jsonl'
    $script:Cfg = Get-Content (Join-Path $script:Root 'alpaca_config.json') -Raw | ConvertFrom-Json
    $script:Bull = [pscustomobject]@{ Regime = 'BULL'; SizeMult = 1.0 }

    function script:Cand([string]$sym, [int]$tier, [double]$score) {
        [pscustomobject]@{ Symbol = $sym; Tier = $tier; Score = $score; Points = [ordered]@{ S021 = 1.0; S022 = 1.2; S024 = 0.8; S028 = 0.0 } }
    }
    function script:Bars60 {
        $out = @()
        for ($i = 0; $i -lt 70; $i++) {
            $out += [pscustomobject]@{ Time = (Get-Date).AddDays(-70 + $i); Open = 100; High = 101; Low = 99; Close = 100; Volume = 1000000 }
        }
        return $out
    }
}

Describe 'Shipped setups-first flag' {
    It 'defaults to shadow and documents that live is not shipped' {
        $script:Cfg.aggr.setups_first_mode | Should -Be 'shadow'
        $script:Cfg.aggr.'//setups_first_mode' | Should -Match 'live is not shipped'
        Get-AggrSetupsFirstMode $script:Cfg.aggr | Should -Be 'shadow'
        Get-AggrSetupsFirstMode ([pscustomobject]@{}) | Should -Be 'shadow'
        Get-AggrSetupsFirstMode ([pscustomobject]@{ setups_first_mode = 'live' }) | Should -Be 'shadow'
        Get-AggrSetupsFirstMode ([pscustomobject]@{ setups_first_mode = 'off' }) | Should -Be 'off'
    }
}

Describe 'Setups-first ranking helpers' {
    It 'ranks valid setups by tier then score, independent of live watch order' {
        $valid = @(
            [pscustomobject]@{ Sym = 'LOW'; Tier = 2; Score = 9.0 }
            [pscustomobject]@{ Sym = 'HIGH'; Tier = 1; Score = 3.0 }
            [pscustomobject]@{ Sym = 'MID'; Tier = 1; Score = 4.0 }
        )
        (Select-SetupsFirstPick $valid).Sym | Should -Be 'MID'
        $live = Select-LiveOrderPick @('LOW', 'HIGH', 'MID') @{
            LOW = $valid[0]; HIGH = $valid[1]; MID = $valid[2]
        }
        $live.Sym | Should -Be 'LOW'
    }

    It 'simple score drops the double-counted activity points' {
        $c = Cand 'NVDA' 1 8.0
        Get-SimpleSetupScore $c | Should -Be 5.0
    }

    It 'live Get-AggrWatchlist order is unchanged by the shadow flag' {
        $legacy = @('SPY', 'QQQ', 'AAA')
        $cands = @((Cand 'BBB' 1 5.0), (Cand 'CCC' 2 9.0))
        $before = @(Get-AggrWatchlist $legacy $cands $script:Cfg.aggr)
        $script:Cfg.aggr.setups_first_mode = 'shadow'
        $after = @(Get-AggrWatchlist $legacy $cands $script:Cfg.aggr)
        ($after -join ',') | Should -Be ($before -join ',')
    }
}

Describe 'Shadow log versus live pick' {
    BeforeEach {
        if (Test-Path $script:AggrSetupsFirstShadowPath) { Remove-Item $script:AggrSetupsFirstShadowPath -Force }
        Mock Get-EasternTime { [datetime]'2026-12-30 11:00:00' }
        Mock Get-LastScreenerCandidates {
            @(
                (Cand 'LOW' 2 9.0)
                (Cand 'HIGH' 1 4.0)
            )
        }
        Mock Get-DailyBars { Bars60 }
        Mock Get-SwingBestSignal {
            param($cfg, $symbol, $dailyBars, $swingRegime, $spyBars)
            [pscustomobject]@{ Strategy = 'BRKOUT'; Side = 'buy'; Confidence = 90; Valid = $true; Symbol = $symbol }
        }
        Mock Invoke-AlpacaApi { throw 'unexpected Invoke-AlpacaApi' }
        Mock Invoke-AlpacaData { throw 'unexpected Invoke-AlpacaData' }
    }

    It 'logs a different setups-first pick and does not place orders' {
        $watch = @('LOW', 'HIGH')
        $rec = Invoke-AggrSetupsFirstShadow $script:Cfg $null $script:Bull @() $watch
        $rec.live_pick | Should -Be 'LOW'
        $rec.setups_first_pick | Should -Be 'HIGH'
        $rec.differed | Should -BeTrue
        $rec.note | Should -Match 'live watchlist order and entries unchanged'
        Test-Path $script:AggrSetupsFirstShadowPath | Should -BeTrue
        $row = (Get-Content $script:AggrSetupsFirstShadowPath | Select-Object -Last 1) | ConvertFrom-Json
        $row.live_pick | Should -Be 'LOW'
        $row.setups_first_pick | Should -Be 'HIGH'
        @($row.valid).Count | Should -Be 2
    }

    It 'off mode writes nothing' {
        $cfg = $script:Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $cfg.aggr.setups_first_mode = 'off'
        $null = Invoke-AggrSetupsFirstShadow $cfg $null $script:Bull @() @('LOW')
        Test-Path $script:AggrSetupsFirstShadowPath | Should -BeFalse
    }
}

Describe 'Offline evaluation script' {
    It 'reports insufficient outcomes when the shadow log has no matched journal R' {
        $shadow = Join-Path $TestDrive 'eval_shadow.jsonl'
        $journal = Join-Path $TestDrive 'eval_journal.json'
        @{ ts = '2026-12-30T16:00:00Z'; et_date = '2026-12-30'; live_pick = 'AAA'; setups_first_pick = 'BBB'; simple_score_pick = 'BBB'; random_pick = 'AAA'; differed = $true } |
            ConvertTo-Json -Compress | Set-Content $shadow
        @{ closed = @() } | ConvertTo-Json | Set-Content $journal
        $out = pwsh -NoProfile -File (Join-Path $script:Root 'tools/eval_setups_first.ps1') -ShadowPath $shadow -JournalPath $journal | Out-String
        $out | Should -Match 'insufficient matched outcomes'
        $out | Should -Match 'KILL rule'
    }

    It 'prints GO when setups-first beats random by more than 0.10R with a positive range' {
        $shadow = Join-Path $TestDrive 'eval_shadow_go.jsonl'
        $journal = Join-Path $TestDrive 'eval_journal_go.json'
        $lines = @()
        $closed = @()
        1..12 | ForEach-Object {
            $day = ('2026-11-{0:D2}' -f $_)
            $lines += (@{
                ts = "${day}T16:00:00Z"; et_date = $day
                live_pick = 'LIVE'; setups_first_pick = 'BEST'; simple_score_pick = 'BEST'; random_pick = 'RAND'; differed = $true
            } | ConvertTo-Json -Compress)
            $closed += [pscustomobject]@{ symbol = 'BEST'; opened_at = "${day}T15:00:00Z"; r_multiple = 0.40 }
            $closed += [pscustomobject]@{ symbol = 'LIVE'; opened_at = "${day}T15:00:00Z"; r_multiple = 0.05 }
            $closed += [pscustomobject]@{ symbol = 'RAND'; opened_at = "${day}T15:00:00Z"; r_multiple = 0.00 }
        }
        $lines | Set-Content $shadow
        @{ closed = $closed } | ConvertTo-Json -Depth 5 | Set-Content $journal
        $out = pwsh -NoProfile -File (Join-Path $script:Root 'tools/eval_setups_first.ps1') -ShadowPath $shadow -JournalPath $journal -Bootstrap 200 | Out-String
        $out | Should -Match 'setups_first: diff='
        $out | Should -Match 'GO'
    }
}
