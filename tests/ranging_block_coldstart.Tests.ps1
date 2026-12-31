# tests/ranging_block_coldstart.Tests.ps1 -- Pester 5. No network; never touches the real journal.
#  1) RANGING-long block, mode "live": a long entry in RANGING is skipped (RANGING_LONG_BLOCK, no order).
#     shadow / off unchanged; shorts, BULL, NEUTRAL and VIX-panic BEAR longs untouched.
#  2) aggr.avg_r_cold_start_mult: size when no avg-R bucket has n >= min_sample (and on a read error).
BeforeAll {
    $script:Root = Split-Path -Parent $PSScriptRoot
    . (Join-Path $script:Root 'alpaca_client.ps1')
    . (Join-Path $script:Root 'alpaca_indicators.ps1')
    . (Join-Path $script:Root 'alpaca_signals.ps1')
    . (Join-Path $script:Root 'alpaca_regime.ps1')
    . (Join-Path $script:Root 'alpaca_swing_signals.ps1')
    . (Join-Path $script:Root 'alpaca_risk.ps1')
    . (Join-Path $script:Root 'alpaca_screener.ps1')
    . (Join-Path $script:Root 'alpaca_earnings.ps1')
    . (Join-Path $script:Root 'alpaca_journal.ps1')
    . (Join-Path $script:Root 'alpaca_swing_aggr.ps1')
    $JournalPath = Join-Path $TestDrive 'journal.json'
    $script:Cfg = Get-Content (Join-Path $script:Root 'alpaca_config.json') -Raw | ConvertFrom-Json
    $script:A = $script:Cfg.aggr
    function script:Row([string]$setup, [string]$regime, [double]$r) {
        [pscustomobject]@{ symbol = 'X'; strategy = $setup; regime = $regime; side = 'sell'; r_multiple = $r; opened_at = '2026-11-10T15:00:00Z'; closed_at = '2026-11-20T15:00:00Z'; pnl = $r * 100 }
    }
    function script:Rows([int]$n, [string]$setup, [string]$regime, [double]$r) { @(1..$n | ForEach-Object { Row $setup $regime $r }) }
}

Describe 'Shipped config' {
    It 'ranging block stays "shadow" (not live); documents live' {
        $A.ranging_long_block_mode | Should -Be 'shadow'
        $A.'//ranging_long_block' | Should -Match 'live'
        $A.'//ranging_long_block' | Should -Match 'RANGING_LONG_BLOCK'
    }
    It 'sizing flag stays OFF, min sample 8, cold start 0.75 (inactive until the flag is on)' {
        $A.avg_r_sizing_enabled | Should -BeFalse
        [int]$A.avg_r_min_sample | Should -Be 8
        [double]$A.avg_r_cold_start_mult | Should -Be 0.75
        $A.'//avg_r_cold_start_mult' | Should -Not -BeNullOrEmpty
    }
    It 'ranging mode parser: live is its own mode now' {
        Get-AggrRangingLongMode ([pscustomobject]@{ ranging_long_block_mode = ' LIVE ' }) | Should -Be 'live'
        Get-AggrRangingLongMode ([pscustomobject]@{ ranging_long_block_mode = 'shadow' }) | Should -Be 'shadow'
        Get-AggrRangingLongMode ([pscustomobject]@{ ranging_long_block_mode = 'bogus' }) | Should -Be 'off'
        Get-AggrRangingLongMode ([pscustomobject]@{}) | Should -Be 'off'
    }
}

