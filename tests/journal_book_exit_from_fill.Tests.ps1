# tests/journal_book_exit_from_fill.Tests.ps1 -- Pester 5. 2026-12-09 root cause: a protective
# OCO/bracket leg that fills between cycles never reaches Sync-ClosedTrades (its filled stop
# leg hangs under a CANCELED parent), so Reconcile-Journal orphaned the row (MSFT 12-08,
# MS 12-09) and the trade fell out of the closed stats. Reconcile-Journal now looks the exit
# fill up in Alpaca first. No network, no real journal.
BeforeAll {
    $script:Root = Split-Path -Parent $PSScriptRoot
    . (Join-Path $script:Root 'alpaca_client.ps1')
    . (Join-Path $script:Root 'alpaca_journal.ps1')
    . (Join-Path $script:Root 'alpaca_swing_aggr.ps1')
    $JournalPath = Join-Path $TestDrive 'journal.json'          # never the real journal

    # MS short as journaled (risk_usd 992.68 -> R = pnl / 992.68, original stop 181.2).
    function MsRow { [pscustomobject]@{ opened_at = '2026-12-04T15:09:23.0940374Z'; symbol = 'MS'; strategy = 'RALLYF'; side = 'sell'
        entry = 170.41; stop = 181.2; qty = 92; risk_usd = 992.68; confidence = 95; regime = 'BEAR'; reason = 't' } }
    # The filled bracket entry (legs canceled), as Alpaca returns it with nested=true.
    function MsEntry([array]$legs = @()) { [pscustomobject]@{ id = 'e1'; symbol = 'MS'; side = 'sell'; type = 'limit'; status = 'filled'; qty = '92'; filled_qty = '92'
        filled_avg_price = '170.44'; created_at = '2026-12-04T15:09:23.075093Z'; submitted_at = '2026-12-04T15:09:23.075093Z'; filled_at = '2026-12-04T15:10:20.687922Z'
        client_order_id = 'AGSW_MS_070923'; order_class = 'bracket'; legs = $legs } }
    function Leg($id, $type, $filledQty, $price, $at, $status = 'filled', $side = 'buy') { [pscustomobject]@{ id = $id; symbol = 'MS'; side = $side; type = $type; status = $status
        qty = '92'; filled_qty = "$filledQty"; filled_avg_price = $(if ($price) { "$price" } else { $null }); filled_at = $at } }
    # The re-planted protective OCO: TP limit parent CANCELED, stop leg FILLED (the MS case).
    function MsOco($stopLeg) { [pscustomobject]@{ id = 'oco1'; symbol = 'MS'; side = 'buy'; type = 'limit'; order_class = 'oco'; status = 'canceled'; qty = '92'; filled_qty = '0'
        filled_avg_price = $null; filled_at = $null; created_at = '2026-12-07T20:07:55Z'; client_order_id = 'PROTECT_AGGR_MS_TP200739'; legs = @($stopLeg) } }
    function Seed([array]$open) { [pscustomobject]@{ open = $open; closed = @(); orphaned = @() } | ConvertTo-Json -Depth 8 | Set-Content $JournalPath }
    function Found($px = 170.4) { { param($row) [pscustomobject]@{ Status = 'Found'; ExitPrice = $px; FilledAt = '2026-12-09T14:45:26.648654Z'; Leg = 'stop leg'
        OrderIds = @('s1'); EntryPrice = 170.44; EntryFromFill = $true; EntryTag = 'AGSW' } }.GetNewClosure() }
}

