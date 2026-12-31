# tests/net_exposure_cap.Tests.ps1 -- Pester 5. Net same-direction exposure cap (approved 2026-12-01). No network.
# A new AGSW stock entry may not push net exposure (long MV - short MV, positions + pending entry orders)
# beyond aggr.net_exposure_cap_pct (40) of equity in its own direction: sized down to fit, blocked if no share fits.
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
    $script:Bear = [pscustomobject]@{ Regime = 'BEAR'; SizeMult = 0.75; VixMult = 1.0; VIX = 20.0 }
    $script:EQ = 100000.0
    function script:Pos([string]$sym, [string]$side, [double]$mv) { [pscustomobject]@{ symbol = $sym; side = $side; asset_class = 'us_equity'; market_value = $(if ($side -eq 'short') { -$mv } else { $mv }); qty = 1; current_price = $mv } }
    function script:Ord([string]$sym, [string]$side, [double]$qty, [double]$px, [string]$status = 'new', [double]$filled = 0) {
        [pscustomobject]@{ symbol = $sym; side = $side; qty = $qty; filled_qty = $filled; limit_price = $px; status = $status; asset_class = 'us_equity'; order_class = 'bracket' }
    }
    function script:RunEntries($cfg, $regime, [string[]]$watch, $shadow = @()) {
        $script:AggrSkipJournal = Join-Path $TestDrive ("skips_{0}.jsonl" -f [guid]::NewGuid())
        $st = [pscustomobject]@{ losses = 0; equity_at_open = 100000.0; active_watchlist = @() }
        Initialize-AggrState $st; $st.aggr_watchlist = $watch; $st.aggr_shadow_open = @($shadow)
        Invoke-AggrEntries $cfg $st $regime @() 100000.0 200000 @() @() @{}
        return @(Get-Content $script:AggrSkipJournal | ForEach-Object { $_ | ConvertFrom-Json })
    }
    function script:Sh([string]$sym, [string]$side, [double]$qty, [double]$entry) { New-AggrShadow $sym 'stock' $side $entry ($entry * 1.04) $null ([int]$qty) 100.0 '2026-12-01T15:00:00Z' }
}

Describe 'Config' {
    It 'ships enabled at 40' { $A.net_exposure_cap_enabled | Should -BeTrue; [double]$A.net_exposure_cap_pct | Should -Be 40 }
    It 'Get-AggrNetCapCfg: absent keys => OFF (default 40)' {
        $c = Get-AggrNetCapCfg ([pscustomobject]@{ conf_floor_bull = 70 }); $c.Enabled | Should -BeFalse; $c.CapPct | Should -Be 40
        (Get-AggrNetCapCfg $null).Enabled | Should -BeFalse
    }
    It 'cap pct is configurable; non-positive falls back to 40' {
        (Get-AggrNetCapCfg ([pscustomobject]@{ net_exposure_cap_enabled = $true; net_exposure_cap_pct = 50 })).CapPct | Should -Be 50
        (Get-AggrNetCapCfg ([pscustomobject]@{ net_exposure_cap_enabled = $true; net_exposure_cap_pct = 0 })).CapPct | Should -Be 40
    }
}

