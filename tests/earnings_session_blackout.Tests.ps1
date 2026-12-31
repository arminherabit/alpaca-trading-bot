# tests/earnings_session_blackout.Tests.ps1 -- Pester 5. No network, no orders.
# Session-counted earnings blackout, S026 bonus 0, shadow pre-earnings exit.
BeforeAll {
    $script:Root = Split-Path -Parent $PSScriptRoot
    . (Join-Path $script:Root 'alpaca_client.ps1')
    . (Join-Path $script:Root 'alpaca_indicators.ps1')
    . (Join-Path $script:Root 'alpaca_earnings.ps1')
    . (Join-Path $script:Root 'alpaca_screener.ps1')

    $EarningsPath = Join-Path $TestDrive 'earnings_calendar.json'
    $EarningsOverridePath = Join-Path $TestDrive 'earnings_override.json'
    $EarningsAlertsPath = Join-Path $TestDrive 'alerts.jsonl'
    $EarningsPreExitShadowPath = Join-Path $TestDrive 'earnings_pre_exit_shadow.jsonl'
    $script:EarningsPersistYahoo = $false
    $script:Cfg = Get-Content (Join-Path $script:Root 'alpaca_config.json') -Raw | ConvertFrom-Json

    function script:WriteCal($obj) {
        $obj | ConvertTo-Json -Depth 8 | Set-Content $EarningsPath
    }
    function script:HealthyYahooCal($rows) {
        $today = (Get-Date).Date
        $symbols = @{}
        foreach ($r in @($rows)) {
            $symbols[$r.symbol] = @{
                next_earnings_date = $r.date
                status = 'dated'
                source = 'yahoo'
                time = $(if ($r.time) { $r.time } else { '' })
                timing = $(if ($r.timing) { $r.timing } else { 'unknown' })
                fetched_at = (Get-Date).ToString('o')
            }
        }
        WriteCal @{
            last_refreshed   = (Get-Date).ToString('o')
            last_success     = (Get-Date).ToString('o')
            last_attempted   = (Get-Date).ToString('o')
            last_status      = 'fallback_ok'
            source           = 'yahoo'
            coverage_from    = $today.ToString('yyyy-MM-dd')
            coverage_through = $today.AddDays(13).ToString('yyyy-MM-dd')
            coverage_mode    = 'yahoo_symbols'
            events           = @()
            symbols          = $symbols
        }
        $cal = Get-Content $EarningsPath -Raw | ConvertFrom-Json
        $cal.symbols | Add-Member -NotePropertyName 'GLD' -NotePropertyValue ([pscustomobject]@{
            next_earnings_date = $null; status = 'none'; source = 'yahoo'; fetched_at = (Get-Date).ToString('o')
        }) -Force
        $cal | ConvertTo-Json -Depth 8 | Set-Content $EarningsPath
    }
}

Describe 'NYSE trading-session calendar' {
    It 'treats weekends as closed' {
        Test-NyseSession ([datetime]'2026-01-31') | Should -BeFalse  # Saturday
        Test-NyseSession ([datetime]'2026-02-01') | Should -BeFalse  # Sunday
        Test-NyseSession ([datetime]'2026-01-30') | Should -BeTrue   # Friday
    }

    It 'treats New Year Day 2027 as closed (Friday Jan 1)' {
        Test-NyseHoliday ([datetime]'2027-01-01') | Should -BeTrue
        Test-NyseSession ([datetime]'2027-01-01') | Should -BeFalse
        Test-NyseSession ([datetime]'2026-12-31') | Should -BeTrue
        (Get-NyseNextSession ([datetime]'2026-12-31')).ToString('yyyy-MM-dd') | Should -Be '2027-01-04'
    }

    It 'counts Friday to Monday as 1 trading session, not 3 calendar days' {
        Get-NyseSessionsUntil ([datetime]'2026-01-30') ([datetime]'2026-02-02') | Should -Be 1
        Get-NyseSessionsUntil ([datetime]'2026-01-29') ([datetime]'2026-02-02') | Should -Be 2
        Get-NyseSessionsUntil ([datetime]'2026-01-28') ([datetime]'2026-02-02') | Should -Be 3
    }

    It 'skips the Jan 1 holiday when counting sessions from Dec 31' {
        Get-NyseSessionsUntil ([datetime]'2026-12-31') ([datetime]'2027-01-04') | Should -Be 1
        Get-NyseSessionsUntil ([datetime]'2026-12-30') ([datetime]'2027-01-04') | Should -Be 2
        Get-NyseSessionsUntil ([datetime]'2026-12-29') ([datetime]'2027-01-04') | Should -Be 3
    }

    It 'maps a holiday report date forward to the next session' {
        Get-NyseSessionsUntil ([datetime]'2026-12-31') ([datetime]'2027-01-01') | Should -Be 1
    }

    It 'Good Friday, Thanksgiving, and Christmas 2026 are closed' {
        Test-NyseHoliday ([datetime]'2026-04-03') | Should -BeTrue
        Test-NyseHoliday ([datetime]'2026-11-26') | Should -BeTrue
        Test-NyseHoliday ([datetime]'2026-12-25') | Should -BeTrue
    }
}

