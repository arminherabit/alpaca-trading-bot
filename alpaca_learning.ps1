# alpaca_learning.ps1 -- bounded self-learning loop for Opus Aggressive Swing (AGSW).
#
# Cadence: after closed trades are synced (journal) and again after the AGSW
# cycle (shadow books). A cycle with no new qualifying close does nothing.
# learning_mode (alpaca_config.json):
#   live   -- default. On Alpaca paper, a candidate that passes the evidence
#             bar is written to data/agsw_learned_params.json and used from the
#             next config load. No per-change approval.
#   shadow -- evaluate and ledger only; the overlay is not applied.
#   off    -- skip the learner. Learned values are not applied.
# Absent or unknown learning_mode is treated as live.
#
# Evidence bar before a change is applied (same bootstrap as
# tools/eval_setups_first.ps1: resample with replacement, 2.5/97.5 percentile):
#   - at least 30 qualifying closed trades (journal or shadow/counterfactual)
#   - bootstrap 95% CI of the improvement in R entirely above zero
#   - candidate mean R beats the random-selection baseline
# One parameter moves per evaluation, and only by that parameter's step.
#
# Rollback: after a live apply, the next 10 qualifying closes are compared
# with the pre-change baseline mean R. If that mean is lower, the overlay
# value is reverted and LEARNING_CHANGE_ROLLED_BACK is written.
#
# This module never places, modifies, or cancels orders. It does not edit
# alpaca_config.json. Hard limits below are refused even if the overlay file
# is edited by hand.

$script:LearningRoot = $PSScriptRoot
$script:LearningOverlayPath = Join-Path $PSScriptRoot "data/agsw_learned_params.json"
$script:LearningLedgerPath = Join-Path $PSScriptRoot "data/learning_ledger.jsonl"
$script:LearningStatePath = Join-Path $PSScriptRoot "data/learning_state.json"
$script:LearningAlertsPath = Join-Path $PSScriptRoot "data/alerts.jsonl"
$script:LearningJournalPath = Join-Path $PSScriptRoot "alpaca_journal.json"
$script:LearningBotStatePath = Join-Path $PSScriptRoot "alpaca_state.json"
$script:LearningSetupsShadowPath = Join-Path $PSScriptRoot "data/setups_first_shadow.jsonl"
$script:LearningScreenerLogPath = Join-Path $PSScriptRoot "data/screener_scores.jsonl"
$script:LearningSince = "2026-10-27T00:00:00Z"
$script:LearningMinSample = 30
$script:LearningRollbackN = 10
$script:LearningBootstrap = 1000
$script:LearningSeed = 31
$script:LearningBarsBySymbol = $null

function Set-LearningPaths {
    param(
        [string]$Root,
        [string]$OverlayPath,
        [string]$LedgerPath,
        [string]$StatePath,
        [string]$AlertsPath,
        [string]$JournalPath,
        [string]$BotStatePath,
        [string]$SetupsShadowPath,
        [string]$ScreenerLogPath
    )
    if ($Root) { $script:LearningRoot = $Root }
    if ($OverlayPath) { $script:LearningOverlayPath = $OverlayPath }
    if ($LedgerPath) { $script:LearningLedgerPath = $LedgerPath }
    if ($StatePath) { $script:LearningStatePath = $StatePath }
    if ($AlertsPath) { $script:LearningAlertsPath = $AlertsPath }
    if ($JournalPath) { $script:LearningJournalPath = $JournalPath }
    if ($BotStatePath) { $script:LearningBotStatePath = $BotStatePath }
    if ($SetupsShadowPath) { $script:LearningSetupsShadowPath = $SetupsShadowPath }
    if ($ScreenerLogPath) { $script:LearningScreenerLogPath = $ScreenerLogPath }
}

function Get-LearningMode($cfg) {
    $raw = $null
    if ($null -ne $cfg -and $null -ne $cfg.learning_mode) { $raw = [string]$cfg.learning_mode }
    $m = if ($raw) { $raw.Trim().ToLowerInvariant() } else { "live" }
    if ($m -in @("off", "shadow", "live")) { return $m }
    return "live"
}

# Parameters the learner may move. Step is the most one update may change.
# Min/Max are absolute rails. Base is the shipped value when the overlay is empty.
function Get-LearningTunableCatalog {
    return @(
        [pscustomobject]@{ Name = "aggr.max_risk_pct"; Base = 1.75; Step = 0.10; Min = 1.00; Max = 2.00; Kind = "size" }
        [pscustomobject]@{ Name = "aggr.call_premium_pct"; Base = 1.00; Step = 0.10; Min = 0.50; Max = 1.50; Kind = "size" }
        [pscustomobject]@{ Name = "aggr.dummy_tp_r"; Base = 3.50; Step = 0.25; Min = 3.00; Max = 4.50; Kind = "target" }
        [pscustomobject]@{ Name = "aggr.swing_stop_atr_mult"; Base = 2.00; Step = 0.10; Min = 1.50; Max = 2.50; Kind = "stop" }
        [pscustomobject]@{ Name = "aggr.max_extension_atr"; Base = 3.00; Step = 0.25; Min = 2.00; Max = 4.00; Kind = "filter" }
        [pscustomobject]@{ Name = "entry_min_stop_atr"; Base = 0.50; Step = 0.05; Min = 0.35; Max = 0.75; Kind = "stop" }
        [pscustomobject]@{ Name = "aggr.conf_floor_bull"; Base = 70; Step = 2; Min = 60; Max = 85; Kind = "filter" }
        [pscustomobject]@{ Name = "aggr.conf_floor_neutral"; Base = 80; Step = 2; Min = 70; Max = 90; Kind = "filter" }
        [pscustomobject]@{ Name = "aggr.regime_size_bull"; Base = 1.00; Step = 0.05; Min = 0.80; Max = 1.00; Kind = "regime" }
        [pscustomobject]@{ Name = "aggr.regime_size_neutral"; Base = 0.50; Step = 0.05; Min = 0.25; Max = 0.70; Kind = "regime" }
        [pscustomobject]@{ Name = "aggr.regime_size_bear"; Base = 0.75; Step = 0.05; Min = 0.40; Max = 0.90; Kind = "regime" }
        [pscustomobject]@{ Name = "aggr.regime_size_ranging"; Base = 0.60; Step = 0.05; Min = 0.30; Max = 0.80; Kind = "regime" }
        [pscustomobject]@{ Name = "aggr.vix_size_elevated"; Base = 0.60; Step = 0.05; Min = 0.40; Max = 0.80; Kind = "regime" }
        [pscustomobject]@{ Name = "aggr.vix_size_high"; Base = 0.40; Step = 0.05; Min = 0.25; Max = 0.60; Kind = "regime" }
        [pscustomobject]@{ Name = "aggr.vix_size_panic"; Base = 0.25; Step = 0.05; Min = 0.15; Max = 0.40; Kind = "regime" }
        [pscustomobject]@{ Name = "score.S020"; Base = 0.50; Step = 0.10; Min = 0.20; Max = 0.80; Kind = "score" }
        [pscustomobject]@{ Name = "score.S021_extreme"; Base = 3.00; Step = 0.20; Min = 2.00; Max = 4.00; Kind = "score" }
        [pscustomobject]@{ Name = "score.S021_high"; Base = 2.00; Step = 0.20; Min = 1.20; Max = 2.80; Kind = "score" }
        [pscustomobject]@{ Name = "score.S021_elevated"; Base = 1.00; Step = 0.10; Min = 0.50; Max = 1.50; Kind = "score" }
        [pscustomobject]@{ Name = "score.S022_large"; Base = 2.00; Step = 0.20; Min = 1.20; Max = 2.80; Kind = "score" }
        [pscustomobject]@{ Name = "score.S022_mid"; Base = 1.20; Step = 0.10; Min = 0.60; Max = 1.80; Kind = "score" }
        [pscustomobject]@{ Name = "score.S023_high"; Base = 1.50; Step = 0.10; Min = 0.80; Max = 2.20; Kind = "score" }
        [pscustomobject]@{ Name = "score.S024"; Base = 0.80; Step = 0.10; Min = 0.40; Max = 1.20; Kind = "score" }
        [pscustomobject]@{ Name = "score.S029_hot"; Base = 2.00; Step = 0.20; Min = 1.00; Max = 3.00; Kind = "score" }
        [pscustomobject]@{ Name = "score.S032_proven"; Base = 1.00; Step = 0.10; Min = 0.50; Max = 1.50; Kind = "score" }
    )
}