Describe 'Get-AggrNetExposure' {
    It 'long minus short from positions; options ignored' {
        $opt = [pscustomobject]@{ symbol = 'X260116C00100000'; side = 'long'; asset_class = 'us_option'; market_value = 9999 }
        $e = Get-AggrNetExposure @((Pos 'A' 'long' 20000), (Pos 'B' 'short' 70000), (Pos 'C' 'short' 5000), $opt) @()
        $e.Long | Should -Be 20000; $e.Short | Should -Be 75000; $e.Net | Should -Be -55000
    }
    It 'pending entry orders are counted (limit x qty), per side' {
        $e = Get-AggrNetExposure @((Pos 'B' 'short' 30000)) @((Ord 'S1' 'sell' 100 50), (Ord 'L1' 'buy' 40 100))
        $e.PendingShort | Should -Be 5000; $e.PendingLong | Should -Be 4000; $e.Net | Should -Be (4000 - 35000)
    }
    It 'partially filled entry counts only the remaining qty (filled part is already in positions)' {
        $e = Get-AggrNetExposure @((Pos 'S1' 'short' 2500)) @((Ord 'S1' 'sell' 100 50 'partially_filled' 50))
        $e.PendingShort | Should -Be 2500; $e.Short | Should -Be 5000
    }
    It 'exit orders on held names, filled/canceled orders and option orders are not exposure' {
        $o = @((Ord 'B' 'buy' 100 50), (Ord 'S9' 'sell' 100 50 'filled' 100), (Ord 'S8' 'sell' 100 50 'canceled'),
               ([pscustomobject]@{ symbol = 'X260116C00100000'; side = 'buy'; qty = 1; filled_qty = 0; limit_price = 3; status = 'new'; asset_class = 'us_option' }))
        $e = Get-AggrNetExposure @((Pos 'B' 'short' 10000)) $o      # buy on a held short = cover/exit
        $e.PendingLong | Should -Be 0; $e.PendingShort | Should -Be 0; $e.Net | Should -Be -10000
    }
    It 'null orders (API error or empty list) / null positions => zero pending, no throw' {
        (Get-AggrNetExposure @((Pos 'A' 'long' 1000)) $null).Net | Should -Be 1000
        (Get-AggrNetExposure $null $null).Net | Should -Be 0
    }
    It 'falls back to qty x price when market_value is missing' {
        $p = [pscustomobject]@{ symbol = 'Z'; side = 'short'; asset_class = 'us_equity'; qty = '-10'; current_price = '50' }
        (Get-AggrNetExposure @($p) @()).Short | Should -Be 500
    }
}

Describe 'Get-AggrNetCapDecision' {
    BeforeAll { $script:On = [pscustomobject]@{ net_exposure_cap_enabled = $true; net_exposure_cap_pct = 40 } }
    It 'disabled => no-op (OFF, shares untouched) even when hugely over the cap' {
        $off = [pscustomobject]@{ net_exposure_cap_enabled = $false; net_exposure_cap_pct = 40 }
        $d = Get-AggrNetCapDecision $off -90000 $EQ 'sell' 50 500
        $d.Action | Should -Be 'OFF'; $d.Shares | Should -Be 500
        (Get-AggrNetCapDecision ([pscustomobject]@{}) -90000 $EQ 'sell' 50 500).Action | Should -Be 'OFF'
    }
    It 'BLOCK a short when net short is already over the cap (-73% vs 40%)' {
        $d = Get-AggrNetCapDecision $On -73000 $EQ 'sell' 100 20
        $d.Action | Should -Be 'BLOCK'; $d.Shares | Should -Be 0; $d.NetPct | Should -Be -73
    }
    It 'BLOCK a long when net long is already over the cap' {
        (Get-AggrNetCapDecision $On 45000 $EQ 'buy' 100 20).Action | Should -Be 'BLOCK'
    }
    It 'opposite direction stays allowed (a buy while 73% net short; a short while net long)' {
        $d = Get-AggrNetCapDecision $On -73000 $EQ 'buy' 100 200
        $d.Action | Should -Be 'ALLOW'; $d.Shares | Should -Be 200
        (Get-AggrNetCapDecision $On 60000 $EQ 'sell' 100 200).Action | Should -Be 'ALLOW'
    }
    It 'edge: a short landing EXACTLY at -40% is allowed; one share more is not' {
        $d = Get-AggrNetCapDecision $On -30000 $EQ 'sell' 100 100           # -30k - 10k = -40k = cap
        $d.Action | Should -Be 'ALLOW'; $d.Shares | Should -Be 100
        $d2 = Get-AggrNetCapDecision $On -30000 $EQ 'sell' 100 101
        $d2.Action | Should -Be 'SIZE_DOWN'; $d2.Shares | Should -Be 100
    }
    It 'edge: already exactly at the cap => BLOCK same direction' {
        (Get-AggrNetCapDecision $On -40000 $EQ 'sell' 100 1).Action | Should -Be 'BLOCK'
        (Get-AggrNetCapDecision $On 40000 $EQ 'buy' 100 1).Action | Should -Be 'BLOCK'
    }
    It 'SIZE_DOWN to the room that remains (backtested rule), floored to whole shares' {
        $d = Get-AggrNetCapDecision $On -35000 $EQ 'sell' 33 400          # room 5000 -> 151 sh
        $d.Action | Should -Be 'SIZE_DOWN'; $d.Shares | Should -Be 151
    }
    It 'a position that does not fit even one share is BLOCKED (no zero-share orders)' {
        (Get-AggrNetCapDecision $On -39950 $EQ 'sell' 100 5).Action | Should -Be 'BLOCK'
    }
    It 'fail-open when exposure or equity is unavailable' {
        (Get-AggrNetCapDecision $On $null $EQ 'sell' 100 5).Action | Should -Be 'UNAVAILABLE'
        $d = Get-AggrNetCapDecision $On -90000 0 'sell' 100 5; $d.Action | Should -Be 'UNAVAILABLE'; $d.Shares | Should -Be 5
    }
    It 'pending orders push the decision over the cap' {
        $net = (Get-AggrNetExposure @((Pos 'B' 'short' 30000)) @((Ord 'S1' 'sell' 100 100))).Net   # -30k -10k pending = -40k
        $net | Should -Be -40000
        (Get-AggrNetCapDecision $On $net $EQ 'sell' 100 10).Action | Should -Be 'BLOCK'
        (Get-AggrNetCapDecision $On (-30000) $EQ 'sell' 100 10).Action | Should -Be 'ALLOW'       # without the pending order
    }
}

