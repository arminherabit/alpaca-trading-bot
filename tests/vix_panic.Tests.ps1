# tests/vix_panic.Tests.ps1 -- Pester 5. VIX panic filter (approved 2026-11-29). No network.
# Prior VIX daily close >= aggr.vix_panic_threshold (30): no new shorts; BEAR-regime longs
# allowed at NEUTRAL half size x the existing VIX size cut. Prior close unavailable => off.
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
    $script:Bear = [pscustomobject]@{ Regime = 'BEAR'; SizeMult = 0.3; VixMult = 0.4; VIX = 35.0 }   # 0.75 x 0.40
    function script:Bars([double[]]$closes) { $closes | ForEach-Object { [pscustomobject]@{ Close = $_ } } }
    function script:Chart([long[]]$ts, $closes) {
        [pscustomobject]@{ chart = [pscustomobject]@{ result = @([pscustomobject]@{ timestamp = $ts
            indicators = [pscustomobject]@{ quote = @([pscustomobject]@{ close = $closes }) } }) } }
    }
    # Dry-run entry harness: LNG only has a long setup outside BEAR, SHT only a short setup in BEAR.
    function script:RunEntries($cfg, $regime, [string[]]$watch) {
        $script:AggrSkipJournal = Join-Path $TestDrive ("skips_{0}.jsonl" -f [guid]::NewGuid())
        $st = [pscustomobject]@{ losses = 0; equity_at_open = 95554.16; active_watchlist = @() }
        Initialize-AggrState $st; $st.aggr_watchlist = $watch
        Invoke-AggrEntries $cfg $st $regime @() 95554.16 190000 @() @() @{}
        return @(Get-Content $script:AggrSkipJournal | ForEach-Object { $_ | ConvertFrom-Json })
    }
}

Describe 'Config' {
    It 'ships enabled at threshold 30' { $A.vix_panic_enabled | Should -BeTrue; [double]$A.vix_panic_threshold | Should -Be 30 }
}

Describe 'Get-AggrVixPanic' {
    It 'active at prior close >= 30 (inclusive); BEAR signals evaluated as NEUTRAL; size 0.50 x VIX cut' {
        $p = Get-AggrVixPanic $A $Bear ([pscustomobject]@{ Close = 30.0; Date = '2026-11-20' })
        $p.Active | Should -BeTrue; $p.LongsInBear | Should -BeTrue; $p.SignalRegime | Should -Be 'NEUTRAL'
        [double]$p.BearLongSizeMult | Should -Be 0.2
    }
    It 'inactive below threshold: regime untouched' {
        $p = Get-AggrVixPanic $A $Bear ([pscustomobject]@{ Close = 29.99; Date = '2026-11-20' })
        $p.Active | Should -BeFalse; $p.SignalRegime | Should -Be 'BEAR'
    }
    It 'prior close unavailable => OFF' {
        $p = Get-AggrVixPanic $A $Bear $null
        $p.Active | Should -BeFalse; $p.SignalRegime | Should -Be 'BEAR'
    }
    It 'flag off => OFF even at VIX 50 (rollback)' {
        $a2 = $A | ConvertTo-Json | ConvertFrom-Json; $a2.vix_panic_enabled = $false
        $p = Get-AggrVixPanic $a2 $Bear ([pscustomobject]@{ Close = 50.0 })
        $p.Enabled | Should -BeFalse; $p.Active | Should -BeFalse; $p.SignalRegime | Should -Be 'BEAR'
    }
    It 'threshold is configurable; missing keys default to enabled at 30' {
        $a2 = $A | ConvertTo-Json | ConvertFrom-Json; $a2.vix_panic_threshold = 35
        (Get-AggrVixPanic $a2 $Bear ([pscustomobject]@{ Close = 33.0 })).Active | Should -BeFalse
        $a3 = [pscustomobject]@{ conf_floor_bull = 70 }
        (Get-AggrVixPanic $a3 $Bear ([pscustomobject]@{ Close = 30.5 })).Active | Should -BeTrue
    }
    It 'non-BEAR regimes keep their own signal regime (filter only blocks shorts there)' {
        $p = Get-AggrVixPanic $A ([pscustomobject]@{ Regime = 'RANGING'; SizeMult = 0.24; VixMult = 0.4 }) ([pscustomobject]@{ Close = 31.0 })
        $p.Active | Should -BeTrue; $p.LongsInBear | Should -BeFalse; $p.SignalRegime | Should -Be 'RANGING'
    }
    It 'missing VixMult (e.g. VIX unavailable) => plain NEUTRAL half size' {
        [double](Get-AggrVixPanic $A ([pscustomobject]@{ Regime = 'BEAR'; SizeMult = 0.75 }) ([pscustomobject]@{ Close = 31.0 })).BearLongSizeMult | Should -Be 0.5
    }
}