function Get-LearningTunable([string]$name) {
    foreach ($t in @(Get-LearningTunableCatalog)) {
        if ($t.Name -eq $name) { return $t }
    }
    return $null
}

# Keys the learner must never write. Mode flags stay at their shipped off/shadow
# values; flipping any of them to live is an owner action.
function Get-LearningFrozenKeys {
    return @(
        "learning_mode",
        "max_risk_pct_cap", "aggr.max_risk_pct_cap",
        "aggr.max_portfolio_heat_pct", "aggr.max_notional_pct",
        "aggr.net_exposure_cap_pct", "aggr.net_exposure_cap_enabled",
        "aggr.dd_floor_equity", "aggr.dd_start_equity",
        "aggr.dd_throttle1_pct", "aggr.dd_throttle2_pct",
        "aggr.dd_throttle1_mult", "aggr.dd_throttle2_mult",
        "max_daily_drawdown_pct", "aggr.max_daily_drawdown_pct",
        "aggr.vix_panic_threshold", "aggr.vix_panic_enabled",
        "aggr.max_positions", "aggr.max_stock_positions", "aggr.max_call_positions",
        "max_positions",
        "earnings_enabled", "earnings_session_blackout", "earnings_blackout_sessions",
        "earnings_blackout_days", "earnings_pre_exit_mode", "earnings_pre_exit_atr",
        "pool_liquidity_mode", "pool_min_price", "pool_min_dollar_volume",
        "aggr.short_entry_mode", "aggr.leveraged_block_extra_mode", "aggr.movers_mode",
        "aggr.setups_first_mode", "aggr.flip_be_mode", "aggr.ranging_long_block_mode",
        "aggr.avg_r_sizing_enabled", "aggr.enabled", "aggr.dry_run",
        "paper_trading", "pyramiding_enabled"
    )
}

function Test-LearningFrozenKey([string]$name) {
    $n = ([string]$name).Trim()
    foreach ($k in @(Get-LearningFrozenKeys)) {
        if ($k -eq $n) { return $true }
    }
    if ($n -match '(^|\.)(short_entry_mode|leveraged_block_extra_mode|movers_mode|setups_first_mode|flip_be_mode|ranging_long_block_mode|pool_liquidity_mode|earnings_pre_exit_mode)$') {
        return $true
    }
    return $false
}

function Get-LearningConfigValue($cfg, [string]$name) {
    $spec = Get-LearningTunable $name
    $fallback = if ($spec) { [double]$spec.Base } else { $null }
    if ($null -eq $cfg) { return $fallback }
    if ($name.StartsWith("aggr.")) {
        $leaf = $name.Substring(5)
        if ($null -ne $cfg.aggr -and $null -ne $cfg.aggr.$leaf) {
            try { return [double]$cfg.aggr.$leaf } catch { return $fallback }
        }
        return $fallback
    }
    if ($name.StartsWith("score.")) { return $fallback }
    if ($null -ne $cfg.$name) {
        try { return [double]$cfg.$name } catch { return $fallback }
    }
    return $fallback
}

function Set-LearningConfigValue($cfg, [string]$name, [double]$value) {
    if ($null -eq $cfg) { return }
    if ($name.StartsWith("aggr.")) {
        if ($null -eq $cfg.aggr) { return }
        $leaf = $name.Substring(5)
        $cfg.aggr | Add-Member -NotePropertyName $leaf -NotePropertyValue $value -Force
        return
    }
    if ($name.StartsWith("score.")) { return }
    $cfg | Add-Member -NotePropertyName $name -NotePropertyValue $value -Force
}

