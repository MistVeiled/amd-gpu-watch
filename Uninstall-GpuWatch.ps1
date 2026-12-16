#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [string]$Destination = 'C:\ProgramData\GpuWatch',
    [switch]$RemoveData
)

$ErrorActionPreference = 'Stop'
$taskName = 'GpuWatch-Monitor'
$Destination = [System.IO.Path]::GetFullPath($Destination).TrimEnd('\')
$appDir = Join-Path $Destination 'app'
$dataDir = Join-Path $Destination 'data'

if ($Destination -match '^[A-Za-z]:$' -or $Destination.Length -lt 12) {
    throw "拒绝操作不安全的安装目录：$Destination"
}

$task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
if ($null -ne $task) {
    Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
    Write-Host "已移除计划任务：$taskName"
} else {
    Write-Host "计划任务未安装：$taskName"
}

if (Test-Path -LiteralPath $appDir -PathType Container) {
    $resolvedApp = [System.IO.Path]::GetFullPath($appDir)
    if (-not $resolvedApp.StartsWith($Destination + '\', [StringComparison]::OrdinalIgnoreCase)) { throw '程序目录路径校验失败。' }
    if ($PSScriptRoot.StartsWith($resolvedApp, [StringComparison]::OrdinalIgnoreCase)) {
        Write-Warning "当前正在从安装目录运行卸载脚本；程序文件将保留，请手动删除 $appDir。"
    } else {
        Remove-Item -LiteralPath $resolvedApp -Recurse -Force
        Write-Host "已移除程序目录：$appDir"
    }
}

if ($RemoveData) {
    $resolvedData = [System.IO.Path]::GetFullPath($dataDir)
    if (-not $resolvedData.StartsWith($Destination + '\', [StringComparison]::OrdinalIgnoreCase)) { throw '数据目录路径校验失败。' }
    if (Test-Path -LiteralPath $resolvedData -PathType Container) {
        Remove-Item -LiteralPath $resolvedData -Recurse -Force
        Write-Host "已删除现场数据：$dataDir"
    }
    if (Test-Path -LiteralPath $Destination -PathType Container) {
        $remaining = @(Get-ChildItem -LiteralPath $Destination -Force -ErrorAction SilentlyContinue)
        if ($remaining.Count -eq 0) { Remove-Item -LiteralPath $Destination -Force }
    }
} else {
    Write-Host "现场数据已保留：$dataDir"
}
