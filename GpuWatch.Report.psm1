Set-StrictMode -Version 2.0

function ConvertTo-GpuWatchArray {
    param([Parameter(Mandatory = $false)] $Value)
    if ($null -eq $Value) { return @() }
    return @($Value)
}

function ConvertTo-GpuWatchUtc {
    param([Parameter(Mandatory = $false)] $Value)
    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string]$Value)) { return $null }
    try {
        $dt = [datetime]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
        if ($dt.Kind -eq [DateTimeKind]::Unspecified) { $dt = [DateTime]::SpecifyKind($dt, [DateTimeKind]::Utc) }
        return $dt.ToUniversalTime()
    } catch {
        return $null
    }
}

function Format-GpuWatchTime {
    param($Value)
    $dt = ConvertTo-GpuWatchUtc $Value
    if ($null -eq $dt) { return '' }
    return $dt.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss')
}

function Format-GpuWatchNumber {
    param($Value, [int]$Digits = 1)
    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string]$Value)) { return '' }
    try { return ([double]$Value).ToString("F$Digits", [Globalization.CultureInfo]::InvariantCulture) } catch { return [string]$Value }
}

function Format-GpuWatchCell {
    param($Value, [int]$MaxLength = 180)
    if ($null -eq $Value) { return '' }
    $text = ([string]$Value).Replace('|', '/').Replace("`r", ' ').Replace("`n", ' ').Trim()
    if ($text.Length -gt $MaxLength) { $text = $text.Substring(0, $MaxLength - 3) + '...' }
    return $text
}

