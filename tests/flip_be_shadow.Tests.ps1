# tests/flip_be_shadow.Tests.ps1 -- Pester 5. No network.
# FLIP_BE (shorts): on a CONFIRMED-close regime flip out of BEAR, move AGSW short stops
# to breakeven (entry fill), only when that tightens risk. Modes off | shadow | live.
# RANGING-long block: shadow logging (entry proceeds unchanged); live mode is covered in ranging_block_coldstart.Tests.ps1.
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

    function script:NewCfg([string]$mode, [bool]$dry = $false) {
        $c = $script:Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $c.aggr.dry_run = $dry
        if ($null -eq $mode) { $c.aggr.PSObject.Properties.Remove('flip_be_mode') } else { $c.aggr.flip_be_mode = $mode }
        return $c
    }
    function script:Pos([string]$sym, [string]$side, [double]$entry, [double]$px, [int]$qty = 100) {
        [pscustomobject]@{ symbol = $sym; side = $side; asset_class = 'us_equity'; avg_entry_price = "$entry"; current_price = "$px"; qty = $(if ($side -eq 'short') { "-$qty" } else { "$qty" }) }
    }
    function script:StopLeg([string]$id, [string]$sym, [double]$stop, [string]$side = 'buy') {
        [pscustomobject]@{ id = $id; symbol = $sym; side = $side; status = 'new'; order_type = 'stop'; type = 'stop'; stop_price = "$stop"; legs = @() }
    }
    function script:TpLeg([string]$id, [string]$sym, [double]$lim) {
        [pscustomobject]@{ id = $id; symbol = $sym; side = 'buy'; status = 'new'; order_type = 'limit'; type = 'limit'; limit_price = "$lim"; legs = @() }
    }
    function script:NewState($last) {
        $st = [pscustomobject]@{}
        Initialize-AggrState $st
        if ($null -ne $last) { $st.aggr_last_regime = [pscustomobject]@{ date = $last[0]; regime = $last[1] } }
        return $st
    }
    function script:Skips { if (Test-Path $script:AggrSkipJournal) { @(Get-Content $script:AggrSkipJournal | ForEach-Object { $_ | ConvertFrom-Json }) } else { @() } }
    function script:Mutations { @($script:Calls | Where-Object { $_.Method -ne 'GET' }) }
}

Describe 'Config and mode parsing' {
    It 'ships flip_be_mode = shadow and ranging_long_block_mode = shadow, with comment keys' {
        $Cfg.aggr.flip_be_mode | Should -Be 'shadow'
        $Cfg.aggr.ranging_long_block_mode | Should -Be 'shadow'
        $Cfg.aggr.'//flip_be' | Should -Not -BeNullOrEmpty
        $Cfg.aggr.'//ranging_long_block' | Should -Not -BeNullOrEmpty
    }
    It 'absent / unknown flip mode => off' {
        Get-AggrFlipBeMode ([pscustomobject]@{}) | Should -Be 'off'
        Get-AggrFlipBeMode $null | Should -Be 'off'
        Get-AggrFlipBeMode ([pscustomobject]@{ flip_be_mode = 'yes' }) | Should -Be 'off'
        Get-AggrFlipBeMode ([pscustomobject]@{ flip_be_mode = 'LIVE' }) | Should -Be 'live'
    }
    It 'ranging mode: off/absent => off; shadow => shadow; live => live' {
        Get-AggrRangingLongMode ([pscustomobject]@{}) | Should -Be 'off'
        Get-AggrRangingLongMode ([pscustomobject]@{ ranging_long_block_mode = 'off' }) | Should -Be 'off'
        Get-AggrRangingLongMode ([pscustomobject]@{ ranging_long_block_mode = 'shadow' }) | Should -Be 'shadow'
        Get-AggrRangingLongMode ([pscustomobject]@{ ranging_long_block_mode = 'live' }) | Should -Be 'live'
    }
}

Describe 'Breakeven price on the tick grid (never above entry)' {
    It 'rounds DOWN to cents >= $1 and to 4 dp below $1' {
        Get-AggrFlipBePrice 170.0 | Should -Be 170.0
        Get-AggrFlipBePrice 170.004 | Should -Be 170.0
        Get-AggrFlipBePrice 25.999 | Should -Be 25.99
        Get-AggrFlipBePrice 0.56789 | Should -Be 0.5678
        Format-AggrStopPrice 170.0 | Should -Be '170.00'
        Format-AggrStopPrice 0.5678 | Should -Be '0.5678'
    }
}