Describe 'Resolve-JournalExitFills (pure)' {
    It 'stop leg of an OCO under a canceled parent is found; weighted price, entry from the entry fill' {
        $orders = @((MsEntry @((Leg 'l1' 'limit' 0 $null $null 'canceled'), (Leg 'l2' 'stop' 0 $null $null 'canceled'))),
                    (MsOco (Leg 's1' 'stop' 92 '170.4' '2026-12-09T14:45:26.648654Z')))
        $r = Resolve-JournalExitFills $orders (MsRow)
        $r.Status | Should -Be 'Found'; $r.ExitPrice | Should -Be 170.4; $r.Qty | Should -Be 92
        $r.Leg | Should -Be 'stop leg'; $r.EntryPrice | Should -Be 170.44; $r.EntryTag | Should -Be 'AGSW'
        @($r.OrderIds) | Should -Be @('s1')
    }
    It 'TP leg (limit) of the original bracket entry is found' {
        $orders = @((MsEntry @((Leg 'tp' 'limit' 92 '160.10' '2026-12-08T15:00:00Z'), (Leg 'sl' 'stop' 0 $null $null 'canceled'))))
        $r = Resolve-JournalExitFills $orders (MsRow)
        $r.Status | Should -Be 'Found'; $r.ExitPrice | Should -Be 160.1; $r.Leg | Should -Be 'TP leg'
    }
    It 'no exit fill (only canceled legs) => NotFound' {
        $orders = @((MsEntry @((Leg 'l1' 'limit' 0 $null $null 'canceled'), (Leg 'l2' 'stop' 0 $null $null 'canceled'))))
        (Resolve-JournalExitFills $orders (MsRow)).Status | Should -Be 'NotFound'
        (Resolve-JournalExitFills @() (MsRow)).Status | Should -Be 'NotFound'
    }
    It 'multiple partial fills across orders are qty-weighted' {
        $orders = @((MsEntry), (Leg 'a' 'stop' 40 '170.00' '2026-12-09T14:45:00Z' 'canceled'), (Leg 'b' 'market' 52 '171.00' '2026-12-09T14:50:00Z'))
        $r = Resolve-JournalExitFills $orders (MsRow)
        $r.Status | Should -Be 'Found'
        $r.ExitPrice | Should -Be ([Math]::Round((40 * 170.00 + 52 * 171.00) / 92, 4))
        $r.Leg | Should -Match 'multiple fills'
        $r.FilledAt | Should -Be '2026-12-09T14:50:00Z'
    }
    It 'fills that do not cover the row qty are NOT booked' {
        $orders = @((MsEntry), (Leg 'a' 'stop' 40 '170.00' '2026-12-09T14:45:00Z' 'canceled'))
        $r = Resolve-JournalExitFills $orders (MsRow)
        $r.Status | Should -Be 'NotFound'; $r.Reason | Should -Match '40 of 92'
    }
    It 'ignores opening-side orders, fills before opened_at, and already-booked order ids' {
        $orders = @((MsEntry), (Leg 'old' 'stop' 92 '175' '2026-12-01T15:00:00Z'), (Leg 'dup' 'stop' 92 '170.4' '2026-12-09T14:45:26Z'))
        (Resolve-JournalExitFills $orders (MsRow) @('dup')).Status | Should -Be 'NotFound'
        (Resolve-JournalExitFills $orders (MsRow)).Status | Should -Be 'Found'
    }
    It 'a long row is closed by a SELL fill and pnl direction is handled by the caller' {
        $row = MsRow; $row.side = 'buy'
        $orders = @((Leg 'x' 'limit' 92 '180' '2026-12-09T14:45:00Z' 'filled' 'sell'))
        (Resolve-JournalExitFills $orders $row).Status | Should -Be 'Found'
        (Resolve-JournalExitFills @((Leg 'y' 'limit' 92 '180' '2026-12-09T14:45:00Z' 'filled' 'buy')) $row).Status | Should -Be 'NotFound'
    }
}

Describe 'Get-JournalExitFromAlpaca (API handling)' {
    BeforeEach { $script:cfg = [pscustomobject]@{} }
    It 'queries closed orders for the symbol with nested legs since just before opened_at' {
        Mock Invoke-AlpacaApi { @((MsEntry), (MsOco (Leg 's1' 'stop' 92 '170.4' '2026-12-09T14:45:26Z'))) }
        Mock Test-AlpacaLastCallFailed { $false }
        $r = Get-JournalExitFromAlpaca $cfg (MsRow)
        $r.Status | Should -Be 'Found'
        Should -Invoke Invoke-AlpacaApi -Times 1 -Exactly -ParameterFilter { $method -eq 'GET' -and $path -match 'status=closed' -and $path -match 'symbols=MS' -and $path -match 'nested=true' -and $path -match 'after=2026-12-04T14:59' }
    }
    It 'API error => Error (never NotFound), even though the call returned nothing' {
        Mock Invoke-AlpacaApi { $null }
        Mock Test-AlpacaLastCallFailed { $true }
        (Get-JournalExitFromAlpaca $cfg (MsRow)).Status | Should -Be 'Error'
    }
    It 'a thrown exception => Error' {
        Mock Invoke-AlpacaApi { throw 'boom' }
        (Get-JournalExitFromAlpaca $cfg (MsRow)).Status | Should -Be 'Error'
    }
    It 'a successful EMPTY answer => NotFound' {
        Mock Invoke-AlpacaApi { $null }
        Mock Test-AlpacaLastCallFailed { $false }
        (Get-JournalExitFromAlpaca $cfg (MsRow)).Status | Should -Be 'NotFound'
    }
}

