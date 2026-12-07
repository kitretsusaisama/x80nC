#Requires -Version 5.1
<#
.SYNOPSIS  Day-complete deterministic backdated history generator (Windows).
.DESCRIPTION
  Appends N commits with assigned author/committer timestamps across a date
  window, guaranteeing at least coverage.min_per_day commits every day.
  Append-only, resumable, never pushes.
.PARAMETER DryRun   Plan + report only.
.PARAMETER Resume   Continue from checkpoint.
.PARAMETER Yes      Skip confirmation.
.PARAMETER Engine   fast-import (default) | porcelain
.PARAMETER NoReset  Leave working tree untouched.
#>
[CmdletBinding()]
param(
  [string]$Config,
  [switch]$DryRun,
  [switch]$Resume,
  [switch]$Yes,
  [ValidateSet('fast-import', 'porcelain')][string]$Engine = 'fast-import',
  [string]$Branch,
  [switch]$NoReset
)

$ErrorActionPreference = 'Stop'
$Version = '2.0.0'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
if (-not $Config) { $Config = Join-Path $PSScriptRoot 'config.json' }

function Write-Log($m) {
  $line = '{0} {1}' -f (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'), $m
  Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8
  Write-Host $line
}
function Write-Step($m) {
  Write-Host "`n==> $m" -ForegroundColor Cyan
  Add-Content -LiteralPath $script:LogFile -Value "==> $m" -Encoding UTF8
}
function Die($m) { Write-Host "ERROR: $m" -ForegroundColor Red; exit 1 }
$script:GitExe = (Get-Command -CommandType Application git -ErrorAction Stop | Select-Object -First 1).Source
function Git {
  param([Parameter(ValueFromRemainingArguments)][string[]]$A)
  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try { & $script:GitExe @A } finally { $ErrorActionPreference = $prev }
}

if (-not (Test-Path -LiteralPath $Config)) { Die "config not found: $Config" }
$Config = (Resolve-Path -LiteralPath $Config).Path
$planEngine = Join-Path $PSScriptRoot 'plan_engine.py'
if (-not (Test-Path -LiteralPath $planEngine)) { Die 'plan_engine.py missing' }

$C = Get-Content -LiteralPath $Config -Raw | ConvertFrom-Json

$Total    = [int]$C.total_commits
$Repo     = if ($C.repository) { $C.repository } else { '.' }
$StartD   = $C.start_date
$EndD     = $C.end_date
$TzName   = if ($C.timezone) { $C.timezone } else { 'Asia/Kolkata' }
$Seed     = [int64]$C.seed
$Ckpt     = if ($C.checkpoint_every) { [int]$C.checkpoint_every } else { 500 }
$Root     = if ($C.history_root) { $C.history_root } else { 'history' }
$StateD   = if ($C.state_dir) { $C.state_dir } else { '.history-gen' }
$LogFile  = if ($C.log_file) { $C.log_file } else { "$StateD/generation.log" }
$Report   = if ($C.report_file) { $C.report_file } else { 'generation-report.json' }
$BodyTpl  = $C.message_body

$State = Join-Path $StateD 'state.json'
$Plan  = Join-Path $StateD 'plan.tsv'
$Stats = Join-Path $StateD 'plan-stats.json'

function Test-Environment {
  Set-Location -LiteralPath $Repo
  [Environment]::CurrentDirectory = (Get-Location -PSProvider FileSystem).ProviderPath
  Git rev-parse --git-dir 2>$null | Out-Null
  if ($LASTEXITCODE -ne 0) { Die "not a Git repository: $Repo" }

  $dirty = @(Git status --porcelain | Where-Object {
    $p = $_.Substring(3).Trim('"')
    $p -ne $StateD -and -not $p.StartsWith("$StateD/") -and $p -ne $Report
  })
  if ($dirty.Count -gt 0 -and -not $Resume) { Die 'working tree not clean; commit or stash first' }

  Ensure-Dirs
  Write-Step "generate-history v$Version"
  Write-Step 'Pre-flight checks'

  if (-not $script:Branch) {
    $b = Git symbolic-ref --quiet --short HEAD 2>$null
    $script:Branch = if ($LASTEXITCODE -eq 0 -and $b) { $b } else { 'main' }
  }
  Git check-ref-format --branch $script:Branch | Out-Null
  if ($LASTEXITCODE -ne 0) { Die "invalid branch: $script:Branch" }
  Write-Log "branch=$Branch engine=$Engine dryRun=$($DryRun.IsPresent) resume=$($Resume.IsPresent)"

  $script:Name  = Git config user.name
  $script:Email = Git config user.email
  if (-not $script:Name)  { Die 'git user.name not configured' }
  if (-not $script:Email) { Die 'git user.email not configured' }

  $script:Base = Git rev-parse --verify --quiet "refs/heads/$Branch"
  if ($LASTEXITCODE -ne 0) { $script:Base = $null }
  if ($script:Base) { Write-Log "appending to existing tip $($script:Base)" }
  else { Write-Log "branch $Branch absent -- new root history" }

  $origin = Git remote get-url origin 2>$null
  if ($LASTEXITCODE -eq 0 -and $origin) { Write-Log "origin: $origin" }
  else { Write-Log "no 'origin' remote configured" }

  $s = [DateTimeOffset]::Parse($StartD, [cultureinfo]::InvariantCulture)
  $e = [DateTimeOffset]::Parse($EndD,   [cultureinfo]::InvariantCulture)
  if ($e -le $s) { Die 'end_date must be after start_date' }

  $days = ($e.Date - $s.Date).Days + 1
  $floor = [int]$C.coverage.min_per_day
  if ($floor * $days -gt $Total) {
    Die "infeasible: $days days x $floor floor = $($floor * $days) > $Total"
  }
  Write-Log "coverage feasible: $days days, floor $floor"
}

function Confirm-Action($msg) {
  if ($Yes) { return $true }
  $a = Read-Host "$msg`nProceed? [y/N]"
  return ($a -eq 'y' -or $a -eq 'Y')
}

function Ensure-Dirs {
  New-Item -ItemType Directory -Force -Path $StateD | Out-Null
  $logDir = Split-Path $LogFile
  if ($logDir) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }
}