Describe 'Invoke-AggrEntries with the cap (dry run: shadow book, no orders)' {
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
        Mock Get-SwingBestSignal {
            param($cfg, $symbol, $dailyBars, $swingRegime)
            if ($symbol -eq 'SHT') { return [pscustomobject]@{ Strategy = 'BRKDN'; Side = 'sell'; Entry = 100; Stop = 104; Confidence = 90; Reason = 't' } }
            if ($symbol -eq 'LNG') { return [pscustomobject]@{ Strategy = 'PULLBK'; Side = 'buy'; Entry = 100; Stop = 96; Confidence = 90; Reason = 't' } }
            return $null
        }
        $script:C = $Cfg | ConvertTo-Json -Depth 6 | ConvertFrom-Json; $script:C.aggr.dry_run = $true; $script:C.adaptive_sizing = $false
        $script:C.aggr.short_entry_mode = 'live'   # cap path under test; shipped default is shadow
    }
    It 'net short over the cap: new short is blocked (NET_CAP) and logged, nothing sent' {
        $l = RunEntries $C $Bear @('SHT') @((Sh 'AAA' 'sell' 500 100), (Sh 'BBB' 'sell' 230 100))    # -73k = -73%
        $r = $l | Where-Object sym -eq 'SHT'
        $r.skip_reason | Should -Be 'NET_CAP'; $r.net_cap.action | Should -Be 'BLOCK'; $r.net_cap.net_pct | Should -Be -73
        Should -Invoke Invoke-AlpacaApi -ParameterFilter { $method -ne 'GET' } -Times 0 -Exactly
    }
    It 'net short over the cap: a long (reduces net) still enters, untouched size' {
        $l = RunEntries $C $Bear @('LNG') @((Sh 'AAA' 'sell' 730 100))
        $r = $l | Where-Object sym -eq 'LNG'
        $r.skip_reason | Should -Be 'DRYRUN_ENTERED'; $r.net_cap.action | Should -Be 'ALLOW'
        $r.net_cap.shares_after | Should -Be $r.net_cap.shares_before
    }
    It 'room left: short is sized DOWN to the room, risk recomputed' {
        $l = RunEntries $C $Bear @('SHT') @((Sh 'AAA' 'sell' 380 100))     # -38k, room 2k => 20 sh @100
        $r = $l | Where-Object sym -eq 'SHT'
        $r.skip_reason | Should -Be 'DRYRUN_ENTERED'; $r.net_cap.action | Should -Be 'SIZE_DOWN'
        [int]$r.net_cap.shares_after | Should -Be 20; [int]$r.payload.qty | Should -Be 20
        [double]$r.risk_usd | Should -Be 80
    }
    It 'flag off: identical to today (no net_cap field, short enters at full size)' {
        $C.aggr.net_exposure_cap_enabled = $false
        $l = RunEntries $C $Bear @('SHT') @((Sh 'AAA' 'sell' 730 100))
        $r = $l | Where-Object sym -eq 'SHT'
        $r.skip_reason | Should -Be 'DRYRUN_ENTERED'; $r.PSObject.Properties.Name | Should -Not -Contain 'net_cap'
    }
    It 'flag key missing: identical to today' {
        $C.aggr.PSObject.Properties.Remove('net_exposure_cap_enabled')
        $l = RunEntries $C $Bear @('SHT') @((Sh 'AAA' 'sell' 730 100))
        ($l | Where-Object sym -eq 'SHT').skip_reason | Should -Be 'DRYRUN_ENTERED'
    }
    It 'empty book: allowed at full size' {
        $r = (RunEntries $C $Bear @('SHT') @()) | Where-Object sym -eq 'SHT'
        $r.skip_reason | Should -Be 'DRYRUN_ENTERED'; $r.net_cap.action | Should -Be 'ALLOW'
    }
}

