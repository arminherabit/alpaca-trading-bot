# tests/agsw_learning.Tests.ps1 -- Pester 5. Bounded AGSW learner. No network, no orders.
BeforeAll {
    $script:Root = Split-Path -Parent $PSScriptRoot
    . (Join-Path $script:Root 'alpaca_client.ps1')
    . (Join-Path $script:Root 'alpaca_indicators.ps1')
    . (Join-Path $script:Root 'alpaca_swing_signals.ps1')
    . (Join-Path $script:Root 'alpaca_screener.ps1')
    . (Join-Path $script:Root 'alpaca_regime.ps1')
    . (Join-Path $script:Root 'alpaca_learning.ps1')

    $script:Cfg = Get-Content (Join-Path $script:Root 'alpaca_config.json') -Raw | ConvertFrom-Json

    function script:Use-LearnDrive {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $dir 'data') | Out-Null
        Set-LearningPaths -Root $dir `
            -OverlayPath (Join-Path $dir 'data/agsw_learned_params.json') `
            -LedgerPath (Join-Path $dir 'data/learning_ledger.jsonl') `
            -StatePath (Join-Path $dir 'data/learning_state.json') `
            -AlertsPath (Join-Path $dir 'data/alerts.jsonl') `
            -JournalPath (Join-Path $dir 'alpaca_journal.json') `
            -BotStatePath (Join-Path $dir 'alpaca_state.json') `
            -SetupsShadowPath (Join-Path $dir 'data/setups_first_shadow.jsonl') `
            -ScreenerLogPath (Join-Path $dir 'data/screener_scores.jsonl')
        '{"updated_at":null,"params":{}}' | Set-Content (Join-Path $dir 'data/agsw_learned_params.json')
        '{"processed_ids":[],"active_change":null,"last_eval_at":null,"rules_version":2}' | Set-Content (Join-Path $dir 'data/learning_state.json')
        $script:LearningBarsBySymbol = @{}
        $script:LearningBootstrap = 400
        return $dir
    }

    function script:Sample([int]$i, [double]$r, [string]$regime = 'BULL', [int]$conf = 90, [string]$side = 'buy') {
        [pscustomobject]@{
            Id = "t$i"; Symbol = "S$i"; R = $r; Regime = $regime; Confidence = $conf
            Strategy = 'BRKOUT'; OpenedAt = '2026-11-01T15:00:00Z'; ClosedAt = '2026-11-03T15:00:00Z'
            Source = 'journal'; Side = $side; Entry = 100; Stop = 96; Exit = 100; RiskUsd = 100
        }
    }

    function script:Pairs([double[]]$a, [double[]]$b) {
        $out = @()
        for ($i = 0; $i -lt $a.Count; $i++) { $out += [pscustomobject]@{ A = $a[$i]; B = $b[$i]; Side = 'buy' } }
        return $out
    }
}

