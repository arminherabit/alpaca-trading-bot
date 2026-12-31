# tests/avg_r_sizing.Tests.ps1 -- Pester 5. Average-R edge sizing for AGSW (flag aggr.avg_r_sizing_enabled,
# default OFF). Edge from AGSW's own closed journal rows (opened_at >= avg_r_since), bucketed setup|regime ->
# setup -> cold 1.0x, ladder on average R. No network; never touches the real journal.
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
    $JournalPath = Join-Path $TestDrive 'journal.json'          # never the real journal
    $script:Cfg = Get-Content (Join-Path $script:Root 'alpaca_config.json') -Raw | ConvertFrom-Json
    $script:A = $script:Cfg.aggr
    $script:On = [pscustomobject]@{ avg_r_sizing_enabled = $true }    # all other keys absent => code defaults
    $script:Bear = [pscustomobject]@{ Regime = 'BEAR'; SizeMult = 0.75; VixMult = 1.0; VIX = 20.0 }
    function script:Row([string]$setup, [string]$regime, [double]$r, [string]$opened = '2026-11-10T15:00:00Z') {
        [pscustomobject]@{ symbol = 'X'; strategy = $setup; regime = $regime; side = 'sell'; r_multiple = $r; opened_at = $opened; closed_at = '2026-11-20T15:00:00Z'; pnl = $r * 100 }
    }
    function script:Rows([int]$n, [string]$setup, [string]$regime, [double]$r) { @(1..$n | ForEach-Object { Row $setup $regime $r }) }
    function script:SaveJ($closed) { [pscustomobject]@{ open = @(); closed = @($closed) } | ConvertTo-Json -Depth 5 | Set-Content $JournalPath }
}

Describe 'Config' {
    It 'ships OFF with documented defaults' {
        $A.avg_r_sizing_enabled | Should -BeFalse
        $A.'//avg_r_sizing' | Should -Not -BeNullOrEmpty
        [int]$A.avg_r_min_sample | Should -Be 8
        [double]$A.avg_r_cut_at | Should -Be (-0.30); [double]$A.avg_r_cut_mult | Should -Be 0.50
        [double]$A.avg_r_neg_mult | Should -Be 0.75; [double]$A.avg_r_up_at | Should -Be 0.30
        [int]$A.avg_r_up_min_sample | Should -Be 15; [double]$A.avg_r_up_mult | Should -Be 1.25; [double]$A.avg_r_max_mult | Should -Be 1.25
    }
    It 'Test-AggrAvgRSizingOn: absent / false / null => OFF' {
        Test-AggrAvgRSizingOn $null | Should -BeFalse
        Test-AggrAvgRSizingOn ([pscustomobject]@{ x = 1 }) | Should -BeFalse
        Test-AggrAvgRSizingOn $A | Should -BeFalse
        Test-AggrAvgRSizingOn $On | Should -BeTrue
    }
    It 'config values equal the code defaults' {
        $c1 = Get-AggrAvgRCfg $A; $c2 = Get-AggrAvgRCfg $On
        foreach ($p in 'MinSample','CutAt','CutMult','NegMult','UpAt','UpMinSample','UpMult','MaxMult','Since') { $c1.$p | Should -Be $c2.$p }
        $c2.Since | Should -Be ([datetime]::Parse('2026-10-27T00:00:00Z').ToUniversalTime())
    }
}

Describe 'Ladder (Get-AggrAvgRMult)' {
    BeforeAll { $script:L = Get-AggrAvgRCfg $On }
    It 'avgR at or below -0.30: 0.50x (boundary included)' { Get-AggrAvgRMult -0.9 20 $L | Should -Be 0.5; Get-AggrAvgRMult -0.30 20 $L | Should -Be 0.5 }
    It 'avgR between -0.30 and 0: 0.75x' { Get-AggrAvgRMult -0.29 20 $L | Should -Be 0.75; Get-AggrAvgRMult -0.01 8 $L | Should -Be 0.75 }
    It 'avgR from 0 up to 0.30: 1.0x' { Get-AggrAvgRMult 0 20 $L | Should -Be 1.0; Get-AggrAvgRMult 0.29 20 $L | Should -Be 1.0 }
    It 'avgR 0.30 or more needs n of 15 or more for 1.25x' {
        Get-AggrAvgRMult 0.30 15 $L | Should -Be 1.25; Get-AggrAvgRMult 2.0 30 $L | Should -Be 1.25
        Get-AggrAvgRMult 2.0 14 $L | Should -Be 1.0
    }
    It 'hard cap 1.25x even if up_mult is configured higher' {
        $c = Get-AggrAvgRCfg ([pscustomobject]@{ avg_r_sizing_enabled = $true; avg_r_up_mult = 2.0 })
        Get-AggrAvgRMult 1.0 20 $c | Should -Be 1.25
    }
}

