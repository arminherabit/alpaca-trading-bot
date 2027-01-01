# alpaca_learning.ps1 -- bounded self-learning loop for Opus Aggressive Swing (AGSW).
#
# Cadence: after closed trades are synced (journal) and again after the AGSW
# cycle (shadow books). A parameter is evaluated only when it has 30 new
# affected closes since its last evaluation.
# learning_mode (alpaca_config.json):
#   shadow -- shipped default. Evaluate and ledger only; the overlay is not applied.
#   live   -- on Alpaca paper only, a candidate that passes the evidence bar
#             is written to data/agsw_learned_params.json.
#   off    -- skip the learner. Learned values are not applied.
# Only the exact strings live and shadow are honored. Missing, blank, or any
# other value resolves to off and writes LEARNING_MODE_INVALID.
# A missing or false paper_trading flag blocks applying.
#
# Evidence bar (bootstrap resample with replacement; 99.75% interval uses the
# 0.125 and 99.875 percentiles):
#   - at least 30 closed trades the candidate actually changes
#   - long and short evidence are scored separately
#   - the 99.75% interval of the improvement in R is entirely above zero
#   - candidate mean R beats the random-selection baseline
# One parameter moves per evaluation, and only by that parameter's step.
#
# Rollback: once 30 affected trades have closed after an apply, replay the old
# and new values on those same trades. If the new value's mean R is worse,
# revert it and lock that parameter for 30 closes. That parameter is not
# applied again in the rollback cycle.
#
# Excluded from the sample:
#   - any trade opened before the 2026-10-27 AGSW go-live, including the
#     AEHL dry-shadow row opened 2026-10-14
#   - the five closes whose journal rows were orphaned or force-sold by the
#     2026-12-07 API outage: RKT (closed 2026-12-07), MSFT (2026-12-08),
#     OXY (2026-12-11), ABBV (2026-12-15), GOOGL (2026-12-21).
#     GLD, SOXX, UNH and BAC were orphaned that day and are still open, so
#     they are not closed-trade exclusions. MS closed 2026-12-09 is not in
#     the repair tool's 2026-12-07 orphan list.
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
$script:LearningEvalEvery = 30
$script:LearningRollbackN = 30
$script:LearningLockCloses = 30
$script:LearningBootstrap = 2000
$script:LearningSeed = 31
$script:LearningBarsBySymbol = $null
$script:LearningRulesVersion = 2
# Two-sided 99.75% interval.
$script:LearningCiLoQ = 0.00125
$script:LearningCiHiQ = 0.99875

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

function Get-LearningModeDecision($cfg) {
    $present = $false
    $raw = $null
    if ($null -ne $cfg -and $null -ne $cfg.PSObject -and ($cfg.PSObject.Properties.Name -contains "learning_mode")) {
        $present = $true
        if ($null -ne $cfg.learning_mode) { $raw = [string]$cfg.learning_mode }
    } elseif ($null -ne $cfg -and $null -ne $cfg.learning_mode) {
        $present = $true
        $raw = [string]$cfg.learning_mode
    }
    if ($present -and $raw -ceq "live") { return [pscustomobject]@{ Mode = "live"; Raw = $raw; Invalid = $false } }
    if ($present -and $raw -ceq "shadow") { return [pscustomobject]@{ Mode = "shadow"; Raw = $raw; Invalid = $false } }
    if ($present -and $raw -ceq "off") { return [pscustomobject]@{ Mode = "off"; Raw = $raw; Invalid = $false } }
    $shown = if (-not $present) { "<missing>" } elseif ($null -eq $raw) { "<null>" } else { $raw }
    return [pscustomobject]@{ Mode = "off"; Raw = $shown; Invalid = $true }
}

function Get-LearningMode($cfg) {
    return (Get-LearningModeDecision $cfg).Mode
}

