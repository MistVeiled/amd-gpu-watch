[CmdletBinding()]
param(
    [string]$Path,
    [string]$DataRoot,
    [switch]$All,
    [switch]$Open
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

$installedRoot = Join-Path $env:ProgramData 'GpuWatch'
$localRoot = Split-Path -Path $PSScriptRoot -Parent
if ([string]::IsNullOrWhiteSpace($DataRoot)) {
    if (Test-Path -LiteralPath (Join-Path $installedRoot 'data') -PathType Container) { $DataRoot = Join-Path $installedRoot 'data' }
    else { $DataRoot = Join-Path $localRoot 'data' }
}
$DataRoot = [System.IO.Path]::GetFullPath($DataRoot)
$incidentsRoot = Join-Path $DataRoot 'incidents'
$reportsRoot = Join-Path $DataRoot 'reports'
if (-not (Test-Path -LiteralPath $reportsRoot -PathType Container)) { New-Item -ItemType Directory -Path $reportsRoot -Force | Out-Null }

$modulePath = Join-Path $PSScriptRoot 'GpuWatch.Report.psm1'
if (-not (Test-Path -LiteralPath $modulePath -PathType Leaf)) { throw "找不到报告模块：$modulePath" }
Import-Module $modulePath -Force

function Write-AnalysisFiles {
    param([string]$IncidentPath)
    $manifestPath = Join-Path $IncidentPath 'manifest.json'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { throw "该目录不是完整现场：$IncidentPath" }
    $markdown = New-GpuWatchReport -IncidentPath $IncidentPath -AnalysisMode
    $title = Split-Path -Path $IncidentPath -Leaf
    $mdPath = Join-Path $IncidentPath 'report.md'
    $htmlPath = Join-Path $IncidentPath 'report.html'
    [System.IO.File]::WriteAllText($mdPath, $markdown, $script:Utf8NoBom)
    $html = Convert-GpuWatchMarkdownToHtml -Markdown $markdown -Title $title
    [System.IO.File]::WriteAllText($htmlPath, $html, $script:Utf8NoBom)
    $copyPath = Join-Path $reportsRoot ($title + '.md')
    [System.IO.File]::WriteAllText($copyPath, $markdown, $script:Utf8NoBom)
    return [pscustomobject]@{ Incident = $title; IncidentPath = $IncidentPath; Markdown = $mdPath; Html = $htmlPath; ReportCopy = $copyPath }
}

$targets = @()
if (-not [string]::IsNullOrWhiteSpace($Path)) {
    $resolved = [System.IO.Path]::GetFullPath($Path)
    if (-not (Test-Path -LiteralPath $resolved -PathType Container)) { throw "找不到现场目录：$resolved" }
    $targets = @($resolved)
} elseif ($All) {
    if (-not (Test-Path -LiteralPath $incidentsRoot -PathType Container)) { throw "没有现场目录：$incidentsRoot" }
    $targets = @(Get-ChildItem -LiteralPath $incidentsRoot -Directory | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'manifest.json') } | Sort-Object LastWriteTimeUtc -Descending | Select-Object -ExpandProperty FullName)
} else {
    if (-not (Test-Path -LiteralPath $incidentsRoot -PathType Container)) { throw "没有现场目录：$incidentsRoot" }
    $latest = Get-ChildItem -LiteralPath $incidentsRoot -Directory | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'manifest.json') } | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
    if ($null -eq $latest) { throw '目前还没有可分析的现场。' }
    $targets = @($latest.FullName)
}

$results = @()
foreach ($target in $targets) {
    try {
        $result = Write-AnalysisFiles -IncidentPath $target
        $results += $result
        Write-Host "已生成分析：$($result.Html)" -ForegroundColor Green
    } catch {
        Write-Warning ("分析失败：" + $target + [Environment]::NewLine + $_.Exception.Message)
    }
}

$results | Format-Table Incident, Html -AutoSize
if ($Open -and $results.Count -gt 0) { Start-Process -FilePath $results[0].Html | Out-Null }