Describe 'Get-AggrAvgREdge (bucket selection)' {
    It 'cold start (no AGSW rows) => 1.0x, not 0.75x' {
        $e = Get-AggrAvgREdge $On 'BRKDN' 'BEAR' @()
        $e.Mult | Should -Be 1.0; $e.Bucket | Should -Be 'cold'; $e.N | Should -Be 0
    }
    It 'shorts are found: BRKDN|BEAR bucket at min sample' {
        $e = Get-AggrAvgREdge $On 'BRKDN' 'BEAR' (Rows 8 'BRKDN' 'BEAR' 1.2)
        $e.Bucket | Should -Be 'BRKDN|BEAR'; $e.N | Should -Be 8; $e.AvgR | Should -Be 1.2; $e.Mult | Should -Be 1.0   # n<15: no size-up yet
        (Get-AggrAvgREdge $On 'BRKDN' 'BEAR' (Rows 15 'BRKDN' 'BEAR' 1.2)).Mult | Should -Be 1.25
        (Get-AggrAvgREdge $On 'RALLYF' 'BEAR' (Rows 9 'RALLYF' 'BEAR' -0.5)).Mult | Should -Be 0.5
    }
    It 'setup|regime preferred over setup when both qualify' {
        $rows = (Rows 8 'BRKOUT' 'BULL' -1.0) + (Rows 8 'BRKOUT' 'RANGING' 0.5)
        $e = Get-AggrAvgREdge $On 'BRKOUT' 'BULL' $rows
        $e.Bucket | Should -Be 'BRKOUT|BULL'; $e.Mult | Should -Be 0.5
    }
    It 'falls back to the setup bucket when setup|regime is too small' {
        $rows = (Rows 3 'PULLBK' 'NEUTRAL' -0.1) + (Rows 6 'PULLBK' 'RANGING' -0.2)
        $e = Get-AggrAvgREdge $On 'PULLBK' 'NEUTRAL' $rows
        $e.Bucket | Should -Be 'PULLBK'; $e.N | Should -Be 9; $e.Mult | Should -Be 0.75
    }
    It 'min sample: 7 rows cold 1.0x; 8 rows use the bucket; configurable' {
        (Get-AggrAvgREdge $On 'BRKOUT' 'BULL' (Rows 7 'BRKOUT' 'BULL' -1.0)).Bucket | Should -Be 'cold'
        (Get-AggrAvgREdge $On 'BRKOUT' 'BULL' (Rows 7 'BRKOUT' 'BULL' -1.0)).Mult | Should -Be 1.0
        (Get-AggrAvgREdge $On 'BRKOUT' 'BULL' (Rows 8 'BRKOUT' 'BULL' -1.0)).Mult | Should -Be 0.5
        $c = [pscustomobject]@{ avg_r_sizing_enabled = $true; avg_r_min_sample = 3 }
        (Get-AggrAvgREdge $c 'BRKOUT' 'BULL' (Rows 3 'BRKOUT' 'BULL' -1.0)).Mult | Should -Be 0.5
    }
    It 'other setups do not leak into a bucket; setup/regime match is case-insensitive' {
        $rows = (Rows 10 'BRKDN' 'BEAR' -1.0)
        (Get-AggrAvgREdge $On 'RALLYF' 'BEAR' $rows).Bucket | Should -Be 'cold'
        (Get-AggrAvgREdge $On 'brkdn' 'bear' $rows).Bucket | Should -Be 'BRKDN|BEAR'
    }
    It 'pre-go-live (legacy) rows, excluded/retired rows and rows without r_multiple are ignored' {
        $rows = @(Rows 8 'BRKOUT' 'BULL' 0.1) + @(1..10 | ForEach-Object { Row 'BRKOUT' 'BULL' -1.0 '2026-10-20T14:00:00Z' })
        $x = Row 'BRKOUT' 'BULL' -5; $x | Add-Member excluded_from_results $true; $rows += $x
        $y = Row 'BRKOUT' 'BULL' -5; $y | Add-Member retired $true; $rows += $y
        $z = Row 'BRKOUT' 'BULL' 0; $z.r_multiple = $null; $rows += $z
        $e = Get-AggrAvgREdge $On 'BRKOUT' 'BULL' $rows
        $e.N | Should -Be 8; $e.AvgR | Should -Be 0.1; $e.Mult | Should -Be 1.0
    }
    It 'go-live date is configurable (avg_r_since)' {
        $rows = @(1..8 | ForEach-Object { Row 'BRKOUT' 'BULL' -1.0 '2026-10-20T14:00:00Z' })
        $c = [pscustomobject]@{ avg_r_sizing_enabled = $true; avg_r_since = '2026-10-01T00:00:00Z' }
        (Get-AggrAvgREdge $c 'BRKOUT' 'BULL' $rows).Mult | Should -Be 0.5
        (Get-AggrAvgREdge $On 'BRKOUT' 'BULL' $rows).Bucket | Should -Be 'cold'
    }
    It 'reads the journal file when no rows are passed (DateTime-parsed opened_at)' {
        SaveJ (Rows 8 'BRKDN' 'BEAR' -0.2)
        $e = Get-AggrAvgREdge $On 'BRKDN' 'BEAR'
        $e.Bucket | Should -Be 'BRKDN|BEAR'; $e.Mult | Should -Be 0.75
    }
}