Describe 'Kill switch fails closed' {
    It 'ships learning_mode shadow' {
        $script:Cfg.learning_mode | Should -Be 'shadow'
        Get-LearningMode $script:Cfg | Should -Be 'shadow'
    }
    It 'honors only exact live and shadow; every other value is off' {
        Get-LearningMode ([pscustomobject]@{ learning_mode = 'live' }) | Should -Be 'live'
        Get-LearningMode ([pscustomobject]@{ learning_mode = 'shadow' }) | Should -Be 'shadow'
        Get-LearningMode ([pscustomobject]@{ learning_mode = 'off' }) | Should -Be 'off'
        (Get-LearningModeDecision ([pscustomobject]@{ learning_mode = 'off' })).Invalid | Should -BeFalse
        foreach ($bad in @($null, '', ' ', 'disabled', 'false', 'FALSE', 'Live', 'LIVE', 'Shadow', 'typo', 'enabled')) {
            $cfg = [pscustomobject]@{ learning_mode = $bad }
            if ($null -eq $bad) { $cfg = [pscustomobject]@{} }
            Get-LearningMode $cfg | Should -Be 'off'
            (Get-LearningModeDecision $cfg).Invalid | Should -BeTrue
        }
        Get-LearningMode ([pscustomobject]@{}) | Should -Be 'off'
    }
    It 'writes LEARNING_MODE_INVALID when the mode is not exact' {
        $dir = Use-LearnDrive
        $cfg = $script:Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $cfg.learning_mode = 'disabled'
        $null = Invoke-LearningCycle $cfg $null @((Sample 1 0.2))
        $alerts = @(Get-Content (Join-Path $dir 'data/alerts.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
        @($alerts | Where-Object { $_.type -eq 'LEARNING_MODE_INVALID' }).Count | Should -Be 1
        $ledger = @(Get-Content (Join-Path $dir 'data/learning_ledger.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
        @($ledger | Where-Object { $_.event -eq 'mode_invalid' }).Count | Should -Be 1
    }
    It 'missing or false paper_trading blocks applying' {
        Test-LearningPaperOn ([pscustomobject]@{ paper_trading = $true }) | Should -BeTrue
        Test-LearningPaperOn ([pscustomobject]@{ paper_trading = $false }) | Should -BeFalse
        Test-LearningPaperOn ([pscustomobject]@{}) | Should -BeFalse
        $null = Use-LearnDrive
        '{"updated_at":"2027-01-01T00:00:00Z","params":{"aggr.conf_floor_bull":72}}' | Set-Content $script:LearningOverlayPath
        $cfg = $script:Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $cfg.learning_mode = 'live'
        $cfg.paper_trading = $false
        [int](Apply-LearningOverlay $cfg).aggr.conf_floor_bull | Should -Be 70
        $cfg2 = $script:Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $cfg2.learning_mode = 'live'
        $cfg2.PSObject.Properties.Remove('paper_trading')
        [int](Apply-LearningOverlay $cfg2).aggr.conf_floor_bull | Should -Be 70
    }
    It 'off skips evaluation and writes no candidate ledger' {
        $dir = Use-LearnDrive
        $cfg = $script:Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $cfg.learning_mode = 'off'
        $null = Invoke-LearningCycle $cfg $null @((Sample 1 0.4))
        Test-Path (Join-Path $dir 'data/learning_ledger.jsonl') | Should -BeFalse
    }
}

Describe 'Hard limits and frozen sizing' {
    It 'does not tune sizing, VIX size, regime size, or entry_min_stop_atr' {
        $names = @(Get-LearningTunableCatalog | ForEach-Object { $_.Name })
        foreach ($k in @(
            'aggr.max_risk_pct', 'aggr.call_premium_pct',
            'aggr.regime_size_bull', 'aggr.regime_size_neutral', 'aggr.regime_size_bear', 'aggr.regime_size_ranging',
            'aggr.vix_size_elevated', 'aggr.vix_size_high', 'aggr.vix_size_panic',
            'entry_min_stop_atr'
        )) {
            $names | Should -Not -Contain $k
            Test-LearningFrozenKey $k | Should -BeTrue
        }
    }
    It 'no tunable can breach the configured hard rules' {
        foreach ($t in @(Get-LearningTunableCatalog)) {
            (Test-LearningChangeAllowed $script:Cfg $t.Name $t.Base $t.Max $false).Ok | Should -BeTrue
            (Test-LearningChangeAllowed $script:Cfg $t.Name $t.Base ($t.Max + $t.Step) $false).Ok | Should -BeFalse
        }
        foreach ($k in @(
            'aggr.max_portfolio_heat_pct', 'aggr.net_exposure_cap_pct', 'aggr.dd_floor_equity',
            'aggr.max_daily_drawdown_pct', 'aggr.vix_panic_threshold',
            'aggr.max_stock_positions', 'aggr.max_call_positions',
            'aggr.short_entry_mode', 'aggr.movers_mode', 'pool_liquidity_mode', 'aggr.setups_first_mode',
            'earnings_blackout_days', 'earnings_session_blackout', 'learning_mode'
        )) {
            (Test-LearningChangeAllowed $script:Cfg $k 0 1 $false).Ok | Should -BeFalse
        }
        $script:Cfg.aggr.max_risk_pct_cap | Should -Be 2.0
        ([double]$script:Cfg.aggr.max_portfolio_heat_pct -eq 15.0) | Should -BeTrue
        $script:Cfg.aggr.net_exposure_cap_pct | Should -Be 40
        ([double]$script:Cfg.aggr.max_daily_drawdown_pct -eq -3.0) | Should -BeTrue
        $script:Cfg.aggr.vix_panic_threshold | Should -Be 30
        $script:Cfg.aggr.max_stock_positions | Should -Be 10
        $script:Cfg.aggr.max_call_positions | Should -Be 1
        ([double]$script:Cfg.aggr.regime_size_neutral -eq 0.5) | Should -BeTrue
    }
    It 'refuses a hand-edited overlay that touches a frozen key or a shadow flag' {
        $null = Use-LearnDrive
        '{"updated_at":"2027-01-01T00:00:00Z","params":{"aggr.max_risk_pct":1.85,"aggr.short_entry_mode":"live","aggr.regime_size_neutral":0.7}}' | Set-Content $script:LearningOverlayPath
        $cfg = $script:Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $cfg.learning_mode = 'live'
        $out = Apply-LearningOverlay $cfg
        [double]$out.aggr.max_risk_pct | Should -Be 1.75
        $out.aggr.short_entry_mode | Should -Be 'shadow'
        [double]$out.aggr.regime_size_neutral | Should -Be 0.5
    }
    It 'compares a size change by new size versus old size, not by mean R > 0' {
        $cmp = Compare-LearningSizedR @(-0.4, -0.2, 0.1) 1.75 1.85
        $cmp.Diff | Should -BeLessThan 0
        $cmp.MeanNew | Should -Not -Be $cmp.MeanOld
    }
    It 'does not loosen confidence or extension limits' {
        (Test-LearningChangeAllowed $script:Cfg 'aggr.conf_floor_bull' 70 68 $true).Ok | Should -BeFalse
        (Test-LearningChangeAllowed $script:Cfg 'aggr.conf_floor_neutral' 80 78 $true).Ok | Should -BeFalse
        (Test-LearningChangeAllowed $script:Cfg 'aggr.max_extension_atr' 3.0 3.25 $true).Ok | Should -BeFalse
        (Test-LearningChangeAllowed $script:Cfg 'aggr.conf_floor_bull' 70 72 $true).Ok | Should -BeTrue
        (Test-LearningChangeAllowed $script:Cfg 'aggr.max_extension_atr' 3.0 2.75 $true).Ok | Should -BeTrue
    }
}

Describe 'Step limits' {
    It 'allows one documented step and rejects a larger jump' {
        (Test-LearningChangeAllowed $script:Cfg 'aggr.dummy_tp_r' 3.5 3.75 $true).Ok | Should -BeTrue
        (Test-LearningChangeAllowed $script:Cfg 'aggr.dummy_tp_r' 3.5 4.0 $true).Reason | Should -Be 'step_limit'
        (Test-LearningChangeAllowed $script:Cfg 'score.S021_extreme' 3.0 3.2 $true).Ok | Should -BeTrue
        (Test-LearningChangeAllowed $script:Cfg 'aggr.swing_stop_atr_mult' 2.0 2.1 $true).Ok | Should -BeTrue
    }
}

Describe 'Evidence bar' {
    It 'rejects fewer than 30 affected trades' {
        $a = @(1..29 | ForEach-Object { 0.5 })
        $b = @(1..29 | ForEach-Object { 0.0 })
        $r = Test-LearningEvidenceBar (Pairs $a $b) (Pairs $a $b) 30 200 31
        $r.Pass | Should -BeFalse
        $r.Reason | Should -Be 'insufficient_sample'
    }
    It 'rejects when the 99.75 percent interval is not entirely above zero' {
        $a = @(1..40 | ForEach-Object { if ($_ % 2 -eq 0) { 0.4 } else { -0.3 } })
        $b = @(1..40 | ForEach-Object { 0.0 })
        $r = Test-LearningEvidenceBar (Pairs $a $b) (Pairs $a @(1..40 | ForEach-Object { -1.0 })) 30 400 31
        $r.Pass | Should -BeFalse
        $r.Reason | Should -Be 'ci_not_above_zero'
    }
    It 'rejects when the candidate does not beat random' {
        $a = @(1..40 | ForEach-Object { 0.40 })
        $b = @(1..40 | ForEach-Object { 0.00 })
        $rand = @(1..40 | ForEach-Object { 0.80 })
        (Test-LearningEvidenceBar (Pairs $a $b) (Pairs $a $rand) 30 400 31).Reason | Should -Be 'does_not_beat_random'
    }
    It 'passes when each side clears 30 affected trades, the 99.75 percent interval, and random' {
        $a = @(1..40 | ForEach-Object { 0.50 })
        $b = @(1..40 | ForEach-Object { 0.10 })
        $rand = @(1..40 | ForEach-Object { 0.00 })
        $r = Test-LearningEvidenceBar (Pairs $a $b) (Pairs $a $rand) 30 400 31
        $r.Pass | Should -BeTrue
        $r.CiLo | Should -BeGreaterThan 0
    }
    It 'does not pool long and short to reach 30' {
        $imp = @()
        $rnd = @()
        for ($i = 1; $i -le 20; $i++) {
            $imp += [pscustomobject]@{ A = 0.5; B = 0.0; Side = 'buy' }
            $rnd += [pscustomobject]@{ A = 0.5; B = 0.0; Side = 'buy' }
            $imp += [pscustomobject]@{ A = 0.5; B = 0.0; Side = 'sell' }
            $rnd += [pscustomobject]@{ A = 0.5; B = 0.0; Side = 'sell' }
        }
        $r = Test-LearningEvidenceBySide $imp $rnd 30 200 31
        $r.Pass | Should -BeFalse
        $r.Reason | Should -Be 'insufficient_sample'
    }
    It 'counts only trades the confidence tighten actually drops' {
        $samples = @()
        for ($i = 1; $i -le 8; $i++) { $samples += Sample $i -0.5 'BULL' 71 }
        for ($i = 9; $i -le 40; $i++) { $samples += Sample $i 0.4 'BULL' 90 }
        $pairs = Get-LearningCandidatePairs $script:Cfg $samples 'aggr.conf_floor_bull' 70 72
        @($pairs.Improve).Count | Should -Be 8
    }
}

Describe 'Clean sample' {
    It 'excludes pre-go-live trades and the five Dec 7 outage exits' {
        Test-LearningExcludedTrade 'AEHL' '2026-10-14T14:10:30Z' | Should -BeTrue
        Test-LearningExcludedTrade 'PLTR' '2026-10-27T14:30:36Z' | Should -BeFalse
        foreach ($row in @(
            @{ S = 'RKT'; O = '2026-12-02T15:01:51Z' },
            @{ S = 'MSFT'; O = '2026-12-03T15:13:44Z' },
            @{ S = 'OXY'; O = '2026-11-17T15:10:30Z' },
            @{ S = 'ABBV'; O = '2026-12-02T15:14:50Z' },
            @{ S = 'GOOGL'; O = '2026-11-16T14:50:29Z' }
        )) {
            Test-LearningExcludedTrade $row.S $row.O | Should -BeTrue
        }
        Test-LearningExcludedTrade 'MS' '2026-12-04T15:09:23Z' | Should -BeFalse
    }
}

Describe 'Shadow apply, live apply, rollback' {
    It 'shadow ledgers a would-apply and does not write the overlay' {
        $dir = Use-LearnDrive
        $cfg = $script:Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $cfg.learning_mode = 'shadow'
        $samples = @()
        for ($i = 1; $i -le 36; $i++) { $samples += Sample $i -1.0 'BULL' 71 }
        for ($i = 37; $i -le 48; $i++) { $samples += Sample $i 0.5 'BULL' 90 }
        $null = Invoke-LearningCycle $cfg $null $samples
        $ledger = @(Get-Content (Join-Path $dir 'data/learning_ledger.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
        @($ledger | Where-Object { $_.event -eq 'shadow_would_apply' -and $_.param -eq 'aggr.conf_floor_bull' }).Count | Should -BeGreaterThan 0
        $overlay = Get-Content (Join-Path $dir 'data/agsw_learned_params.json') -Raw | ConvertFrom-Json
        @($overlay.params.PSObject.Properties.Name) | Should -BeNullOrEmpty
    }
    It 'live on paper applies a passing tighten and writes the alert' {
        $dir = Use-LearnDrive
        $cfg = $script:Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $cfg.learning_mode = 'live'
        $cfg.paper_trading = $true
        $samples = @()
        for ($i = 1; $i -le 36; $i++) { $samples += Sample $i -1.0 'BULL' 71 }
        for ($i = 37; $i -le 48; $i++) { $samples += Sample $i 0.5 'BULL' 90 }
        $null = Invoke-LearningCycle $cfg $null $samples
        $overlay = Get-Content (Join-Path $dir 'data/agsw_learned_params.json') -Raw | ConvertFrom-Json
        [int]$overlay.params.'aggr.conf_floor_bull' | Should -Be 72
        $alerts = @(Get-Content (Join-Path $dir 'data/alerts.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
        @($alerts | Where-Object { $_.type -eq 'LEARNING_CHANGE_APPLIED' }).Count | Should -Be 1
        $disk = Get-Content (Join-Path $script:Root 'alpaca_config.json') -Raw | ConvertFrom-Json
        [int]$disk.aggr.conf_floor_bull | Should -Be 70
    }
    It 'replays old and new on the same 30 affected trades and locks the parameter' {
        $dir = Use-LearnDrive
        $cfg = $script:Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $cfg.learning_mode = 'live'
        $cfg.paper_trading = $true
        $samples = @()
        for ($i = 1; $i -le 36; $i++) { $samples += Sample $i -1.0 'BULL' 71 }
        for ($i = 37; $i -le 48; $i++) { $samples += Sample $i 0.5 'BULL' 90 }
        $null = Invoke-LearningCycle $cfg $null $samples
        $later = @($samples)
        # After the tighten, newly dropped trades are winners, so the new floor is worse.
        for ($i = 49; $i -le 84; $i++) { $later += Sample $i 1.2 'BULL' 71 }
        $null = Invoke-LearningCycle $cfg $null $later
        $ledger = @(Get-Content (Join-Path $dir 'data/learning_ledger.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
        $rb = @($ledger | Where-Object { $_.event -eq 'rolled_back' })
        $rb.Count | Should -Be 1
        $rb[0].param | Should -Be 'aggr.conf_floor_bull'
        $alerts = @(Get-Content (Join-Path $dir 'data/alerts.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
        @($alerts | Where-Object { $_.type -eq 'LEARNING_CHANGE_ROLLED_BACK' }).Count | Should -Be 1
        $overlay = Get-Content (Join-Path $dir 'data/agsw_learned_params.json') -Raw | ConvertFrom-Json
        @($overlay.params.PSObject.Properties.Name) | Should -Not -Contain 'aggr.conf_floor_bull'
        @($ledger | Where-Object { $_.event -eq 'applied' -and $_.param -eq 'aggr.conf_floor_bull' }).Count | Should -Be 1
    }
}

Describe 'No-edge Monte Carlo' {
    It 'false-change rate is at most 5 percent over 120 no-edge closes' {
        $rng = [System.Random]::new(7)
        $trials = 80
        $falseChanges = 0
        for ($t = 0; $t -lt $trials; $t++) {
            $changed = $false
            $a = @(); $b = @(); $rand = @()
            for ($n = 1; $n -le 120; $n++) {
                $cand = if ($rng.NextDouble() -lt 0.5) { 1.0 } else { -1.0 }
                $base = if ($rng.NextDouble() -lt 0.5) { 1.0 } else { -1.0 }
                $other = if ($rng.NextDouble() -lt 0.5) { 1.0 } else { -1.0 }
                $a += $cand; $b += $base; $rand += $other
                if (($n % 30) -eq 0) {
                    $ev = Test-LearningEvidenceBar (Pairs $a $b) (Pairs $a $rand) 30 300 31
                    if ($ev.Pass) { $changed = $true }
                }
            }
            if ($changed) { $falseChanges++ }
        }
        $rate = $falseChanges / $trials
        $rate | Should -BeLessOrEqual 0.05
        Write-Host ("Monte Carlo false-change rate: {0:P1} ({1}/{2})" -f $rate, $falseChanges, $trials)
    }
}

Describe 'PR #29 state migration' {
    It 'runs the bot entry point on the old state file, including the market-closed path, without the hashtable cast error' {
        $dir = Use-LearnDrive
        $legacy = @'
{
  "processed_ids": [
    "journal|PLTR|10/27/2026 14:30:36|10/30/2026 17:50:20",
    "dry_shadow|AEHL|10/14/2026 14:10:30|STOP"
  ],
  "active_change": null,
  "last_eval_at": "2027-01-01T16:47:53.383011Z"
}
'@
        $legacy | Set-Content (Join-Path $dir 'data/learning_state.json')
        Copy-Item (Join-Path $script:Root 'alpaca_journal.json') (Join-Path $dir 'alpaca_journal.json')
        Copy-Item (Join-Path $script:Root 'alpaca_state.json') (Join-Path $dir 'alpaca_state.json')
        $journalBefore = Get-Content (Join-Path $dir 'alpaca_journal.json') -Raw
        $cfg = $script:Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $cfg.learning_mode = 'shadow'
        $cfg.paper_trading = $true
        $script:LearningBarsBySymbol = @{}

        { Invoke-LearningCycle $cfg $null } | Should -Not -Throw

        (Get-Content (Join-Path $dir 'alpaca_journal.json') -Raw) | Should -Be $journalBefore
        $migrated = Get-Content (Join-Path $dir 'data/learning_state.json') -Raw | ConvertFrom-Json
        [int]$migrated.rules_version | Should -Be 2
        @($migrated.processed_ids | Where-Object { $_ -like 'journal|PLTR|*' }).Count | Should -BeGreaterThan 0
        @($migrated.processed_ids | Where-Object { $_ -like 'dry_shadow|AEHL|*' }).Count | Should -BeGreaterThan 0
        $migrated.last_eval_at | Should -Not -BeNullOrEmpty
        $overlay = Get-Content (Join-Path $dir 'data/agsw_learned_params.json') -Raw | ConvertFrom-Json
        @($overlay.params.PSObject.Properties.Name) | Should -BeNullOrEmpty

        { Invoke-LearningCycle $cfg $null } | Should -Not -Throw

        $bot = Get-Content (Join-Path $script:Root 'alpaca_bot.ps1') -Raw
        $learnAt = $bot.IndexOf('Invoke-LearningCycle $cfg $state')
        $closedAt = $bot.IndexOf('Market closed -- waiting.')
        $learnAt | Should -BeGreaterThan 0
        $closedAt | Should -BeGreaterThan $learnAt
    }
}

Describe 'Timezone-stable trade ids' {
    It 'treats timezone-less UTC clocks as UTC in both PDT and PST' {
        $probe = @'
$ErrorActionPreference = "Stop"
. ./alpaca_learning.ps1
$pdt = ConvertTo-LearningIdStamp "10/27/2026 14:30:36"
$pst = ConvertTo-LearningIdStamp "12/07/2026 18:18:03"
$iso = ConvertTo-LearningIdStamp "2026-10-27T14:30:36.4006052Z"
if ($pdt -ne "2026-10-27T14:30:36Z") { throw "PDT stamp $pdt" }
if ($pst -ne "2026-12-07T18:18:03Z") { throw "PST stamp $pst" }
if ($iso -ne "2026-10-27T14:30:36Z") { throw "ISO stamp $iso" }
Write-Output "ok"
'@
        $probePath = Join-Path $TestDrive 'tz_probe.ps1'
        $probe | Set-Content $probePath
        foreach ($tz in @('UTC', 'America/Los_Angeles')) {
            $out = & pwsh -NoProfile -Command "`$env:TZ='$tz'; Set-Location '$($script:Root)'; & '$probePath'"
            $out | Should -Contain 'ok'
        }
    }

    It 'does not treat PR #29 or post-PR #31 processed trades as new, across two cycles' {
        $runner = @'
param($Root, $StateJson, $Work)
$ErrorActionPreference = "Stop"
. (Join-Path $Root "alpaca_client.ps1")
. (Join-Path $Root "alpaca_learning.ps1")
New-Item -ItemType Directory -Force -Path (Join-Path $Work "data") | Out-Null
Copy-Item (Join-Path $Root "alpaca_journal.json") (Join-Path $Work "alpaca_journal.json")
Copy-Item (Join-Path $Root "alpaca_state.json") (Join-Path $Work "alpaca_state.json")
Set-Content (Join-Path $Work "data/learning_state.json") $StateJson
'{"updated_at":null,"params":{}}' | Set-Content (Join-Path $Work "data/agsw_learned_params.json")
Set-LearningPaths -Root $Work -OverlayPath (Join-Path $Work "data/agsw_learned_params.json") -LedgerPath (Join-Path $Work "data/learning_ledger.jsonl") -StatePath (Join-Path $Work "data/learning_state.json") -JournalPath (Join-Path $Work "alpaca_journal.json") -BotStatePath (Join-Path $Work "alpaca_state.json") -AlertsPath (Join-Path $Work "data/alerts.jsonl") -SetupsShadowPath (Join-Path $Work "data/setups_first_shadow.jsonl") -ScreenerLogPath (Join-Path $Work "data/screener_scores.jsonl")
$script:LearningBarsBySymbol = @{}
$cfg = Get-Content (Join-Path $Root "alpaca_config.json") -Raw | ConvertFrom-Json
$cfg.learning_mode = "shadow"
$journalBefore = Get-Content (Join-Path $Work "alpaca_journal.json") -Raw
$samples = @(Get-LearningSamples)
$before = Get-Content (Join-Path $Work "data/learning_state.json") -Raw | ConvertFrom-Json
$repaired = @(Repair-LearningProcessedIds $before.processed_ids)
foreach ($s in $samples) {
  if ($repaired -notcontains $s.Id) { throw "previously processed trade reported as new: $($s.Id)" }
}
$null = Invoke-LearningCycle $cfg $null
$null = Invoke-LearningCycle $cfg $null
if ((Get-Content (Join-Path $Work "alpaca_journal.json") -Raw) -ne $journalBefore) { throw "journal rewritten" }
$state = Get-Content (Join-Path $Work "data/learning_state.json") -Raw | ConvertFrom-Json
$pltr = @($state.processed_ids | Where-Object { $_ -like "journal|PLTR|*" })
if ($pltr.Count -ne 1) { throw "PLTR ids: $($pltr -join ',')" }
if ($pltr[0] -ne "journal|PLTR|2026-10-27T14:30:36Z|2026-10-30T17:50:20Z") { throw "PLTR id $($pltr[0])" }
$aehl = @($state.processed_ids | Where-Object { $_ -like "dry_shadow|AEHL|*" })
if ($aehl.Count -ne 1) { throw "AEHL ids: $($aehl -join ',')" }
if ($aehl[0] -ne "dry_shadow|AEHL|2026-10-14T14:10:30Z|STOP") { throw "AEHL id $($aehl[0])" }
Write-Output "repaired"
'@
        $runnerPath = Join-Path $TestDrive 'tz_cycle.ps1'
        $runner | Set-Content $runnerPath

        $legacy = Get-Content (Join-Path $script:Root 'data/learning_state.json') -Raw
        # The committed file may already be the post-PR #31 duplicate. Build both fixtures explicitly.
        $pr29 = @'
{
  "processed_ids": [
    "journal|PLTR|10/27/2026 14:30:36|10/30/2026 17:50:20",
    "journal|AAPL|10/29/2026 14:01:16|10/30/2026 18:30:18",
    "journal|TSLA|10/27/2026 14:01:00|11/04/2026 14:40:21",
    "journal|AMZN|11/04/2026 15:01:23|11/05/2026 15:50:17",
    "journal|SOFI|10/28/2026 14:01:47|11/05/2026 16:20:22",
    "journal|PFE|10/29/2026 13:50:42|11/06/2026 14:40:19",
    "journal|AVGO|11/05/2026 15:20:27|11/10/2026 15:00:25",
    "journal|NKE|11/04/2026 14:50:31|11/11/2026 16:30:24",
    "journal|ISRG|11/02/2026 14:50:29|11/19/2026 17:10:20",
    "journal|SPCX|11/10/2026 14:50:20|11/25/2026 14:36:14",
    "journal|NVDA|11/05/2026 15:01:28|11/25/2026 14:35:15",
    "journal|CVX|11/18/2026 19:20:24|11/30/2026 15:28:49",
    "journal|NET|11/20/2026 14:50:32|11/30/2026 15:28:49",
    "journal|IBIT|11/13/2026 15:01:29|12/03/2026 14:54:10",
    "journal|AMZN|12/01/2026 17:53:41|12/04/2026 15:09:19",
    "journal|RKT|12/02/2026 15:01:51|12/07/2026 18:18:03",
    "journal|MSFT|12/03/2026 15:13:44|12/08/2026 14:34:05",
    "journal|MS|12/04/2026 15:09:23|12/09/2026 14:45:26",
    "journal|OXY|11/17/2026 15:10:30|12/11/2026 14:37:50",
    "journal|ABBV|12/02/2026 15:14:50|12/15/2026 14:47:13",
    "journal|GOOGL|11/16/2026 14:50:29|12/21/2026 14:37:06",
    "dry_shadow|AEHL|10/14/2026 14:10:30|STOP"
  ],
  "active_change": null,
  "last_eval_at": "2027-01-01T16:47:53.383011Z"
}
'@
        $dup = Get-Content (Join-Path $script:Root 'data/learning_state.json') -Raw
        if ($dup -notmatch '2026-10-27T21:30:36Z') {
            $dup = $pr29
        }

        foreach ($fixture in @($pr29, $dup)) {
            $work = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $statePath = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.json')
            $fixture | Set-Content $statePath
            $out = & pwsh -NoProfile -Command "`$env:TZ='America/Los_Angeles'; & '$runnerPath' -Root '$($script:Root)' -StateJson (Get-Content -Raw '$statePath') -Work '$work' 2>&1"
            ($out | Out-String) | Should -Match 'repaired'
            $ledger = Join-Path $work 'data/learning_ledger.jsonl'
            if (Test-Path $ledger) {
                $newLines = @(Get-Content $ledger)
                # A repaired history must not announce the old closes as a fresh batch of 16.
                ($newLines -join "`n") | Should -Not -Match '16 new close'
            }
        }
    }
}
