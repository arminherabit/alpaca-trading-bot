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
        '{"processed_ids":[],"active_change":null,"last_eval_at":null}' | Set-Content (Join-Path $dir 'data/learning_state.json')
        $script:LearningBarsBySymbol = @{}
        return $dir
    }

    function script:Sample([int]$i, [double]$r, [string]$regime = 'BULL', [int]$conf = 90) {
        [pscustomobject]@{
            Id = "t$i"; Symbol = "S$i"; R = $r; Regime = $regime; Confidence = $conf
            Strategy = 'BRKOUT'; OpenedAt = '2026-11-01T15:00:00Z'; ClosedAt = '2026-11-03T15:00:00Z'
            Source = 'journal'; Side = 'buy'; Entry = 100; Stop = 96; Exit = 100 + $r * 4; RiskUsd = 100
        }
    }

    function script:Pairs([double[]]$a, [double[]]$b) {
        $out = @()
        for ($i = 0; $i -lt $a.Count; $i++) { $out += [pscustomobject]@{ A = $a[$i]; B = $b[$i] } }
        return $out
    }
}

Describe 'Kill switch and shipped default' {
    It 'defaults learning_mode to live and accepts off and shadow' {
        $script:Cfg.learning_mode | Should -Be 'live'
        Get-LearningMode $script:Cfg | Should -Be 'live'
        Get-LearningMode ([pscustomobject]@{}) | Should -Be 'live'
        Get-LearningMode ([pscustomobject]@{ learning_mode = 'shadow' }) | Should -Be 'shadow'
        Get-LearningMode ([pscustomobject]@{ learning_mode = 'off' }) | Should -Be 'off'
        Get-LearningMode ([pscustomobject]@{ learning_mode = 'bogus' }) | Should -Be 'live'
    }
    It 'off skips evaluation and writes no ledger' {
        $dir = Use-LearnDrive
        $cfg = $script:Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $cfg.learning_mode = 'off'
        $samples = 1..30 | ForEach-Object { Sample $_ 0.4 }
        $null = Invoke-LearningCycle $cfg $null $samples
        Test-Path (Join-Path $dir 'data/learning_ledger.jsonl') | Should -BeFalse
        ((Read-LearningOverlay).params.PSObject.Properties.Name) | Should -BeNullOrEmpty
    }
}

Describe 'Hard limits' {
    It 'refuses max_risk_pct above the 2.0 cap' {
        $chk = Test-LearningChangeAllowed $script:Cfg 'aggr.max_risk_pct' 1.95 2.05 $true
        $chk.Ok | Should -BeFalse
        $chk.Reason | Should -Be 'outside_bounds'
        $chk2 = Test-LearningChangeAllowed $script:Cfg 'aggr.max_risk_pct' 1.90 2.00 $true
        $chk2.Ok | Should -BeTrue
    }
    It 'refuses frozen risk, slot, earnings, and mode keys' {
        foreach ($k in @(
            'aggr.max_portfolio_heat_pct', 'aggr.net_exposure_cap_pct', 'aggr.dd_floor_equity',
            'aggr.max_daily_drawdown_pct', 'aggr.vix_panic_threshold',
            'aggr.max_stock_positions', 'aggr.max_call_positions',
            'aggr.short_entry_mode', 'aggr.leveraged_block_extra_mode', 'aggr.movers_mode',
            'pool_liquidity_mode', 'aggr.setups_first_mode', 'earnings_pre_exit_mode',
            'earnings_blackout_days', 'earnings_session_blackout', 'learning_mode'
        )) {
            Test-LearningFrozenKey $k | Should -BeTrue
            (Test-LearningChangeAllowed $script:Cfg $k 0 1 $false).Ok | Should -BeFalse
        }
        $script:Cfg.aggr.max_portfolio_heat_pct | Should -Be 15.0
        $script:Cfg.aggr.net_exposure_cap_pct | Should -Be 40
        ([double]$script:Cfg.aggr.max_daily_drawdown_pct -eq -3.0) | Should -BeTrue
        $script:Cfg.aggr.vix_panic_threshold | Should -Be 30
        $script:Cfg.aggr.max_stock_positions | Should -Be 10
        $script:Cfg.aggr.max_call_positions | Should -Be 1
        $script:Cfg.aggr.short_entry_mode | Should -Be 'shadow'
        $script:Cfg.earnings_session_blackout | Should -BeTrue
    }
    It 'does not apply a hand-edited overlay that flips a shadow flag or breaches the risk cap' {
        $null = Use-LearnDrive
        $cfg = $script:Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $cfg.learning_mode = 'live'
        @{ updated_at = '2027-01-01T00:00:00Z'; params = @{
            'aggr.max_risk_pct' = 2.5
            'aggr.short_entry_mode' = 'live'
            'aggr.max_portfolio_heat_pct' = 25
            'aggr.max_risk_pct_ok' = 1.85
        } } | ConvertTo-Json -Depth 5 | Set-Content $script:LearningOverlayPath
        # rewrite with valid json keys only
        '{"updated_at":"2027-01-01T00:00:00Z","params":{"aggr.max_risk_pct":2.5,"aggr.short_entry_mode":"live","aggr.max_portfolio_heat_pct":25}}' | Set-Content $script:LearningOverlayPath
        $out = Apply-LearningOverlay $cfg
        [double]$out.aggr.max_risk_pct | Should -Be 1.75
        $out.aggr.short_entry_mode | Should -Be 'shadow'
        [double]$out.aggr.max_portfolio_heat_pct | Should -Be 15.0
    }
    It 'shadow and off do not apply a stored overlay' {
        $null = Use-LearnDrive
        '{"updated_at":"2027-01-01T00:00:00Z","params":{"aggr.max_risk_pct":1.65}}' | Set-Content $script:LearningOverlayPath
        foreach ($mode in @('shadow', 'off')) {
            $cfg = $script:Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
            $cfg.learning_mode = $mode
            $out = Apply-LearningOverlay $cfg
            [double]$out.aggr.max_risk_pct | Should -Be 1.75
        }
    }
}