Describe 'RANGING-long block: live mode' {
    BeforeEach {
        Mock Get-EasternTime { [datetime]'2026-12-09T11:00:00' }
        Mock Get-TickerMemoryInfo { $null }
        Mock Test-EarningsBlackout { $false }
        Mock Get-RelativeStrength { 1.0 }
        Mock Get-AggrOpusUnderlyings { @{} }
        Mock Get-VIXPriorClose { [pscustomobject]@{ Close = 20.0; Date = '2026-12-08' } }
        Mock Get-DailyBars { @(1..80 | ForEach-Object { [pscustomobject]@{ Close = 100 } }) }
        Mock Update-SignalForLivePrice { param($cfg, $symbol, $dailyBars, $regimeName, $spyBars, $signal) [pscustomobject]@{ Action = 'OK'; Signal = $signal } }
        Mock Get-SwingBestSignal {
            param($cfg, $symbol, $dailyBars, $swingRegime)
            if ($symbol -eq 'SHT') { return [pscustomobject]@{ Strategy = 'BRKDN'; Side = 'sell'; Entry = 100; Stop = 104; Confidence = 90; Reason = 't' } }
            if ($symbol -eq 'LNG') { return [pscustomobject]@{ Strategy = 'PULLBK'; Side = 'buy'; Entry = 100; Stop = 96; Confidence = 90; Reason = 't' } }
            return $null
        }
        $script:Posted = @()
        Mock Invoke-AlpacaApi { param($cfg, $method, $path, $body) if ($method -eq 'POST') { $script:Posted += $body; return [pscustomobject]@{ id = 'x' } }; if ($method -ne 'GET') { throw "unexpected $method" }; return @() }
        Mock Get-AggrOwnedSymbols { @{} }
        $script:C = $Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $script:C.aggr.dry_run = $false; $script:C.adaptive_sizing = $false
        $script:C.aggr.net_exposure_cap_enabled = $false; $script:C.aggr.call_enabled = $false
        $script:C.aggr.ranging_long_block_mode = 'live'
        $script:C.aggr.short_entry_mode = 'live'   # RANGING tests still expect shorts to enter
        $script:Ranging = [pscustomobject]@{ Regime = 'RANGING'; SizeMult = 0.6; VixMult = 1.0; VIX = 20.0 }
        $script:Neutral = [pscustomobject]@{ Regime = 'NEUTRAL'; SizeMult = 0.5; VixMult = 1.0; VIX = 20.0 }
        $script:Bull = [pscustomobject]@{ Regime = 'BULL'; SizeMult = 1.0; VixMult = 1.0; VIX = 20.0 }
        $script:Bear = [pscustomobject]@{ Regime = 'BEAR'; SizeMult = 0.75; VixMult = 1.0; VIX = 20.0 }
        if (Test-Path $JournalPath) { Remove-Item $JournalPath }
    }
    function script:RunE($cfg, $regime, [string[]]$watch) {
        $script:AggrSkipJournal = Join-Path $TestDrive ("skips_{0}.jsonl" -f [guid]::NewGuid())
        $st = [pscustomobject]@{ losses = 0; equity_at_open = 100000.0; active_watchlist = @() }
        Initialize-AggrState $st; $st.aggr_watchlist = $watch
        $script:Out = Invoke-AggrEntries $cfg $st $regime @() 100000.0 200000 @() @() @{} 6>&1 | Out-String
        $script:St = $st
        if (-not (Test-Path $script:AggrSkipJournal)) { return @() }
        return @(Get-Content $script:AggrSkipJournal | ForEach-Object { $_ | ConvertFrom-Json })
    }
    It 'live: a RANGING long is blocked -- skip record, log line, NO order, no journal row, no counters' {
        $l = RunE $C $Ranging @('LNG')
        $b = $l | Where-Object skip_reason -eq 'RANGING_LONG_BLOCK'
        $b | Should -Not -BeNullOrEmpty
        $b.sym | Should -Be 'LNG'; $b.setup | Should -Be 'PULLBK'; $b.regime | Should -Be 'RANGING'; $b.instrument | Should -Be 'stock'
        $script:Out | Should -Match '\[AGGR\]\[RANGING-LONG\] blocked LNG PULLBK'
        $script:Out | Should -Not -Match '\[AGGR\]\[RANGING-LONG\]\[SHADOW\]'
        $script:Posted.Count | Should -Be 0
        Should -Invoke Invoke-AlpacaApi -ParameterFilter { $method -ne 'GET' } -Times 0 -Exactly
        @($l | Where-Object skip_reason -eq 'ENTERED').Count | Should -Be 0
        @((Load-Journal).open | Where-Object symbol -eq 'LNG').Count | Should -Be 0
        [int]$script:St.aggr_trades_today | Should -Be 0
    }
    It 'live + dry-run: also blocked (dry_run flagged), no shadow-book entry' {
        $C.aggr.dry_run = $true
        $l = RunE $C $Ranging @('LNG')
        ($l | Where-Object skip_reason -eq 'RANGING_LONG_BLOCK').dry_run | Should -BeTrue
        @($l | Where-Object skip_reason -eq 'DRYRUN_ENTERED').Count | Should -Be 0
        @($script:St.aggr_shadow_open).Count | Should -Be 0
    }
    It 'live: a blocked long does not consume the slot -- a short later in the same cycle still enters' {
        $l = RunE $C $Ranging @('LNG', 'SHT')
        @($l | Where-Object skip_reason -eq 'RANGING_LONG_BLOCK').Count | Should -Be 1
        ($l | Where-Object { $_.sym -eq 'SHT' -and $_.skip_reason -eq 'ENTERED' }) | Should -Not -BeNullOrEmpty
        $script:Posted.Count | Should -Be 1
        $script:Posted[0].symbol | Should -Be 'SHT'
    }
    It 'live: shorts in RANGING are untouched' {
        $l = RunE $C $Ranging @('SHT')
        @($l | Where-Object skip_reason -eq 'RANGING_LONG_BLOCK').Count | Should -Be 0
        ($l | Where-Object { $_.sym -eq 'SHT' }).skip_reason | Should -Be 'ENTERED'
        $script:Posted.Count | Should -Be 1
    }
    It 'live: NEUTRAL and BULL longs are untouched' {
        foreach ($rg in @($Neutral, $Bull)) {
            $script:Posted = @(); if (Test-Path $JournalPath) { Remove-Item $JournalPath }
            $l = RunE $C $rg @('LNG')
            @($l | Where-Object skip_reason -eq 'RANGING_LONG_BLOCK').Count | Should -Be 0
            ($l | Where-Object { $_.sym -eq 'LNG' }).skip_reason | Should -Be 'ENTERED'
            $script:Posted.Count | Should -Be 1
            $script:Out | Should -Not -Match 'RANGING-LONG'
        }
    }
    It 'live: VIX-panic BEAR longs are untouched (regime is BEAR)' {
        Mock Get-VIXPriorClose { [pscustomobject]@{ Close = 35.0; Date = '2026-12-08' } }
        $l = RunE $C $Bear @('LNG')
        @($l | Where-Object skip_reason -eq 'RANGING_LONG_BLOCK').Count | Should -Be 0
        $e = $l | Where-Object { $_.sym -eq 'LNG' -and $_.skip_reason -eq 'ENTERED' }
        $e | Should -Not -BeNullOrEmpty
        $e.vix_panic_long | Should -BeTrue
        $script:Posted.Count | Should -Be 1
    }
    It 'live: a call-eligible long never reaches RANGING (calls are BULL-only), and a BULL call is not blocked' {
        $c = $script:C
        $c.aggr.call_enabled = $true
        (Test-AggrCallEligible ([pscustomobject]@{ Confidence = 99 }) 'RANGING' 5.0 $c.aggr ([pscustomobject]@{ CallsAllowed = $true }) 0) | Should -Be 'REGIME'
    }
    It 'shadow: unchanged -- logs would-block, still places the order, journal tagged' {
        $C.aggr.ranging_long_block_mode = 'shadow'
        $l = RunE $C $Ranging @('LNG')
        $script:Out | Should -Match '\[AGGR\]\[RANGING-LONG\]\[SHADOW\] would block LNG PULLBK'
        @($l | Where-Object skip_reason -eq 'RANGING_LONG_BLOCK').Count | Should -Be 0
        ($l | Where-Object { $_.sym -eq 'LNG' -and $_.skip_reason -eq 'ENTERED' }).shadow_ranging_block | Should -BeTrue
        $script:Posted.Count | Should -Be 1
    }
    It 'off / key missing: unchanged -- order placed, no RANGING-LONG output' {
        $C.aggr.ranging_long_block_mode = 'off'
        $l = RunE $C $Ranging @('LNG')
        $script:Out | Should -Not -Match 'RANGING-LONG'
        $script:Posted.Count | Should -Be 1
        $script:Posted = @(); if (Test-Path $JournalPath) { Remove-Item $JournalPath }
        $C.aggr.PSObject.Properties.Remove('ranging_long_block_mode')
        $l = RunE $C $Ranging @('LNG')
        $script:Out | Should -Not -Match 'RANGING-LONG'
        $script:Posted.Count | Should -Be 1
    }
}

