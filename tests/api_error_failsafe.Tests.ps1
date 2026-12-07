# tests/api_error_failsafe.Tests.ps1 -- Pester 5. Reproduces the 2026-12-07 incident:
# SSL errors on GET /v2/account and /v2/positions read as equity $0 and zero
# positions; the scan then canceled every held bracket as a "stale entry",
# orphaned the journal, and latched the DD halt. A failed per-symbol ownership
# lookup also made held OXY look foreign (journal orphan at 17:38Z, protective
# stop canceled at 19:22Z). Every failure path below must now act on NOTHING.
# No network, no real journal.
BeforeAll {
    $script:Root = Split-Path -Parent $PSScriptRoot
    . (Join-Path $script:Root 'alpaca_client.ps1')
    . (Join-Path $script:Root 'alpaca_indicators.ps1')
    . (Join-Path $script:Root 'alpaca_swing_signals.ps1')
    . (Join-Path $script:Root 'alpaca_risk.ps1')
    . (Join-Path $script:Root 'alpaca_screener.ps1')
    . (Join-Path $script:Root 'alpaca_earnings.ps1')
    . (Join-Path $script:Root 'alpaca_journal.ps1')
    . (Join-Path $script:Root 'alpaca_swing_aggr.ps1')
    $JournalPath = Join-Path $TestDrive 'journal.json'          # never the real journal
    $script:Cfg = Get-Content (Join-Path $script:Root 'alpaca_config.json') -Raw | ConvertFrom-Json
    $script:A = $script:Cfg.aggr
    $script:BotAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Root 'alpaca_bot.ps1'), [ref]$null, [ref]$null)
    foreach ($fn in $script:BotAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $n.Name -in @('Cancel-StaleEntries','Test-EntryCancelConfirmed','Get-MyOpenSymbols','Cancel-ForeignManagementOrders','Test-SymbolHasOurEntry',
                          'Protect-NakedAggrPositions','New-ProtectiveStop','Get-StopLegForPosition') }, $true)) {
        . ([scriptblock]::Create($fn.Extent.Text))
    }
    $script:SslMsg = 'The SSL connection could not be established, see inner exception.'
    function HeldPos($sym, $side, $qty, $upl = '100') {
        [pscustomobject]@{ symbol = $sym; asset_class = 'us_equity'; side = $side; qty = "$qty"; avg_entry_price = '100'; current_price = '95'; unrealized_pl = $upl }
    }
    # A filled bracket's live leg as Alpaca lists it under status=open: class bracket, filled_qty 0, no legs.
    function LiveLeg($sym, $id, $type, $created) {
        [pscustomobject]@{ id = $id; symbol = $sym; order_class = 'bracket'; type = $type; side = 'buy'; status = $(if ($type -eq 'stop') { 'held' } else { 'new' })
                           filled_qty = '0'; created_at = $created; legs = $null }
    }
    function Seed-Journal {
        $j = [pscustomobject]@{ open = @(
                [pscustomobject]@{ opened_at = '2026-11-12T15:00:55Z'; symbol = 'GLD';  strategy = 'BRKDN';  side = 'sell'; entry = 354.6;  stop = 368.25; qty = 64;  risk_usd = 873.6 }
                [pscustomobject]@{ opened_at = '2026-11-17T15:10:30Z'; symbol = 'OXY';  strategy = 'RALLYF'; side = 'sell'; entry = 57.63;  stop = 59.78;  qty = 410; risk_usd = 881.5 } )
            closed = @(); orphaned = @() }
        Save-Journal $j
    }
}