Describe 'Step limits' {
    It 'allows one documented step and rejects a larger jump' {
        (Test-LearningChangeAllowed $script:Cfg 'aggr.max_risk_pct' 1.75 1.85 $true).Ok | Should -BeTrue
        $bad = Test-LearningChangeAllowed $script:Cfg 'aggr.max_risk_pct' 1.75 1.95 $true
        $bad.Ok | Should -BeFalse
        $bad.Reason | Should -Be 'step_limit'
        (Test-LearningChangeAllowed $script:Cfg 'aggr.dummy_tp_r' 3.5 3.75 $true).Ok | Should -BeTrue
        (Test-LearningChangeAllowed $script:Cfg 'aggr.dummy_tp_r' 3.5 4.0 $true).Reason | Should -Be 'step_limit'
        (Test-LearningChangeAllowed $script:Cfg 'aggr.conf_floor_bull' 70 72 $true).Ok | Should -BeTrue
        (Test-LearningChangeAllowed $script:Cfg 'score.S021_extreme' 3.0 3.2 $true).Ok | Should -BeTrue
        (Test-LearningChangeAllowed $script:Cfg 'aggr.regime_size_neutral' 0.50 0.55 $true).Ok | Should -BeTrue
    }
}

Describe 'Evidence bar' {
    It 'rejects fewer than 30 qualifying trades' {
        $a = @(1..29 | ForEach-Object { 0.5 })
        $b = @(1..29 | ForEach-Object { 0.0 })
        $r = Test-LearningEvidenceBar (Pairs $a $b) (Pairs $a $b) 30 200 31
        $r.Pass | Should -BeFalse
        $r.Reason | Should -Be 'insufficient_sample'
    }
    It 'rejects when the bootstrap CI of improvement is not entirely above zero' {
        $a = @(1..40 | ForEach-Object { if ($_ % 2 -eq 0) { 0.4 } else { -0.3 } })
        $b = @(1..40 | ForEach-Object { 0.0 })
        $r = Test-LearningEvidenceBar (Pairs $a $b) (Pairs $a @(1..40 | ForEach-Object { -1.0 })) 30 400 31
        $r.Pass | Should -BeFalse
        $r.Reason | Should -Be 'ci_not_above_zero'
    }
    It 'rejects when the candidate does not beat the random baseline' {
        $a = @(1..40 | ForEach-Object { 0.40 })
        $b = @(1..40 | ForEach-Object { 0.00 })
        $rand = @(1..40 | ForEach-Object { 0.80 })
        $r = Test-LearningEvidenceBar (Pairs $a $b) (Pairs $a $rand) 30 400 31
        $r.Pass | Should -BeFalse
        $r.Reason | Should -Be 'does_not_beat_random'
    }
    It 'passes when n>=30, CI is above zero, and the candidate beats random' {
        $a = @(1..40 | ForEach-Object { 0.50 })
        $b = @(1..40 | ForEach-Object { 0.10 })
        $rand = @(1..40 | ForEach-Object { 0.00 })
        $r = Test-LearningEvidenceBar (Pairs $a $b) (Pairs $a $rand) 30 400 31
        $r.Pass | Should -BeTrue
        $r.CiLo | Should -BeGreaterThan 0
        $r.BeatRandom | Should -BeTrue
    }
}