Describe 'Get-AggrConfirmedRegime: completed daily bars only' {
    BeforeAll {
        # 80 weekday bars ending Tue 2026-12-08 in a steady decline (BEAR), then today's (12-09) spike bar.
        $d = [datetime]'2026-12-08'; $dates = @()
        while ($dates.Count -lt 80) { if ($d.DayOfWeek -ne 'Saturday' -and $d.DayOfWeek -ne 'Sunday') { $dates = ,$d + $dates }; $d = $d.AddDays(-1) }
        $script:Bars = @(); $i = 0
        foreach ($x in $dates) { $script:Bars += [pscustomobject]@{ Time = [datetime]::SpecifyKind($x.AddHours(5), 'Utc'); Close = 200.0 - $i }; $i++ }
        $script:Today = [pscustomobject]@{ Time = [datetime]::SpecifyKind(([datetime]'2026-12-09').AddHours(5), 'Utc'); Close = 400.0 }
    }
    It 'ignores today''s in-progress bar (a spike today does not count as a flip)' {
        Get-AggrRegimeLabel ([double[]](@($Bars + $Today) | ForEach-Object { $_.Close })) | Should -Not -Be 'BEAR'
        $r = Get-AggrConfirmedRegime @($Bars + $Today) ([datetime]'2026-12-09T10:00:00')
        $r.Regime | Should -Be 'BEAR'; $r.Date | Should -Be '2026-12-08'
    }
    It 'too few bars or $null => $null (uncertain)' {
        Get-AggrConfirmedRegime $null ([datetime]'2026-12-09T10:00:00') | Should -BeNullOrEmpty
        Get-AggrConfirmedRegime @($Bars | Select-Object -First 30) ([datetime]'2026-12-09T10:00:00') | Should -BeNullOrEmpty
    }
    It 'same classification as Get-SwingRegime on the same closes' {
        Mock Get-VIXLevel { 18.0 }
        $sw = Get-SwingRegime $null @($Bars)
        (Get-AggrConfirmedRegime @($Bars) ([datetime]'2026-12-09T10:00:00')).Regime | Should -Be $sw.Regime
    }
}