Describe 'Invoke-AlpacaApi: error vs empty result' {
    It 'an SSL failure returns $null AND sets the failure flag' {
        Mock Invoke-RestMethod { throw [System.Net.Http.HttpRequestException]::new($script:SslMsg) }
        Invoke-AlpacaApi $Cfg 'GET' '/v2/positions' | Should -BeNullOrEmpty
        Test-AlpacaLastCallFailed | Should -BeTrue
        (Get-AlpacaLastError).Path | Should -Be '/v2/positions'
    }
    It 'an empty list returns $null too, but the flag is clear' {
        Mock Invoke-RestMethod { return ,@() }
        Invoke-AlpacaApi $Cfg 'GET' '/v2/positions' | Should -BeNullOrEmpty
        Test-AlpacaLastCallFailed | Should -BeFalse
    }
    It 'the flag resets on the next successful call' {
        Mock Invoke-RestMethod { throw 'boom' }
        $null = Invoke-AlpacaApi $Cfg 'GET' '/v2/account'
        Mock Invoke-RestMethod { [pscustomobject]@{ equity = '1' } }
        $null = Invoke-AlpacaApi $Cfg 'GET' '/v2/account'
        Test-AlpacaLastCallFailed | Should -BeFalse
    }
}

Describe 'Get-AccountSnapshot / Get-PositionsChecked' {
    It 'account SSL failure -> Ok = $false (equity is NOT trusted as 0)' {
        Mock Invoke-RestMethod { throw $script:SslMsg }
        $a = Get-AccountSnapshot $Cfg
        $a.Ok | Should -BeFalse; $a.Reason | Should -Match 'failed'
    }
    It 'equity 0 reported -> Ok = $false' {
        Mock Invoke-RestMethod { [pscustomobject]@{ equity = '0'; buying_power = '0' } }
        (Get-AccountSnapshot $Cfg).Ok | Should -BeFalse
    }
    It 'normal account -> Ok with equity' {
        Mock Invoke-RestMethod { [pscustomobject]@{ equity = '102223.10'; buying_power = '243000' } }
        $a = Get-AccountSnapshot $Cfg
        $a.Ok | Should -BeTrue; $a.Equity | Should -Be 102223.10
    }
    It 'positions SSL failure -> $null (unknown), not an empty book' {
        Mock Invoke-RestMethod { throw $script:SslMsg }
        Get-PositionsChecked $Cfg | Should -Be $null
    }
    It 'genuinely flat account -> empty array (not $null)' {
        Mock Invoke-RestMethod { return ,@() }
        $p = Get-PositionsChecked $Cfg
        ($null -eq $p) | Should -BeFalse; @($p).Count | Should -Be 0
    }
    It 'held positions come back as an array' {
        Mock Invoke-RestMethod { return ,@((HeldPos 'GLD' 'short' -64)) }
        @(Get-PositionsChecked $Cfg).Count | Should -Be 1
    }
}

Describe 'Run-Scan fail-safe ordering (static)' {
    BeforeAll {
        $fn = $script:BotAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Run-Scan' }, $true)
        $script:Src = $fn.Extent.Text
        function Pos([string]$needle) { $i = $script:Src.IndexOf($needle); if ($i -lt 0) { throw "not found: $needle" }; $i }
    }
    It 'account guard returns before any destructive step' {
        $guard = Pos 'if (-not $acct.Ok)'
        $guard | Should -BeLessThan (Pos 'Cancel-ForeignManagementOrders $cfg $mySymbols')
        $guard | Should -BeLessThan (Pos 'Reconcile-Journal $heldForJournal')
        $guard | Should -BeLessThan (Pos 'Cancel-StaleEntries $cfg $allPosSyms')
        $guard | Should -BeLessThan (Pos 'Invoke-AggrCycle $cfg')
    }
    It 'positions guard returns before foreign cancels, journal reconcile and stale-cancel' {
        $guard = Pos 'if ($null -eq $allPositions)'
        $guard | Should -BeLessThan (Pos 'Cancel-ForeignManagementOrders $cfg $mySymbols')
        $guard | Should -BeLessThan (Pos 'Reconcile-Journal $heldForJournal')
        $guard | Should -BeLessThan (Pos 'Cancel-StaleEntries $cfg $allPosSyms')
    }
    It 'Run-Scan no longer reads equity via Get-Equity (0 on failure)' {
        $script:Src | Should -Not -Match '\$equity\s*=\s*Get-Equity'
    }
}