Describe 'Get-AggrAvgREdge fails open' {
    It 'journal load throws => 1.0x, no exception' {
        Mock Load-Journal { throw 'disk on fire' }
        { Get-AggrAvgREdge $On 'BRKDN' 'BEAR' } | Should -Not -Throw
        $e = Get-AggrAvgREdge $On 'BRKDN' 'BEAR'; $e.Mult | Should -Be 1.0; $e.Bucket | Should -Be 'error'
    }
    It 'corrupt journal file => 1.0x' {
        Set-Content $JournalPath '{ not json'
        (Get-AggrAvgREdge $On 'BRKDN' 'BEAR').Mult | Should -Be 1.0
    }
    It 'unparseable row => 1.0x' {
        $bad = Row 'BRKDN' 'BEAR' 1; $bad.opened_at = 'garbage'
        $e = Get-AggrAvgREdge $On 'BRKDN' 'BEAR' (@(Rows 8 'BRKDN' 'BEAR' -1.0) + $bad)
        $e.Mult | Should -Be 1.0; $e.Bucket | Should -Be 'error'
    }
}

Describe 'Invoke-AggrEntries sizing path (dry run: shadow book, no orders)' {
    BeforeAll {
        function script:RunEntries($cfg, $regime, [string[]]$watch) {
            $script:AggrSkipJournal = Join-Path $TestDrive ("skips_{0}.jsonl" -f [guid]::NewGuid())
            $st = [pscustomobject]@{ losses = 0; equity_at_open = 100000.0; active_watchlist = @() }
            Initialize-AggrState $st; $st.aggr_watchlist = $watch; $st.aggr_shadow_open = @()
            Invoke-AggrEntries $cfg $st $regime @() 100000.0 200000 @() @() @{}
            return @(Get-Content $script:AggrSkipJournal | ForEach-Object { $_ | ConvertFrom-Json })
        }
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
        $script:C.aggr.PSObject.Properties.Remove('avg_r_cold_start_mult')   # these tests pin the #17 code default (1.0x); the shipped 0.75 is covered in ranging_block_coldstart.Tests.ps1
        SaveJ @()
    }
    It 'flag OFF (as shipped): legacy Get-StrategyEdge path, no edge field, 0.75x size' {
        $r = (RunEntries $C $Bear @('SHT')) | Where-Object sym -eq 'SHT'
        $r.skip_reason | Should -Be 'DRYRUN_ENTERED'
        $r.PSObject.Properties.Name | Should -Not -Contain 'edge'
        Should -Invoke Get-StrategyEdge -Times 1 -Exactly
        [double]$r.riskPct | Should -Be ([Math]::Round([double]$C.aggr.max_risk_pct * 0.75 * 0.75, 4))
    }
    It 'flag key missing: identical legacy path' {
        $C.aggr.PSObject.Properties.Remove('avg_r_sizing_enabled')
        $r = (RunEntries $C $Bear @('SHT')) | Where-Object sym -eq 'SHT'
        $r.PSObject.Properties.Name | Should -Not -Contain 'edge'
        Should -Invoke Get-StrategyEdge -Times 1 -Exactly
    }
    It 'flag ON, cold start: 1.0x, legacy ladder not consulted, edge logged' {
        $C.aggr.avg_r_sizing_enabled = $true
        $r = (RunEntries $C $Bear @('SHT')) | Where-Object sym -eq 'SHT'
        $r.skip_reason | Should -Be 'DRYRUN_ENTERED'
        Should -Invoke Get-StrategyEdge -Times 0 -Exactly
        $r.edge.bucket | Should -Be 'cold'; [double]$r.edge.mult | Should -Be 1.0
        [double]$r.riskPct | Should -Be ([Math]::Round([double]$C.aggr.max_risk_pct * 1.0 * 0.75, 4))
        Should -Invoke Invoke-AlpacaApi -ParameterFilter { $method -ne 'GET' } -Times 0 -Exactly
    }
    It 'flag ON with a proven BRKDN|BEAR record: 1.25x, still under max_risk_pct_cap' {
        $C.aggr.avg_r_sizing_enabled = $true
        SaveJ (Rows 15 'BRKDN' 'BEAR' 1.0)
        $r = (RunEntries $C $Bear @('SHT')) | Where-Object sym -eq 'SHT'
        $r.edge.bucket | Should -Be 'BRKDN|BEAR'; [int]$r.edge.n | Should -Be 15; [double]$r.edge.mult | Should -Be 1.25
        $want = [Math]::Min([double]$C.aggr.max_risk_pct * 1.25 * 0.75, [double]$C.aggr.max_risk_pct_cap)
        [double]$r.riskPct | Should -Be ([Math]::Round($want, 4))
    }
    It 'flag ON, journal unreadable: fails open at 1.0x and still enters' {
        $C.aggr.avg_r_sizing_enabled = $true
        Mock Load-Journal { throw 'boom' }
        $r = (RunEntries $C $Bear @('SHT')) | Where-Object sym -eq 'SHT'
        $r.skip_reason | Should -Be 'DRYRUN_ENTERED'; $r.edge.bucket | Should -Be 'error'; [double]$r.edge.mult | Should -Be 1.0
    }
}
