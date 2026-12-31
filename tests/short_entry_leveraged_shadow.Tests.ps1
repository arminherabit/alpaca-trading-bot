# tests/short_entry_leveraged_shadow.Tests.ps1 -- Pester 5. No network.
# Owner-approved 2026-12-30 shadow switches:
#   1) aggr.short_entry_mode = shadow: new BRKDN/RALLYF shorts are logged and tracked, never sent.
#   2) aggr.leveraged_block_extra_mode = shadow: NVDL/TSLL/MUU stay on the list; would_block_leveraged is logged.
# Existing open shorts and longs are unchanged. Tests write only to the Pester TestDrive.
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
    if (-not (Get-Command Get-WeekdayCount -ErrorAction SilentlyContinue)) { function Get-WeekdayCount([datetime]$from, [datetime]$to) { 0 } }
    $JournalPath = Join-Path $TestDrive 'journal.json'
    $script:Cfg = Get-Content (Join-Path $script:Root 'alpaca_config.json') -Raw | ConvertFrom-Json
    $script:Bear = [pscustomobject]@{ Regime = 'BEAR'; SizeMult = 0.75; VixMult = 1.0; VIX = 20.0 }
    $script:Bull = [pscustomobject]@{ Regime = 'BULL'; SizeMult = 1.0; VixMult = 1.0; VIX = 20.0 }
    function script:Bar($t, $o, $h, $l, $c) { [pscustomobject]@{ Time = [datetime]::Parse($t).ToUniversalTime(); Open = $o; High = $h; Low = $l; Close = $c } }
    function script:Cand([string]$sym, [int]$tier, [double]$score) { [pscustomobject]@{ Symbol = $sym; Tier = $tier; Score = $score } }
}

Describe 'Shipped config' {
    It 'ships short_entry_mode = shadow and leveraged_block_extra_mode = shadow, with comment keys' {
        $Cfg.aggr.short_entry_mode | Should -Be 'shadow'
        $Cfg.aggr.leveraged_block_extra_mode | Should -Be 'shadow'
        $Cfg.aggr.'//short_entry_mode' | Should -Match 'live'
        $Cfg.aggr.'//leveraged_block_extra' | Should -Match 'would_block_leveraged'
        $Cfg.aggr.ranging_long_block_mode | Should -Be 'shadow'
        $Cfg.aggr.flip_be_mode | Should -Be 'shadow'
        $Cfg.aggr.max_risk_pct | Should -Be 1.75
        $Cfg.aggr.max_trades_per_day | Should -Be 2
    }
    It 'mode parsers: live is explicit; absent/unknown => shadow' {
        Get-AggrShortEntryMode ([pscustomobject]@{ short_entry_mode = ' LIVE ' }) | Should -Be 'live'
        Get-AggrShortEntryMode ([pscustomobject]@{ short_entry_mode = 'shadow' }) | Should -Be 'shadow'
        Get-AggrShortEntryMode ([pscustomobject]@{}) | Should -Be 'shadow'
        Get-AggrShortEntryMode ([pscustomobject]@{ short_entry_mode = 'bogus' }) | Should -Be 'shadow'
        Get-AggrLeveragedExtraMode ([pscustomobject]@{ leveraged_block_extra_mode = 'live' }) | Should -Be 'live'
        Get-AggrLeveragedExtraMode ([pscustomobject]@{}) | Should -Be 'shadow'
        $LEVERAGED_BLOCKLIST_EXTRA | Should -Be @('NVDL', 'TSLL', 'MUU')
        $LEVERAGED_BLOCKLIST | Should -Not -Contain 'NVDL'
    }
}