Describe 'Cancel-StaleEntries: 2026-12-07 scenario' {
    BeforeEach { Mock Get-EasternTime { [datetime]'2026-12-07T13:00:00' } }
    It 'held positions unknown ($null) -> no API calls at all' {
        Mock Invoke-AlpacaApi { throw 'must not be called' }
        { Cancel-StaleEntries $Cfg $null } | Should -Not -Throw
        Should -Invoke Invoke-AlpacaApi -Times 0 -Exactly
    }
    It 'live legs of FILLED brackets (empty held list after an outage) are never canceled' {
        Mock Invoke-AlpacaApi { param($cfg, $method, $path, $body)
            if ($method -eq 'GET' -and $path -like '/v2/orders?status=open*') {
                return @( (LiveLeg 'GLD' 'g-tp' 'limit' '2026-11-12T15:00:55Z'), (LiveLeg 'GLD' 'g-sl' 'stop' '2026-11-12T15:00:55Z'),
                          (LiveLeg 'MSFT' 'm-tp' 'limit' '2026-12-03T15:13:44Z'), (LiveLeg 'MSFT' 'm-sl' 'stop' '2026-12-03T15:13:44Z') ) }
            return $null }
        Cancel-StaleEntries $Cfg @{}
        Should -Invoke Invoke-AlpacaApi -Times 0 -Exactly -ParameterFilter { $method -eq 'DELETE' }
    }
    It 'a parent listed as filled is never canceled' {
        Mock Invoke-AlpacaApi { param($cfg, $method, $path, $body)
            if ($method -eq 'GET' -and $path -like '/v2/orders?status=open*') {
                return @([pscustomobject]@{ id = 'p1'; symbol = 'BAC'; order_class = 'bracket'; status = 'filled'; filled_qty = '444'; created_at = '2026-12-03T14:54:13Z'
                                            legs = @((LiveLeg 'BAC' 'b-sl' 'stop' '2026-12-03T14:54:13Z')) }) }
            return $null }
        Cancel-StaleEntries $Cfg @{}
        Should -Invoke Invoke-AlpacaApi -Times 0 -Exactly -ParameterFilter { $method -eq 'DELETE' }
    }
    It 'parent shows 0 filled in the list but the pre-cancel re-read shows a partial fill -> not canceled' {
        Mock Invoke-AlpacaApi { param($cfg, $method, $path, $body)
            if ($method -eq 'GET' -and $path -like '/v2/orders?status=open*') {
                return @([pscustomobject]@{ id = 'p2'; symbol = 'ABBV'; order_class = 'bracket'; status = 'new'; filled_qty = '0'; created_at = '2026-12-02T15:14:50Z'
                                            legs = @((LiveLeg 'ABBV' 'a-sl' 'stop' '2026-12-02T15:14:50Z')) }) }
            if ($method -eq 'GET' -and $path -eq '/v2/orders/p2') { return [pscustomobject]@{ id = 'p2'; status = 'partially_filled'; filled_qty = '20' } }
            return $null }
        Cancel-StaleEntries $Cfg @{}
        Should -Invoke Invoke-AlpacaApi -Times 0 -Exactly -ParameterFilter { $method -eq 'DELETE' }
    }
    It 'pre-cancel re-read fails (SSL) -> not canceled' {
        Mock Invoke-AlpacaApi { param($cfg, $method, $path, $body)
            if ($method -eq 'GET' -and $path -like '/v2/orders?status=open*') {
                return @([pscustomobject]@{ id = 'p3'; symbol = 'RKT'; order_class = 'bracket'; status = 'new'; filled_qty = '0'; created_at = '2026-12-02T15:01:51Z'
                                            legs = @((LiveLeg 'RKT' 'r-sl' 'stop' '2026-12-02T15:01:51Z')) }) }
            return $null }
        Cancel-StaleEntries $Cfg @{}
        Should -Invoke Invoke-AlpacaApi -Times 0 -Exactly -ParameterFilter { $method -eq 'DELETE' }
    }
    It 'a genuinely unfilled prior-day parent is still canceled (feature preserved)' {
        Mock Invoke-AlpacaApi { param($cfg, $method, $path, $body)
            if ($method -eq 'GET' -and $path -like '/v2/orders?status=open*') {
                return @([pscustomobject]@{ id = 'p4'; symbol = 'XYZ'; order_class = 'bracket'; status = 'new'; filled_qty = '0'; created_at = '2026-12-04T15:00:00Z'
                                            legs = @((LiveLeg 'XYZ' 'x-sl' 'stop' '2026-12-04T15:00:00Z')) }) }
            if ($method -eq 'GET' -and $path -eq '/v2/orders/p4') { return [pscustomobject]@{ id = 'p4'; status = 'new'; filled_qty = '0' } }
            return $null }
        Mock Test-EntryCancelConfirmed { [pscustomobject]@{ Ok = $false; Reason = 'test' } }
        Cancel-StaleEntries $Cfg @{}
        Should -Invoke Invoke-AlpacaApi -Times 1 -Exactly -ParameterFilter { $method -eq 'DELETE' -and $path -eq '/v2/orders/p4' }
    }
}