Describe 'Session blackout window' {
    BeforeEach {
        $script:EarningsConfigLoaded = $false
        $script:EarningsSessionBlackout = $true
        $script:EarningsBlackoutSessions = 2
        $script:EarningsBlackoutLogged = @{}
        $script:EarningsYahooFetcher = { param($sym) [pscustomobject]@{ Ok = $false; Unknown = $true; Date = $null; None = $false; Error = 'mocked' } }
        $script:EarningsYahooQuoteFetcher = { param($syms) @{} }
        if (Test-Path $EarningsAlertsPath) { Remove-Item $EarningsAlertsPath -Force }
    }

    It 'blocks a Friday name whose report is Monday (1 session, 3 calendar days)' {
        $info = [pscustomobject]@{ Known = $true; Days = 3; Sessions = 1; Date = '2026-02-02'; Timing = 'unknown' }
        Test-EarningsInBlackoutWindow $info 2 | Should -BeTrue
    }

    It 'allows a name 3 sessions out even when calendar days are more than 2' {
        $info = [pscustomobject]@{ Known = $true; Days = 5; Sessions = 3; Date = '2026-02-04'; Timing = 'unknown' }
        Test-EarningsInBlackoutWindow $info 2 | Should -BeFalse
    }

    It 'blocks a report due today (0 sessions)' {
        $info = [pscustomobject]@{ Known = $true; Days = 0; Sessions = 0; Date = '2026-12-31'; Timing = 'before_open' }
        Test-EarningsInBlackoutWindow $info 2 | Should -BeTrue
    }

    It 'calendar-day rollback still uses Days, not Sessions' {
        $script:EarningsConfigLoaded = $true
        $script:EarningsSessionBlackout = $false
        $info = [pscustomobject]@{ Known = $true; Days = 3; Sessions = 1; Date = '2026-02-02'; Timing = 'unknown' }
        Test-EarningsInBlackoutWindow $info 2 | Should -BeFalse
    }

    It 'unknown timing is treated as before-open for the last close ahead' {
        $last = Get-LastCloseAheadOfEarnings ([datetime]'2026-02-02') 'unknown'
        $last.ToString('yyyy-MM-dd') | Should -Be '2026-01-30'
        $after = Get-LastCloseAheadOfEarnings ([datetime]'2026-02-02') 'after_close'
        $after.ToString('yyyy-MM-dd') | Should -Be '2026-02-02'
        $before = Get-LastCloseAheadOfEarnings ([datetime]'2026-02-02') 'before_open'
        $before.ToString('yyyy-MM-dd') | Should -Be '2026-01-30'
    }

    It 'Test-EarningsBlackout uses sessions on a Yahoo-mode cache' {
        $today = (Get-Date).Date
        $monday = $today
        while ($monday.DayOfWeek -ne [DayOfWeek]::Monday) { $monday = $monday.AddDays(1) }
        if ($monday -eq $today) { $monday = $monday.AddDays(7) }
        $friday = $monday.AddDays(-3)
        # Drive the blackout from a constructed info object via Resolve path:
        # cache a date that is 3 calendar days out but only 1 session if today is Friday.
        HealthyYahooCal @(@{ symbol = 'PLTR'; date = $monday.ToString('yyyy-MM-dd'); timing = 'unknown' })
        $sessions = Get-NyseSessionsUntil $today $monday
        $blocked = Test-EarningsBlackout 'PLTR' 2
        if ($sessions -le 2) { $blocked | Should -BeTrue } else { $blocked | Should -BeFalse }
        Test-EarningsBlackout 'GLD' 2 | Should -BeFalse
    }
}