Describe 'BEAR-day replay: new shorts go to shadow, no order is sent' {
    BeforeEach {
        Mock Get-EasternTime { [datetime]'2026-12-02T11:00:00' }
        Mock Get-TickerMemoryInfo { $null }
        Mock Test-EarningsBlackout { $false }
        Mock Get-RelativeStrength { -4.0 }
        Mock Get-AggrOpusUnderlyings { @{} }
        Mock Get-VIXPriorClose { [pscustomobject]@{ Close = 20.0; Date = '2026-12-01' } }
        Mock Get-DailyBars { @(1..80 | ForEach-Object { [pscustomobject]@{ Close = 100 } }) }
        Mock Update-SignalForLivePrice { param($cfg, $symbol, $dailyBars, $regimeName, $spyBars, $signal) [pscustomobject]@{ Action = 'OK'; Signal = $signal } }
        Mock Get-SwingBestSignal {
            param($cfg, $symbol, $dailyBars, $swingRegime)
            if ($symbol -eq 'BRK1') { return [pscustomobject]@{ Strategy = 'BRKDN'; Side = 'sell'; Entry = 100; Stop = 104; Confidence = 90; Reason = 't' } }
            if ($symbol -eq 'RLY1') { return [pscustomobject]@{ Strategy = 'RALLYF'; Side = 'sell'; Entry = 50; Stop = 52; Confidence = 88; Reason = 't' } }
            if ($symbol -eq 'LNG')  { return [pscustomobject]@{ Strategy = 'PULLBK'; Side = 'buy'; Entry = 100; Stop = 96; Confidence = 90; Reason = 't' } }
            return $null
        }
        $script:Posted = @()
        Mock Invoke-AlpacaApi { param($cfg, $method, $path, $body) if ($method -eq 'POST') { $script:Posted += $body; return [pscustomobject]@{ id = 'x' } }; if ($method -ne 'GET') { throw "unexpected $method $path" }; return @() }
        Mock Get-AggrOwnedSymbols { @{} }
        Mock Add-JournalEntry { }
        $script:C = $Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $script:C.aggr.dry_run = $false; $script:C.adaptive_sizing = $false
        $script:C.aggr.net_exposure_cap_enabled = $false; $script:C.aggr.call_enabled = $false
        if (Test-Path $JournalPath) { Remove-Item $JournalPath }
        [pscustomobject]@{ open = @(); closed = @() } | ConvertTo-Json | Set-Content $JournalPath
    }
    function script:RunBear($cfg, [string[]]$watch, $held = @()) {
        $script:AggrSkipJournal = Join-Path $TestDrive ("skips_{0}.jsonl" -f [guid]::NewGuid())
        $st = [pscustomobject]@{ losses = 0; equity_at_open = 100000.0; active_watchlist = @() }
        Initialize-AggrState $st; $st.aggr_watchlist = $watch
        $script:Out = Invoke-AggrEntries $cfg $st $Bear @() 100000.0 200000 $held $held @{} 6>&1 | Out-String
        $lines = if (Test-Path $script:AggrSkipJournal) { @(Get-Content $script:AggrSkipJournal | ForEach-Object { $_ | ConvertFrom-Json }) } else { @() }
        return [pscustomobject]@{ Lines = $lines; State = $st }
    }
    It 'replay: BRKDN and RALLYF are logged with the required fields and no short order is POSTed' {
        $r = RunBear $C @('BRK1', 'RLY1')
        $script:Posted.Count | Should -Be 0
        Should -Invoke Invoke-AlpacaApi -ParameterFilter { $method -ne 'GET' } -Times 0 -Exactly
        $shorts = @($r.Lines | Where-Object skip_reason -eq 'SHADOW_SHORT_ENTRY')
        $shorts.Count | Should -Be 2
        foreach ($s in $shorts) {
            $s.sym | Should -Not -BeNullOrEmpty
            $s.setup | Should -BeIn @('BRKDN', 'RALLYF')
            $s.entry | Should -Not -BeNullOrEmpty
            $s.stop | Should -Not -BeNullOrEmpty
            $s.target | Should -Not -BeNullOrEmpty
            $s.size | Should -BeGreaterThan 0
            $s.regime | Should -Be 'BEAR'
            $s.time | Should -Not -BeNullOrEmpty
        }
        ($shorts | Where-Object sym -eq 'BRK1').setup | Should -Be 'BRKDN'
        ($shorts | Where-Object sym -eq 'RLY1').setup | Should -Be 'RALLYF'
        $script:Out | Should -Match '\[AGGR\]\[SHORT-ENTRY\]\[SHADOW\] would place BRK1 BRKDN'
        $script:Out | Should -Match '\[AGGR\]\[SHORT-ENTRY\]\[SHADOW\] would place RLY1 RALLYF'
        @($r.Lines | Where-Object skip_reason -eq 'ENTERED').Count | Should -Be 0
        @($r.State.aggr_short_shadow_open).Count | Should -Be 2
        Should -Invoke Add-JournalEntry -Times 0 -Exactly
    }
    It 'shadow shorts do not consume slots, heat, daily entry limit, or ONE_PER_SCAN -- a later long still enters' {
        $r = RunBear $C @('BRK1', 'LNG')
        ($r.Lines | Where-Object { $_.sym -eq 'BRK1' }).skip_reason | Should -Be 'SHADOW_SHORT_ENTRY'
        ($r.Lines | Where-Object { $_.sym -eq 'LNG' -and $_.skip_reason -eq 'ENTERED' }) | Should -Not -BeNullOrEmpty
        $script:Posted.Count | Should -Be 1
        $script:Posted[0].symbol | Should -Be 'LNG'
        $script:Posted[0].side | Should -Be 'buy'
        [int]$r.State.aggr_trades_today | Should -Be 1
        [int]$r.State.losses | Should -Be 0
        @($r.State.aggr_short_shadow_open).Count | Should -Be 1
        $r.State.aggr_short_shadow_open[0].sym | Should -Be 'BRK1'
        @($r.State.aggr_shadow_open).Count | Should -Be 0
    }
    It 'existing open shorts stay HELD_OR_WORKING and are not rewritten as shadow entries' {
        $held = @(
            [pscustomobject]@{ symbol = 'BAC'; asset_class = 'us_equity'; side = 'short'; qty = '-10'; avg_entry_price = '40'; current_price = '39'; market_value = '-390' },
            [pscustomobject]@{ symbol = 'GLD'; asset_class = 'us_equity'; side = 'short'; qty = '-10'; avg_entry_price = '340'; current_price = '330'; market_value = '-3300' }
        )
        Mock Get-LiveExitLegs { [pscustomobject]@{ stop = 50; target = 30 } }
        $r = RunBear $C @('BAC', 'GLD', 'BRK1') $held
        ($r.Lines | Where-Object sym -eq 'BAC').skip_reason | Should -Be 'HELD_OR_WORKING'
        ($r.Lines | Where-Object sym -eq 'GLD').skip_reason | Should -Be 'HELD_OR_WORKING'
        ($r.Lines | Where-Object sym -eq 'BRK1').skip_reason | Should -Be 'SHADOW_SHORT_ENTRY'
        $script:Posted.Count | Should -Be 0
    }
    It 'live mode still places the short (rollback path)' {
        $C.aggr.short_entry_mode = 'live'
        $r = RunBear $C @('BRK1')
        ($r.Lines | Where-Object sym -eq 'BRK1').skip_reason | Should -Be 'ENTERED'
        $script:Posted.Count | Should -Be 1
        $script:Posted[0].side | Should -Be 'sell'
        @($r.State.aggr_short_shadow_open).Count | Should -Be 0
    }
    It 'a long is unchanged under the shipped shadow short switch' {
        $r = RunBear $C @('LNG')
        ($r.Lines | Where-Object { $_.sym -eq 'LNG' }).skip_reason | Should -Be 'ENTERED'
        $script:Posted.Count | Should -Be 1
        $script:Posted[0].side | Should -Be 'buy'
    }
    It 'VIX panic still blocks the short before the shadow gate (gate stays after every other gate)' {
        Mock Get-VIXPriorClose { [pscustomobject]@{ Close = 35.0; Date = '2026-12-01' } }
        $r = RunBear $C @('BRK1')
        ($r.Lines | Where-Object sym -eq 'BRK1').skip_reason | Should -Be 'VIX_PANIC_NO_SHORT'
        @($r.Lines | Where-Object skip_reason -eq 'SHADOW_SHORT_ENTRY').Count | Should -Be 0
        @($r.State.aggr_short_shadow_open).Count | Should -Be 0
    }
}