Describe 'Reconcile-Journal: positions unknown' {
    BeforeEach { Seed-Journal }
    It '$null held list (positions call failed) orphans nothing' {
        Reconcile-Journal $null | Should -Be 0
        $j = Load-Journal
        @($j.open).Count | Should -Be 2; @($j.orphaned | Where-Object { $_ }).Count | Should -Be 0
    }
    It 'a confirmed held list still keeps held rows open' {
        Reconcile-Journal @('GLD','OXY') | Should -Be 0
        @((Load-Journal).open).Count | Should -Be 2
    }
    It 'a confirmed flat book (@()) still orphans old rows (feature preserved)' {
        Reconcile-Journal @() | Should -Be 2
    }
}

Describe 'Get-AggrDdState / halt latch: equity unavailable' {
    It 'equity 0 blocks entries this scan but is flagged Unavailable (not a real halt)' {
        $d = Get-AggrDdState 0 $A
        $d.Halted | Should -BeTrue; $d.Unavailable | Should -BeTrue; $d.Tier | Should -Be 'EQUITY_UNAVAILABLE'; $d.MaxPositions | Should -Be 0
    }
    It 'a real breach of the floor is not Unavailable' {
        $d = Get-AggrDdState 70000 $A
        $d.Halted | Should -BeTrue; $d.Unavailable | Should -BeFalse; $d.Tier | Should -Be 'HALT'
    }
    It 'already halted + equity 0 stays HALT' { (Get-AggrDdState 0 $A $true).Tier | Should -Be 'HALT' }

    Context 'Invoke-AggrEntries latch' {
        BeforeAll {
            function RunDd([double]$equity) {
                $cfg = $script:Cfg | ConvertTo-Json -Depth 8 | ConvertFrom-Json
                $cfg.aggr.dry_run = $true
                $script:AggrSkipJournal = Join-Path $TestDrive ([guid]::NewGuid().ToString() + '.jsonl')
                Mock Invoke-AlpacaApi { param($cfg, $method, $path, $body) if ($method -ne 'GET') { throw "LIVE CALL $method" }; return @() }
                Mock Get-AggrOpusUnderlyings { @{} }
                Mock Get-TickerMemoryInfo { $null }
                $st = [pscustomobject]@{ losses = 0; equity_at_open = 102000; active_watchlist = @() }
                Initialize-AggrState $st; $st.aggr_watchlist = @('ABBV'); $st.aggr_halted = $false
                Invoke-AggrEntries $cfg $st ([pscustomobject]@{ Regime = 'BEAR'; SizeMult = 1.0 }) @() $equity 0 @() @() @{}
                return $st
            }
        }
        It 'equity 0 (API error) does NOT latch aggr_halted' { (RunDd 0).aggr_halted | Should -BeFalse }
        It 'equity at/below the floor still latches (feature preserved)' { (RunDd 70000).aggr_halted | Should -BeTrue }
    }
}