Describe 'Invoke-AggrEntries live path: positions + PENDING entry orders are counted (mocked API, no real orders)' {
    BeforeEach {
        $script:Posted = @()
        Mock Invoke-AlpacaApi {
            param($cfg,$method,$path,$body)
            if ($method -eq 'POST') { $script:Posted += $body; return [pscustomobject]@{ id = 'x' } }
            if ($path -like '*nested=true*') { return @($script:OpenOrders) }
            return @()
        }
        Mock Get-EasternTime { [datetime]'2026-12-02T11:00:00' }
        Mock Get-TickerMemoryInfo { $null }
        Mock Test-EarningsBlackout { $false }
        Mock Get-RelativeStrength { -4.0 }
        Mock Get-AggrOpusUnderlyings { @{} }
        Mock Get-AggrOwnedSymbols { @{} }
        Mock Get-VIXPriorClose { [pscustomobject]@{ Close = 20.0; Date = '2026-12-01' } }
        Mock Get-DailyBars { @(1..80 | ForEach-Object { [pscustomobject]@{ Close = 100 } }) }
        Mock Add-JournalEntry { }
        Mock Update-SignalForLivePrice { param($cfg, $symbol, $dailyBars, $regimeName, $spyBars, $signal) [pscustomobject]@{ Action = 'OK'; Signal = $signal } }
        Mock Get-SwingBestSignal { [pscustomobject]@{ Strategy = 'BRKDN'; Side = 'sell'; Entry = 100; Stop = 104; Confidence = 90; Reason = 't' } }
        $script:C = $Cfg | ConvertTo-Json -Depth 6 | ConvertFrom-Json; $script:C.aggr.dry_run = $false; $script:C.adaptive_sizing = $false
        $script:C.aggr.short_entry_mode = 'live'   # cap path under test; shipped default is shadow
        $script:Held = @((Pos 'AAA' 'short' 30000))
    }
    function script:RunLive($cfg, $watch) {
        $script:AggrSkipJournal = Join-Path $TestDrive ("skips_{0}.jsonl" -f [guid]::NewGuid())
        $st = [pscustomobject]@{ losses = 0; equity_at_open = 100000.0; active_watchlist = @() }
        Initialize-AggrState $st; $st.aggr_watchlist = $watch
        Mock Get-LiveExitLegs { [pscustomobject]@{ stop = 104; target = 80 } }
        Invoke-AggrEntries $cfg $st $Bear @() 100000.0 200000 $script:Held $script:Held @{}
        return @(Get-Content $script:AggrSkipJournal | ForEach-Object { $_ | ConvertFrom-Json })
    }
    It 'pending short entry order (limit x qty) tips the book over the cap => new short blocked, no POST' {
        $script:OpenOrders = @((Ord 'PEND' 'sell' 100 100))        # -30k held, -10k pending = -40% => at cap
        $r = (RunLive $C @('SHT')) | Where-Object sym -eq 'SHT'
        $r.skip_reason | Should -Be 'NET_CAP'; $r.net_cap.net_pct | Should -Be -40
        $script:Posted.Count | Should -Be 0
    }
    It 'same book WITHOUT the pending order: short is allowed and POSTed (sized to the room)' {
        $script:OpenOrders = @()
        $r = (RunLive $C @('SHT')) | Where-Object sym -eq 'SHT'
        $r.skip_reason | Should -Be 'ENTERED'; $r.net_cap.net_pct | Should -Be -30
        $script:Posted.Count | Should -Be 1
        [int]$script:Posted[0].qty | Should -BeLessOrEqual 100       # room = 10k @100
    }
}