function New-Plan {
  Ensure-Dirs
  Write-Step 'Generating day-complete plan'
  & python $planEngine --config $Config --out $Plan --stats $Stats
  if ($LASTEXITCODE -ne 0) { Die 'plan generation failed' }
  $script:PlanSha = (Get-FileHash -LiteralPath $Plan -Algorithm SHA256).Hash
  Write-Log "plan sha256: $script:PlanSha"
}

function Save-State([int]$next) {
  @{
    next_index = $next
    base       = $script:Base
    branch     = $Branch
    seed       = $Seed
    plan_sha   = $script:PlanSha
  } | ConvertTo-Json -Compress | Set-Content -LiteralPath $State -Encoding UTF8
}

function Invoke-FastImport([int]$from, [int]$count) {
  $chunk = Join-Path $env:TEMP ("gh-{0}.fi" -f ([guid]::NewGuid().ToString('N')))
  $rows = [IO.File]::ReadAllLines($Plan)
  $sb = New-Object System.Text.StringBuilder
  [void]$sb.Append("feature done`n")

  $end = [Math]::Min($from - 1 + $count, $rows.Count)
  for ($i = $from - 1; $i -lt $end; $i++) {
    $f = $rows[$i] -split "`t"
    $idx = [int]$f[0]; $ts = $f[1]; $off = $f[2]; $iso = $f[3]
    $path = $f[4]; $ty = $f[5]; $sc = $f[6]; $msg = $f[7]

    $body = $BodyTpl.Replace('{index}', "$idx").Replace('{total}', "$Total").
                      Replace('{iso}', $iso).Replace('{seed}', "$Seed")
    $full = "$msg`n`n$body"

    [void]$sb.Append("commit refs/heads/$Branch`n")
    [void]$sb.Append("author $script:Name <$script:Email> $ts $off`n")
    [void]$sb.Append("committer $script:Name <$script:Email> $ts $off`n")
    [void]$sb.Append("data $([Text.Encoding]::UTF8.GetByteCount($full))`n")
    [void]$sb.Append("$full`n")
    if ($i -eq $from - 1 -and $script:Parent) { [void]$sb.Append("from $script:Parent`n") }

    $content = "$iso $ty($sc)`n$msg`nsynthetic commit $idx/$Total"
    [void]$sb.Append("M 100644 inline $path`n")
    [void]$sb.Append("data $([Text.Encoding]::UTF8.GetByteCount($content))`n")
    [void]$sb.Append("$content`n")

    $latest = "{0:D6}`t{1}`t{2}" -f $idx, $iso, $msg
    [void]$sb.Append("M 100644 inline $Root/latest.txt`n")
    [void]$sb.Append("data $([Text.Encoding]::UTF8.GetByteCount($latest))`n")
    [void]$sb.Append("$latest`n`n")
  }
  [void]$sb.Append("done`n")

  [IO.File]::WriteAllText($chunk, $sb.ToString(), $Utf8NoBom)
  try {
    $p = Start-Process -FilePath 'git' -ArgumentList 'fast-import', '--quiet', '--force' `
         -RedirectStandardInput $chunk -NoNewWindow -PassThru -Wait
    if ($p.ExitCode -ne 0) { Die "fast-import failed at index $from ($($p.ExitCode))" }
  } finally {
    Remove-Item -LiteralPath $chunk -Force -ErrorAction SilentlyContinue
  }
}

function Invoke-Porcelain([int]$from, [int]$count) {
  $rows = [IO.File]::ReadAllLines($Plan)
  $end = [Math]::Min($from - 1 + $count, $rows.Count)
  for ($i = $from - 1; $i -lt $end; $i++) {
    $f = $rows[$i] -split "`t"
    $idx = [int]$f[0]; $off = $f[2]; $iso = $f[3]
    $path = $f[4]; $ty = $f[5]; $sc = $f[6]; $msg = $f[7]

    New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
    [IO.File]::WriteAllText($path, "$iso $ty($sc)`n$msg`n", $Utf8NoBom)

    New-Item -ItemType Directory -Force -Path $Root | Out-Null
    [IO.File]::WriteAllText("$Root/latest.txt", ("{0:D6}`t{1}`t{2}" -f $idx, $iso, $msg), $Utf8NoBom)

    $env:GIT_AUTHOR_DATE = "$iso$off"
    $env:GIT_COMMITTER_DATE = "$iso$off"
    Git add -- $path "$Root/latest.txt"
    if ($LASTEXITCODE -ne 0) { Die "git add failed at index $idx" }
    Git commit --quiet -m $msg
    if ($LASTEXITCODE -ne 0) { Die "git commit failed at index $idx" }
  }
}