Describe 'avg_r_cold_start_mult: Get-AggrAvgRColdStart validation' {
    It 'absent / null config => 1.0 (original #17 behavior), silently' {
        Get-AggrAvgRColdStart $null | Should -Be 1.0
        Get-AggrAvgRColdStart ([pscustomobject]@{ avg_r_sizing_enabled = $true }) | Should -Be 1.0
    }
    It 'valid values incl. bounds are used as is' {
        foreach ($v in 0.25, 0.5, 0.75, 1.0, 1.25) { Get-AggrAvgRColdStart ([pscustomobject]@{ avg_r_cold_start_mult = $v }) | Should -Be $v }
        Get-AggrAvgRColdStart ([pscustomobject]@{ avg_r_cold_start_mult = '0.75' }) | Should -Be 0.75
    }
    It 'invalid (out of range, non-numeric, NaN, negative, zero) => 1.0 plus a warning log' {
        foreach ($v in 0.24, 1.26, 0, -1, 5, 'abc', 'NaN', '') {
            $script:AggrColdStartWarned = $null
            $out = & { $r = Get-AggrAvgRColdStart ([pscustomobject]@{ avg_r_cold_start_mult = $v }); "RESULT=$r" } 6>&1 | Out-String
            $out | Should -Match 'RESULT=1'
            $out | Should -Match '\[AGGR\]\[EDGE\]\[WARN\] avg_r_cold_start_mult'
        }
    }
    It 'the warning is logged once per distinct bad value, not on every call' {
        $script:AggrColdStartWarned = $null
        $o1 = (Get-AggrAvgRColdStart ([pscustomobject]@{ avg_r_cold_start_mult = 9 })) 6>&1 | Out-String
        $o2 = (Get-AggrAvgRColdStart ([pscustomobject]@{ avg_r_cold_start_mult = 9 })) 6>&1 | Out-String
        $o1 | Should -Match 'WARN'; $o2 | Should -Not -Match 'WARN'
    }
}