Describe 'Live apply, shadow log, alerts, rollback' {
    It 'live applies a passing change, writes the overlay, ledger, and alert' {
        $dir = Use-LearnDrive
        $cfg = $script:Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $cfg.learning_mode = 'live'
        $cfg.paper_trading = $true
        # 36 BULL trades: confidence 71 losers and confidence 90 winners.
        # Raising conf_floor_bull from 70 to 72 drops the losers.
        $samples = @()
        for ($i = 1; $i -le 12; $i++) { $samples += Sample $i -0.8 'BULL' 71 }
        for ($i = 13; $i -le 48; $i++) { $samples += Sample $i 0.6 'BULL' 90 }
        $script:LearningBootstrap = 300
        $null = Invoke-LearningCycle $cfg $null $samples
        $ledger = @(Get-Content (Join-Path $dir 'data/learning_ledger.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
        @($ledger | Where-Object { $_.event -eq 'rejected' }).Count | Should -BeGreaterThan 0
        $applied = @($ledger | Where-Object { $_.event -eq 'applied' })
        $applied.Count | Should -BeGreaterThan 0
        $applied[0].param | Should -Be 'aggr.conf_floor_bull'
        [double]$applied[0].before | Should -Be 70
        [double]$applied[0].after | Should -Be 72
        $overlay = Get-Content (Join-Path $dir 'data/agsw_learned_params.json') -Raw | ConvertFrom-Json
        [double]$overlay.params.'aggr.conf_floor_bull' | Should -Be 72
        $alerts = @(Get-Content (Join-Path $dir 'data/alerts.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
        $hit = @($alerts | Where-Object { $_.type -eq 'LEARNING_CHANGE_APPLIED' })
        $hit.Count | Should -Be 1
        $hit[0].dedupe_key | Should -Match '^LEARNING_CHANGE_APPLIED:aggr.conf_floor_bull:'
        # Base config file is untouched.
        $disk = Get-Content (Join-Path $script:Root 'alpaca_config.json') -Raw | ConvertFrom-Json
        [int]$disk.aggr.conf_floor_bull | Should -Be 70
    }
    It 'shadow ledgers a would-apply and does not write the overlay or an apply alert' {
        $dir = Use-LearnDrive
        $cfg = $script:Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $cfg.learning_mode = 'shadow'
        $samples = @()
        for ($i = 1; $i -le 12; $i++) { $samples += Sample $i -0.8 'BULL' 71 }
        for ($i = 13; $i -le 48; $i++) { $samples += Sample $i 0.6 'BULL' 90 }
        $script:LearningBootstrap = 300
        $null = Invoke-LearningCycle $cfg $null $samples
        $ledger = @(Get-Content (Join-Path $dir 'data/learning_ledger.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
        @($ledger | Where-Object { $_.event -eq 'shadow_would_apply' }).Count | Should -BeGreaterThan 0
        @($ledger | Where-Object { $_.event -eq 'applied' }).Count | Should -Be 0
        $overlay = Get-Content (Join-Path $dir 'data/agsw_learned_params.json') -Raw | ConvertFrom-Json
        $overlay.params.PSObject.Properties.Name | Should -BeNullOrEmpty
        if (Test-Path (Join-Path $dir 'data/alerts.jsonl')) {
            @(Get-Content (Join-Path $dir 'data/alerts.jsonl') | Where-Object { $_ -match 'LEARNING_CHANGE_APPLIED' }).Count | Should -Be 0
        }
    }
    It 'rolls back after the next 10 trades underperform the pre-change baseline' {
        $dir = Use-LearnDrive
        $cfg = $script:Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $cfg.learning_mode = 'live'
        $cfg.paper_trading = $true
        $samples = @()
        for ($i = 1; $i -le 12; $i++) { $samples += Sample $i -0.8 'BULL' 71 }
        for ($i = 13; $i -le 48; $i++) { $samples += Sample $i 0.6 'BULL' 90 }
        $script:LearningBootstrap = 300
        $null = Invoke-LearningCycle $cfg $null $samples
        $overlay = Get-Content (Join-Path $dir 'data/agsw_learned_params.json') -Raw | ConvertFrom-Json
        [double]$overlay.params.'aggr.conf_floor_bull' | Should -Be 72

        $later = @($samples)
        for ($i = 49; $i -le 58; $i++) { $later += Sample $i -1.2 'BULL' 90 }
        $null = Invoke-LearningCycle $cfg $null $later
        $ledger = @(Get-Content (Join-Path $dir 'data/learning_ledger.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
        $rbRows = @($ledger | Where-Object { $_.event -eq 'rolled_back' })
        $rbRows.Count | Should -Be 1
        $rbRows[0].param | Should -Be 'aggr.conf_floor_bull'
        [double]$rbRows[0].after | Should -Be 70
        $alerts = @(Get-Content (Join-Path $dir 'data/alerts.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
        @($alerts | Where-Object { $_.type -eq 'LEARNING_CHANGE_ROLLED_BACK' }).Count | Should -Be 1
        $rb = @($alerts | Where-Object { $_.type -eq 'LEARNING_CHANGE_ROLLED_BACK' })[0]
        $rb.dedupe_key | Should -Match '^LEARNING_CHANGE_ROLLED_BACK:aggr.conf_floor_bull:'
    }
}

Describe 'Runtime overlay reaches sizing geometry' {
    It 'live overlay changes stop ATR and target R used by the signal engine' {
        $null = Use-LearnDrive
        '{"updated_at":"2027-01-01T00:00:00Z","params":{"aggr.swing_stop_atr_mult":2.1,"aggr.dummy_tp_r":3.75}}' | Set-Content $script:LearningOverlayPath
        $cfg = $script:Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $cfg.learning_mode = 'live'
        $null = Apply-LearningOverlay $cfg
        Get-SwingStopAtrMult | Should -Be 2.1
        Get-SwingTargetR | Should -Be 3.75
        Set-SwingLearningGeometry 2.0 3.5
    }
}