Describe 'ConvertFrom-VixDailyChart (prior close)' {
    It 'skips today''s forming bar and returns the last completed close' {
        # 2026-11-19, 11-20, 11-23 at 14:30Z (09:30 ET); today = 2026-11-23
        $c = Chart @(1795098600, 1795185000, 1795444200) @(28.44, 35.89, 30.1)
        $r = ConvertFrom-VixDailyChart $c '2026-11-23'
        $r.Close | Should -Be 35.89; $r.Date | Should -Be '2026-11-20'
    }
    It 'skips null closes; garbage => $null' {
        (ConvertFrom-VixDailyChart (Chart @(1795098600, 1795185000) @(28.44, $null)) '2026-11-23').Close | Should -Be 28.44
        ConvertFrom-VixDailyChart $null '2026-11-23' | Should -BeNullOrEmpty
        ConvertFrom-VixDailyChart ([pscustomobject]@{ chart = $null }) '2026-11-23' | Should -BeNullOrEmpty
    }
}

Describe 'Get-SwingRegime exposes VixMult (sizes unchanged)' {
    BeforeAll { $script:BearBars = Bars (@(1..80 | ForEach-Object { 200.0 - $_ })) }
    It 'VIX 35 -> VixMult 0.40, BEAR SizeMult still 0.30' {
        Mock Get-VIXLevel { 35.0 }
        $r = Get-SwingRegime $null $BearBars; [double]$r.VixMult | Should -Be 0.4; [double]$r.SizeMult | Should -Be 0.3
    }
    It 'VIX unavailable -> VixMult 1.0' { Mock Get-VIXLevel { $null }; [double](Get-SwingRegime $null $BearBars).VixMult | Should -Be 1.0 }
}