Describe 'Ownership: API errors mean UNKNOWN, not foreign' {
    BeforeAll {
        # OXY: AGSW short entry older than the 20-day window, so ownership needs the per-symbol lookup.
        $script:OxyEntry = [pscustomobject]@{ id = 'e1'; symbol = 'OXY'; client_order_id = 'AGSW_OXY_151030'; status = 'filled'; filled_qty = '410'; side = 'sell'; submitted_at = '2026-11-17T15:10:30Z' }
        $script:GldEntry = [pscustomobject]@{ id = 'e2'; symbol = 'GLD'; client_order_id = 'AGSW_GLD_150055'; status = 'filled'; filled_qty = '64';  side = 'sell'; submitted_at = '2026-11-20T15:00:55Z' }
    }
    It 'per-symbol history SSL failure -> Get-MyOpenSymbols returns $null (scan acts on nothing)' {
        Mock Test-AlpacaLastCallFailed { $true }
        Mock Invoke-AlpacaApi { param($cfg, $method, $path, $body)
            if ($path -eq '/v2/positions') { return @((HeldPos 'OXY' 'short' -410), (HeldPos 'GLD' 'short' -64)) }
            if ($path -like '/v2/orders?status=all&symbols=OXY*') { return $null }      # SSL error
            return @($script:GldEntry) }
        Get-MyOpenSymbols $Cfg | Should -Be $null
    }
    It 'positions SSL failure inside the older-owned pass -> $null, not the partial 20-day list' {
        Mock Test-AlpacaLastCallFailed { $true }
        Mock Invoke-AlpacaApi { param($cfg, $method, $path, $body)
            if ($path -eq '/v2/positions') { return $null }
            return @($script:GldEntry) }
        Get-MyOpenSymbols $Cfg | Should -Be $null
    }
    It 'aggr ownership: history SSL failure -> Get-AggrOwnedSymbols returns $null' {
        Mock Test-AlpacaLastCallFailed { $true }
        Mock Invoke-AggrApi { param($cfg, $method, $path, $body)
            if ($path -eq '/v2/positions') { return @((HeldPos 'OXY' 'short' -410)) }
            if ($path -like '/v2/orders?status=all&symbols=OXY*') { return $null }
            return @($script:GldEntry) }
        Get-AggrOwnedSymbols $Cfg | Should -Be $null
    }
    It 'healthy lookup still claims the old OXY short' {
        Mock Invoke-AlpacaApi { param($cfg, $method, $path, $body)
            if ($path -eq '/v2/positions') { return @((HeldPos 'OXY' 'short' -410)) }
            if ($path -like '/v2/orders?status=all&symbols=OXY*') { return @($script:OxyEntry) }
            return @($script:GldEntry) }
        (Get-MyOpenSymbols $Cfg).ContainsKey('OXY') | Should -BeTrue
    }
}