Describe 'Invoke-AggrFlipBe' {
    BeforeEach {
        $script:AggrSkipJournal = Join-Path $TestDrive ("skips_{0}.jsonl" -f [guid]::NewGuid())
        $script:Calls = @(); $script:PatchFail = $false; $script:Owned = @{ SOXX = $true; GLD = $true; UNH = $true; ABBV = $true }
        $script:Orders = @(
            (StopLeg 'soxx-stop' 'SOXX' 175.0), (TpLeg 'soxx-tp' 'SOXX' 100.0),   # short, stop above entry 170 => move
            (StopLeg 'gld-stop' 'GLD' 338.0),                                     # short, stop already below entry 340
            (StopLeg 'unh-stop' 'UNH' 320.0),                                     # short, price 310 above entry 300 (underwater)
            (StopLeg 'abbv-stop' 'ABBV' 280.0 'sell'),                            # long: never touched
            (StopLeg 'hd-stop' 'HD' 400.0))                                       # short not AGSW-owned
        $script:Positions = @((Pos 'SOXX' 'short' 170.0 155.0 58), (Pos 'GLD' 'short' 340.0 330.0 64), (Pos 'UNH' 'short' 300.0 310.0 27),
                              (Pos 'ABBV' 'long' 290.0 300.0 44), (Pos 'HD' 'short' 390.0 380.0 10))
        $script:CurReg = [pscustomobject]@{ Date = '2026-12-08'; Regime = 'RANGING' }
        Mock Get-EasternTime { [datetime]'2026-12-09T10:00:00' }
        Mock Get-AggrConfirmedRegime { $script:CurReg }
        Mock Get-AggrOwnedSymbols { $script:Owned }
        Mock Invoke-AggrApi {
            param($cfg, $method, $path, $body)
            $script:Calls += [pscustomobject]@{ Method = $method; Path = $path; Body = $body }
            if ($method -eq 'GET') {
                if ($path -match 'symbols=([A-Z]+)') { $s = $Matches[1]; return @($script:Orders | Where-Object { $_.symbol -eq $s }) }
                return @()
            }
            if ($method -eq 'PATCH') { if ($script:PatchFail) { return $null }; return [pscustomobject]@{ id = 'replaced-' + ($path -split '/')[-1] } }
            throw "unexpected $method"
        }
    }

    It 'off: no API calls, no logs, no state written' {
        Mock Write-Host {}
        $st = NewState @('2026-12-05', 'BEAR')
        $r = Invoke-AggrFlipBe (NewCfg 'off') $st $null $Positions
        $r.Action | Should -Be 'OFF'
        $script:Calls.Count | Should -Be 0
        Should -Invoke Write-Host -Times 0 -Exactly
        $st.aggr_last_regime.date | Should -Be '2026-12-05'; $st.aggr_flip_be | Should -BeNullOrEmpty
        @(Skips).Count | Should -Be 0
        Should -Invoke Get-AggrConfirmedRegime -Times 0 -Exactly
    }
    It 'flag key missing: same as off' {
        $st = NewState @('2026-12-05', 'BEAR')
        (Invoke-AggrFlipBe (NewCfg $null) $st $null $Positions).Action | Should -Be 'OFF'
        $script:Calls.Count | Should -Be 0
    }
    It 'first run (no prior regime): remembers it, never a flip, no orders' {
        $st = NewState $null
        $r = Invoke-AggrFlipBe (NewCfg 'live') $st $null $Positions
        $r.Action | Should -Be 'FIRST_RUN'
        $st.aggr_last_regime.regime | Should -Be 'RANGING'; $st.aggr_last_regime.date | Should -Be '2026-12-08'
        $script:Calls.Count | Should -Be 0
    }
    It 'shadow: logs the move + skip record, NO PATCH/POST/DELETE' {
        $st = NewState @('2026-12-05', 'BEAR')
        $out = @(Invoke-AggrFlipBe (NewCfg 'shadow') $st $null $Positions 6>&1)
        $res = $out | Where-Object { $null -ne $_.PSObject.Properties['Action'] } | Select-Object -First 1
        @(Mutations).Count | Should -Be 0
        ($out | Out-String) | Should -Match '\[AGGR\]\[FLIP_BE\]\[SHADOW\] SOXX entry 170 stop 175->170\.00'
        $sk = @(Skips | Where-Object { $_.skip_reason -eq 'SHADOW_FLIP_BE' })
        @($sk | ForEach-Object sym) | Should -Contain 'SOXX'
        @($sk | ForEach-Object sym) | Should -Not -Contain 'GLD'
        ($sk | Where-Object sym -eq 'SOXX' | Select-Object -First 1).be_stop | Should -Be 170
        $res.Action | Should -Be 'FLIP'
        (@($res.Results) | Where-Object Sym -eq 'SOXX').Outcome | Should -Be 'SHADOW'
    }
    It 'shadow is idempotent: a second scan the same day logs nothing new' {
        $st = NewState @('2026-12-05', 'BEAR')
        $null = Invoke-AggrFlipBe (NewCfg 'shadow') $st $null $Positions
        $n = @(Skips).Count
        $r2 = Invoke-AggrFlipBe (NewCfg 'shadow') $st $null $Positions
        @(Skips).Count | Should -Be $n
        @($r2.Results).Count | Should -Be 0
        @(Mutations).Count | Should -Be 0
    }
    It 'live: PATCHes only the short whose stop is above entry, to the entry price' {
        $st = NewState @('2026-12-05', 'BEAR')
        $r = Invoke-AggrFlipBe (NewCfg 'live') $st $null $Positions
        $m = @(Mutations)
        $m.Count | Should -Be 1
        $m[0].Method | Should -Be 'PATCH'; $m[0].Path | Should -Be '/v2/orders/soxx-stop'
        $m[0].Body.stop_price | Should -Be '170.00'
        $m[0].Body.Keys.Count | Should -Be 1
        (@($r.Results) | Where-Object Sym -eq 'SOXX').Outcome | Should -Be 'MOVED'
        (@($r.Results) | Where-Object Sym -eq 'GLD').Outcome | Should -Be 'ALREADY_TIGHT'
        (@($r.Results) | Where-Object Sym -eq 'UNH').Outcome | Should -Be 'UNDERWATER'
        @(Skips | ForEach-Object skip_reason) | Should -Contain 'FLIP_BE_MOVED'
        @(Skips | ForEach-Object skip_reason) | Should -Contain 'FLIP_BE_UNDERWATER'
        $st.aggr_last_regime.regime | Should -Be 'RANGING'
    }
    It 'live never loosens: longs, unowned shorts and stops already at/below entry are never PATCHed' {
        $null = Invoke-AggrFlipBe (NewCfg 'live') (NewState @('2026-12-05', 'BEAR')) $null $Positions
        $paths = @(Mutations | ForEach-Object Path)
        $paths | Should -Not -Contain '/v2/orders/gld-stop'
        $paths | Should -Not -Contain '/v2/orders/abbv-stop'
        $paths | Should -Not -Contain '/v2/orders/hd-stop'
        $paths | Should -Not -Contain '/v2/orders/unh-stop'
        foreach ($c in @(Mutations)) {
            $o = $script:Orders | Where-Object { $_.id -eq ($c.Path -split '/')[-1] }
            [double]$c.Body.stop_price | Should -BeLessThan ([double]$o.stop_price)
        }
    }
    It 'live is idempotent: acts once per flip event' {
        $st = NewState @('2026-12-05', 'BEAR')
        $null = Invoke-AggrFlipBe (NewCfg 'live') $st $null $Positions
        $null = Invoke-AggrFlipBe (NewCfg 'live') $st $null $Positions
        $null = Invoke-AggrFlipBe (NewCfg 'live') $st $null $Positions
        @(Mutations).Count | Should -Be 1
    }
    It 'dry_run=true forces shadow even when mode is live' {
        $r = Invoke-AggrFlipBe (NewCfg 'live' $true) (NewState @('2026-12-05', 'BEAR')) $null $Positions
        $r.Mode | Should -Be 'shadow'
        @(Mutations).Count | Should -Be 0
    }
    It 'only BEAR -> non-BEAR transitions fire: <from> -> <to> = <fires>' -ForEach @(
        @{ from = 'BEAR'; to = 'RANGING'; fires = $true }, @{ from = 'BEAR'; to = 'NEUTRAL'; fires = $true }, @{ from = 'BEAR'; to = 'BULL'; fires = $true },
        @{ from = 'BEAR'; to = 'BEAR'; fires = $false }, @{ from = 'BULL'; to = 'BEAR'; fires = $false }, @{ from = 'RANGING'; to = 'NEUTRAL'; fires = $false },
        @{ from = 'NEUTRAL'; to = 'RANGING'; fires = $false }, @{ from = 'BULL'; to = 'RANGING'; fires = $false }) {
        $script:CurReg = [pscustomobject]@{ Date = '2026-12-08'; Regime = $to }
        $st = NewState @('2026-12-05', $from)
        $r = Invoke-AggrFlipBe (NewCfg 'live') $st $null $Positions
        ($r.Action -eq 'FLIP') | Should -Be $fires
        (@(Mutations).Count -gt 0) | Should -Be $fires
        $st.aggr_last_regime.regime | Should -Be $to
    }
    It 'same confirmed close as last time (intraday re-scan): no flip even if stored regime differs' {
        $st = NewState @('2026-12-08', 'BEAR')
        $r = Invoke-AggrFlipBe (NewCfg 'live') $st $null $Positions
        $r.Action | Should -Be 'NO_FLIP'; @(Mutations).Count | Should -Be 0
    }
    It 'regime unavailable: no action, last regime unchanged' {
        $script:CurReg = $null
        $st = NewState @('2026-12-05', 'BEAR')
        $r = Invoke-AggrFlipBe (NewCfg 'live') $st $null $Positions
        $r.Action | Should -Be 'NO_DATA'
        $script:Calls.Count | Should -Be 0
        $st.aggr_last_regime.regime | Should -Be 'BEAR'; $st.aggr_last_regime.date | Should -Be '2026-12-05'
    }
    It 'ownership read fails: no action, last regime unchanged; next scan (API back) acts' {
        $script:Owned = $null
        $st = NewState @('2026-12-05', 'BEAR')
        $r = Invoke-AggrFlipBe (NewCfg 'live') $st $null $Positions
        $r.Action | Should -Be 'OWNERSHIP_UNAVAILABLE'
        @(Mutations).Count | Should -Be 0
        $st.aggr_last_regime.regime | Should -Be 'BEAR'
        $script:Owned = @{ SOXX = $true }
        $r2 = Invoke-AggrFlipBe (NewCfg 'live') $st $null $Positions
        $r2.Action | Should -Be 'FLIP'; @(Mutations).Count | Should -Be 1
    }
    It 'stop leg read empty/failed: symbol not touched, retried next scan' {
        $saved = $script:Orders; $script:Orders = @()
        $st = NewState @('2026-12-05', 'BEAR')
        $r = Invoke-AggrFlipBe (NewCfg 'live') $st $null @((Pos 'SOXX' 'short' 170.0 155.0 58))
        (@($r.Results) | Where-Object Sym -eq 'SOXX').Outcome | Should -Be 'NO_STOP'
        @(Mutations).Count | Should -Be 0
        $script:Orders = $saved
        $null = Invoke-AggrFlipBe (NewCfg 'live') $st $null @((Pos 'SOXX' 'short' 170.0 155.0 58))
        @(Mutations).Count | Should -Be 1
    }
    It 'PATCH failure: logged, existing stop kept, retried the same day; not retried the next day' {
        $script:PatchFail = $true
        $st = NewState @('2026-12-05', 'BEAR')
        $r = Invoke-AggrFlipBe (NewCfg 'live') $st $null $Positions
        (@($r.Results) | Where-Object Sym -eq 'SOXX').Outcome | Should -Be 'PATCH_FAILED'
        @(Skips | ForEach-Object skip_reason) | Should -Contain 'FLIP_BE_PATCH_FAILED'
        $script:PatchFail = $false
        $null = Invoke-AggrFlipBe (NewCfg 'live') $st $null $Positions
        @(Mutations).Count | Should -Be 2         # failed try + successful retry
        # A fresh failing event, then the next ET day: the stale event is not acted on.
        $script:PatchFail = $true; $script:Calls = @()
        $st2 = NewState @('2026-12-05', 'BEAR')
        $null = Invoke-AggrFlipBe (NewCfg 'live') $st2 $null $Positions
        Mock Get-EasternTime { [datetime]'2026-12-10T10:00:00' }
        $script:CurReg = [pscustomobject]@{ Date = '2026-12-09'; Regime = 'RANGING' }
        $script:PatchFail = $false; $script:Calls = @()
        $r3 = Invoke-AggrFlipBe (NewCfg 'live') $st2 $null $Positions
        $r3.Action | Should -Be 'NO_FLIP'; @(Mutations).Count | Should -Be 0
    }
    It 'state survives a JSON round trip (Save-State) and stays idempotent' {
        $st = NewState @('2026-12-05', 'BEAR')
        $null = Invoke-AggrFlipBe (NewCfg 'live') $st $null $Positions
        $st2 = $st | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $null = Invoke-AggrFlipBe (NewCfg 'live') $st2 $null $Positions
        @(Mutations).Count | Should -Be 1
    }
}