Describe 'Shadow short tracking to stop / target' {
    BeforeEach {
        $script:AggrSkipJournal = Join-Path $TestDrive ("trk_{0}.jsonl" -f [guid]::NewGuid().ToString('N'))
        Mock Invoke-AlpacaApi { param($cfg,$method,$path,$body) if ($method -ne 'GET') { throw "LIVE CALL $method" }; return @() }
        Mock Get-EasternTime { [datetime]'2026-12-03T11:00:00' }
        Mock Get-WeekdayCount { 1 }
    }
    It 'stop hit closes the hypothetical short and logs the result; live slot book is untouched' {
        $st = [pscustomobject]@{ losses = 0 }
        Initialize-AggrState $st
        $sh = New-AggrShadow 'BRK1' 'stock' 'sell' 100 104 86 10 40 '2026-12-02T16:00:00Z'
        $st.aggr_short_shadow_open = @($sh)
        Mock Get-Bars { @((Bar '2026-12-02T16:05:00Z' 100 101 99 100), (Bar '2026-12-03T15:00:00Z' 103 105 102 104.5)) }
        Update-AggrShortShadowBook $Cfg $st
        @($st.aggr_short_shadow_open).Count | Should -Be 0
        @($st.aggr_short_shadow_closed).Count | Should -Be 1
        $st.aggr_short_shadow_closed[0].exit_reason | Should -Be 'STOP'
        [int]$st.losses | Should -Be 0
        $j = Get-Content $script:AggrSkipJournal | ConvertFrom-Json
        $j.skip_reason | Should -Be 'SHADOW_SHORT_EXIT'; $j.exit_reason | Should -Be 'STOP'
        Should -Invoke Invoke-AlpacaApi -ParameterFilter { $method -ne 'GET' } -Times 0 -Exactly
    }
    It 'target hit closes as TARGET' {
        $st = [pscustomobject]@{}
        Initialize-AggrState $st
        $sh = New-AggrShadow 'RLY1' 'stock' 'sell' 50 52 43 20 40 '2026-12-02T16:00:00Z'
        $st.aggr_short_shadow_open = @($sh)
        Mock Get-Bars { @((Bar '2026-12-02T16:05:00Z' 50 50.2 49.8 50), (Bar '2026-12-03T15:00:00Z' 44 44.5 42.5 43)) }
        Update-AggrShortShadowBook $Cfg $st
        $st.aggr_short_shadow_closed[0].exit_reason | Should -Be 'TARGET'
        [double]$st.aggr_short_shadow_closed[0].pnl | Should -BeGreaterThan 0
    }
}