Describe 'Reconcile-Journal with exit-fill recovery' {
    It 'STOP-LEG fill: row moves open -> closed with real exit, pnl from entry fill, R from ORIGINAL stop, SCRATCH, real closed_at' {
        Seed @((MsRow))
        $out = Reconcile-Journal @() 2 (Found 170.4) 6>&1 | Out-String
        $out | Should -Match 'MS booked exit from Alpaca fill 170.40 \(stop leg\)'
        $j = Load-Journal
        @($j.open).Count | Should -Be 0; @($j.orphaned | Where-Object { $_ }).Count | Should -Be 0
        @($j.closed).Count | Should -Be 1
        $c = $j.closed[0]
        $c.symbol | Should -Be 'MS'; $c.exit | Should -Be 170.4
        $c.pnl | Should -Be 3.68                      # (170.44 - 170.40) * 92, the real entry fill
        $c.r_multiple | Should -Be 0                  # 3.68 / 992.68 = 0.004
        $c.outcome | Should -Be 'SCRATCH'             # the same rule as Complete-JournalEntry (|R| < 0.15)
        $c.stop | Should -Be 181.2                    # original stop untouched
        (_Journal-AsUtc $c.closed_at).ToString('yyyy-MM-ddTHH:mm:ssZ') | Should -Be '2026-12-09T14:45:26Z'
        (Get-Content $JournalPath -Raw) | Should -Match '"closed_at":\s*"2026-12-09T14:45:26Z"'
        $c.hold_days | Should -Be 3
        $c.exit_source | Should -Be 'alpaca_fill'; $c.correction_note | Should -Match 'Alpaca fill 170.40'
        @($script:ReconcileBooked).Count | Should -Be 1
        $script:ReconcileBooked[0].Pnl | Should -Be 3.68
    }
    It 'TP-leg fill books a WIN with the correct R' {
        Seed @((MsRow))
        $lk = { param($row) [pscustomobject]@{ Status = 'Found'; ExitPrice = 160.10; FilledAt = '2026-12-08T15:00:00Z'; Leg = 'TP leg'; OrderIds = @('tp'); EntryPrice = 170.44; EntryFromFill = $true; EntryTag = 'AGSW' } }
        Reconcile-Journal @() 2 $lk | Should -Be 0
        $c = (Load-Journal).closed[0]
        $c.pnl | Should -Be 951.28                     # (170.44 - 160.10) * 92
        $c.r_multiple | Should -Be 0.96
        $c.outcome | Should -Be 'WIN'
    }
    It 'a LONG row books pnl = (exit - entry) * qty (LOSS on a stop-out)' {
        $row = MsRow; $row.side = 'buy'; $row.symbol = 'GLD'; $row.risk_usd = 1000
        Seed @($row)
        $lk = { param($row) [pscustomobject]@{ Status = 'Found'; ExitPrice = 90; FilledAt = '2026-12-09T15:00:00Z'; Leg = 'stop leg'; OrderIds = @('x'); EntryPrice = 100; EntryFromFill = $true; EntryTag = 'AGSW' } }
        Reconcile-Journal @() 2 $lk | Out-Null
        $c = (Load-Journal).closed[0]
        $c.pnl | Should -Be -920; $c.outcome | Should -Be 'LOSS'
    }
    It 'NO fill found: orphaned exactly as before' {
        Seed @((MsRow))
        $lk = { param($row) [pscustomobject]@{ Status = 'NotFound'; Reason = 'none' } }
        Reconcile-Journal @() 2 $lk | Should -Be 1
        $j = Load-Journal
        @($j.open).Count | Should -Be 0; @($j.closed).Count | Should -Be 0
        $j.orphaned[0].orphan_reason | Should -Be 'position not held; exit never journaled'
        @($script:ReconcileBooked).Count | Should -Be 0
    }
    It 'API ERROR: row stays OPEN, nothing closed or orphaned' {
        Seed @((MsRow))
        $lk = { param($row) [pscustomobject]@{ Status = 'Error'; Reason = 'ssl' } }
        Reconcile-Journal @() 2 $lk | Should -Be 0
        $j = Load-Journal
        @($j.open).Count | Should -Be 1; @($j.closed).Count | Should -Be 0; @($j.orphaned | Where-Object { $_ }).Count | Should -Be 0
    }
    It 'a lookup that THROWS keeps the row open too' {
        Seed @((MsRow))
        Reconcile-Journal @() 2 { param($row) throw 'kaboom' } | Should -Be 0
        @((Load-Journal).open).Count | Should -Be 1
    }
    It 'PARTIAL fills through the real lookup: weighted exit price booked' {
        Seed @((MsRow))
        Mock Invoke-AlpacaApi { @((MsEntry), (Leg 'a' 'stop' 40 '170.00' '2026-12-09T14:45:00Z' 'canceled'), (Leg 'b' 'market' 52 '171.00' '2026-12-09T14:50:00Z')) }
        Mock Test-AlpacaLastCallFailed { $false }
        $script:cfg = [pscustomobject]@{}
        $lk = { param($row) Get-JournalExitFromAlpaca $script:cfg $row @() }
        Reconcile-Journal @() 2 $lk | Should -Be 0
        $c = (Load-Journal).closed[0]
        $c.exit | Should -Be 170.57                   # (40*170 + 52*171)/92 = 170.565 -> 2dp
        $c.pnl | Should -Be ([Math]::Round((170.44 - (40 * 170.00 + 52 * 171.00) / 92) * 92, 2))
    }
    It 'only the unmatched row is orphaned when two rows are not held' {
        $b = MsRow; $b.symbol = 'OXY'; $b.opened_at = '2026-11-17T15:10:30Z'
        Seed @((MsRow), $b)
        $lk = { param($row) if ($row.symbol -eq 'MS') { [pscustomobject]@{ Status = 'Found'; ExitPrice = 170.4; FilledAt = '2026-12-09T14:45:26Z'; Leg = 'stop leg'; OrderIds = @('s'); EntryPrice = 170.44; EntryFromFill = $true; EntryTag = 'AGSW' } } else { [pscustomobject]@{ Status = 'NotFound'; Reason = 'x' } } }
        Reconcile-Journal @() 2 $lk | Should -Be 1
        $j = Load-Journal
        (@($j.closed) | ForEach-Object symbol) -join ',' | Should -Be 'MS'
        (@($j.orphaned) | ForEach-Object symbol) -join ',' | Should -Be 'OXY'
    }
    It 'a symbol with two open rows (base + PYRA) is not looked up -- old orphan behavior' {
        $b = MsRow; $b.strategy = 'PYRA'; $b.opened_at = '2026-12-05T15:00:00Z'
        Seed @((MsRow), $b)
        $script:called = 0
        $lk = { param($row) $script:called++; [pscustomobject]@{ Status = 'Error'; Reason = 'x' } }
        Reconcile-Journal @() 2 $lk | Should -Be 2
        $script:called | Should -Be 0
    }
    It 'held symbols and unknown positions are untouched (lookup never called)' {
        Seed @((MsRow))
        $script:called = 0
        $lk = { param($row) $script:called++; [pscustomobject]@{ Status = 'Found' } }
        Reconcile-Journal @('MS') 2 $lk | Should -Be 0
        Reconcile-Journal $null 2 $lk | Should -Be 0
        $script:called | Should -Be 0
        @((Load-Journal).open).Count | Should -Be 1
    }
    It 'without a lookup the behavior is unchanged (orphans)' {
        Seed @((MsRow))
        Reconcile-Journal @() | Should -Be 1
        @((Load-Journal).orphaned).Count | Should -Be 1
    }
    It 'booked row feeds the avg-R sizing buckets like a normal close' {
        Seed @((MsRow))
        Reconcile-Journal @() 2 (Found 150.0) | Out-Null
        $b = Get-AggrAvgRBuckets @((Load-Journal).closed) ([datetime]'2026-10-27')
        $b['RALLYF'].N | Should -Be 1
        $b['RALLYF|BEAR'].N | Should -Be 1
        $b['RALLYF'].AvgR | Should -BeGreaterThan 1
    }
}

Describe 'alpaca_bot.ps1 wiring' {
    It 'passes the Alpaca exit lookup to Reconcile-Journal and feeds memory/state for booked rows' {
        $src = Get-Content (Join-Path $script:Root 'alpaca_bot.ps1') -Raw
        $src | Should -Match 'Reconcile-Journal \$heldForJournal 2 \$fillLookup'
        $src | Should -Match 'Get-JournalExitFromAlpaca \$cfg \$row'
        $src | Should -Match 'Update-TickerMemory -symbol \$bk\.Row\.symbol'
        $src | Should -Match 'recorded_exits = @\(\$state\.recorded_exits\) \+ @\(\$bk\.Fill\.OrderIds\)'
    }
}