# Step, rail, and hard-cap check for one proposed move. $enforceStep is false
# when validating a stored overlay, which may sit several accepted steps from base.
function Test-LearningChangeAllowed($cfg, [string]$name, [double]$before, [double]$after, [bool]$enforceStep = $true) {
    if (Test-LearningFrozenKey $name) {
        return [pscustomobject]@{ Ok = $false; Reason = "frozen_key" }
    }
    $spec = Get-LearningTunable $name
    if ($null -eq $spec) {
        return [pscustomobject]@{ Ok = $false; Reason = "not_tunable" }
    }
    if ([double]::IsNaN($after) -or [double]::IsInfinity($after)) {
        return [pscustomobject]@{ Ok = $false; Reason = "not_numeric" }
    }
    if ($after -lt ([double]$spec.Min - 1e-9) -or $after -gt ([double]$spec.Max + 1e-9)) {
        return [pscustomobject]@{ Ok = $false; Reason = "outside_bounds" }
    }
    if ($enforceStep) {
        $delta = [Math]::Abs($after - $before)
        if ($delta -lt 1e-9) {
            return [pscustomobject]@{ Ok = $false; Reason = "no_change" }
        }
        if ($delta -gt ([double]$spec.Step + 1e-9)) {
            return [pscustomobject]@{ Ok = $false; Reason = "step_limit" }
        }
    }
    if ($name -eq "aggr.max_risk_pct") {
        $cap = 2.0
        if ($null -ne $cfg -and $null -ne $cfg.aggr -and $null -ne $cfg.aggr.max_risk_pct_cap) {
            try { $cap = [double]$cfg.aggr.max_risk_pct_cap } catch { $cap = 2.0 }
        }
        if ($cap -gt 2.0) { $cap = 2.0 }
        if ($after -gt $cap + 1e-9 -or $after -gt 2.0 + 1e-9) {
            return [pscustomobject]@{ Ok = $false; Reason = "max_risk_pct_cap" }
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = "ok" }
}

function Get-LearningMean($xs) {
    $a = @($xs | Where-Object { $null -ne $_ })
    if ($a.Count -eq 0) { return $null }
    return (($a | Measure-Object -Average).Average)
}

# Same percentile bootstrap as tools/eval_setups_first.ps1.
function Get-LearningBootstrapDiff($pairs, [int]$n, [int]$seed) {
    $rng = [System.Random]::new($seed)
    $diffs = @()
    $list = @($pairs)
    if ($list.Count -eq 0) { return $null }
    for ($i = 0; $i -lt $n; $i++) {
        $sample = @()
        for ($j = 0; $j -lt $list.Count; $j++) {
            $sample += $list[$rng.Next(0, $list.Count)]
        }
        $ma = Get-LearningMean @($sample | ForEach-Object { $_.A })
        $mb = Get-LearningMean @($sample | ForEach-Object { $_.B })
        if ($null -ne $ma -and $null -ne $mb) { $diffs += ($ma - $mb) }
    }
    $sorted = @($diffs | Sort-Object)
    if ($sorted.Count -eq 0) { return $null }
    $lo = $sorted[[int][Math]::Floor(0.025 * ($sorted.Count - 1))]
    $hi = $sorted[[int][Math]::Floor(0.975 * ($sorted.Count - 1))]
    return [pscustomobject]@{ Lo = $lo; Hi = $hi; Mean = (Get-LearningMean $diffs) }
}

# $pairsImprove: @{A=candidate R; B=baseline R}
# $pairsRandom:  @{A=candidate R; B=random-baseline R}
function Test-LearningEvidenceBar($pairsImprove, $pairsRandom, [int]$minSample = 30, [int]$bootstrap = 1000, [int]$seed = 31) {
    $imp = @($pairsImprove)
    $rnd = @($pairsRandom)
    $n = $imp.Count
    $result = [ordered]@{
        Pass = $false
        Reason = ""
        N = $n
        MeanCandidate = $null
        MeanBaseline = $null
        MeanRandom = $null
        Diff = $null
        CiLo = $null
        CiHi = $null
        RandomDiff = $null
        BeatRandom = $false
    }
    if ($n -lt $minSample) {
        $result.Reason = "insufficient_sample"
        return [pscustomobject]$result
    }
    $meanA = Get-LearningMean @($imp | ForEach-Object { $_.A })
    $meanB = Get-LearningMean @($imp | ForEach-Object { $_.B })
    $result.MeanCandidate = $meanA
    $result.MeanBaseline = $meanB
    if ($null -eq $meanA -or $null -eq $meanB) {
        $result.Reason = "missing_r"
        return [pscustomobject]$result
    }
    $result.Diff = $meanA - $meanB
    $ci = Get-LearningBootstrapDiff $imp $bootstrap $seed
    if ($null -eq $ci) {
        $result.Reason = "bootstrap_failed"
        return [pscustomobject]$result
    }
    $result.CiLo = $ci.Lo
    $result.CiHi = $ci.Hi
    if (-not ($ci.Lo -gt 0)) {
        $result.Reason = "ci_not_above_zero"
        return [pscustomobject]$result
    }
    if ($rnd.Count -lt $minSample) {
        $result.Reason = "random_baseline_insufficient"
        return [pscustomobject]$result
    }
    $meanR = Get-LearningMean @($rnd | ForEach-Object { $_.B })
    $meanC = Get-LearningMean @($rnd | ForEach-Object { $_.A })
    $result.MeanRandom = $meanR
    if ($null -eq $meanR -or $null -eq $meanC) {
        $result.Reason = "random_baseline_missing"
        return [pscustomobject]$result
    }
    $result.RandomDiff = $meanC - $meanR
    $result.BeatRandom = ($meanC -gt $meanR)
    if (-not $result.BeatRandom) {
        $result.Reason = "does_not_beat_random"
        return [pscustomobject]$result
    }
    $result.Pass = $true
    $result.Reason = "passed"
    return [pscustomobject]$result
}

function Read-LearningJson([string]$path) {
    if (-not (Test-Path $path)) { return $null }
    try { return (Get-Content $path -Raw | ConvertFrom-Json) } catch { return $null }
}

function Write-LearningJson([string]$path, $obj) {
    $dir = Split-Path -Parent $path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    ($obj | ConvertTo-Json -Depth 8) | Set-Content -Path $path -Encoding utf8
}

function Read-LearningOverlay {
    $o = Read-LearningJson $script:LearningOverlayPath
    if ($null -eq $o) {
        return [pscustomobject]@{ updated_at = $null; params = [pscustomobject]@{} }
    }
    if ($null -eq $o.params) { $o | Add-Member -NotePropertyName params -NotePropertyValue ([pscustomobject]@{}) -Force }
    return $o
}

function Read-LearningState {
    $s = Read-LearningJson $script:LearningStatePath
    if ($null -eq $s) {
        return [pscustomobject]@{
            processed_ids = @()
            active_change = $null
            last_eval_at = $null
        }
    }
    if ($null -eq $s.processed_ids) { $s | Add-Member -NotePropertyName processed_ids -NotePropertyValue @() -Force }
    return $s
}

function Write-LearningLedger($rec) {
    $path = $script:LearningLedgerPath
    $dir = Split-Path -Parent $path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    try {
        ($rec | ConvertTo-Json -Compress -Depth 8) | Add-Content -Path $path -Encoding utf8
    } catch {
        Write-Host ("  [LEARN][WARN] could not write ledger: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
    }
}

function Test-LearningAlertWritten([string]$dedupe) {
    $path = $script:LearningAlertsPath
    if (-not (Test-Path $path)) { return $false }
    foreach ($line in @(Get-Content $path -ErrorAction SilentlyContinue)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try {
            $row = $line | ConvertFrom-Json
            if ([string]$row.dedupe_key -eq $dedupe) { return $true }
        } catch {}
    }
    return $false
}

function Write-LearningAlert([string]$type, [string]$dedupe, $fields) {
    if (Test-LearningAlertWritten $dedupe) { return }
    $path = $script:LearningAlertsPath
    $dir = Split-Path -Parent $path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $etDate = ""
    try {
        $tz = $null
        try { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById("Eastern Standard Time") }
        catch { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById("America/New_York") }
        $etDate = [System.TimeZoneInfo]::ConvertTimeFromUtc([datetime]::UtcNow, $tz).ToString("yyyy-MM-dd")
    } catch { $etDate = [datetime]::UtcNow.ToString("yyyy-MM-dd") }
    $rec = [ordered]@{
        ts = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        et_date = $etDate
        type = $type
        severity = "warning"
        dedupe_key = $dedupe
        watch = "data/alerts.jsonl field type=$type (dedupe_key=$dedupe)"
    }
    if ($fields) {
        foreach ($k in @($fields.Keys)) { $rec[$k] = $fields[$k] }
    }
    try {
        ($rec | ConvertTo-Json -Compress -Depth 6) | Add-Content -Path $path -Encoding utf8
    } catch {
        Write-Host ("  [LEARN][WARN] could not write alert: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
    }
}

function Get-LearningEtDate {
    try {
        $tz = $null
        try { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById("Eastern Standard Time") }
        catch { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById("America/New_York") }
        return [System.TimeZoneInfo]::ConvertTimeFromUtc([datetime]::UtcNow, $tz).ToString("yyyy-MM-dd")
    } catch { return [datetime]::UtcNow.ToString("yyyy-MM-dd") }
}

function ConvertTo-LearningUtc($value) {
    if ($null -eq $value -or [string]$value -eq "") { return $null }
    try {
        if (Get-Command _Journal-AsUtc -ErrorAction SilentlyContinue) { return (_Journal-AsUtc $value) }
    } catch {}
    try { return ([datetime]::Parse([string]$value)).ToUniversalTime() } catch { return $null }
}

function New-LearningSample {
    param($id, $symbol, $r, $regime, $confidence, $strategy, $opened, $closed, $source, $side, $entry, $stop, $exitPx, $riskUsd)
    return [pscustomobject]@{
        Id = [string]$id
        Symbol = [string]$symbol
        R = [double]$r
        Regime = [string]$regime
        Confidence = $(if ($null -ne $confidence) { [int]$confidence } else { 0 })
        Strategy = [string]$strategy
        OpenedAt = $opened
        ClosedAt = $closed
        Source = [string]$source
        Side = [string]$side
        Entry = $entry
        Stop = $stop
        Exit = $exitPx
        RiskUsd = $riskUsd
    }
}

function Get-LearningShadowR($sh) {
    if ($null -ne $sh.r_multiple) { try { return [double]$sh.r_multiple } catch {} }
    $entry = $null; $stop = $null; $exitPx = $null
    try { $entry = [double]$sh.entry } catch {}
    try { $stop = [double]$sh.stop } catch {}
    try { $exitPx = [double]$sh.exit } catch {}
    if ($null -eq $entry -or $null -eq $stop -or $null -eq $exitPx) { return $null }
    $risk = [Math]::Abs($entry - $stop)
    if ($null -ne $sh.limit -and [double]$sh.limit -gt 0) {
        $planned = [Math]::Abs([double]$sh.limit - $stop)
        if ($planned -gt 0) { $risk = $planned }
    }
    if ($risk -le 0) { return $null }
    $dir = if ([string]$sh.side -eq "sell") { -1.0 } else { 1.0 }
    return [Math]::Round($dir * ($exitPx - $entry) / $risk, 4)
}

# Qualifying closes: AGSW-era journal rows plus closed shadow books.
function Get-LearningSamples {
    $out = @()
    $since = ConvertTo-LearningUtc $script:LearningSince
    $journal = Read-LearningJson $script:LearningJournalPath
    if ($journal -and $journal.closed) {
        foreach ($row in @($journal.closed)) {
            if ($null -eq $row -or $null -eq $row.r_multiple) { continue }
            if (($null -ne $row.excluded_from_results -and [bool]$row.excluded_from_results) -or ($null -ne $row.retired -and [bool]$row.retired)) { continue }
            $opened = ConvertTo-LearningUtc $row.opened_at
            if ($null -eq $opened -or ($since -and $opened -lt $since)) { continue }
            $strat = ([string]$row.strategy).ToUpperInvariant()
            if ($strat -eq "PYRA") { continue }
            $id = "journal|{0}|{1}|{2}" -f $row.symbol, $row.opened_at, $row.closed_at
            $out += New-LearningSample $id $row.symbol $row.r_multiple $row.regime $row.confidence $strat $row.opened_at $row.closed_at "journal" $row.side $row.entry $row.stop $row.exit $row.risk_usd
        }
    }
    $state = Read-LearningJson $script:LearningBotStatePath
    if ($state) {
        foreach ($pair in @(
            @{ Rows = $state.aggr_short_shadow_closed; Source = "short_shadow" },
            @{ Rows = $state.aggr_shadow_closed; Source = "dry_shadow" }
        )) {
            foreach ($sh in @($pair.Rows)) {
                if ($null -eq $sh) { continue }
                if ($null -ne $sh.excluded_from_results -and [bool]$sh.excluded_from_results) { continue }
                if ([string]$sh.exit_reason -eq "UNFILLED" -or [string]$sh.exit_reason -like "RETIRED*") { continue }
                $r = Get-LearningShadowR $sh
                if ($null -eq $r) { continue }
                $sym = if ($sh.sym) { $sh.sym } else { $sh.symbol }
                $id = "{0}|{1}|{2}|{3}" -f $pair.Source, $sym, $sh.opened_at, $sh.exit_reason
                $out += New-LearningSample $id $sym $r $sh.regime $sh.confidence $sh.strategy $sh.opened_at $sh.closed_at $pair.Source $sh.side $sh.entry $sh.stop $sh.exit $sh.risk_usd
            }
        }
    }
    return @($out)
}

function Get-LearningJournalRMap {
    $map = @{}
    $journal = Read-LearningJson $script:LearningJournalPath
    if (-not $journal) { return $map }
    foreach ($row in @($journal.closed)) {
        if ($null -eq $row -or -not $row.symbol -or $null -eq $row.r_multiple) { continue }
        $day = ""
        try { $day = ([datetime]::Parse([string]$row.opened_at)).ToString("yyyy-MM-dd") } catch { continue }
        $key = "{0}|{1}" -f $day, ([string]$row.symbol).ToUpperInvariant()
        $map[$key] = [double]$row.r_multiple
    }
    return $map
}

function Read-LearningJsonl([string]$path) {
    $rows = @()
    if (-not (Test-Path $path)) { return $rows }
    foreach ($line in @(Get-Content $path)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { $rows += ($line | ConvertFrom-Json) } catch {}
    }
    return $rows
}

function Get-LearningScorePointsMap {
    $map = @{}
    foreach ($row in @(Read-LearningJsonl $script:LearningScreenerLogPath)) {
        if ([string]$row.type -ne "candidate" -or -not $row.sym) { continue }
        $day = [string]$row.et_date
        if (-not $day) { continue }
        $key = "{0}|{1}" -f $day, ([string]$row.sym).ToUpperInvariant()
        $map[$key] = $row
    }
    return $map
}

function Get-LearningRescored([double]$score, $points, [string]$weightName, [double]$oldW, [double]$newW) {
    if ($oldW -eq 0) { return $score }
    $leaf = $weightName
    if ($weightName.StartsWith("score.")) { $leaf = $weightName.Substring(6) }
    $pointKey = switch ($leaf) {
        "S021_extreme" { "S021" }
        "S021_high" { "S021" }
        "S021_elevated" { "S021" }
        "S022_large" { "S022" }
        "S022_mid" { "S022" }
        "S023_high" { "S023" }
        "S029_hot" { "S029" }
        "S032_proven" { "S032" }
        default { $leaf }
    }
    $pt = $null
    if ($points) {
        if ($points.$pointKey) { $pt = [double]$points.$pointKey }
        elseif ($points[$pointKey]) { $pt = [double]$points[$pointKey] }
    }
    if ($null -eq $pt) { return $score }
    # Only rescale when the logged points match this tier's old weight.
    if ([Math]::Abs($pt - $oldW) -gt 0.051 -and [Math]::Abs($pt + $oldW) -gt 0.051) { return $score }
    $scaled = $pt * ($newW / $oldW)
    return ($score - $pt + $scaled)
}

function Get-LearningRandomIndex([int]$count, [string]$seed) {
    if ($count -le 0) { return 0 }
    $h = 0
    foreach ($ch in ([string]$seed).ToCharArray()) { $h = (($h * 33) + [int]$ch) -band 0x7fffffff }
    return ($h % $count)
}

# Build paired R samples for one candidate value.
function Get-LearningCandidatePairs($cfg, $samples, [string]$name, [double]$before, [double]$after) {
    $spec = Get-LearningTunable $name
    $improve = @()
    $random = @()
    if ($null -eq $spec) { return [pscustomobject]@{ Improve = $improve; Random = $random; Reason = "not_tunable" } }

    if ($spec.Kind -eq "score") {
        $rMap = Get-LearningJournalRMap
        $ptMap = Get-LearningScorePointsMap
        $rows = @(Read-LearningJsonl $script:LearningSetupsShadowPath)
        foreach ($row in $rows) {
            $day = [string]$row.et_date
            $valid = @($row.valid | Where-Object { $_ -and $_.sym })
            if ($valid.Count -eq 0) { continue }
            $rescored = @()
            foreach ($v in $valid) {
                $sym = ([string]$v.sym).ToUpperInvariant()
                $score = if ($null -ne $v.score) { [double]$v.score } else { 0.0 }
                $ptRow = $ptMap["{0}|{1}" -f $day, $sym]
                $points = if ($ptRow) { $ptRow.points } else { $null }
                $newScore = Get-LearningRescored $score $points $name $before $after
                $rescored += [pscustomobject]@{ Sym = $sym; Tier = $(if ($v.tier) { [int]$v.tier } else { 3 }); Score = $newScore }
            }
            $pick = @($rescored | Sort-Object @{Expression = "Tier"; Ascending = $true }, @{Expression = "Score"; Descending = $true }, @{Expression = "Sym"; Ascending = $true })[0]
            $baseSym = if ($row.setups_first_pick) { ([string]$row.setups_first_pick).ToUpperInvariant() } elseif ($row.live_pick) { ([string]$row.live_pick).ToUpperInvariant() } else { "" }
            $randSym = if ($row.random_pick) { ([string]$row.random_pick).ToUpperInvariant() } else { "" }
            if (-not $pick -or -not $baseSym -or -not $randSym) { continue }
            $kA = "{0}|{1}" -f $day, $pick.Sym
            $kB = "{0}|{1}" -f $day, $baseSym
            $kR = "{0}|{1}" -f $day, $randSym
            if (-not $rMap.ContainsKey($kA) -or -not $rMap.ContainsKey($kB) -or -not $rMap.ContainsKey($kR)) { continue }
            $improve += [pscustomobject]@{ A = [double]$rMap[$kA]; B = [double]$rMap[$kB] }
            $random += [pscustomobject]@{ A = [double]$rMap[$kA]; B = [double]$rMap[$kR] }
        }
        return [pscustomobject]@{ Improve = $improve; Random = $random; Reason = "score" }
    }

    if ($spec.Kind -eq "filter" -and ($name -eq "aggr.conf_floor_bull" -or $name -eq "aggr.conf_floor_neutral")) {
        $regimeWanted = if ($name -eq "aggr.conf_floor_bull") { "BULL" } else { $null }
        $pool = @($samples | Where-Object {
            if ($regimeWanted) { ([string]$_.Regime).ToUpperInvariant() -eq "BULL" }
            else { ([string]$_.Regime).ToUpperInvariant() -ne "BULL" }
        })
        $kept = @($pool | Where-Object { [int]$_.Confidence -ge [int][Math]::Round($after) })
        $baseKept = @($pool | Where-Object { [int]$_.Confidence -ge [int][Math]::Round($before) })
        foreach ($s in $kept) {
            $improve += [pscustomobject]@{ A = [double]$s.R; B = [double]$s.R }
        }
        # Improvement is kept-set mean vs the current-policy kept set, paired by
        # repeating the baseline mean onto each kept trade so the bootstrap sees
        # the candidate sample. Random baseline: a same-size random subset of the pool.
        $baseMean = Get-LearningMean @($baseKept | ForEach-Object { $_.R })
        $improve = @()
        if ($null -ne $baseMean) {
            foreach ($s in $kept) { $improve += [pscustomobject]@{ A = [double]$s.R; B = [double]$baseMean } }
        }
        $ordered = @($pool | Sort-Object Id)
        if ($ordered.Count -gt 0 -and $kept.Count -gt 0) {
            for ($i = 0; $i -lt $kept.Count; $i++) {
                $idx = Get-LearningRandomIndex $ordered.Count ("{0}|{1}|{2}" -f $name, $after, $i)
                $random += [pscustomobject]@{ A = [double]$kept[$i].R; B = [double]$ordered[$idx].R }
            }
        }
        return [pscustomobject]@{ Improve = $improve; Random = $random; Reason = "filter" }
    }

    if ($spec.Kind -eq "filter" -and $name -eq "aggr.max_extension_atr") {
        # Journal reason carries "ext X.XX ATR" for breakouts. Tightening the gate
        # drops extended breakouts; loosening cannot be replayed without the scan.
        $kept = @()
        $baseKept = @()
        foreach ($s in @($samples)) {
            $ext = $null
            # Samples do not store reason; fall back to treating every sample as kept
            # when extension is unknown. Unknown extension stays in both sets.
            $kept += $s
            $baseKept += $s
        }
        # Without per-trade extension on the sample, this candidate cannot show a
        # different kept set. Mark insufficient by returning the raw sample as a
        # zero-improvement pair only when we later see extension on the journal.
        $journal = Read-LearningJson $script:LearningJournalPath
        $improve = @()
        $random = @()
        $parsed = @()
        if ($journal) {
            foreach ($row in @($journal.closed)) {
                $reason = [string]$row.reason
                if ($reason -notmatch 'ext ([0-9.]+) ATR') { continue }
                $ext = [double]$Matches[1]
                if ($null -eq $row.r_multiple) { continue }
                $opened = ConvertTo-LearningUtc $row.opened_at
                $since = ConvertTo-LearningUtc $script:LearningSince
                if ($null -eq $opened -or ($since -and $opened -lt $since)) { continue }
                $parsed += [pscustomobject]@{ R = [double]$row.r_multiple; Ext = $ext; Id = "{0}|{1}" -f $row.symbol, $row.opened_at }
            }
        }
        $baseKept = @($parsed | Where-Object { $_.Ext -le $before })
        $kept = @($parsed | Where-Object { $_.Ext -le $after })
        $baseMean = Get-LearningMean @($baseKept | ForEach-Object { $_.R })
        if ($null -ne $baseMean) {
            foreach ($s in $kept) { $improve += [pscustomobject]@{ A = [double]$s.R; B = [double]$baseMean } }
        }
        $ordered = @($parsed | Sort-Object Id)
        for ($i = 0; $i -lt $kept.Count; $i++) {
            if ($ordered.Count -eq 0) { break }
            $idx = Get-LearningRandomIndex $ordered.Count ("ext|{0}|{1}" -f $after, $i)
            $random += [pscustomobject]@{ A = [double]$kept[$i].R; B = [double]$ordered[$idx].R }
        }
        return [pscustomobject]@{ Improve = $improve; Random = $random; Reason = "extension" }
    }

    if ($spec.Kind -eq "regime" -or $spec.Kind -eq "size") {
        $metric = {
            param($sample, $value, $paramName)
            $mult = 1.0
            if ($paramName -eq "aggr.max_risk_pct" -or $paramName -eq "aggr.call_premium_pct") {
                $mult = [double]$value
            } elseif ($paramName -like "aggr.regime_size_*") {
                $want = $paramName.Substring("aggr.regime_size_".Length).ToUpperInvariant()
                if (([string]$sample.Regime).ToUpperInvariant() -eq $want) { $mult = [double]$value }
                else { $mult = 1.0 }
            } elseif ($paramName -like "aggr.vix_size_*") {
                $mult = [double]$value
            }
            return ([double]$sample.R * $mult)
        }
        foreach ($s in @($samples)) {
            $a = & $metric $s $after $name
            $b = & $metric $s $before $name
            $improve += [pscustomobject]@{ A = $a; B = $b }
        }
        # Random baseline: a random feasible value of the same parameter, seeded.
        $randVal = [double]$spec.Min + ((Get-LearningRandomIndex 1000 ("rand|{0}|{1}" -f $name, $after)) / 999.0) * ([double]$spec.Max - [double]$spec.Min)
        if ([Math]::Abs($randVal - $before) -lt 1e-9) { $randVal = [double]$spec.Min }
        foreach ($s in @($samples)) {
            $a = & $metric $s $after $name
            $b = & $metric $s $randVal $name
            $random += [pscustomobject]@{ A = $a; B = $b }
        }
        return [pscustomobject]@{ Improve = $improve; Random = $random; Reason = "size_or_regime" }
    }

    if ($spec.Kind -eq "stop" -or $spec.Kind -eq "target") {
        $barsMap = $script:LearningBarsBySymbol
        if ($null -eq $barsMap) {
            return [pscustomobject]@{ Improve = @(); Random = @(); Reason = "no_path_data" }
        }
        $improve = @()
        $random = @()
        $randVal = [double]$spec.Min
        if ([Math]::Abs($randVal - $after) -lt 1e-9) { $randVal = [double]$spec.Max }
        foreach ($s in @($samples)) {
            $sym = ([string]$s.Symbol).ToUpperInvariant()
            if (-not $barsMap.ContainsKey($sym)) { continue }
            $bars = @($barsMap[$sym])
            $baseR = Invoke-LearningReplay $s $bars $name $before $cfg
            $candR = Invoke-LearningReplay $s $bars $name $after $cfg
            $randR = Invoke-LearningReplay $s $bars $name $randVal $cfg
            if ($null -eq $baseR -or $null -eq $candR -or $null -eq $randR) { continue }
            $improve += [pscustomobject]@{ A = [double]$candR; B = [double]$baseR }
            $random += [pscustomobject]@{ A = [double]$candR; B = [double]$randR }
        }
        $reason = if ($improve.Count -eq 0) { "no_path_data" } else { "replay" }
        return [pscustomobject]@{ Improve = $improve; Random = $random; Reason = $reason }
    }

    return [pscustomobject]@{ Improve = @(); Random = @(); Reason = "unsupported" }
}

function Invoke-LearningReplay($sample, $bars, [string]$name, [double]$value, $cfg) {
    if ($null -eq $sample.Entry -or $null -eq $sample.Stop) { return $null }
    $entry = [double]$sample.Entry
    $stop0 = [double]$sample.Stop
    $risk0 = [Math]::Abs($entry - $stop0)
    if ($risk0 -le 0) { return $null }
    $side = ([string]$sample.Side).ToLowerInvariant()
    $isShort = ($side -eq "sell" -or $side -eq "short")
    $stopMult = 2.0
    $targetR = 3.5
    $minStop = 0.5
    if ($cfg -and $cfg.aggr) {
        if ($null -ne $cfg.aggr.swing_stop_atr_mult) { $stopMult = [double]$cfg.aggr.swing_stop_atr_mult }
        if ($null -ne $cfg.aggr.dummy_tp_r) { $targetR = [double]$cfg.aggr.dummy_tp_r }
    }
    if ($cfg -and $null -ne $cfg.entry_min_stop_atr) { $minStop = [double]$cfg.entry_min_stop_atr }
    if ($name -eq "aggr.swing_stop_atr_mult") { $stopMult = $value }
    if ($name -eq "aggr.dummy_tp_r") { $targetR = $value }
    if ($name -eq "entry_min_stop_atr") { $minStop = $value }

    $atr = $risk0 / 2.0
    $strat = ([string]$sample.Strategy).ToUpperInvariant()
    if ($strat -in @("BRKOUT", "BRKDN") -and $stopMult -gt 0) {
        # Original stop was stopMult_at_entry * ATR. Use the shipped 2.0 unless the
        # sample was opened under a learned mult; risk0 / 2.0 is the estimate.
        $atr = $risk0 / 2.0
    }
    $stopDist = [Math]::Max($stopMult * $atr, $minStop * $atr)
    $stop = if ($isShort) { $entry + $stopDist } else { $entry - $stopDist }
    $target = if ($isShort) { $entry - $targetR * $stopDist } else { $entry + $targetR * $stopDist }
    $opened = ConvertTo-LearningUtc $sample.OpenedAt

    foreach ($b in @($bars)) {
        if ($null -eq $b) { continue }
        $t = $null
        try { $t = ConvertTo-LearningUtc $b.Time } catch { $t = $null }
        if ($opened -and $t -and $t -le $opened) { continue }
        $hi = [double]$b.High; $lo = [double]$b.Low; $op = [double]$b.Open
        if (-not $isShort) {
            $stopHit = ($lo -le $stop)
            $tgtHit = ($hi -ge $target)
            if ($stopHit -and $tgtHit) { return (($stop - $entry) / $stopDist) }
            if ($stopHit) {
                $px = if ($op -lt $stop) { $op } else { $stop }
                return (($px - $entry) / $stopDist)
            }
            if ($tgtHit) { return $targetR }
        } else {
            $stopHit = ($hi -ge $stop)
            $tgtHit = ($lo -le $target)
            if ($stopHit -and $tgtHit) { return (($entry - $stop) / $stopDist) }
            if ($stopHit) {
                $px = if ($op -gt $stop) { $op } else { $stop }
                return (($entry - $px) / $stopDist)
            }
            if ($tgtHit) { return $targetR }
        }
    }
    if ($null -ne $sample.Exit) {
        $exitPx = [double]$sample.Exit
        if ($isShort) { return (($entry - $exitPx) / $stopDist) }
        return (($exitPx - $entry) / $stopDist)
    }
    return $null
}

function Get-LearningCurrentValue($cfg, $overlay, [string]$name) {
    if ($overlay -and $overlay.params -and $null -ne $overlay.params.$name) {
        try { return [double]$overlay.params.$name } catch {}
    }
    return (Get-LearningConfigValue $cfg $name)
}

function Get-LearningProposedMoves($cfg, $overlay) {
    $moves = @()
    foreach ($spec in @(Get-LearningTunableCatalog)) {
        $before = Get-LearningCurrentValue $cfg $overlay $spec.Name
        foreach ($dir in @(-1, 1)) {
            $after = [Math]::Round(($before + $dir * [double]$spec.Step), 4)
            $chk = Test-LearningChangeAllowed $cfg $spec.Name $before $after $true
            if ($chk.Ok) {
                $moves += [pscustomobject]@{ Name = $spec.Name; Before = $before; After = $after; Kind = $spec.Kind }
            }
        }
    }
    return $moves
}

function Write-LearningEvalLedger($mode, $move, $evidence, [string]$event, [string]$reason) {
    $rec = [ordered]@{
        ts = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        et_date = Get-LearningEtDate
        event = $event
        learning_mode = $mode
        param = $move.Name
        before = $move.Before
        after = $move.After
        evidence = [ordered]@{
            n = $evidence.N
            mean_candidate = $evidence.MeanCandidate
            mean_baseline = $evidence.MeanBaseline
            mean_random = $evidence.MeanRandom
            diff = $evidence.Diff
            ci_lo = $evidence.CiLo
            ci_hi = $evidence.CiHi
            random_diff = $evidence.RandomDiff
            beat_random = $evidence.BeatRandom
        }
        reason = $reason
    }
    Write-LearningLedger $rec
}

function Save-LearningOverlayParam([string]$name, $value) {
    $overlay = Read-LearningOverlay
    $params = [ordered]@{}
    if ($overlay.params) {
        foreach ($p in $overlay.params.PSObject.Properties) { $params[$p.Name] = $p.Value }
    }
    if ($null -eq $value) { $params.Remove($name) }
    else { $params[$name] = $value }
    $out = [ordered]@{
        updated_at = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        params = $params
    }
    Write-LearningJson $script:LearningOverlayPath $out
}

# Apply overlay onto an in-memory config. Never writes alpaca_config.json.
# shadow/off: leave trading parameters at the base config.
function Apply-LearningOverlay($cfg) {
    if ($null -eq $cfg) { return $cfg }
    $mode = Get-LearningMode $cfg
    $paper = $true
    if ($null -ne $cfg.paper_trading) { $paper = [bool]$cfg.paper_trading }
    if ($mode -ne "live" -or -not $paper) {
        Set-LearningRuntimeDefaults $cfg
        return $cfg
    }
    $overlay = Read-LearningOverlay
    if ($overlay.params) {
        foreach ($p in @($overlay.params.PSObject.Properties)) {
            $name = [string]$p.Name
            $after = $null
            try { $after = [double]$p.Value } catch { continue }
            $before = Get-LearningConfigValue $cfg $name
            $chk = Test-LearningChangeAllowed $cfg $name $before $after $false
            if (-not $chk.Ok) {
                Write-Host ("  [LEARN] overlay refused {0}={1} ({2})" -f $name, $after, $chk.Reason) -ForegroundColor Yellow
                continue
            }
            if ($name.StartsWith("score.")) { continue }
            Set-LearningConfigValue $cfg $name $after
        }
    }
    Set-LearningRuntimeDefaults $cfg
    return $cfg
}

function Set-LearningRuntimeDefaults($cfg) {
    $stop = 2.0
    $target = 3.5
    if ($cfg -and $cfg.aggr) {
        if ($null -ne $cfg.aggr.swing_stop_atr_mult) { try { $stop = [double]$cfg.aggr.swing_stop_atr_mult } catch {} }
        if ($null -ne $cfg.aggr.dummy_tp_r) { try { $target = [double]$cfg.aggr.dummy_tp_r } catch {} }
    }
    if (Get-Command Set-SwingLearningGeometry -ErrorAction SilentlyContinue) {
        Set-SwingLearningGeometry $stop $target
    }
    if (Get-Command Set-ScreenerScoreWeights -ErrorAction SilentlyContinue) {
        $weights = @{}
        $mode = Get-LearningMode $cfg
        $paper = $true
        if ($cfg -and $null -ne $cfg.paper_trading) { $paper = [bool]$cfg.paper_trading }
        if ($mode -eq "live" -and $paper) {
            $overlay = Read-LearningOverlay
            if ($overlay.params) {
                foreach ($p in @($overlay.params.PSObject.Properties)) {
                    if (([string]$p.Name).StartsWith("score.")) {
                        $weights[[string]$p.Name] = $p.Value
                    }
                }
            }
        }
        Set-ScreenerScoreWeights $weights
    }
}

function Invoke-LearningRollback($cfg, $samples, $state, [string]$mode) {
    $active = $state.active_change
    if ($null -eq $active) { return $state }
    $appliedIds = @($active.sample_ids_at_apply)
    $newOnes = @($samples | Where-Object { $appliedIds -notcontains $_.Id })
    if ($newOnes.Count -lt $script:LearningRollbackN) { return $state }
    $watch = @($newOnes | Select-Object -First $script:LearningRollbackN)
    $meanNow = Get-LearningMean @($watch | ForEach-Object { $_.R })
    $baseline = [double]$active.baseline_mean_r
    if ($null -eq $meanNow) { return $state }
    if ($meanNow -lt $baseline) {
        $before = $active.after
        $after = $active.before
        if ($mode -eq "live") {
            Save-LearningOverlayParam ([string]$active.param) $after
            # If the reverted value equals the shipped base, drop the key so the overlay stays a diff.
            $spec = Get-LearningTunable ([string]$active.param)
            if ($spec -and [Math]::Abs(([double]$after) - [double]$spec.Base) -lt 1e-9) {
                Save-LearningOverlayParam ([string]$active.param) $null
            }
        }
        $evidence = [pscustomobject]@{
            N = $watch.Count; MeanCandidate = $meanNow; MeanBaseline = $baseline; MeanRandom = $null
            Diff = ($meanNow - $baseline); CiLo = $null; CiHi = $null; RandomDiff = $null; BeatRandom = $false
        }
        $move = [pscustomobject]@{ Name = $active.param; Before = $before; After = $after }
        Write-LearningEvalLedger $mode $move $evidence "rolled_back" ("underperformed baseline over next {0} trades" -f $script:LearningRollbackN)
        if ($mode -eq "live") {
            $dedupe = "LEARNING_CHANGE_ROLLED_BACK:{0}:{1}" -f $active.param, $active.applied_at
            Write-LearningAlert "LEARNING_CHANGE_ROLLED_BACK" $dedupe @{
                param = $active.param
                before = $before
                after = $after
                baseline_mean_r = $baseline
                watch_mean_r = $meanNow
                n = $watch.Count
                reason = "rollback"
            }
            Write-Host ("  [LEARN] rolled back {0}: {1} -> {2} (next {3} mean R {4:F3} < baseline {5:F3})" -f $active.param, $before, $after, $watch.Count, $meanNow, $baseline) -ForegroundColor Yellow
        } else {
            Write-Host ("  [LEARN][SHADOW] would roll back {0}" -f $active.param) -ForegroundColor DarkCyan
        }
        $state.active_change = $null
    } else {
        Write-LearningLedger ([ordered]@{
            ts = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
            et_date = Get-LearningEtDate
            event = "rollback_hold"
            learning_mode = $mode
            param = $active.param
            before = $active.before
            after = $active.after
            evidence = [ordered]@{ n = $watch.Count; mean_candidate = $meanNow; mean_baseline = $baseline }
            reason = "held_after_rollback_window"
        })
        $state.active_change = $null
    }
    return $state
}

function Invoke-LearningCycle($cfg, $state, $samples = $null) {
    $mode = Get-LearningMode $cfg
    if ($mode -eq "off") { return $cfg }
    if ($null -eq $samples) { $samples = @(Get-LearningSamples) }
    $learnState = Read-LearningState
    $processed = @($learnState.processed_ids | ForEach-Object { [string]$_ })
    $ids = @($samples | ForEach-Object { [string]$_.Id })
    $newIds = @($ids | Where-Object { $processed -notcontains $_ })

    $learnState = Invoke-LearningRollback $cfg $samples $learnState $mode

    if ($newIds.Count -eq 0) {
        $learnState.processed_ids = $ids
        Write-LearningJson $script:LearningStatePath $learnState
        return $cfg
    }

    # An active change is still inside its rollback window: record the closes,
    # do not stack another apply.
    if ($null -ne $learnState.active_change) {
        $learnState.processed_ids = $ids
        $learnState.last_eval_at = (Get-Date).ToUniversalTime().ToString("o")
        Write-LearningJson $script:LearningStatePath $learnState
        return $cfg
    }

    $canFetchBars = $false
    if ($cfg -and $cfg.api_key -and [string]$cfg.api_key -notin @("", "FROM_ENV")) { $canFetchBars = $true }
    if ($null -eq $script:LearningBarsBySymbol -and $canFetchBars -and (Get-Command Get-DailyBars -ErrorAction SilentlyContinue)) {
        $map = @{}
        foreach ($s in @($samples)) {
            $sym = ([string]$s.Symbol).ToUpperInvariant()
            if (-not $sym -or $map.ContainsKey($sym)) { continue }
            try { $map[$sym] = @(Get-DailyBars $cfg $sym) } catch { $map[$sym] = @() }
        }
        $script:LearningBarsBySymbol = $map
    }

    $overlay = Read-LearningOverlay
    $moves = @(Get-LearningProposedMoves $cfg $overlay)
    $best = $null
    $bestEvidence = $null
    foreach ($move in $moves) {
        $pairs = Get-LearningCandidatePairs $cfg $samples $move.Name $move.Before $move.After
        $evidence = Test-LearningEvidenceBar $pairs.Improve $pairs.Random $script:LearningMinSample $script:LearningBootstrap $script:LearningSeed
        $reason = $evidence.Reason
        if (-not $evidence.Pass -and $pairs.Reason -eq "no_path_data") { $reason = "no_path_data" }
        if ($evidence.Pass) {
            Write-LearningEvalLedger $mode $move $evidence "evaluated" "passed"
            if ($null -eq $best -or ([double]$evidence.Diff -gt [double]$bestEvidence.Diff)) {
                $best = $move
                $bestEvidence = $evidence
            }
        } else {
            Write-LearningEvalLedger $mode $move $evidence "rejected" $reason
        }
    }

    if ($null -ne $best) {
        $paper = $true
        if ($null -ne $cfg.paper_trading) { $paper = [bool]$cfg.paper_trading }
        $baselineMean = Get-LearningMean @($samples | ForEach-Object { $_.R })
        if ($mode -eq "live" -and $paper) {
            Save-LearningOverlayParam $best.Name $best.After
            Write-LearningEvalLedger $mode $best $bestEvidence "applied" "passed_evidence_bar"
            $appliedAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
            $dedupe = "LEARNING_CHANGE_APPLIED:{0}:{1}:{2}" -f $best.Name, $best.After, $appliedAt
            Write-LearningAlert "LEARNING_CHANGE_APPLIED" $dedupe @{
                param = $best.Name
                before = $best.Before
                after = $best.After
                n = $bestEvidence.N
                diff = $bestEvidence.Diff
                ci_lo = $bestEvidence.CiLo
                ci_hi = $bestEvidence.CiHi
                reason = "passed_evidence_bar"
            }
            $learnState.active_change = [pscustomobject]@{
                param = $best.Name
                before = $best.Before
                after = $best.After
                applied_at = $appliedAt
                baseline_mean_r = $baselineMean
                sample_ids_at_apply = $ids
            }
            Write-Host ("  [LEARN] applied {0}: {1} -> {2} (n={3}, diff={4:F3}R)" -f $best.Name, $best.Before, $best.After, $bestEvidence.N, $bestEvidence.Diff) -ForegroundColor Cyan
            $cfg = Apply-LearningOverlay $cfg
        } elseif ($mode -eq "live" -and -not $paper) {
            Write-LearningEvalLedger $mode $best $bestEvidence "rejected" "not_paper"
        } else {
            Write-LearningEvalLedger $mode $best $bestEvidence "shadow_would_apply" "passed_evidence_bar"
            Write-Host ("  [LEARN][SHADOW] would apply {0}: {1} -> {2}" -f $best.Name, $best.Before, $best.After) -ForegroundColor DarkCyan
        }
    } else {
        Write-Host ("  [LEARN] no candidate passed the evidence bar ({0} new close(s), mode={1})" -f $newIds.Count, $mode) -ForegroundColor DarkGray
    }

    $learnState.processed_ids = $ids
    $learnState.last_eval_at = (Get-Date).ToUniversalTime().ToString("o")
    Write-LearningJson $script:LearningStatePath $learnState
    return $cfg
}