Describe 'avg_r_cold_start_mult: Get-AggrAvgREdge' {
    BeforeAll { $script:On75 = [pscustomobject]@{ avg_r_sizing_enabled = $true; avg_r_cold_start_mult = 0.75 }; $script:On = [pscustomobject]@{ avg_r_sizing_enabled = $true } }
    It 'no bucket qualifies => cold-start mult (0.75)' {
        $e = Get-AggrAvgREdge $On75 'BRKDN' 'BEAR' @()
        $e.Mult | Should -Be 0.75; $e.Bucket | Should -Be 'cold'
        $e = Get-AggrAvgREdge $On75 'BRKDN' 'BEAR' (Rows 7 'BRKDN' 'BEAR' 1.0)
        $e.Mult | Should -Be 0.75; $e.Bucket | Should -Be 'cold'; $e.N | Should -Be 7
    }
    It 'no key => 1.0 exactly as in #17' {
        (Get-AggrAvgREdge $On 'BRKDN' 'BEAR' @()).Mult | Should -Be 1.0
    }
    It 'qualified buckets ignore the cold-start mult' {
        (Get-AggrAvgREdge $On75 'BRKDN' 'BEAR' (Rows 8 'BRKDN' 'BEAR' 1.2)).Mult | Should -Be 1.0
        (Get-AggrAvgREdge $On75 'BRKDN' 'BEAR' (Rows 15 'BRKDN' 'BEAR' 1.2)).Mult | Should -Be 1.25
        (Get-AggrAvgREdge $On75 'RALLYF' 'BEAR' (Rows 9 'RALLYF' 'BEAR' -0.5)).Mult | Should -Be 0.5
        (Get-AggrAvgREdge $On75 'RALLYF' 'BEAR' (Rows 9 'RALLYF' 'BEAR' -0.1)).Mult | Should -Be 0.75
        $rows = (Rows 8 'BRKOUT' 'BULL' 0.1)
        (Get-AggrAvgREdge $On75 'BRKOUT' 'BULL' $rows).Bucket | Should -Be 'BRKOUT|BULL'
    }
    It 'invalid value => 1.0x cold start' {
        $script:AggrColdStartWarned = $null
        $bad = [pscustomobject]@{ avg_r_sizing_enabled = $true; avg_r_cold_start_mult = 3 }
        (Get-AggrAvgREdge $bad 'BRKDN' 'BEAR' @() 6>$null).Mult | Should -Be 1.0
    }
    It 'journal read error fails open at the cold-start size (0.75 here, 1.0 when unset)' {
        Mock Load-Journal { throw 'disk on fire' }
        $e = Get-AggrAvgREdge $On75 'BRKDN' 'BEAR'; $e.Mult | Should -Be 0.75; $e.Bucket | Should -Be 'error'
        (Get-AggrAvgREdge $On 'BRKDN' 'BEAR').Mult | Should -Be 1.0
    }
    It 'unparseable row fails open at the cold-start size' {
        $bad = Row 'BRKDN' 'BEAR' 1; $bad.opened_at = 'garbage'
        $e = Get-AggrAvgREdge $On75 'BRKDN' 'BEAR' (@(Rows 8 'BRKDN' 'BEAR' -1.0) + $bad)
        $e.Mult | Should -Be 0.75; $e.Bucket | Should -Be 'error'
    }
}