Describe 'Cancel-ForeignManagementOrders: never cancel on uncertain ownership' {
    BeforeAll {
        function OpenProtect { @([pscustomobject]@{ id = 'oxy-stop'; symbol = 'OXY'; client_order_id = 'PROTECT_BREAKEVEN_OXY_101801'; side = 'buy'; type = 'stop' }) }
    }
    It '$null ownership -> no API calls' {
        Mock Invoke-AlpacaApi { throw 'must not be called' }
        Cancel-ForeignManagementOrders $Cfg $null
        Should -Invoke Invoke-AlpacaApi -Times 0 -Exactly
    }
    It 'OXY missing from the owned map + per-symbol re-check fails (SSL) -> stop is NOT canceled' {
        Mock Invoke-AlpacaApi { param($cfg, $method, $path, $body)
            if ($path -like '/v2/orders?status=open*') { return OpenProtect }
            if ($path -like '/v2/orders?status=all&symbols=OXY*') { return $null }   # SSL error
            return $null }
        Mock Test-AlpacaLastCallFailed { $true }
        Cancel-ForeignManagementOrders $Cfg @{ GLD = $true }
        Should -Invoke Invoke-AlpacaApi -Times 0 -Exactly -ParameterFilter { $method -eq 'DELETE' }
    }
    It 're-check finds our AGSW entry -> stop is kept' {
        Mock Test-AlpacaLastCallFailed { $false }
        Mock Invoke-AlpacaApi { param($cfg, $method, $path, $body)
            if ($path -like '/v2/orders?status=open*') { return OpenProtect }
            if ($path -like '/v2/orders?status=all&symbols=OXY*') { return @([pscustomobject]@{ symbol = 'OXY'; client_order_id = 'AGSW_OXY_151030'; status = 'filled'; filled_qty = '410'; side = 'sell' }) }
            return $null }
        Cancel-ForeignManagementOrders $Cfg @{ GLD = $true }
        Should -Invoke Invoke-AlpacaApi -Times 0 -Exactly -ParameterFilter { $method -eq 'DELETE' }
    }
    It 'confirmed foreign symbol -> our stray order is still canceled (feature preserved)' {
        Mock Test-AlpacaLastCallFailed { $false }
        Mock Invoke-AlpacaApi { param($cfg, $method, $path, $body)
            if ($path -like '/v2/orders?status=open*') { return OpenProtect }
            if ($path -like '/v2/orders?status=all&symbols=OXY*') { return @([pscustomobject]@{ symbol = 'OXY'; client_order_id = 'other-bot-uuid'; status = 'filled'; filled_qty = '410'; side = 'sell' }) }
            return $null }
        Cancel-ForeignManagementOrders $Cfg @{ GLD = $true }
        Should -Invoke Invoke-AlpacaApi -Times 1 -Exactly -ParameterFilter { $method -eq 'DELETE' -and $path -eq '/v2/orders/oxy-stop' }
    }
}

Describe 'Protective-stop pass: failed lookup vs OCO protection' {
    It 'stop lookup fails (SSL) -> no stop planted, no market close' {
        Mock Test-AlpacaLastCallFailed { $true }
        Mock Invoke-AlpacaApi { param($cfg, $method, $path, $body) if ($method -ne 'GET') { throw "LIVE CALL $method" }; return $null }
        { Protect-NakedAggrPositions $Cfg @((HeldPos 'GOOGL' 'short' -44 '-50')) @{ GOOGL = $true } } | Should -Not -Throw
        Should -Invoke Invoke-AlpacaApi -Times 0 -Exactly -ParameterFilter { $method -ne 'GET' }
    }
    It 'an OCO (PROTECT_AGGR_ parent = TP limit, stop as held leg) counts as the stop -- no duplicate' {
        Mock Invoke-AlpacaApi { param($cfg, $method, $path, $body)
            if ($method -ne 'GET') { throw "LIVE CALL $method" }
            return @([pscustomobject]@{ id = 'oco1'; symbol = 'GLD'; side = 'buy'; type = 'limit'; order_type = 'limit'; order_class = 'oco'; status = 'new'
                                        limit_price = '306.83'; client_order_id = 'PROTECT_AGGR_GLD_TP200739'
                                        legs = @([pscustomobject]@{ id = 'oco1-sl'; symbol = 'GLD'; side = 'buy'; type = 'stop'; order_type = 'stop'; status = 'held'; stop_price = '354.25' }) }) }
        $leg = Get-StopLegForPosition $Cfg (HeldPos 'GLD' 'short' -64)
        $leg.id | Should -Be 'oco1-sl'
        { Protect-NakedAggrPositions $Cfg @((HeldPos 'GLD' 'short' -64)) @{ GLD = $true } } | Should -Not -Throw
        Should -Invoke Invoke-AlpacaApi -Times 0 -Exactly -ParameterFilter { $method -ne 'GET' }
    }
}

