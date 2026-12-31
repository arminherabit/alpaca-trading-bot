# Offline evaluation of setups-first vs live order vs random same-day picks.
# Reads data/setups_first_shadow.jsonl and alpaca_journal.json. No network.
# Go (review proposal): an order beats random by at least 0.10R per trade,
# with a 95% range above zero. Kill: no order passes.
#
# Usage:
#   pwsh ./tools/eval_setups_first.ps1
#   pwsh ./tools/eval_setups_first.ps1 -ShadowPath ./data/setups_first_shadow.jsonl -JournalPath ./alpaca_journal.json

param(
    [string]$ShadowPath = "",
    [string]$JournalPath = "",
    [int]$Bootstrap = 1000,
    [int]$Seed = 31
)

$root = Split-Path -Parent $PSScriptRoot
if (-not $ShadowPath) { $ShadowPath = Join-Path $root "data/setups_first_shadow.jsonl" }
if (-not $JournalPath) { $JournalPath = Join-Path $root "alpaca_journal.json" }

function Get-JournalRByDay($journal) {
    $map = @{}
    foreach ($row in @($journal.closed)) {
        if ($null -eq $row -or -not $row.symbol) { continue }
        $day = ""
        try { $day = ([datetime]::Parse([string]$row.opened_at)).ToString("yyyy-MM-dd") } catch { continue }
        $key = "{0}|{1}" -f $day, ([string]$row.symbol).ToUpper()
        if ($null -ne $row.r_multiple) { $map[$key] = [double]$row.r_multiple }
    }
    return $map
}

function Get-Mean($xs) {
    $a = @($xs | Where-Object { $null -ne $_ })
    if ($a.Count -eq 0) { return $null }
    return (($a | Measure-Object -Average).Average)
}

function Get-BootstrapDiff($pairs, [int]$n, [int]$seed) {
    # $pairs: list of @{ A; B } same-day R for order vs random
    $rng = [System.Random]::new($seed)
    $diffs = @()
    if (@($pairs).Count -eq 0) { return $null }
    for ($i = 0; $i -lt $n; $i++) {
        $sample = @()
        for ($j = 0; $j -lt $pairs.Count; $j++) {
            $sample += $pairs[$rng.Next(0, $pairs.Count)]
        }
        $ma = Get-Mean @($sample | ForEach-Object { $_.A })
        $mb = Get-Mean @($sample | ForEach-Object { $_.B })
        if ($null -ne $ma -and $null -ne $mb) { $diffs += ($ma - $mb) }
    }
    $sorted = @($diffs | Sort-Object)
    if ($sorted.Count -eq 0) { return $null }
    $lo = $sorted[[int][Math]::Floor(0.025 * ($sorted.Count - 1))]
    $hi = $sorted[[int][Math]::Floor(0.975 * ($sorted.Count - 1))]
    return [pscustomobject]@{ Lo = $lo; Hi = $hi; Mean = (Get-Mean $diffs) }
}

if (-not (Test-Path $ShadowPath)) {
    Write-Host "No shadow log at $ShadowPath. Run the bot in setups_first_mode=shadow first."
    exit 0
}

$journal = $null
if (Test-Path $JournalPath) {
    try { $journal = Get-Content $JournalPath -Raw | ConvertFrom-Json } catch { $journal = $null }
}
$rMap = if ($journal) { Get-JournalRByDay $journal } else { @{} }

$rows = @()
foreach ($line in @(Get-Content $ShadowPath)) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    try { $rows += ($line | ConvertFrom-Json) } catch {}
}

$orders = @("live", "setups_first", "simple_score", "random")
$pickField = @{
    live = "live_pick"
    setups_first = "setups_first_pick"
    simple_score = "simple_score_pick"
    random = "random_pick"
}

$byOrder = @{}
foreach ($o in $orders) { $byOrder[$o] = @() }
$pairs = @{
    live = @()
    setups_first = @()
    simple_score = @()
}

foreach ($row in $rows) {
    $day = [string]$row.et_date
    $rRand = $null
    if ($row.random_pick) {
        $k = "{0}|{1}" -f $day, ([string]$row.random_pick).ToUpper()
        if ($rMap.ContainsKey($k)) { $rRand = [double]$rMap[$k] }
    }
    foreach ($o in $orders) {
        $sym = [string]$row.($pickField[$o])
        if (-not $sym) { continue }
        $k = "{0}|{1}" -f $day, $sym.ToUpper()
        if (-not $rMap.ContainsKey($k)) { continue }
        $r = [double]$rMap[$k]
        $byOrder[$o] += $r
        if ($o -ne "random" -and $null -ne $rRand) {
            $pairs[$o] += [pscustomobject]@{ A = $r; B = $rRand }
        }
    }
}

Write-Host "Setups-first offline evaluation"
Write-Host ("Shadow rows: {0}" -f $rows.Count)
Write-Host ("Differed from live: {0}" -f @($rows | Where-Object { $_.differed }).Count)
Write-Host ""
Write-Host ("{0,-14} {1,6} {2,8}" -f "Order", "N", "MeanR")
foreach ($o in $orders) {
    $m = Get-Mean $byOrder[$o]
    $ms = if ($null -eq $m) { "n/a" } else { "{0:F3}" -f $m }
    Write-Host ("{0,-14} {1,6} {2,8}" -f $o, @($byOrder[$o]).Count, $ms)
}

Write-Host ""
Write-Host "Go/no-go vs random (need >= +0.10R and 95% range above zero):"
$anyGo = $false
foreach ($o in @("live", "setups_first", "simple_score")) {
    $meanA = Get-Mean $byOrder[$o]
    $meanR = Get-Mean $byOrder["random"]
    if ($null -eq $meanA -or $null -eq $meanR -or @($pairs[$o]).Count -lt 2) {
        Write-Host ("  {0}: insufficient matched outcomes" -f $o)
        continue
    }
    $diff = $meanA - $meanR
    $ci = Get-BootstrapDiff $pairs[$o] $Bootstrap $Seed
    $go = ($diff -ge 0.10 -and $null -ne $ci -and $ci.Lo -gt 0)
    if ($go) { $anyGo = $true }
    $verdict = if ($go) { "GO" } else { "NO-GO" }
    Write-Host ("  {0}: diff={1:F3}R  95%=[{2:F3}, {3:F3}]  {4}" -f $o, $diff, $ci.Lo, $ci.Hi, $verdict)
}

if (-not $anyGo) {
    Write-Host ""
    Write-Host "KILL rule: no order passed. Keep the hard filters; do not promote a ranking change."
} else {
    Write-Host ""
    Write-Host "At least one order met the proposed go metric on the matched journal sample. Live selection is still unchanged."
}