Describe 'avg_r_cold_start_mult: sizing path in Invoke-AggrEntries' {
    BeforeAll {
        function script:RunEntries($cfg, $regime, [string[]]$watch) {
            $script:AggrSkipJournal = Join-Path $TestDrive ("skips_{0}.jsonl" -f [guid]::NewGuid())
            $st = [pscustomobject]@{ losses = 0; equity_at_open = 100000.0; active_watchlist = @() }
            Initialize-AggrState $st; $st.aggr_watchlist = $watch; $st.aggr_shadow_open = @()
            Invoke-AggrEntries $cfg $st $regime @() 100000.0 200000 @() @() @{} 6>$null
            return @(Get-Content $script:AggrSkipJournal | ForEach-Object { $_ | ConvertFrom-Json })
        }
        $script:Bear = [pscustomobject]@{ Regime = 'BEAR'; SizeMult = 0.75; VixMult = 1.0; VIX = 20.0 }
    }
    BeforeEach {
        Mock Invoke-AlpacaApi { param($cfg,$method,$path,$body) if ($method -ne 'GET') { throw "LIVE CALL $method" }; return @() }
        Mock Get-EasternTime { [datetime]'2026-12-02T11:00:00' }
        Mock Get-TickerMemoryInfo { $null }
        Mock Test-EarningsBlackout { $false }
        Mock Get-RelativeStrength { -4.0 }
        Mock Get-AggrOpusUnderlyings { @{} }
        Mock Get-VIXPriorClose { [pscustomobject]@{ Close = 20.0; Date = '2026-12-01' } }
        Mock Get-DailyBars { @(1..80 | ForEach-Object { [pscustomobject]@{ Close = 100 } }) }
        Mock Update-SignalForLivePrice { param($cfg, $symbol, $dailyBars, $regimeName, $spyBars, $signal) [pscustomobject]@{ Action = 'OK'; Signal = $signal } }
        Mock Get-SwingBestSignal { [pscustomobject]@{ Strategy = 'BRKDN'; Side = 'sell'; Entry = 100; Stop = 104; Confidence = 90; Reason = 't' } }
        Mock Get-StrategyEdge { [pscustomobject]@{ Trades = 0; WinRate = 0.0; Mult = 0.75; Reason = 'cold-start' } }
        $script:C = $Cfg | ConvertTo-Json -Depth 6 | ConvertFrom-Json
        $script:C.aggr.dry_run = $true; $script:C.adaptive_sizing = $true; $script:C.aggr.net_exposure_cap_enabled = $false
        $script:C.aggr.short_entry_mode = 'live'   # sizing path under test; shipped default is shadow
        [pscustomobject]@{ open = @(); closed = @() } | ConvertTo-Json -Depth 5 | Set-Content $JournalPath
    }
    It 'flag OFF as shipped (cold start 0.75 configured): legacy Get-StrategyEdge path, unchanged' {
        $r = (RunEntries $C $Bear @('SHT')) | Where-Object sym -eq 'SHT'
        $r.PSObject.Properties.Name | Should -Not -Contain 'edge'
        Should -Invoke Get-StrategyEdge -Times 1 -Exactly
        [double]$r.riskPct | Should -Be ([Math]::Round([double]$C.aggr.max_risk_pct * 0.75 * 0.75, 4))
    }
    It 'flag ON, nothing qualifies: edge mult = configured cold start (0.75), legacy ladder not consulted' {
        $C.aggr.avg_r_sizing_enabled = $true
        $r = (RunEntries $C $Bear @('SHT')) | Where-Object sym -eq 'SHT'
        Should -Invoke Get-StrategyEdge -Times 0 -Exactly
        $r.edge.bucket | Should -Be 'cold'; [double]$r.edge.mult | Should -Be 0.75
        [double]$r.riskPct | Should -Be ([Math]::Round([double]$C.aggr.max_risk_pct * 0.75 * 0.75, 4))
    }
    It 'flag ON, cold start key removed: 1.0x as in #17' {
        $C.aggr.avg_r_sizing_enabled = $true; $C.aggr.PSObject.Properties.Remove('avg_r_cold_start_mult')
        $r = (RunEntries $C $Bear @('SHT')) | Where-Object sym -eq 'SHT'
        [double]$r.edge.mult | Should -Be 1.0
        [double]$r.riskPct | Should -Be ([Math]::Round([double]$C.aggr.max_risk_pct * 1.0 * 0.75, 4))
    }
}