function Read-GpuWatchJsonFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Get-GpuWatchTelemetryStats {
    param([string]$IncidentPath)

    $records = @()
    $manifest = Read-GpuWatchJsonFile (Join-Path $IncidentPath 'manifest.json')
    $triggerTime = $null
    if ($null -ne $manifest) {
        if ($manifest.triggerUtc) { $triggerTime = ConvertTo-GpuWatchUtc $manifest.triggerUtc }
        elseif ($manifest.createdUtc) { $triggerTime = ConvertTo-GpuWatchUtc $manifest.createdUtc }
    }
    $telemetryPath = Join-Path $IncidentPath 'telemetry-window.jsonl'
    if (Test-Path -LiteralPath $telemetryPath -PathType Leaf) {
        foreach ($line in Get-Content -LiteralPath $telemetryPath -Encoding UTF8) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try {
                $item = $line | ConvertFrom-Json
                $records += $item
            } catch { }
        }
    }

    $samples = @($records | Where-Object { $_.type -eq 'sample' -and $_.tUtc } | Sort-Object { ConvertTo-GpuWatchUtc $_.tUtc })
    $result = [ordered]@{
        SampleCount = $samples.Count
        FirstSampleUtc = $null
        LastSampleUtc = $null
        LastSampleAgeAtCaptureMinutes = $null
        MaxCpuPercent = $null
        MaxMemoryUsedPercent = $null
        MaxDedicatedMemoryMB = $null
        MaxEngineUtilizationPct = $null
        TopEngine = $null
        TopGpuProcess = $null
        LargeGapCount = 0
        LargestGapSeconds = $null
        LargestGapFromUtc = $null
        LargestGapToUtc = $null
        Gaps = @()
    }

    if ($samples.Count -eq 0) { return [pscustomobject]$result }

    $result.FirstSampleUtc = $samples[0].tUtc
    $result.LastSampleUtc = $samples[-1].tUtc
    $lastSampleTime = ConvertTo-GpuWatchUtc $result.LastSampleUtc
    if ($null -ne $triggerTime -and $null -ne $lastSampleTime) {
        $result.LastSampleAgeAtCaptureMinutes = [math]::Round(($triggerTime - $lastSampleTime).TotalMinutes, 2)
    }

    $engineStats = @{}
    $topProcess = $null
    $lastTime = $null
    $largestGap = 0.0
    foreach ($sample in $samples) {
        if ($null -ne $sample.cpuPct) {
            $v = [double]$sample.cpuPct
            if ($null -eq $result.MaxCpuPercent -or $v -gt [double]$result.MaxCpuPercent) { $result.MaxCpuPercent = $v }
        }
        if ($null -ne $sample.memoryUsedPct) {
            $v = [double]$sample.memoryUsedPct
            if ($null -eq $result.MaxMemoryUsedPercent -or $v -gt [double]$result.MaxMemoryUsedPercent) { $result.MaxMemoryUsedPercent = $v }
        }
        foreach ($mem in (ConvertTo-GpuWatchArray $sample.gpuMemoryMB)) {
            if ($null -ne $mem.dedicatedMB) {
                $v = [double]$mem.dedicatedMB
                if ($null -eq $result.MaxDedicatedMemoryMB -or $v -gt [double]$result.MaxDedicatedMemoryMB) { $result.MaxDedicatedMemoryMB = $v }
            }
        }
        foreach ($engine in (ConvertTo-GpuWatchArray $sample.engineGroups)) {
            if ($null -eq $engine.utilizationPct) { continue }
            $key = ('{0}|{1}' -f [string]$engine.type, [string]$engine.engine)
            $v = [double]$engine.utilizationPct
            if (-not $engineStats.ContainsKey($key)) {
                $engineStats[$key] = [ordered]@{ Type = [string]$engine.type; Engine = [string]$engine.engine; Max = $v; Sum = $v; Count = 1 }
            } else {
                $engineStats[$key].Sum += $v
                $engineStats[$key].Count++
                if ($v -gt $engineStats[$key].Max) { $engineStats[$key].Max = $v }
            }
        }
        foreach ($proc in (ConvertTo-GpuWatchArray $sample.topGpuProcesses)) {
            if ($null -eq $proc.utilizationPct) { continue }
            $v = [double]$proc.utilizationPct
            if ($null -eq $topProcess -or $v -gt [double]$topProcess.utilizationPct) {
                $topProcess = [pscustomobject]@{ TimeUtc = $sample.tUtc; ProcessName = $proc.processName; Pid = $proc.pid; utilizationPct = $v }
            }
        }

        $sampleTime = ConvertTo-GpuWatchUtc $sample.tUtc
        if ($null -ne $lastTime -and $null -ne $sampleTime) {
            $gap = ($sampleTime - $lastTime).TotalSeconds
            if ($gap -gt 15) {
                $result.LargeGapCount++
                $gapItem = [pscustomobject]@{ FromUtc = $lastTime.ToString('o'); ToUtc = $sampleTime.ToString('o'); Seconds = $gap }
                $result.Gaps = @($result.Gaps) + $gapItem
            }
            if ($gap -gt $largestGap) {
                $largestGap = $gap
                $result.LargestGapSeconds = $gap
                $result.LargestGapFromUtc = $lastTime.ToString('o')
                $result.LargestGapToUtc = $sampleTime.ToString('o')
            }
        }
        $lastTime = $sampleTime
    }

    if ($engineStats.Count -gt 0) {
        $best = $engineStats.Values | Sort-Object @{ Expression = { $_.Max }; Descending = $true } | Select-Object -First 1
        $result.MaxEngineUtilizationPct = $best.Max
        $result.TopEngine = ('{0} engine {1}' -f $best.Type, $best.Engine).Trim()
    }
    $result.TopGpuProcess = $topProcess
    return [pscustomobject]$result
}

function Get-GpuWatchEventList {
    param([string]$IncidentPath)

    $events = @()
    foreach ($name in @('events-system.json', 'events-application.json')) {
        $value = Read-GpuWatchJsonFile (Join-Path $IncidentPath $name)
        $events += ConvertTo-GpuWatchArray $value
    }
    return @($events | Sort-Object { ConvertTo-GpuWatchUtc $_.TimeCreatedUtc })
}

