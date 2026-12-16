#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [string]$Destination = 'C:\ProgramData\GpuWatch',
    [switch]$SkipStart
)

$ErrorActionPreference = 'Stop'
$taskName = 'GpuWatch-Monitor'
$Destination = [System.IO.Path]::GetFullPath($Destination)
$appDir = Join-Path $Destination 'app'
$dataDir = Join-Path $Destination 'data'
$logsDir = Join-Path $dataDir 'logs'
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Write-InstallLog {
    param([string]$Message)
    if (-not (Test-Path -LiteralPath $logsDir -PathType Container)) { New-Item -ItemType Directory -Path $logsDir -Force | Out-Null }
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $Message
    [System.IO.File]::AppendAllText((Join-Path $logsDir 'install.log'), $line + [Environment]::NewLine, $utf8)
}

$requiredFiles = @('GpuWatch.ps1', 'GpuWatch.Report.psm1', 'Analyze-GpuWatch.ps1', 'config.json')
foreach ($name in $requiredFiles) {
    $source = Join-Path $PSScriptRoot $name
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "安装包缺少文件：$source" }
}

$parseErrors = $null
[void][System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'GpuWatch.ps1'), [ref]$null, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) { throw ("GpuWatch.ps1 语法检查失败：" + [Environment]::NewLine + (($parseErrors | ForEach-Object { $_.Message }) -join [Environment]::NewLine)) }

New-Item -ItemType Directory -Path $appDir, $dataDir, $logsDir -Force | Out-Null
Write-InstallLog "开始安装到 $Destination"

$existingTask = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
if ($null -ne $existingTask) {
    Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 500
}

foreach ($name in $requiredFiles) {
    $source = Join-Path $PSScriptRoot $name
    $target = Join-Path $appDir $name
    if ($name -eq 'config.json' -and (Test-Path -LiteralPath $target -PathType Leaf)) {
        Write-InstallLog "保留已有配置：$target"
    } else {
        Copy-Item -LiteralPath $source -Destination $target -Force
    }
}
foreach ($name in @('README.md')) {
    $source = Join-Path $PSScriptRoot $name
    if (Test-Path -LiteralPath $source -PathType Leaf) { Copy-Item -LiteralPath $source -Destination (Join-Path $appDir $name) -Force }
}

$installedScript = Join-Path $appDir 'GpuWatch.ps1'
$installedConfig = Join-Path $appDir 'config.json'
$powerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Mode Run -DataRoot "{1}" -ConfigPath "{2}"' -f $installedScript, $dataDir, $installedConfig
$action = New-ScheduledTaskAction -Execute $powerShell -Argument $arguments -WorkingDirectory $appDir
$trigger = New-ScheduledTaskTrigger -AtStartup
$trigger.Delay = 'PT20S'
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero)
try { $settings.Hidden = $true } catch { }
try { $settings.Priority = 6 } catch { }

Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description 'Local AMD GPU/driver black-screen telemetry and forensic capture' -Force | Out-Null
Write-InstallLog "计划任务已注册：$taskName"

if (-not $SkipStart) {
    Start-ScheduledTask -TaskName $taskName
    Start-Sleep -Seconds 8
    $task = Get-ScheduledTask -TaskName $taskName
    $taskInfo = Get-ScheduledTaskInfo -TaskName $taskName
    Write-InstallLog "任务状态：$($task.State)，LastTaskResult=$($taskInfo.LastTaskResult)"
    if ($task.State -ne 'Running') { Write-Warning "计划任务未处于 Running 状态，请查看 $logsDir\monitor-*.log。" }
}

$testOutput = & $powerShell -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $installedScript -Mode Test -DataRoot $dataDir -ConfigPath $installedConfig 2>&1
$testExitCode = $LASTEXITCODE
$testOutput | Set-Content -LiteralPath (Join-Path $logsDir 'install-selftest.txt') -Encoding UTF8
if ($testExitCode -ne 0) { Write-Warning "安装自检返回 ExitCode=$testExitCode，请查看 $logsDir\install-selftest.txt。" }

Write-Host ''
Write-Host 'GpuWatch 安装完成。' -ForegroundColor Green
Write-Host "程序目录：$appDir"
Write-Host "数据目录：$dataDir"
Write-Host "计划任务：$taskName（SYSTEM 权限，开机 20 秒后自动启动）"
Write-Host ''
Write-Host '查看状态：'
Write-Host "  & '$installedScript' -Mode Status"
Write-Host ''
Write-Host '手动抓取：'
Write-Host "  & '$installedScript' -Mode Capture -Reason manual-check"
Write-Host ''
Write-Host '分析最近现场：'
Write-Host "  & '$(Join-Path $appDir 'Analyze-GpuWatch.ps1')' -Open"
Write-Host ''
Write-Host '安装自检结果：'
$testOutput | Write-Host