Describe 'S010 extras NVDL/TSLL/MUU' {
    BeforeEach {
        Mock Get-EasternTime { [datetime]'2026-12-02T11:00:00' }
        $script:AggrSkipJournal = Join-Path $TestDrive ("lev_{0}.jsonl" -f [guid]::NewGuid().ToString('N'))
        # Fill the 20-name aggr list so dropping the three extras frees slots for CCC/DDD/EEE.
        $fill = @(1..14 | ForEach-Object { Cand ("F{0:D2}" -f $_) 2 (6.5 - $_ * 0.01) })
        $script:Cands = @(
            (Cand 'NVDL' 1 9.0), (Cand 'AAA' 1 8.0), (Cand 'TSLL' 2 7.0)
        ) + $fill + @(
            (Cand 'MUU' 2 5.0), (Cand 'CCC' 3 4.0), (Cand 'DDD' 3 3.0), (Cand 'EEE' 3 2.0)
        )
        Mock Get-LastScreenerCandidates { $script:Cands }
    }
    It 'shadow: extras stay on the aggr list; would_block_leveraged names the replacements' {
        $a = $Cfg.aggr
        $legacy = @('SPY', 'QQQ', 'NVDL')
        $now = @(Get-AggrWatchlist $legacy $Cands $a)
        $now | Should -Contain 'NVDL'
        $now | Should -Contain 'TSLL'
        $st = [pscustomobject]@{ active_watchlist = $legacy; aggr_watchlist = $now }
        Initialize-AggrState $st
        Write-AggrLeveragedExtraShadow $Cfg $st
        $lines = @(Get-Content $script:AggrSkipJournal | ForEach-Object { $_ | ConvertFrom-Json })
        $blocked = @($lines | Where-Object skip_reason -eq 'would_block_leveraged')
        $blocked.Count | Should -Be 3
        ($blocked.sym | Sort-Object) -join ',' | Should -Be 'MUU,NVDL,TSLL'
        @($blocked[0].replacements) | Should -Contain 'CCC'
        @($blocked[0].replacements) | Should -Contain 'DDD'
        @($blocked[0].replacements) | Should -Contain 'EEE'
        @($st.aggr_watchlist) | Should -Contain 'NVDL'
    }
    It 'live: extras leave the aggr list and replacements take the slots' {
        $c = $Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $c.aggr.leveraged_block_extra_mode = 'live'
        $now = @(Get-AggrWatchlist @('SPY', 'QQQ', 'NVDL') $Cands $c.aggr)
        $now | Should -Not -Contain 'NVDL'
        $now | Should -Not -Contain 'TSLL'
        $now | Should -Not -Contain 'MUU'
        $now | Should -Contain 'AAA'
        $now | Should -Contain 'CCC'
        $now | Should -Contain 'EEE'
        Test-ScreenerLeveragedExtraLive $c 'NVDL' | Should -BeTrue
        Test-ScreenerLeveragedExtraLive $Cfg 'NVDL' | Should -BeFalse
    }
    It 'live: entry skip is LEVERAGED for an extra name; existing S010 names stay blocked in both modes' {
        Mock Invoke-AlpacaApi { param($cfg,$method,$path,$body) if ($method -ne 'GET') { throw "LIVE CALL $method" }; return @() }
        Mock Get-TickerMemoryInfo { $null }
        Mock Test-EarningsBlackout { $false }
        Mock Get-AggrOpusUnderlyings { @{} }
        Mock Get-VIXPriorClose { [pscustomobject]@{ Close = 20.0; Date = '2026-12-01' } }
        Mock Get-AggrOwnedSymbols { @{} }
        $c = $Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $c.aggr.dry_run = $false; $c.aggr.leveraged_block_extra_mode = 'live'; $c.adaptive_sizing = $false
        $st = [pscustomobject]@{ losses = 0; equity_at_open = 100000.0; active_watchlist = @() }
        Initialize-AggrState $st; $st.aggr_watchlist = @('NVDL', 'TQQQ')
        Invoke-AggrEntries $c $st $Bear @() 100000.0 200000 @() @() @{}
        $l = @(Get-Content $script:AggrSkipJournal | ForEach-Object { $_ | ConvertFrom-Json })
        ($l | Where-Object sym -eq 'NVDL').skip_reason | Should -Be 'LEVERAGED'
        ($l | Where-Object sym -eq 'TQQQ').skip_reason | Should -Be 'LEVERAGED'
    }
    It 'shadow: NVDL is not skipped as LEVERAGED at entry' {
        Mock Invoke-AlpacaApi { param($cfg,$method,$path,$body) if ($method -ne 'GET') { throw "LIVE CALL $method" }; return @() }
        Mock Get-TickerMemoryInfo { $null }
        Mock Test-EarningsBlackout { $false }
        Mock Get-AggrOpusUnderlyings { @{} }
        Mock Get-VIXPriorClose { [pscustomobject]@{ Close = 20.0; Date = '2026-12-01' } }
        Mock Get-DailyBars { $null }
        Mock Get-AggrOwnedSymbols { @{} }
        $c = $Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $c.aggr.dry_run = $false; $c.adaptive_sizing = $false
        $st = [pscustomobject]@{ losses = 0; equity_at_open = 100000.0; active_watchlist = @() }
        Initialize-AggrState $st; $st.aggr_watchlist = @('NVDL')
        Invoke-AggrEntries $c $st $Bear @() 100000.0 200000 @() @() @{}
        $l = @(Get-Content $script:AggrSkipJournal | ForEach-Object { $_ | ConvertFrom-Json })
        ($l | Where-Object sym -eq 'NVDL').skip_reason | Should -Be 'NO_DATA'
    }
}