function Get-GpuWatchEventFindings {
    param([string]$IncidentPath)

    $events = Get-GpuWatchEventList $IncidentPath
    $findings = @()
    foreach ($event in $events) {
        $provider = [string]$event.ProviderName
        $id = if ($null -ne $event.Id) { [int]$event.Id } else { -1 }
        $message = [string]$event.Message
        $category = $null
        $severity = $null
        $explanation = $null

        if ($provider -match 'Display' -and $id -in @(4101, 4102, 4113)) {
            $category = '显示驱动 TDR / 重置'
            $severity = '关键'
            $explanation = 'Windows 检测到显示驱动未响应并执行/尝试重置。若画面没有恢复，说明重置失败或系统随后整体挂起。'
        } elseif ($provider -match 'WHEA') {
            $category = 'WHEA 硬件错误'
            $severity = '高'
            $explanation = 'WHEA 记录到处理器、PCIe、内存或平台硬件层面的错误，需要优先排查硬件/固件/供电。'
        } elseif ($provider -match 'Kernel-Power' -and $id -eq 41) {
            $category = '异常断电/强制重启'
            $severity = '关键'
            $bug = ''
            if ($message -match '(?i)BugcheckCode\s+(0x[0-9a-f]+|\d+)') { $bug = "，BugcheckCode=$($Matches[1])" }
            $explanation = "Windows 上次没有正常关机$bug。常见于整机冻死后长按电源键、断电、硬件挂起或蓝屏未能正常写盘。"
        } elseif ($provider -match 'EventLog' -and $id -eq 6008) {
            $category = '非正常关机'
            $severity = '关键'
            $explanation = '系统日志服务记录了上一次关机是意外的。'
        } elseif ($id -eq 1001 -and ($provider -match 'BugCheck|WER-SystemErrorReporting')) {
            $category = '蓝屏 BugCheck'
            $severity = '关键'
            $explanation = 'Windows 报告了 BugCheck。结合 dump 和 BugcheckCode 可进一步判断驱动或硬件原因。'
        } elseif ($provider -match 'AMD|amdk|atik|Radeon' -or $message -match '(?i)amdkmdag|amdwddmg|atikmdag|atidxx|amdxx|atio6axx|Radeon') {
            if ($null -eq $event.Level -or [int]$event.Level -le 3) {
                $category = 'AMD 驱动/软件事件'
                $severity = '高'
                $explanation = 'AMD 驱动或相关软件输出了警告/错误，可作为驱动版本或崩溃模块的线索。'
            }
        }

        if ($null -ne $category) {
            $findings += [pscustomobject]@{
                TimeCreatedUtc = $event.TimeCreatedUtc
                Severity = $severity
                Category = $category
                ProviderName = $provider
                Id = $id
                Explanation = $explanation
                Message = $message
            }
        }
    }
    return @($findings)
}

function Get-GpuWatchAnalysisSuggestions {
    param($Stats, $Findings, $Events)

    $suggestions = @()
    $categories = @($Findings | ForEach-Object { $_.Category })
    if ($categories -contains '显示驱动 TDR / 重置') {
        $suggestions += '出现了 TDR/显示驱动重置。优先核对 AMD 驱动版本是否存在 RX 7800 XT 黑屏/TDR 的已知问题，并考虑使用 DDU 在安全模式干净安装另一个版本。'
    }
    if ($categories -contains 'WHEA 硬件错误') {
        $suggestions += '出现 WHEA 错误时，不应只归因于显卡驱动。建议先恢复 BIOS 默认设置、关闭 EXPO/XMP/PBO，检查两根独立 PCIe 供电线、内存、CPU 插槽/针脚和主板 BIOS。'
    }
    if ($categories -contains '异常断电/强制重启' -or $categories -contains '非正常关机') {
        $suggestions += '本次记录包含异常关机。若 Kernel-Power 41 的 BugcheckCode 为 0 且没有 dump，通常更符合整机硬挂起/断电，而不是常规蓝屏。'
    }
    if ($Stats.LargeGapCount -gt 0) {
        $suggestions += "遥测中出现 $($Stats.LargeGapCount) 个超过 15 秒的采样空洞，最大约 $([math]::Round([double]$Stats.LargestGapSeconds, 1)) 秒。请把空洞时间点与画面冻结/黑屏时间对齐；这通常意味着系统调度或磁盘写入已经停顿。"
    }
    if ($null -ne $Stats.LastSampleAgeAtCaptureMinutes -and [double]$Stats.LastSampleAgeAtCaptureMinutes -gt 1) {
        $suggestions += "最后一条遥测距离触发事件约 $([math]::Round([double]$Stats.LastSampleAgeAtCaptureMinutes, 1)) 分钟。这个空档说明监控进程或整台系统在黑屏时已经停止继续落盘，应优先与用户看到黑屏的时间对齐。"
    }
    if ($Stats.MaxDedicatedMemoryMB -gt 0) {
        $suggestions += '显存占用已记录。若最大值明显接近显卡物理显存且异常只在大场景发生，可继续保留每 5 秒数据和游戏内显存设置做对照；但小游戏也黑屏说明不能只按爆显存处理。'
    }
    if (@($Findings).Count -eq 0) {
        $suggestions += '现场中没有发现标准 TDR/WHEA/BugCheck 事件。这很可能是无事件记录的黑屏/整机冻死：保存的迁移前遥测和最终采样缺口尤其重要，建议同时收集 HWiNFO64 CSV 和显示器/显卡温度。'
    }
    $suggestions += '在排除软件前，先做最小变量测试：BIOS 默认值、关闭 EXPO/PBO/显卡超频、单根独立 PCIe 供电、更新主板 BIOS 和芯片组驱动，再用不同驱动版本复现。'
    return $suggestions
}