Describe 'Invoke-AggrCycle wiring' {
    It 'off: cycle runs exactly as before (FLIP_BE makes no calls)' {
        Mock Invoke-AggrManage {}
        Mock Invoke-AggrEntries {}
        Mock Update-AggrShadowBook {}
        Mock Get-AggrOwnedSymbols { throw 'should not be called' }
        Mock Write-Host {}
        $c = NewCfg 'off'
        $st = NewState $null
        Invoke-AggrCycle $c $st $null $null 100000 200000 @() @() @{} $false
        Should -Invoke Get-AggrOwnedSymbols -Times 0 -Exactly
        Should -Invoke Write-Host -ParameterFilter { "$Object" -match 'FLIP_BE' } -Times 0 -Exactly
        $st.aggr_last_regime | Should -BeNullOrEmpty
    }
    It 'a FLIP_BE error never breaks the cycle' {
        Mock Invoke-AggrManage {}
        Mock Invoke-AggrEntries {}
        Mock Invoke-AggrFlipBe { throw 'boom' }
        Mock Write-Host {}
        { Invoke-AggrCycle (NewCfg 'live') (NewState $null) $null $null 100000 200000 @() @() @{} $true } | Should -Not -Throw
        Should -Invoke Invoke-AggrEntries -Times 1 -Exactly
    }
}

