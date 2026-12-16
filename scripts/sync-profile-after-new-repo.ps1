<#
.SYNOPSIS
新建 GitHub 仓库后，等待约 1 小时再自动触发个人主页 README 同步。

.DESCRIPTION
用法：
  .\sync-profile-after-new-repo.ps1 -RepoName my-new-repo

脚本流程：
  1. 检查 GitHub CLI 登录状态；
  2. 读取新仓库的创建时间 created_at；
  3. 计算 target = created_at + DelayMinutes（默认 60 分钟）；
  4. 到点后在后台（或前台）执行：
     gh workflow run sync-profile.yml --repo difaandailisi/difaandailisi --ref main
  5. 如果运行时已经超过目标时间，则立即触发同步。

可选参数：
  -Owner difaandailisi       新仓库所属账号
  -ProfileRepo difaandailisi/difaandailisi  主页仓库，默认 <Owner>/<Owner>
  -DelayMinutes 60           建仓后等待的分钟数
  -Foreground                在当前窗口等待，不启动后台进程
  -LogPath <path>            日志文件路径，默认 %TEMP%\profile-sync-<仓库名>.log

注意：
  后台模式依赖本机保持开机/登录状态；如果电脑在这 1 小时内关机或重启，
  后台等待进程会终止，届时重新运行本脚本或手动触发工作流即可。
#>

[CmdletBinding()]
param(
  [Parameter(Mandatory = $true, Position = 0)]
  [string]$RepoName,

  [string]$Owner = 'difaandailisi',

  [string]$ProfileRepo = '',

  [ValidateRange(0, 10080)]
  [int]$DelayMinutes = 60,

  [string]$LogPath = '',

  [switch]$Foreground,

  # 内部参数：后台等待进程使用
  [switch]$Worker,

  [string]$TargetTimeUtc = ''
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($ProfileRepo)) {
  $ProfileRepo = "$Owner/$Owner"
}

if ([string]::IsNullOrWhiteSpace($LogPath)) {
  $safeName = $RepoName -replace '[^\w.\-]', '_'
  $LogPath = Join-Path $env:TEMP ("profile-sync-{0}.log" -f $safeName)
}

function Write-Log {
  param([string]$Message)
  $line = "[{0}] {1}" -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message
  Write-Host $line
  try {
    Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
  } catch {
  }
}

function Resolve-GhPath {
  $cmd = Get-Command gh -ErrorAction SilentlyContinue
  if ($cmd -and $cmd.Source) {
    return $cmd.Source
  }
  $fallback = 'C:\Program Files\GitHub CLI\gh.exe'
  if (Test-Path -LiteralPath $fallback) {
    return $fallback
  }
  throw '未找到 gh (GitHub CLI)。请先安装并运行 gh auth login。'
}

function Invoke-SyncDispatch {
  $gh = Resolve-GhPath
  Write-Log "触发主页同步：$ProfileRepo (workflow=sync-profile.yml, ref=main)"
  $output = & $gh workflow run sync-profile.yml --repo $ProfileRepo --ref main 2>&1
  foreach ($line in $output) {
    if ($null -ne $line -and $line.ToString().Trim().Length -gt 0) {
      Write-Log $line.ToString()
    }
  }
  if ($LASTEXITCODE -ne 0) {
    throw "gh workflow run 失败，退出码 $LASTEXITCODE"
  }
  Write-Log '主页同步已触发。'
}

function Wait-UntilTarget {
  param([datetime]$TargetUtc)
  while ($true) {
    $remaining = $TargetUtc - (Get-Date).ToUniversalTime()
    if ($remaining.TotalSeconds -le 0) {
      break
    }
    $sleepSeconds = [int][Math]::Min(60, [Math]::Max(1, [Math]::Ceiling($remaining.TotalSeconds)))
    Start-Sleep -Seconds $sleepSeconds
  }
}

# ---------- 后台等待进程模式 ----------
if ($Worker) {
  try {
    $target = [datetime]::Parse(
      $TargetTimeUtc,
      [System.Globalization.CultureInfo]::InvariantCulture,
      [System.Globalization.DateTimeStyles]::RoundtripKind
    ).ToUniversalTime()

    Write-Log "后台等待进程启动，目标时间：$($target.ToString('u'))"
    Wait-UntilTarget -TargetUtc $target

    $attempt = 0
    while ($true) {
      try {
        Invoke-SyncDispatch
        break
      } catch {
        $attempt++
        Write-Log "触发失败（第 $attempt 次）：$($_.Exception.Message)"
        if ($attempt -ge 3) {
          exit 1
        }
        Start-Sleep -Seconds 60
      }
    }
    exit 0
  } catch {
    Write-Log "后台等待进程异常：$($_.Exception.Message)"
    exit 1
  }
}

# ---------- 正常模式：检查仓库并安排触发 ----------
$gh = Resolve-GhPath

& $gh auth status 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) {
  throw 'GitHub CLI 尚未登录，请先运行 gh auth login。'
}

$repoMeta = & $gh repo view "$Owner/$RepoName" --json createdAt,nameWithOwner --jq '[.createdAt, .nameWithOwner] | @tsv' 2>&1
if ($LASTEXITCODE -ne 0) {
  throw "无法读取仓库 $Owner/$RepoName：$repoMeta"
}

$metaLine = ($repoMeta | Select-Object -First 1).ToString().Trim()
$metaParts = $metaLine -split "`t"
if ($metaParts.Count -lt 2) {
  throw "无法解析仓库信息：$metaLine"
}
$createdAtRaw = $metaParts[0]
$repoFullName = $metaParts[1]
$createdAt = [datetime]::Parse(
  $createdAtRaw,
  [System.Globalization.CultureInfo]::InvariantCulture,
  [System.Globalization.DateTimeStyles]::RoundtripKind
).ToUniversalTime()

$target = $createdAt.AddMinutes($DelayMinutes)
$now = (Get-Date).ToUniversalTime()
$waitSeconds = [int][Math]::Max(0, [Math]::Ceiling(($target - $now).TotalSeconds))

Write-Log "仓库：$repoFullName"
Write-Log "创建时间：$($createdAt.ToString('u'))"
Write-Log "目标触发时间：$($target.ToString('u'))（约 $waitSeconds 秒后）"
Write-Log "日志：$LogPath"

if ($waitSeconds -le 0) {
  Write-Log '目标时间已到，立即触发主页同步。'
  Invoke-SyncDispatch
  exit 0
}

if ($Foreground) {
  Write-Log '前台等待中，按 Ctrl+C 可取消...'
  Wait-UntilTarget -TargetUtc $target
  Invoke-SyncDispatch
  exit 0
}

$shell = (Get-Process -Id $PID).Path
$argList = @(
  '-NoProfile',
  '-ExecutionPolicy', 'Bypass',
  '-File', ('"{0}"' -f $PSCommandPath),
  '-Worker',
  '-Owner', $Owner,
  '-RepoName', $RepoName,
  '-ProfileRepo', $ProfileRepo,
  '-DelayMinutes', $DelayMinutes,
  '-TargetTimeUtc', $target.ToString('o'),
  '-LogPath', ('"{0}"' -f $LogPath)
)

Start-Process -FilePath $shell -ArgumentList $argList -WindowStyle Hidden
Write-Log "已启动后台等待进程，将在约 $waitSeconds 秒后自动触发主页同步。"