function New-GpuWatchReport {
    param(
        [Parameter(Mandatory = $true)][string]$IncidentPath,
        [switch]$AnalysisMode
    )

    $manifest = Read-GpuWatchJsonFile (Join-Path $IncidentPath 'manifest.json')
    $trigger = Read-GpuWatchJsonFile (Join-Path $IncidentPath 'trigger.json')
    $systemInfo = Read-GpuWatchJsonFile (Join-Path $IncidentPath 'system-info.json')
    $gpuInfo = Read-GpuWatchJsonFile (Join-Path $IncidentPath 'gpu-info.json')
    $stats = Get-GpuWatchTelemetryStats $IncidentPath
    $findings = @(Get-GpuWatchEventFindings $IncidentPath)
    $events = @(Get-GpuWatchEventList $IncidentPath)
    $suggestions = @(Get-GpuWatchAnalysisSuggestions -Stats $stats -Findings $findings -Events $events)

    $incidentName = Split-Path -Path $IncidentPath -Leaf
    $triggerTime = if ($trigger.TriggerUtc) { $trigger.TriggerUtc } elseif ($manifest.TriggerUtc) { $manifest.TriggerUtc } else { $manifest.CreatedUtc }
    $reason = if ($trigger.Reason) { $trigger.Reason } elseif ($manifest.Reason) { $manifest.Reason } else { 'unknown' }
    $kind = if ($trigger.Kind) { $trigger.Kind } elseif ($manifest.Kind) { $manifest.Kind } else { 'unknown' }

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('# AMD 显卡掉驱动 / 黑屏现场报告')
    $lines.Add('')
    $lines.Add("**现场目录：** ``$IncidentPath``  ")
    $lines.Add("**现场类型：** $kind  ")
    $lines.Add("**触发原因：** $reason  ")
    $lines.Add("**触发时间：** $(Format-GpuWatchTime $triggerTime)  ")
    $lines.Add("**报告生成：** $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  ")
    if ($AnalysisMode) { $lines.Add('**模式：** 重启后复分析') }
    $lines.Add('')

    $computerName = ''
    $osCaption = ''
    $osBuild = ''
    $gpuName = ''
    $driverVersion = ''
    if ($null -ne $systemInfo) {
        $computerName = [string]$systemInfo.ComputerSystem.Name
        if ($null -ne $systemInfo.OperatingSystem) {
            $osCaption = [string]$systemInfo.OperatingSystem.Caption
            $osBuild = [string]$systemInfo.OperatingSystem.BuildNumber
        }
    }
    $gpuControllers = @(ConvertTo-GpuWatchArray $gpuInfo)
    if ($gpuControllers.Count -gt 0) {
        $amdGpu = $gpuControllers | Where-Object { ([string]$_.Name) -match 'AMD|Radeon' -or ([string]$_.PNPDeviceID) -match 'VEN_1002' } | Select-Object -First 1
        if ($null -eq $amdGpu) { $amdGpu = $gpuControllers | Select-Object -First 1 }
        if ($null -ne $amdGpu) {
            $gpuName = [string]$amdGpu.Name
            $driverVersion = [string]$amdGpu.DriverVersion
        }
    }
    $lines.Add('## 系统概要')
    $lines.Add('')
    $lines.Add("- 计算机：$computerName")
    $lines.Add("- 系统：$osCaption (Build $osBuild)")
    $lines.Add("- 显卡：$gpuName")
    $lines.Add("- 驱动版本：$driverVersion")
    $lines.Add('')

    $lines.Add('## 关键结论摘要')
    $lines.Add('')
    if ($findings.Count -gt 0) {
        $criticalCount = @($findings | Where-Object { $_.Severity -eq '关键' }).Count
        $highCount = @($findings | Where-Object { $_.Severity -eq '高' }).Count
        $lines.Add("本次事件范围内识别到 **$($findings.Count)** 条相关系统事件（关键 $criticalCount 条，高 $highCount 条）。")
        foreach ($finding in ($findings | Select-Object -First 5)) {
            $lines.Add("- **$($finding.Severity)**｜$(Format-GpuWatchTime $finding.TimeCreatedUtc)｜$($finding.Category)｜$($finding.ProviderName) / $($finding.Id)")
        }
    } else {
        $lines.Add('本次事件范围内没有发现标准 TDR、WHEA、BugCheck 或异常关机事件。这种黑屏更可能表现为没有任何事件落盘的整机冻死，需重点比较最后遥测时间、采样缺口和重启后的 Kernel-Power 41/6008。')
    }
    if ($stats.SampleCount -gt 0) {
        $lines.Add("- 黑屏前最后一条遥测：$(Format-GpuWatchTime $stats.LastSampleUtc)")
        if ($null -ne $stats.LargestGapSeconds) {
            $lines.Add("- 最大采样间隔：$([math]::Round([double]$stats.LargestGapSeconds, 1)) 秒（$(Format-GpuWatchTime $stats.LargestGapFromUtc) → $(Format-GpuWatchTime $stats.LargestGapToUtc)）")
        }
        if ($null -ne $stats.LastSampleAgeAtCaptureMinutes) {
            $lines.Add("- 最后采样距触发事件：$([math]::Round([double]$stats.LastSampleAgeAtCaptureMinutes, 1)) 分钟")
        }
        $lines.Add("- 遥测样本数：$($stats.SampleCount)；最大 CPU：$(Format-GpuWatchNumber $stats.MaxCpuPercent)%；最大内存占用：$(Format-GpuWatchNumber $stats.MaxMemoryUsedPercent)%；最大专用显存：$(Format-GpuWatchNumber $stats.MaxDedicatedMemoryMB) MB")
        if ($null -ne $stats.MaxEngineUtilizationPct) {
            $lines.Add("- 最高 GPU 引擎计数：$([math]::Round([double]$stats.MaxEngineUtilizationPct, 1))%（$($stats.TopEngine)）")
        }
    } else {
        $lines.Add('- 没有可用的连续遥测样本，无法评估崩溃前资源趋势。')
    }
    $lines.Add('')

    $lines.Add('## 关键系统事件')
    $lines.Add('')
    if ($findings.Count -gt 0) {
        $lines.Add('| 时间 | 级别 | 类别 | 来源/ID | 说明 |')
        $lines.Add('|---|---|---|---|---|')
        foreach ($finding in ($findings | Select-Object -First 40)) {
            $lines.Add("| $(Format-GpuWatchTime $finding.TimeCreatedUtc) | $($finding.Severity) | $(Format-GpuWatchCell $finding.Category 40) | $(Format-GpuWatchCell $finding.ProviderName 60) / $($finding.Id) | $(Format-GpuWatchCell $finding.Explanation 220) |")
        }
    } else {
        $lines.Add('未发现匹配的分类事件。')
    }
    $lines.Add('')

    $lines.Add('## 事件时间线')
    $lines.Add('')
    if ($events.Count -gt 0) {
        $lines.Add('| 时间 | 级别 | 来源 | ID | 摘要 |')
        $lines.Add('|---|---|---|---:|---|')
        foreach ($event in ($events | Select-Object -Last 50)) {
            $lines.Add("| $(Format-GpuWatchTime $event.TimeCreatedUtc) | $(Format-GpuWatchCell $event.LevelDisplayName 20) | $(Format-GpuWatchCell $event.ProviderName 60) | $($event.Id) | $(Format-GpuWatchCell $event.Message 240) |")
        }
    } else {
        $lines.Add('现场包中没有系统/应用事件记录。')
    }
    $lines.Add('')

    $lines.Add('## 遥测与资源趋势')
    $lines.Add('')
    if ($stats.SampleCount -gt 0) {
        $lines.Add('- 首次样本：' + (Format-GpuWatchTime $stats.FirstSampleUtc))
        $lines.Add('- 最后样本：' + (Format-GpuWatchTime $stats.LastSampleUtc))
        $lines.Add('- 最大 CPU：' + (Format-GpuWatchNumber $stats.MaxCpuPercent) + '%')
        $lines.Add('- 最大内存占用：' + (Format-GpuWatchNumber $stats.MaxMemoryUsedPercent) + '%')
        $lines.Add('- 最大专用显存：' + (Format-GpuWatchNumber $stats.MaxDedicatedMemoryMB) + ' MB')
        if ($stats.TopGpuProcess) {
            $lines.Add("- 最高 GPU 占用进程：$($stats.TopGpuProcess.ProcessName) (PID $($stats.TopGpuProcess.Pid))，计数 $([math]::Round([double]$stats.TopGpuProcess.utilizationPct, 1))")
        }
    }
    $lines.Add('')

    $lines.Add('## 可能方向与建议')
    $lines.Add('')
    foreach ($suggestion in $suggestions) { $lines.Add("- $suggestion") }
    $lines.Add('')

    $lines.Add('## 现场文件')
    $lines.Add('')
    if ($null -ne $manifest -and $null -ne $manifest.Collectors) {
        foreach ($collector in @($manifest.Collectors)) {
            $status = if ($collector.Success) { '成功' } else { '失败' }
            $lines.Add("- ``$($collector.File)``：$status $($collector.Error)")
        }
    } else {
        $lines.Add('- 查看本目录下的 JSON、TXT 和 dumps 子目录。')
    }
    $lines.Add('')
    $lines.Add('> 注意：这是一份基于本机事件与遥测的证据摘要，不是对硬件故障的最终结论。若报告中有 WHEA、重复 BugCheck 或持续无事件黑屏，应按硬件/固件/驱动三个方向做隔离验证。')

    return ($lines -join [Environment]::NewLine)
}