Describe 'S026 run-up bonus' {
    It 'ships earnings_runup_bonus = 0' {
        $script:Cfg.earnings_runup_bonus | Should -Be 0
        $script:Cfg.earnings_session_blackout | Should -BeTrue
        $script:Cfg.earnings_blackout_sessions | Should -Be 2
        $script:Cfg.earnings_pre_exit_mode | Should -Be 'shadow'
    }

    It 'default Score-Candidate run-up bonus is 0' {
        Mock Get-TickerScore { 1.0 }
        $c = Score-Candidate 'NVDA' 140 1 2 2 1 1 $null 5 2 10 $null
        $c.Rejected | Should -BeFalse
        $c.Points.S026 | Should -Be 0.0
        $c.Reasons | Should -Not -Contain 'earnings in 5d (run-up)'
    }

    It 'passing bonus 1.0 still records the old S026 points' {
        Mock Get-TickerScore { 1.0 }
        $c = Score-Candidate 'NVDA' 140 1 2 2 1 1 $null 5 2 10 $null 1.0
        $c.Points.S026 | Should -Be 1.0
    }
}

Describe 'Shadow pre-earnings exit decision' {
    BeforeEach {
        if (Test-Path $EarningsPreExitShadowPath) { Remove-Item $EarningsPreExitShadowPath -Force }
        if (Test-Path $EarningsAlertsPath) { Remove-Item $EarningsAlertsPath -Force }
    }

    It 'would close when it is the last close ahead and price is within 2 ATR of the stop' {
        $info = [pscustomobject]@{ Known = $true; Date = '2026-02-02'; Days = 3; Sessions = 1; Timing = 'before_open'; Source = 'test' }
        $d = Get-EarningsPreExitDecision -symbol 'BAC' -asOf ([datetime]'2026-01-30') -price 46.25 -stop 47.58 -atr 0.89 -side 'short' -info $info -atrMult 2.0
        $d.WouldClose | Should -BeTrue
        $d.Reason | Should -Be 'would_close_before_earnings'
        $d.LastCloseAhead | Should -Be '2026-01-30'
        [double]$d.RoomAtr | Should -BeLessOrEqual 2.0
    }

    It 'does not flag a name with more than 2 ATR of room' {
        $info = [pscustomobject]@{ Known = $true; Date = '2026-02-02'; Days = 3; Sessions = 1; Timing = 'before_open'; Source = 'test' }
        $d = Get-EarningsPreExitDecision -symbol 'UNH' -asOf ([datetime]'2026-01-30') -price 348.73 -stop 388.45 -atr 8.45 -side 'short' -info $info -atrMult 2.0
        $d.WouldClose | Should -BeFalse
        $d.Reason | Should -Be 'room_above_atr_limit'
    }

    It 'does not flag a day that is not the last close ahead' {
        $info = [pscustomobject]@{ Known = $true; Date = '2026-02-02'; Days = 4; Sessions = 2; Timing = 'before_open'; Source = 'test' }
        $d = Get-EarningsPreExitDecision -symbol 'BAC' -asOf ([datetime]'2026-01-29') -price 46.25 -stop 47.58 -atr 0.89 -side 'short' -info $info -atrMult 2.0
        $d.WouldClose | Should -BeFalse
        $d.Reason | Should -Be 'not_last_close_ahead'
    }

    It 'alerts each session-blackout and pre-exit symbol once per ET day' {
        $et = Get-EarningsEasternDate
        Write-EarningsAlertRecord -Type 'EARNINGS_SESSION_BLACKOUT' -Severity 'warning' -GlobalBlock $false `
            -Reasons @('report due today or within session blackout') -UnknownSymbols @('PLTR') -BlackoutDays 2
        Write-EarningsAlertRecord -Type 'EARNINGS_SESSION_BLACKOUT' -Severity 'warning' -GlobalBlock $false `
            -Reasons @('report due today or within session blackout') -UnknownSymbols @('PLTR') -BlackoutDays 2
        Write-EarningsAlertRecord -Type 'EARNINGS_SESSION_BLACKOUT' -Severity 'warning' -GlobalBlock $false `
            -Reasons @('report due today or within session blackout') -UnknownSymbols @('NKE') -BlackoutDays 2
        Write-EarningsAlertRecord -Type 'EARNINGS_PRE_EXIT_SHADOW' -Severity 'info' -GlobalBlock $false `
            -Reasons @('would close before earnings') -UnknownSymbols @('BAC') -BlackoutDays 2
        Write-EarningsAlertRecord -Type 'EARNINGS_PRE_EXIT_SHADOW' -Severity 'info' -GlobalBlock $false `
            -Reasons @('would close before earnings') -UnknownSymbols @('BAC') -BlackoutDays 2
        Write-EarningsAlertRecord -Type 'EARNINGS_PRE_EXIT_SHADOW' -Severity 'info' -GlobalBlock $false `
            -Reasons @('would close before earnings') -UnknownSymbols @('UNH') -BlackoutDays 2
        $rows = @(Get-Content $EarningsAlertsPath | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json })
        @($rows | Where-Object { $_.type -eq 'EARNINGS_SESSION_BLACKOUT' }).Count | Should -Be 2
        @($rows | Where-Object { $_.dedupe_key -eq "EARNINGS_SESSION_BLACKOUT:${et}:PLTR" }).Count | Should -Be 1
        @($rows | Where-Object { $_.dedupe_key -eq "EARNINGS_SESSION_BLACKOUT:${et}:NKE" }).Count | Should -Be 1
        @($rows | Where-Object { $_.type -eq 'EARNINGS_PRE_EXIT_SHADOW' }).Count | Should -Be 2
        @($rows | Where-Object { $_.dedupe_key -eq "EARNINGS_PRE_EXIT_SHADOW:${et}:BAC" }).Count | Should -Be 1
        @($rows | Where-Object { $_.dedupe_key -eq "EARNINGS_PRE_EXIT_SHADOW:${et}:UNH" }).Count | Should -Be 1
    }

    It 'writes a shadow record and does not mention orders' {
        $info = [pscustomobject]@{ Known = $true; Date = '2026-02-02'; Days = 3; Sessions = 1; Timing = 'unknown'; Source = 'test' }
        $d = Get-EarningsPreExitDecision -symbol 'BAC' -asOf ([datetime]'2026-01-30') -price 46.25 -stop 47.58 -atr 0.89 -side 'short' -info $info
        Write-EarningsPreExitShadowRecord $d
        $row = (Get-Content $EarningsPreExitShadowPath | Select-Object -Last 1) | ConvertFrom-Json
        $row.type | Should -Be 'EARNINGS_PRE_EXIT_SHADOW'
        $row.would_close | Should -BeTrue
        $row.outcome | Should -Be 'pending'
        $row.note | Should -Match 'no orders'
        Write-EarningsPreExitFollowup -symbol 'BAC' -reportDate '2026-02-02' -price 45.10 -heldOrClosed 'held'
        $eval = (Get-Content $EarningsPreExitShadowPath | Select-Object -Last 1) | ConvertFrom-Json
        $eval.type | Should -Be 'EARNINGS_PRE_EXIT_EVAL'
        $eval.outcome | Should -Be 'held'
    }
}