Describe 'tools/repair_journal_api_outage_2026-12-07.ps1 (preview by default)' {
    BeforeAll {
        $script:Tool = Join-Path $script:Root 'tools/repair_journal_api_outage_2026-12-07.ps1'
        function Seed-Outage([string]$path) {
            $o = { param($sym, $strat, $side, $opened, $entry, $stop, $qty, $risk, $orph)
                   [ordered]@{ opened_at = $opened; symbol = $sym; strategy = $strat; side = $side; entry = $entry; stop = $stop; qty = $qty; risk_usd = $risk
                               orphaned_at = $orph; orphan_reason = 'position not held; exit never journaled' } }
            $j = [ordered]@{
                open = @([ordered]@{ opened_at = '2026-12-04T15:09:23Z'; symbol = 'MS'; strategy = 'RALLYF'; side = 'sell'; entry = 170.41; stop = 181.2; qty = 92; risk_usd = 992.68 })
                closed = @()
                orphaned = @( (& $o 'OXY' 'RALLYF' 'sell' '2026-11-17T15:10:30Z' 57.63 59.78 410 881.5 '2026-12-07T17:39:36Z'),
                              (& $o 'GLD' 'BRKDN'  'sell' '2026-11-12T15:00:55Z' 354.6 368.25 64 873.6 '2026-12-07T18:03:35Z'),
                              (& $o 'RKT' 'BRKOUT' 'buy'  '2026-12-02T15:01:51Z' 15.82 14.54 530 678.4 '2026-12-07T18:03:35Z'),
                              (& $o 'HD'  'PULLBK' 'buy'  '2026-10-01T15:00:00Z' 400 390 10 100 '2026-10-10T15:00:00Z') ) }
            $j | ConvertTo-Json -Depth 6 | Set-Content $path
        }
    }
    It 'preview writes nothing' {
        $p = Join-Path $TestDrive 'j-preview.json'; Seed-Outage $p; $before = Get-Content $p -Raw
        $null = & $script:Tool -JournalFile $p -NoAlpaca -HeldSymbols 'OXY,GLD,MS' 6>$null
        Get-Content $p -Raw | Should -Be $before
    }
    It '-Apply restores held rows, books RKT, leaves older orphans, and is idempotent' {
        $p = Join-Path $TestDrive 'j-apply.json'; Seed-Outage $p
        $null = & $script:Tool -JournalFile $p -NoAlpaca -HeldSymbols 'OXY,GLD,MS' -Apply 6>$null
        $j = Get-Content $p -Raw | ConvertFrom-Json
        @($j.open | ForEach-Object symbol) | Sort-Object | Should -Be @('GLD','MS','OXY')
        @($j.open | Where-Object { $_.PSObject.Properties['orphan_reason'] }).Count | Should -Be 0
        @($j.orphaned | ForEach-Object symbol) | Should -Be @('HD')
        $r = @($j.closed)[0]
        $r.symbol | Should -Be 'RKT'; $r.exit | Should -Be 15.09; $r.pnl | Should -Be -386.9; $r.r_multiple | Should -Be -0.57; $r.outcome | Should -Be 'LOSS'
        $after = Get-Content $p -Raw
        $null = & $script:Tool -JournalFile $p -NoAlpaca -HeldSymbols 'OXY,GLD,MS' -Apply 6>$null
        Get-Content $p -Raw | Should -Be $after
    }
}