function Convert-GpuWatchMarkdownToHtml {
    param([Parameter(Mandatory = $true)][string]$Markdown, [string]$Title = 'AMD GPU Watch Report')
    $encoded = [System.Net.WebUtility]::HtmlEncode($Markdown)
    return @"
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>$([System.Net.WebUtility]::HtmlEncode($Title))</title>
<style>
body{margin:0;background:#11151b;color:#dbe4ef;font:15px/1.55 -apple-system,BlinkMacSystemFont,"Segoe UI","Microsoft YaHei",sans-serif}
main{max-width:1180px;margin:0 auto;padding:28px 22px 60px}
pre{white-space:pre-wrap;word-break:break-word;background:#171d25;border:1px solid #2b3643;border-radius:10px;padding:22px;font:14px/1.6 "Cascadia Mono","SFMono-Regular",Consolas,monospace;overflow:auto}
.note{color:#8fa4ba;margin-bottom:16px}
</style>
</head>
<body><main><div class="note">GpuWatch local forensic report</div><pre>$encoded</pre></main></body>
</html>
"@
}

Export-ModuleMember -Function @(
    'Get-GpuWatchTelemetryStats',
    'Get-GpuWatchEventList',
    'Get-GpuWatchEventFindings',
    'New-GpuWatchReport',
    'Convert-GpuWatchMarkdownToHtml'
)