function Test-LearningPaperOn($cfg) {
    if ($null -eq $cfg) { return $false }
    if ($null -eq $cfg.PSObject -or -not ($cfg.PSObject.Properties.Name -contains "paper_trading")) { return $false }
    if ($cfg.paper_trading -is [bool]) { return [bool]$cfg.paper_trading }
    return $false
}

# Parameters the learner may move. Step is the most one update may change.
# Min/Max are absolute rails. Base is the shipped value when the overlay is empty.
function Get-LearningTunableCatalog {
    return @(
        [pscustomobject]@{ Name = "aggr.dummy_tp_r"; Base = 3.50; Step = 0.25; Min = 3.00; Max = 4.50; Kind = "target" }
        [pscustomobject]@{ Name = "aggr.swing_stop_atr_mult"; Base = 2.00; Step = 0.10; Min = 1.50; Max = 2.50; Kind = "stop" }
        [pscustomobject]@{ Name = "aggr.max_extension_atr"; Base = 3.00; Step = 0.25; Min = 2.00; Max = 3.00; Kind = "filter" }
        [pscustomobject]@{ Name = "aggr.conf_floor_bull"; Base = 70; Step = 2; Min = 70; Max = 85; Kind = "filter" }
        [pscustomobject]@{ Name = "aggr.conf_floor_neutral"; Base = 80; Step = 2; Min = 80; Max = 90; Kind = "filter" }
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
        "paper_trading", "pyramiding_enabled",
        "aggr.max_risk_pct", "aggr.call_premium_pct",
        "aggr.regime_size_bull", "aggr.regime_size_neutral", "aggr.regime_size_bear", "aggr.regime_size_ranging",
        "aggr.vix_size_elevated", "aggr.vix_size_high", "aggr.vix_size_panic",
        "entry_min_stop_atr"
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
    $lo = $sorted[[int][Math]::Floor($script:LearningCiLoQ * ($sorted.Count - 1))]
    $hi = $sorted[[int][Math]::Floor($script:LearningCiHiQ * ($sorted.Count - 1))]
    return [pscustomobject]@{ Lo = $lo; Hi = $hi; Mean = (Get-LearningMean $diffs) }
}

# $pairsImprove: @{A=candidate R; B=baseline R}
# $pairsRandom:  @{A=candidate R; B=random-baseline R}
function Get-LearningSideKey($side) {
    $s = ([string]$side).Trim().ToLowerInvariant()
    if ($s -in @("sell", "short")) { return "short" }
    return "long"
}

# Long and short evidence stay separate. A side with any affected trades must
# itself clear the 30-trade bar. Sides are never pooled to reach 30.
function Test-LearningEvidenceBySide($pairsImprove, $pairsRandom, [int]$minSample = 30, [int]$bootstrap = 2000, [int]$seed = 31) {
    $imp = @($pairsImprove)
    $rnd = @($pairsRandom)
    if ($imp.Count -eq 0) {
        return (Test-LearningEvidenceBar @() @() $minSample $bootstrap $seed)
    }
    $sides = @($imp | ForEach-Object { Get-LearningSideKey $_.Side } | Select-Object -Unique)
    $worst = $null
    foreach ($side in $sides) {
        $si = @($imp | Where-Object { (Get-LearningSideKey $_.Side) -eq $side })
        $sr = @($rnd | Where-Object { (Get-LearningSideKey $_.Side) -eq $side })
        $ev = Test-LearningEvidenceBar $si $sr $minSample $bootstrap $seed
        if (-not $ev.Pass) { return $ev }
        if ($null -eq $worst -or [double]$ev.Diff -lt [double]$worst.Diff) { $worst = $ev }
    }
    $worst.N = $imp.Count
    return $worst
}

function Compare-LearningSizedR([double[]]$r, [double]$oldSize, [double]$newSize) {
    # Size changes are judged by new size versus old size, not by mean R > 0.
    $old = @($r | ForEach-Object { [double]$_ * $oldSize })
    $new = @($r | ForEach-Object { [double]$_ * $newSize })
    return [pscustomobject]@{
        MeanOld = (Get-LearningMean $old)
        MeanNew = (Get-LearningMean $new)
        Diff = ((Get-LearningMean $new) - (Get-LearningMean $old))
    }
}

function Test-LearningEvidenceBar($pairsImprove, $pairsRandom, [int]$minSample = 30, [int]$bootstrap = 2000, [int]$seed = 31) {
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

function Get-LearningOutageExclusions {
    # Closed trades whose exits were corrupted or force-booked by the 2026-12-07 outage.
    return @(
        "RKT|2026-12-02",
        "MSFT|2026-12-03",
        "OXY|2026-11-17",
        "ABBV|2026-12-02",
        "GOOGL|2026-11-16"
    )
}

function Test-LearningExcludedTrade($symbol, $openedAt) {
    $opened = ConvertTo-LearningUtc $openedAt
    $since = ConvertTo-LearningUtc $script:LearningSince
    if ($null -eq $opened) { return $true }
    if ($since -and $opened -lt $since) { return $true }
    $day = $opened.ToString("yyyy-MM-dd")
    $key = "{0}|{1}" -f ([string]$symbol).ToUpperInvariant(), $day
    foreach ($ex in @(Get-LearningOutageExclusions)) {
        if ($ex -eq $key) { return $true }
    }
    return $false
}

function ConvertTo-LearningIdStamp($value) {
    $utc = ConvertTo-LearningUtc $value
    if ($null -eq $utc) { return [string]$value }
    return $utc.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
}

function ConvertTo-LearningCanonicalId([string]$id) {
    $parts = @([string]$id -split '\|')
    if ($parts.Count -lt 3) { return [string]$id }
    $stamp = ConvertTo-LearningIdStamp $parts[2]
    if ($parts.Count -ge 4 -and $parts[0] -eq "journal") {
        $closed = ConvertTo-LearningIdStamp $parts[3]
        return ("journal|{0}|{1}|{2}" -f $parts[1], $stamp, $closed)
    }
    return ("{0}|{1}|{2}|{3}" -f $parts[0], $parts[1], $stamp, $parts[3])
}

function Test-LearningHasZone([string]$text) {
    return ($text -match '(Z|[+-]\d{2}:?\d{2})\s*$')
}

# Journal timestamps and the PR #29 processed ids are UTC even when the string
# has no zone. Parsing those as local time shifts them by the machine offset
# (7 hours in PDT, 8 hours in PST).
function ConvertTo-LearningUtc($value) {
    if ($null -eq $value -or [string]$value -eq "") { return $null }
    try {
        if ($value -is [datetime]) {
            $dt = [datetime]$value
            if ($dt.Kind -eq [DateTimeKind]::Utc) { return $dt }
            if ($dt.Kind -eq [DateTimeKind]::Local) { return $dt.ToUniversalTime() }
            return [datetime]::SpecifyKind($dt, [DateTimeKind]::Utc)
        }
        $text = ([string]$value).Trim()
        $styles = [System.Globalization.DateTimeStyles]::AllowWhiteSpaces
        if (Test-LearningHasZone $text) {
            $styles = $styles -bor [System.Globalization.DateTimeStyles]::RoundtripKind
            return ([datetime]::Parse($text, [System.Globalization.CultureInfo]::InvariantCulture, $styles)).ToUniversalTime()
        }
        $styles = $styles -bor [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
        return [datetime]::Parse($text, [System.Globalization.CultureInfo]::InvariantCulture, $styles)
    } catch { return $null }
}

function Get-LearningPacificZone {
    try { return [System.TimeZoneInfo]::FindSystemTimeZoneById("America/Los_Angeles") }
    catch { return [System.TimeZoneInfo]::FindSystemTimeZoneById("Pacific Standard Time") }
}

# PR #31 wrote timezone-less UTC clocks through ToUniversalTime() on the
# America/Los_Angeles box, so the stored Z time is the UTC clock plus the
# Pacific offset. Undo that only when the result matches a real trade id.
function ConvertFrom-LearningPacificShift([string]$id) {
    $parts = @([string]$id -split '\|')
    if ($parts.Count -lt 3) { return $null }
    $zone = Get-LearningPacificZone
    $fix = {
        param($stamp)
        if (-not (Test-LearningHasZone ([string]$stamp))) { return $null }
        $utc = ConvertTo-LearningUtc $stamp
        if ($null -eq $utc) { return $null }
        $local = [System.TimeZoneInfo]::ConvertTimeFromUtc($utc, $zone)
        return [datetime]::SpecifyKind($local, [DateTimeKind]::Utc).ToString("yyyy-MM-ddTHH:mm:ssZ")
    }
    $opened = & $fix $parts[2]
    if (-not $opened) { return $null }
    if ($parts[0] -eq "journal" -and $parts.Count -ge 4) {
        $closed = & $fix $parts[3]
        if (-not $closed) { return $null }
        return ("journal|{0}|{1}|{2}" -f $parts[1], $opened, $closed)
    }
    if ($parts.Count -ge 4) {
        return ("{0}|{1}|{2}|{3}" -f $parts[0], $parts[1], $opened, $parts[3])
    }
    return $null
}

function Get-LearningKnownTradeIds {
    $ids = New-Object System.Collections.Generic.List[string]
    $journal = Read-LearningJson $script:LearningJournalPath
    if ($journal) {
        foreach ($row in @($journal.closed)) {
            if ($null -eq $row -or -not $row.symbol) { continue }
            $ids.Add(("journal|{0}|{1}|{2}" -f $row.symbol, (ConvertTo-LearningIdStamp $row.opened_at), (ConvertTo-LearningIdStamp $row.closed_at)))
        }
    }
    $state = Read-LearningJson $script:LearningBotStatePath
    if ($state) {
        foreach ($pair in @(
            @{ Rows = $state.aggr_shadow_closed; Source = "dry_shadow" },
            @{ Rows = $state.aggr_short_shadow_closed; Source = "short_shadow" }
        )) {
            foreach ($sh in @($pair.Rows)) {
                if ($null -eq $sh) { continue }
                $sym = if ($sh.sym) { $sh.sym } else { $sh.symbol }
                $ids.Add(("{0}|{1}|{2}|{3}" -f $pair.Source, $sym, (ConvertTo-LearningIdStamp $sh.opened_at), $sh.exit_reason))
            }
        }
    }
    return @($ids | Select-Object -Unique)
}

function Repair-LearningProcessedIds($processedIds) {
    $known = @{}
    foreach ($id in @(Get-LearningKnownTradeIds)) { $known[$id] = $true }
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($raw in @($processedIds)) {
        $canon = ConvertTo-LearningCanonicalId ([string]$raw)
        if ($known.ContainsKey($canon)) {
            if (-not $out.Contains($canon)) { $out.Add($canon) }
            continue
        }
        $undone = ConvertFrom-LearningPacificShift $canon
        if ($undone -and $known.ContainsKey($undone)) {
            if (-not $out.Contains($undone)) { $out.Add($undone) }
            continue
        }
        if ($canon -and -not $out.Contains($canon)) { $out.Add($canon) }
    }
    return @($out)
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
            if (Test-LearningExcludedTrade $row.symbol $row.opened_at) { continue }
            $opened = ConvertTo-LearningUtc $row.opened_at
            $strat = ([string]$row.strategy).ToUpperInvariant()
            if ($strat -eq "PYRA") { continue }
            $id = "journal|{0}|{1}|{2}" -f $row.symbol, (ConvertTo-LearningIdStamp $row.opened_at), (ConvertTo-LearningIdStamp $row.closed_at)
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
                $sym = if ($sh.sym) { $sh.sym } else { $sh.symbol }
                if (Test-LearningExcludedTrade $sym $sh.opened_at) { continue }
                $r = Get-LearningShadowR $sh
                if ($null -eq $r) { continue }
                $id = "{0}|{1}|{2}|{3}" -f $pair.Source, $sym, (ConvertTo-LearningIdStamp $sh.opened_at), $sh.exit_reason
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
        if (Test-LearningExcludedTrade $row.symbol $row.opened_at) { continue }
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
            if ($pick.Sym -eq $baseSym) { continue }
            $side = "buy"
            $picked = @($valid | Where-Object { ([string]$_.sym).ToUpperInvariant() -eq $pick.Sym })[0]
            if ($picked -and $picked.side) { $side = [string]$picked.side }
            $improve += [pscustomobject]@{ A = [double]$rMap[$kA]; B = [double]$rMap[$kB]; Side = $side }
            $random += [pscustomobject]@{ A = [double]$rMap[$kA]; B = [double]$rMap[$kR]; Side = $side }
        }
        return [pscustomobject]@{ Improve = $improve; Random = $random; Reason = "score" }
    }

    if ($spec.Kind -eq "filter" -and ($name -eq "aggr.conf_floor_bull" -or $name -eq "aggr.conf_floor_neutral")) {
        # Tightening only. Affected trades are those the new floor drops.
        # Candidate R is 0 (not taken). Improvement is 0 - realized R.
        if ($after -le $before) {
            return [pscustomobject]@{ Improve = @(); Random = @(); Reason = "loosening_not_learnable" }
        }
        $regimeWanted = if ($name -eq "aggr.conf_floor_bull") { "BULL" } else { $null }
        $pool = @($samples | Where-Object {
            if ($regimeWanted) { ([string]$_.Regime).ToUpperInvariant() -eq "BULL" }
            else { ([string]$_.Regime).ToUpperInvariant() -ne "BULL" }
        })
        $dropped = @($pool | Where-Object {
            [int]$_.Confidence -ge [int][Math]::Round($before) -and [int]$_.Confidence -lt [int][Math]::Round($after)
        })
        $ordered = @($pool | Sort-Object Id)
        for ($i = 0; $i -lt $dropped.Count; $i++) {
            $s = $dropped[$i]
            $improve += [pscustomobject]@{ A = 0.0; B = [double]$s.R; Side = [string]$s.Side }
            if ($ordered.Count -gt 0) {
                $idx = Get-LearningRandomIndex $ordered.Count ("{0}|{1}|{2}" -f $name, $after, $s.Id)
                # Skip-benefit of the rule versus skipping a random trade from the same pool.
                $random += [pscustomobject]@{ A = (0.0 - [double]$s.R); B = (0.0 - [double]$ordered[$idx].R); Side = [string]$s.Side }
            }
        }
        return [pscustomobject]@{ Improve = $improve; Random = $random; Reason = "filter" }
    }

    if ($spec.Kind -eq "filter" -and $name -eq "aggr.max_extension_atr") {
        # Tightening only. Affected = breakouts the new gate drops.
        if ($after -ge $before) {
            return [pscustomobject]@{ Improve = @(); Random = @(); Reason = "loosening_not_learnable" }
        }
        $journal = Read-LearningJson $script:LearningJournalPath
        $improve = @()
        $random = @()
        $parsed = @()
        if ($journal) {
            foreach ($row in @($journal.closed)) {
                if (Test-LearningExcludedTrade $row.symbol $row.opened_at) { continue }
                $reason = [string]$row.reason
                if ($reason -notmatch 'ext ([0-9.]+) ATR') { continue }
                if ($null -eq $row.r_multiple) { continue }
                $parsed += [pscustomobject]@{
                    R = [double]$row.r_multiple
                    Ext = [double]$Matches[1]
                    Id = "{0}|{1}" -f $row.symbol, $row.opened_at
                    Side = [string]$row.side
                }
            }
        }
        $dropped = @($parsed | Where-Object { $_.Ext -le $before -and $_.Ext -gt $after })
        $ordered = @($parsed | Sort-Object Id)
        for ($i = 0; $i -lt $dropped.Count; $i++) {
            $s = $dropped[$i]
            $improve += [pscustomobject]@{ A = 0.0; B = [double]$s.R; Side = $s.Side }
            if ($ordered.Count -gt 0) {
                $idx = Get-LearningRandomIndex $ordered.Count ("ext|{0}|{1}" -f $after, $s.Id)
                $random += [pscustomobject]@{ A = (0.0 - [double]$s.R); B = (0.0 - [double]$ordered[$idx].R); Side = $s.Side }
            }
        }
        return [pscustomobject]@{ Improve = $improve; Random = $random; Reason = "extension" }
    }

    if ($spec.Kind -eq "regime" -or $spec.Kind -eq "size") {
        return [pscustomobject]@{ Improve = @(); Random = @(); Reason = "sizing_frozen" }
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
            if ([Math]::Abs(([double]$candR) - ([double]$baseR)) -lt 1e-9) { continue }
            $improve += [pscustomobject]@{ A = [double]$candR; B = [double]$baseR; Side = [string]$s.Side }
            $random += [pscustomobject]@{ A = [double]$candR; B = [double]$randR; Side = [string]$s.Side }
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
    $paper = Test-LearningPaperOn $cfg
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
        $paper = Test-LearningPaperOn $cfg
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

function Get-LearningCountMap($value) {
    # Hashtable.PSObject.Properties includes Keys, and [int] on that collection
    # throws. Read dictionary entries directly, and skip adapter metadata.
    $map = @{}
    if ($null -eq $value) { return $map }
    if ($value -is [hashtable] -or $value -is [System.Collections.IDictionary]) {
        foreach ($k in @($value.Keys)) {
            try { $map[[string]$k] = [int]$value[$k] } catch {}
        }
        return $map
    }
    foreach ($p in @($value.PSObject.Properties)) {
        if ($p.MemberType -ne "NoteProperty") { continue }
        try { $map[[string]$p.Name] = [int]$p.Value } catch {}
    }
    return $map
}

function Get-LearningLockMap($state) {
    if ($null -eq $state) { return @{} }
    return (Get-LearningCountMap $state.locks)
}

# PR #29 state has processed_ids, active_change, and last_eval_at only.
# Add the PR #30 fields and keep the existing history.
function Update-LearningStateSchema($state) {
    if ($null -eq $state) { $state = Read-LearningState }
    if ($null -eq $state.processed_ids) {
        $state | Add-Member -NotePropertyName processed_ids -NotePropertyValue @() -Force
    }
    if ($null -eq $state.rules_version -or [int]$state.rules_version -ne $script:LearningRulesVersion) {
        $state | Add-Member -NotePropertyName rules_version -NotePropertyValue $script:LearningRulesVersion -Force
    }
    $counts = Get-LearningCountMap $state.eval_counts
    $state | Add-Member -NotePropertyName eval_counts -NotePropertyValue $counts -Force
    $locks = Get-LearningCountMap $state.locks
    $state | Add-Member -NotePropertyName locks -NotePropertyValue $locks -Force
    return $state
}

function Invoke-LearningRollback($cfg, $samples, $state, [string]$mode) {
    $active = $state.active_change
    $script:LearningRolledBackParam = $null
    if ($null -eq $active) { return $state }
    $appliedIds = @($active.sample_ids_at_apply)
    $newOnes = @($samples | Where-Object { $appliedIds -notcontains $_.Id })
    $pairs = Get-LearningCandidatePairs $cfg $newOnes ([string]$active.param) ([double]$active.before) ([double]$active.after)
    $affected = @($pairs.Improve)
    if ($affected.Count -lt $script:LearningRollbackN) { return $state }
    $watch = @($affected | Select-Object -First $script:LearningRollbackN)
    $meanNew = Get-LearningMean @($watch | ForEach-Object { $_.A })
    $meanOld = Get-LearningMean @($watch | ForEach-Object { $_.B })
    if ($null -eq $meanNew -or $null -eq $meanOld) { return $state }
    if ($meanNew -lt $meanOld) {
        $before = $active.after
        $after = $active.before
        if ($mode -eq "live" -and (Test-LearningPaperOn $cfg)) {
            Save-LearningOverlayParam ([string]$active.param) $after
            $spec = Get-LearningTunable ([string]$active.param)
            if ($spec -and [Math]::Abs(([double]$after) - [double]$spec.Base) -lt 1e-9) {
                Save-LearningOverlayParam ([string]$active.param) $null
            }
        }
        $evidence = [pscustomobject]@{
            N = $watch.Count; MeanCandidate = $meanNew; MeanBaseline = $meanOld; MeanRandom = $null
            Diff = ($meanNew - $meanOld); CiLo = $null; CiHi = $null; RandomDiff = $null; BeatRandom = $false
        }
        $move = [pscustomobject]@{ Name = $active.param; Before = $before; After = $after }
        Write-LearningEvalLedger $mode $move $evidence "rolled_back" ("replay of old and new on the same {0} affected trades: new mean R {1:F3} < old {2:F3}" -f $watch.Count, $meanNew, $meanOld)
        if ($mode -eq "live" -and (Test-LearningPaperOn $cfg)) {
            $dedupe = "LEARNING_CHANGE_ROLLED_BACK:{0}:{1}" -f $active.param, $active.applied_at
            Write-LearningAlert "LEARNING_CHANGE_ROLLED_BACK" $dedupe @{
                param = $active.param
                before = $before
                after = $after
                old_mean_r = $meanOld
                new_mean_r = $meanNew
                n = $watch.Count
                reason = "rollback_replay"
            }
        }
        $locks = Get-LearningLockMap $state
        $locks[[string]$active.param] = $script:LearningLockCloses
        $state | Add-Member -NotePropertyName locks -NotePropertyValue $locks -Force
        $script:LearningRolledBackParam = [string]$active.param
        $state.active_change = $null
        Write-Host ("  [LEARN] rolled back {0}: replay new {1:F3}R < old {2:F3}R on {3} affected trades" -f $active.param, $meanNew, $meanOld, $watch.Count) -ForegroundColor Yellow
    } else {
        Write-LearningLedger ([ordered]@{
            ts = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
            et_date = Get-LearningEtDate
            event = "rollback_hold"
            learning_mode = $mode
            param = $active.param
            before = $active.before
            after = $active.after
            evidence = [ordered]@{ n = $watch.Count; mean_candidate = $meanNew; mean_baseline = $meanOld }
            reason = "replay_not_worse"
        })
        $state.active_change = $null
    }
    return $state
}

function Write-LearningModeInvalid($decision) {
    $raw = [string]$decision.Raw
    $dedupe = "LEARNING_MODE_INVALID:{0}:{1}" -f (Get-LearningEtDate), $raw
    Write-LearningAlert "LEARNING_MODE_INVALID" $dedupe @{
        raw = $raw
        resolved = "off"
        reason = "learning_mode must be the exact string live or shadow"
    }
    Write-LearningLedger ([ordered]@{
        ts = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        et_date = Get-LearningEtDate
        event = "mode_invalid"
        learning_mode = "off"
        param = $null
        before = $null
        after = $null
        evidence = [ordered]@{ raw = $raw }
        reason = "invalid_learning_mode_resolved_off"
    })
}

function Invoke-LearningCycle($cfg, $state, $samples = $null) {
    $decision = Get-LearningModeDecision $cfg
    if ($decision.Invalid) { Write-LearningModeInvalid $decision }
    $mode = $decision.Mode
    if ($mode -eq "off") { return $cfg }
    if ($null -eq $samples) { $samples = @(Get-LearningSamples) }
    $learnState = Update-LearningStateSchema (Read-LearningState)
    $processed = @(Repair-LearningProcessedIds $learnState.processed_ids)
    $learnState.processed_ids = $processed
    $ids = @($samples | ForEach-Object { ConvertTo-LearningCanonicalId ([string]$_.Id) })
    $newIds = @($ids | Where-Object { $processed -notcontains $_ })

    $learnState = Invoke-LearningRollback $cfg $samples $learnState $mode
    $rolled = $script:LearningRolledBackParam

    # Decrement locks by the number of new qualifying closes.
    $locks = Get-LearningLockMap $learnState
    if ($newIds.Count -gt 0 -and $locks.Count -gt 0) {
        foreach ($k in @($locks.Keys)) {
            $locks[$k] = [Math]::Max(0, [int]$locks[$k] - $newIds.Count)
        }
        $learnState | Add-Member -NotePropertyName locks -NotePropertyValue $locks -Force
    }

    if ($newIds.Count -eq 0) {
        $learnState.processed_ids = @(@($processed) + @($ids) | Select-Object -Unique)
        Write-LearningJson $script:LearningStatePath $learnState
        return $cfg
    }

    # An active change is still inside its rollback window: record the closes,
    # do not stack another apply.
    if ($null -ne $learnState.active_change) {
        $learnState.processed_ids = @(@($processed) + @($ids) | Select-Object -Unique)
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
    $evalCounts = Get-LearningCountMap $learnState.eval_counts
    $locks = Get-LearningLockMap $learnState
    foreach ($move in $moves) {
        if ($rolled -and $move.Name -eq $rolled) {
            Write-LearningEvalLedger $mode $move ([pscustomobject]@{ N = 0; MeanCandidate = $null; MeanBaseline = $null; MeanRandom = $null; Diff = $null; CiLo = $null; CiHi = $null; RandomDiff = $null; BeatRandom = $false }) "rejected" "rollback_same_cycle"
            continue
        }
        if ($locks.ContainsKey($move.Name) -and [int]$locks[$move.Name] -gt 0) {
            Write-LearningEvalLedger $mode $move ([pscustomobject]@{ N = 0; MeanCandidate = $null; MeanBaseline = $null; MeanRandom = $null; Diff = $null; CiLo = $null; CiHi = $null; RandomDiff = $null; BeatRandom = $false }) "rejected" "locked_after_rollback"
            continue
        }
        $pairs = Get-LearningCandidatePairs $cfg $samples $move.Name $move.Before $move.After
        $affectedN = @($pairs.Improve).Count
        $prev = 0
        if ($evalCounts.ContainsKey($move.Name)) { $prev = [int]$evalCounts[$move.Name] }
        if ($affectedN -lt $script:LearningMinSample -or ($affectedN - $prev) -lt $script:LearningEvalEvery) {
            $evidence = [pscustomobject]@{ Pass = $false; Reason = "awaiting_30_new_affected"; N = $affectedN; MeanCandidate = $null; MeanBaseline = $null; MeanRandom = $null; Diff = $null; CiLo = $null; CiHi = $null; RandomDiff = $null; BeatRandom = $false }
            Write-LearningEvalLedger $mode $move $evidence "rejected" $(if ($pairs.Reason -eq "no_path_data") { "no_path_data" } else { "awaiting_30_new_affected" })
            continue
        }
        $evalCounts[$move.Name] = $affectedN
        $evidence = Test-LearningEvidenceBySide $pairs.Improve $pairs.Random $script:LearningMinSample $script:LearningBootstrap $script:LearningSeed
        $reason = $evidence.Reason
        if (-not $evidence.Pass -and $pairs.Reason -in @("no_path_data", "loosening_not_learnable", "sizing_frozen")) { $reason = $pairs.Reason }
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
    $learnState | Add-Member -NotePropertyName eval_counts -NotePropertyValue $evalCounts -Force

    if ($null -ne $best) {
        $paper = Test-LearningPaperOn $cfg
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

    $learnState.processed_ids = @(@($processed) + @($ids) | Select-Object -Unique)
    $learnState.last_eval_at = (Get-Date).ToUniversalTime().ToString("o")
    Write-LearningJson $script:LearningStatePath $learnState
    return $cfg
}