Describe 'RANGING-long shadow block (entries proceed unchanged)' {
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
        $script:C = $Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json; $script:C.aggr.dry_run = $true; $script:C.adaptive_sizing = $false
        $script:C.aggr.net_exposure_cap_enabled = $false; $script:C.aggr.call_enabled = $false
        $script:C.aggr.short_entry_mode = 'live'   # RANGING-long tests; shipped short default is shadow
        $script:Ranging = [pscustomobject]@{ Regime = 'RANGING'; SizeMult = 0.6; VixMult = 1.0; VIX = 20.0 }
        $script:Bull = [pscustomobject]@{ Regime = 'BULL'; SizeMult = 1.0; VixMult = 1.0; VIX = 20.0 }
    }
    function script:RunE($cfg, $regime, [string[]]$watch) {
        $script:AggrSkipJournal = Join-Path $TestDrive ("skips_{0}.jsonl" -f [guid]::NewGuid())
        $st = [pscustomobject]@{ losses = 0; equity_at_open = 100000.0; active_watchlist = @() }
        Initialize-AggrState $st; $st.aggr_watchlist = $watch
        $script:Out = Invoke-AggrEntries $cfg $st $regime @() 100000.0 200000 @() @() @{} 6>&1 | Out-String
        return @(Get-Content $script:AggrSkipJournal | ForEach-Object { $_ | ConvertFrom-Json })
    }
    It 'shadow: RANGING long logs "would block" + skip record, and still enters with the same size' {
        $base = (RunE (& { $c = $C | ConvertTo-Json -Depth 8 | ConvertFrom-Json; $c.aggr.ranging_long_block_mode = 'off'; $c }) $Ranging @('LNG')) | Where-Object { $_.sym -eq 'LNG' -and $_.skip_reason -eq 'DRYRUN_ENTERED' }
        $l = RunE $C $Ranging @('LNG')
        $script:Out | Should -Match '\[AGGR\]\[RANGING-LONG\]\[SHADOW\] would block LNG PULLBK'
        $sh = $l | Where-Object skip_reason -eq 'SHADOW_RANGING_LONG_BLOCK'
        $sh.sym | Should -Be 'LNG'; $sh.setup | Should -Be 'PULLBK'; $sh.regime | Should -Be 'RANGING'
        $e = $l | Where-Object { $_.sym -eq 'LNG' -and $_.skip_reason -eq 'DRYRUN_ENTERED' }
        $e | Should -Not -BeNullOrEmpty
        $e.shadow_ranging_block | Should -BeTrue
        [int]$e.payload.qty | Should -Be ([int]$base.payload.qty)
    }
    It 'off: no shadow log, no record, no tag' {
        $C.aggr.ranging_long_block_mode = 'off'
        $l = RunE $C $Ranging @('LNG')
        $script:Out | Should -Not -Match 'RANGING-LONG'
        @($l | Where-Object skip_reason -eq 'SHADOW_RANGING_LONG_BLOCK').Count | Should -Be 0
        ($l | Where-Object skip_reason -eq 'DRYRUN_ENTERED').PSObject.Properties.Name | Should -Not -Contain 'shadow_ranging_block'
    }
    It 'key missing: same as off' {
        $C.aggr.PSObject.Properties.Remove('ranging_long_block_mode')
        $l = RunE $C $Ranging @('LNG')
        @($l | Where-Object skip_reason -eq 'SHADOW_RANGING_LONG_BLOCK').Count | Should -Be 0
    }
    It 'only longs in RANGING: a RANGING short and a BULL long are not flagged' {
        $l = RunE $C $Ranging @('SHT')
        @($l | Where-Object skip_reason -eq 'SHADOW_RANGING_LONG_BLOCK').Count | Should -Be 0
        $l2 = RunE $C $Bull @('LNG')
        @($l2 | Where-Object skip_reason -eq 'SHADOW_RANGING_LONG_BLOCK').Count | Should -Be 0
        ($l2 | Where-Object skip_reason -eq 'DRYRUN_ENTERED').sym | Should -Be 'LNG'
    }
    It 'live path: order is POSTed as normal and the journal row is tagged shadow_ranging_block=true' {
        $script:Posted = @()
        Mock Invoke-AlpacaApi { param($cfg, $method, $path, $body) if ($method -eq 'POST') { $script:Posted += $body; return [pscustomobject]@{ id = 'x' } }; if ($method -ne 'GET') { throw "unexpected $method" }; return @() }
        Mock Get-AggrOwnedSymbols { @{} }
        if (Test-Path $JournalPath) { Remove-Item $JournalPath }
        $C.aggr.dry_run = $false
        $l = RunE $C $Ranging @('LNG')
        $script:Posted.Count | Should -Be 1
        ($l | Where-Object { $_.sym -eq 'LNG' -and $_.skip_reason -eq 'ENTERED' }).shadow_ranging_block | Should -BeTrue
        $row = @((Load-Journal).open) | Where-Object symbol -eq 'LNG'
        $row.shadow_ranging_block | Should -BeTrue
    }
}