Describe 'Invoke-AggrEntries with the filter (dry run, no orders)' {
    BeforeEach {
        Mock Invoke-AlpacaApi { param($cfg,$method,$path,$body) if ($method -ne 'GET') { throw "LIVE CALL $method" }; return @() }
        Mock Get-EasternTime { [datetime]'2026-11-23T11:00:00' }
        Mock Get-TickerMemoryInfo { $null }
        Mock Test-EarningsBlackout { $false }
        Mock Get-RelativeStrength { 4.0 }
        Mock Get-AggrOpusUnderlyings { @{} }
        Mock Get-DailyBars { @(1..80 | ForEach-Object { [pscustomobject]@{ Close = 100 } }) }
        Mock Update-SignalForLivePrice { param($cfg, $symbol, $dailyBars, $regimeName, $spyBars, $signal) [pscustomobject]@{ Action = 'OK'; Signal = $signal } }
        Mock Get-SwingBestSignal {
            param($cfg, $symbol, $dailyBars, $swingRegime)
            if ($symbol -eq 'LNG' -and $swingRegime -ne 'BEAR') { return [pscustomobject]@{ Strategy = 'PULLBK'; Side = 'buy'; Entry = 104; Stop = 100; Confidence = 90; Reason = 't' } }
            if ($symbol -eq 'SHT' -and $swingRegime -eq 'BEAR') { return [pscustomobject]@{ Strategy = 'BRKDN'; Side = 'sell'; Entry = 100; Stop = 104; Confidence = 90; Reason = 't' } }
            return $null
        }
        $script:C = $Cfg | ConvertTo-Json -Depth 6 | ConvertFrom-Json; $script:C.aggr.dry_run = $true; $script:C.adaptive_sizing = $false
        $script:C.aggr.short_entry_mode = 'live'   # VIX filter under test; shipped default is shadow
    }
    It 'ACTIVE (prior 35.89): short blocked + logged, BEAR long enters at 0.20x => 0.35% risk' {
        Mock Get-VIXPriorClose { [pscustomobject]@{ Close = 35.89; Date = '2026-11-20' } }
        $l = RunEntries $C $Bear @('SHT', 'LNG')
        $s = $l | Where-Object sym -eq 'SHT'
        $s.skip_reason | Should -Be 'VIX_PANIC_NO_SHORT'; $s.setup | Should -Be 'BRKDN'; $s.vix_panic | Should -BeTrue; $s.vix_prior_close | Should -Be 35.89
        $g = $l | Where-Object sym -eq 'LNG'
        $g.skip_reason | Should -Be 'DRYRUN_ENTERED'; $g.vix_panic_long | Should -BeTrue
        [double]$g.regime_mult | Should -Be 0.2; [double]$g.riskPct | Should -Be 0.35
        $g.regime | Should -Be 'BEAR'
        Should -Invoke Invoke-AlpacaApi -ParameterFilter { $method -ne 'GET' } -Times 0 -Exactly
    }
    It 'inactive (prior 26.8): unchanged -- short enters, long has no setup' {
        Mock Get-VIXPriorClose { [pscustomobject]@{ Close = 26.8; Date = '2026-11-25' } }
        $l = RunEntries $C $Bear @('LNG', 'SHT')
        ($l | Where-Object sym -eq 'LNG').skip_reason | Should -Be 'NO_SETUP'
        $s = $l | Where-Object sym -eq 'SHT'; $s.skip_reason | Should -Be 'DRYRUN_ENTERED'
        $s.PSObject.Properties.Name | Should -Not -Contain 'vix_panic'
    }
    It 'prior close unavailable: filter OFF, behaviour unchanged' {
        Mock Get-VIXPriorClose { $null }
        $l = RunEntries $C $Bear @('LNG', 'SHT')
        ($l | Where-Object sym -eq 'LNG').skip_reason | Should -Be 'NO_SETUP'
        ($l | Where-Object sym -eq 'SHT').skip_reason | Should -Be 'DRYRUN_ENTERED'
    }
    It 'flag off: no VIX lookup, behaviour unchanged' {
        Mock Get-VIXPriorClose { [pscustomobject]@{ Close = 50.0 } }
        $C.aggr.vix_panic_enabled = $false
        $l = RunEntries $C $Bear @('LNG', 'SHT')
        ($l | Where-Object sym -eq 'SHT').skip_reason | Should -Be 'DRYRUN_ENTERED'
        Should -Invoke Get-VIXPriorClose -Times 0 -Exactly
    }
    It 'ACTIVE keeps the confidence floor (80 outside BULL)' {
        Mock Get-VIXPriorClose { [pscustomobject]@{ Close = 35.89 } }
        Mock Get-SwingBestSignal { param($cfg, $symbol, $dailyBars, $swingRegime)
            if ($swingRegime -ne 'BEAR') { [pscustomobject]@{ Strategy = 'PULLBK'; Side = 'buy'; Entry = 104; Stop = 100; Confidence = 75; Reason = 't' } } }
        $l = RunEntries $C $Bear @('LNG')
        ($l | Where-Object sym -eq 'LNG').skip_reason | Should -Be 'CONF_FLOOR'
    }
}