function Invoke-Generation {
  if (-not (Confirm-Action "Append $Total commits to '$Branch' in $(Get-Location) via $Engine.")) {
    Write-Log 'aborted by user'; exit 0
  }

  $script:PlanSha = (Get-FileHash -LiteralPath $Plan -Algorithm SHA256).Hash

  if ($Resume) {
    if (-not (Test-Path -LiteralPath $State)) { Die 'no checkpoint to resume from' }
    $st = Get-Content -LiteralPath $State -Raw | ConvertFrom-Json
    $next = [int]$st.next_index
    $script:Base = $st.base
    Write-Log "resuming at index $next"
  } else {
    if ($script:Base) {
      $recov = "refs/history-gen/backup-$((Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ'))"
      Git update-ref $recov $script:Base
      Write-Log "recovery reference: $recov -> $($script:Base)"
    }
    $next = 1
  }

  $script:Parent = Git rev-parse --verify --quiet "refs/heads/$Branch"
  if ($LASTEXITCODE -ne 0) { $script:Parent = $null }
  Save-State $next

  while ($next -le $Total) {
    $n = [Math]::Min($Ckpt, $Total - $next + 1)
    if ($Engine -eq 'porcelain') { Invoke-Porcelain $next $n }
    else { Invoke-FastImport $next $n }
    $next += $n
    $script:Parent = Git rev-parse --verify --quiet "refs/heads/$Branch"
    if ($LASTEXITCODE -ne 0) { $script:Parent = $null }
    Save-State $next
    Write-Log "progress: $($next - 1)/$Total"
  }

  if (-not $NoReset) { Git reset --hard --quiet "refs/heads/$Branch" | Out-Null }
}

function Write-Report([string]$status) {
  $tip = Git rev-parse "refs/heads/$Branch" 2>$null
  if ($LASTEXITCODE -ne 0) { $tip = '' }
  $statsObj = Get-Content -LiteralPath $Stats -Raw | ConvertFrom-Json

  @{
    tool       = @{ name = 'generate-history'; version = $Version; engine = $Engine; dry_run = [bool]$DryRun }
    repository = (Get-Location).Path
    branch     = $Branch
    base_commit = $script:Base
    new_tip    = $tip
    config     = @{ total_commits = $Total; seed = $Seed; start = $StartD; end = $EndD; timezone = $TzName }
    plan_stats = $statsObj
    result     = @{ status = $status; published = 'pending' }
    generated_at = (Get-Date).ToUniversalTime().ToString('o')
    note       = 'Synthetic timestamps, deterministic seed, day-complete coverage.'
  } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $Report -Encoding UTF8
  Write-Log "report: $Report"
}

# ------------------------------------------------------------------ main
Test-Environment

if ($Resume -and (Test-Path -LiteralPath $Plan)) {
  Write-Log 'reusing existing deterministic plan'
  $script:PlanSha = (Get-FileHash -LiteralPath $Plan -Algorithm SHA256).Hash
} else {
  New-Plan
}

Get-Content -LiteralPath $Stats -Raw | Write-Host

if ($DryRun) { Write-Report 'dry-run'; Write-Log 'dry run complete'; exit 0 }

Invoke-Generation
Write-Report 'generated'
$revSpec = if ($script:Base) { "$($script:Base)..refs/heads/$Branch" } else { "refs/heads/$Branch" }
Write-Step "Done -- $((Git rev-list --count $revSpec)) commits appended"
Write-Host "`nVerify:  python verify-history.py --repo . --base '$($script:Base)' --config '$Config'"
Write-Host "Publish: git push origin '$Branch'"