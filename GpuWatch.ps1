[CmdletBinding()]
param(
    [ValidateSet('Run', 'Capture', 'Status', 'Test')]
    [string]$Mode = 'Run',
    [string]$ConfigPath,
    [string]$DataRoot,
    [string]$RequestPath,
    [string]$Reason = 'manual-check'
)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:ProcessNameCache = @{}
$script:SeenEventKeys = New-Object 'System.Collections.Generic.HashSet[string]'
$script:SessionId = $null
$script:SampleSequence = 0
$script:SnapshotSequence = 0

$installedRoot = Join-Path $env:ProgramData 'GpuWatch'
$installedApp = Join-Path $installedRoot 'app'
$installedConfig = Join-Path $installedApp 'config.json'
$installedData = Join-Path $installedRoot 'data'
if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    if ((Test-Path -LiteralPath $installedConfig -PathType Leaf) -and $PSScriptRoot -ne $installedApp) { $ConfigPath = $installedConfig }
    else { $ConfigPath = Join-Path $PSScriptRoot 'config.json' }
}
if ([string]::IsNullOrWhiteSpace($DataRoot)) {
    if ((Test-Path -LiteralPath $installedData -PathType Container) -and $PSScriptRoot -ne $installedApp) { $DataRoot = $installedData }
    else { $DataRoot = Join-Path (Split-Path -Path $PSScriptRoot -Parent) 'data' }
}

$script:ConfigPath = [System.IO.Path]::GetFullPath($ConfigPath)
$script:DataRoot = [System.IO.Path]::GetFullPath($DataRoot)
$script:LogsRoot = Join-Path $script:DataRoot 'logs'
$script:StateRoot = Join-Path $script:DataRoot 'state'
$script:IncidentsRoot = Join-Path $script:DataRoot 'incidents'
$script:ReportsRoot = Join-Path $script:DataRoot 'reports'
$script:RequestsRoot = Join-Path $script:StateRoot 'capture-requests'
$script:SessionsRoot = Join-Path $script:StateRoot 'sessions'
$script:SessionFile = Join-Path $script:StateRoot 'session.json'
$script:LastCaptureFile = Join-Path $script:StateRoot 'last-capture.json'
$script:EventCursorFile = Join-Path $script:StateRoot 'event-cursor.json'

function Get-UtcNow { return [DateTime]::UtcNow }

function ConvertTo-UtcText {
    param($Value)
    if ($null -eq $Value) { return $null }
    try {
        if ($Value -is [datetime]) {
            if ($Value.Kind -eq [DateTimeKind]::Unspecified) { $Value = [DateTime]::SpecifyKind($Value, [DateTimeKind]::Local) }
            return $Value.ToUniversalTime().ToString('o')
        }
        $dt = [datetime]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
        if ($dt.Kind -eq [DateTimeKind]::Unspecified) { $dt = [DateTime]::SpecifyKind($dt, [DateTimeKind]::Utc) }
        return $dt.ToUniversalTime().ToString('o')
    } catch { return $null }
}

function ConvertFrom-UtcText {
    param($Value)
    if ([string]::IsNullOrWhiteSpace([string]$Value)) { return $null }
    try {
        $dt = [datetime]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
        if ($dt.Kind -eq [DateTimeKind]::Unspecified) { $dt = [DateTime]::SpecifyKind($dt, [DateTimeKind]::Utc) }
        return $dt.ToUniversalTime()
    } catch { return $null }
}

function Ensure-GpuWatchDirectories {
    foreach ($path in @($script:DataRoot, $script:LogsRoot, $script:StateRoot, $script:IncidentsRoot, $script:ReportsRoot, $script:RequestsRoot, $script:SessionsRoot)) {
        if (-not (Test-Path -LiteralPath $path -PathType Container)) { New-Item -ItemType Directory -Path $path -Force | Out-Null }
    }
}

function Read-JsonFileSafe {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Write-JsonFileSafe {
    param([string]$Path, $Object)
    $parent = Split-Path -Path $Path -Parent
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    $json = ConvertTo-Json -InputObject $Object -Depth 14
    $temp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    [System.IO.File]::WriteAllText($temp, $json, $script:Utf8NoBom)
    Move-Item -LiteralPath $temp -Destination $Path -Force
}

function Write-JsonLine {
    param([string]$Path, $Object)
    $parent = Split-Path -Path $Path -Parent
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    $json = $Object | ConvertTo-Json -Compress -Depth 12
    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
    $writer = New-Object System.IO.StreamWriter($stream, $script:Utf8NoBom)
    try {
        $writer.AutoFlush = $true
        $writer.WriteLine($json)
    } finally {
        $writer.Dispose()
        $stream.Dispose()
    }
}

function Write-GpuWatchLog {
    param([ValidateSet('INFO', 'WARN', 'ERROR', 'DEBUG')][string]$Level = 'INFO', [string]$Message, $Data = $null)
    try {
        Ensure-GpuWatchDirectories
        $path = Join-Path $script:LogsRoot ("monitor-{0}.log" -f (Get-Date -Format 'yyyyMMdd'))
        $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $Level, $Message
        if ($null -ne $Data) { try { $line += ' ' + ($Data | ConvertTo-Json -Compress -Depth 8) } catch { } }
        [System.IO.File]::AppendAllText($path, $line + [Environment]::NewLine, $script:Utf8NoBom)
    } catch { }
}

function Get-ConfigValue {
    param([string]$Name, $Default)
    if ($null -ne $script:Config) {
        $prop = $script:Config.PSObject.Properties[$Name]
        if ($null -ne $prop -and $null -ne $prop.Value) { return $prop.Value }
    }
    return $Default
}

function Get-ConfigInt {
    param([string]$Name, [int]$Default, [int]$Min = 1, [int]$Max = 86400)
    $value = Get-ConfigValue $Name $Default
    try { $number = [int]$value } catch { return $Default }
    if ($number -lt $Min) { return $Min }
    if ($number -gt $Max) { return $Max }
    return $number
}

function Load-GpuWatchConfig {
    $defaults = [ordered]@{
        sampleIntervalSeconds = 5; fullSnapshotIntervalSeconds = 300; heartbeatIntervalSeconds = 30
        eventPollIntervalSeconds = 10; eventLookbackMinutesAtStartup = 15; incidentCooldownMinutes = 8
        incidentTelemetryMinutes = 30; logRetentionDays = 7; incidentRetentionDays = 90
        maxDumpCopyMB = 128; runDxDiag = $true; topProcessCount = 15
    }
    if (Test-Path -LiteralPath $script:ConfigPath -PathType Leaf) {
        try { $script:Config = Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json }
        catch { $script:Config = [pscustomobject]$defaults; Write-GpuWatchLog -Level WARN -Message '无法读取 config.json，使用默认配置。' -Data $_.Exception.Message }
    } else { $script:Config = [pscustomobject]$defaults }
}

function Get-BootUtc {
    try { $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop; return $os.LastBootUpTime.ToUniversalTime() }
    catch { return (Get-UtcNow).AddHours(-1) }
}

function Get-ComputerFacts { try { return Get-CimInstance Win32_ComputerSystem -ErrorAction Stop } catch { return $null } }
function Get-OperatingSystemFacts { try { return Get-CimInstance Win32_OperatingSystem -ErrorAction Stop } catch { return $null } }
function Get-VideoControllerFacts { try { return @(Get-CimInstance Win32_VideoController -ErrorAction Stop) } catch { return @() } }
function Get-DateFileName { return (Get-Date -Format 'yyyyMMdd') }
function Get-SampleLogPath { return (Join-Path $script:LogsRoot ("samples-{0}.jsonl" -f (Get-DateFileName))) }
function Get-EventLogPath { return (Join-Path $script:LogsRoot ("events-{0}.jsonl" -f (Get-DateFileName))) }

function Get-ProcessNameSafe {
    param([int]$ProcessId)
    if ($ProcessId -le 0) { return 'unknown' }
    if ($script:ProcessNameCache.ContainsKey($ProcessId)) { return $script:ProcessNameCache[$ProcessId] }
    try { $name = (Get-Process -Id $ProcessId -ErrorAction Stop).ProcessName; $script:ProcessNameCache[$ProcessId] = $name; return $name }
    catch { return "pid-$ProcessId" }
}

function Get-GpuCounterMetrics {
    $result = [ordered]@{ engineGroups = @(); gpuMemoryMB = @(); topGpuProcesses = @(); counterError = $null }
    $paths = @('\GPU Engine(*)\Utilization Percentage', '\GPU Adapter Memory(*)\Dedicated Usage')
    $samples = @()
    try { $data = Get-Counter -Counter $paths -MaxSamples 1 -ErrorAction Stop; $samples = @($data[-1].CounterSamples) }
    catch {
        $result.counterError = $_.Exception.Message
        foreach ($fallbackPath in $paths) {
            try { $data = Get-Counter -Counter $fallbackPath -MaxSamples 1 -ErrorAction Stop; $samples += @($data[-1].CounterSamples) } catch { }
        }
    }
    if ($samples.Count -eq 0) { return [pscustomobject]$result }

    $engines = @{}; $processes = @{}; $memory = @{}
    foreach ($sample in $samples) {
        $instance = [string]$sample.InstanceName
        if ([string]::IsNullOrWhiteSpace($instance) -or $instance -notmatch 'luid_') { continue }
        $value = 0.0
        try { $value = [double]$sample.CookedValue } catch { continue }
        if ($instance -match 'engtype_(?<type>[^)]+)') {
            $engineType = [string]$Matches['type']; $engineNumber = ''; $luid = 'unknown'; $phys = '0'
            if ($instance -match '_eng_(?<eng>\d+)_') { $engineNumber = [string]$Matches['eng'] }
            if ($instance -match 'luid_(?<luid>0x[0-9a-fA-F]+_0x[0-9a-fA-F]+)_phys_(?<phys>\d+)') { $luid = [string]$Matches['luid']; $phys = [string]$Matches['phys'] }
            $key = "$luid|$phys|$engineNumber|$engineType"
            if (-not $engines.ContainsKey($key)) { $engines[$key] = [ordered]@{ luid = $luid; phys = $phys; engine = $engineNumber; type = $engineType; utilizationPct = 0.0 } }
            $engines[$key].utilizationPct = [double]$engines[$key].utilizationPct + $value
            if ($instance -match 'pid_(?<pid>\d+)_') {
                $processId = [int]$Matches['pid']
                if (-not $processes.ContainsKey($processId)) { $processes[$processId] = [ordered]@{ pid = $processId; processName = (Get-ProcessNameSafe -ProcessId $processId); utilizationPct = 0.0 } }
                $processes[$processId].utilizationPct = [double]$processes[$processId].utilizationPct + $value
            }
        } elseif ($instance -notmatch 'engtype_' -and $instance -match 'luid_') {
            $luid = 'unknown'; $phys = '0'
            if ($instance -match 'luid_(?<luid>0x[0-9a-fA-F]+_0x[0-9a-fA-F]+)_phys_(?<phys>\d+)') { $luid = [string]$Matches['luid']; $phys = [string]$Matches['phys'] }
            $key = "$luid|$phys"
            if (-not $memory.ContainsKey($key)) { $memory[$key] = [ordered]@{ luid = $luid; phys = $phys; dedicatedMB = 0.0 } }
            $memory[$key].dedicatedMB = [double]$memory[$key].dedicatedMB + ($value / 1MB)
        }
    }
    foreach ($group in @($engines.Values)) { $group.utilizationPct = [math]::Round([double]$group.utilizationPct, 2) }
    foreach ($group in @($memory.Values)) { $group.dedicatedMB = [math]::Round([double]$group.dedicatedMB, 1) }
    foreach ($group in @($processes.Values)) { $group.utilizationPct = [math]::Round([double]$group.utilizationPct, 2) }
    $result.engineGroups = @($engines.Values | Where-Object { $_.utilizationPct -ge 0.05 } | Sort-Object type, engine)
    $result.gpuMemoryMB = @($memory.Values | Where-Object { $_.dedicatedMB -gt 0 } | Sort-Object luid, phys)
    $result.topGpuProcesses = @($processes.Values | Where-Object { $_.utilizationPct -ge 0.1 } | Sort-Object @{ Expression = { $_.utilizationPct }; Descending = $true } | Select-Object -First 8)
    return [pscustomobject]$result
}

function Get-TelemetrySample {
    $now = Get-UtcNow; $cpuPct = $null; $memAvailableMB = $null; $memoryUsedPct = $null; $commitUsedMB = $null; $totalMemoryMB = $null
    try { $cpuData = Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'" -ErrorAction Stop; if ($null -ne $cpuData) { $cpuPct = [double]$cpuData.PercentProcessorTime } } catch { }
    try {
        $os = Get-OperatingSystemFacts
        if ($null -ne $os) {
            $freeMB = [double]$os.FreePhysicalMemory / 1KB; $totalMB = [double]$os.TotalVisibleMemorySize / 1KB
            $memAvailableMB = [math]::Round($freeMB, 1); $totalMemoryMB = [math]::Round($totalMB, 1)
            if ($totalMB -gt 0) { $memoryUsedPct = [math]::Round((($totalMB - $freeMB) / $totalMB) * 100.0, 2) }
            $commitUsedMB = [math]::Round((([double]$os.TotalVirtualMemorySize - [double]$os.FreeVirtualMemory) / 1KB), 1)
        }
    } catch { }
    $gpu = Get-GpuCounterMetrics; $bootUtc = $script:BootUtc
    $uptimeSeconds = [math]::Max(0, [math]::Round(($now - $bootUtc).TotalSeconds, 1))
    return [ordered]@{
        type = 'sample'; tUtc = $now.ToString('o'); sessionId = $script:SessionId; sequence = [int]$script:SampleSequence
        bootUtc = $bootUtc.ToString('o'); uptimeSeconds = $uptimeSeconds; cpuPct = $cpuPct; memoryUsedPct = $memoryUsedPct
        memAvailableMB = $memAvailableMB; totalMemoryMB = $totalMemoryMB; commitUsedMB = $commitUsedMB
        engineGroups = @($gpu.engineGroups); gpuMemoryMB = @($gpu.gpuMemoryMB); topGpuProcesses = @($gpu.topGpuProcesses); gpuCounterError = $gpu.counterError
    }
}

function Get-PnpDisplayFacts {
    try { if (Get-Command Get-PnpDevice -ErrorAction SilentlyContinue) { return @(Get-PnpDevice -Class Display -ErrorAction Stop | Select-Object Status, Class, FriendlyName, InstanceId, Problem, ProblemDescription) } } catch { }
    return @()
}
function Get-AmdServices {
    try { return @(Get-CimInstance Win32_Service -ErrorAction Stop | Where-Object { ([string]$_.Name -match '(?i)amd|radeon|ati') -or ([string]$_.DisplayName -match '(?i)amd|radeon|ati') -or ([string]$_.PathName -match '(?i)amd|radeon|ati') } | Select-Object Name, DisplayName, State, StartMode, StartName, PathName, ProcessId, ExitCode) } catch { return @() }
}
function Get-AmdProcesses {
    try { return @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '(?i)amd|radeon|ati' } | Select-Object Id, ProcessName, StartTime, CPU, WorkingSet64, Path) } catch { return @() }
}
function Get-AmdDriverFiles {
    try {
        $driverRoot = Join-Path $env:SystemRoot 'System32\drivers'
        return @(Get-ChildItem -LiteralPath $driverRoot -File -ErrorAction Stop | Where-Object { $_.Name -match '(?i)^(amd|atik|ati).+\.sys$' } | ForEach-Object {
            $version = ''; try { $version = [string]$_.VersionInfo.FileVersion } catch { }
            [pscustomobject]@{ Name = $_.Name; FullName = $_.FullName; Length = $_.Length; LastWriteTimeUtc = $_.LastWriteTimeUtc.ToString('o'); FileVersion = $version }
        })
    } catch { return @() }
}
function Get-TopProcesses {
    param([int]$Count = 15)
    try { return @(Get-Process -ErrorAction SilentlyContinue | Sort-Object WorkingSet64 -Descending | Select-Object -First $Count | ForEach-Object { [pscustomobject]@{ Id = $_.Id; ProcessName = $_.ProcessName; WorkingSetMB = [math]::Round([double]$_.WorkingSet64 / 1MB, 1); CpuSeconds = $_.CPU; StartTime = if ($_.StartTime) { $_.StartTime.ToUniversalTime().ToString('o') } else { $null }; Path = $_.Path } }) } catch { return @() }
}
function Get-FullSnapshot {
    param($Sample)
    $now = Get-UtcNow; $video = @(Get-VideoControllerFacts); $powerPlan = $null
    try { $powerPlan = (& powercfg.exe /getactivescheme 2>&1 | Out-String).Trim() } catch { }
    return [ordered]@{
        type = 'snapshot'; tUtc = $now.ToString('o'); sessionId = $script:SessionId; sequence = [int]$script:SnapshotSequence; sample = $Sample
        videoControllers = @($video | Select-Object Name, PNPDeviceID, DriverVersion, DriverDate, Status, AdapterCompatibility, AdapterRAM, VideoProcessor)
        pnpDisplay = @(Get-PnpDisplayFacts); amdServices = @(Get-AmdServices); amdProcesses = @(Get-AmdProcesses); amdDriverFiles = @(Get-AmdDriverFiles)
        topProcesses = @(Get-TopProcesses -Count (Get-ConfigInt -Name 'topProcessCount' -Default 15 -Min 3 -Max 50)); activePowerPlan = $powerPlan
    }
}

function Convert-EventRecord {
    param($Event, [string]$LogName)
    $message = ''; try { $message = [string]$Event.Message } catch { }
    if ($message.Length -gt 8192) { $message = $message.Substring(0, 8192) + '...' }
    $props = [ordered]@{}
    try { foreach ($prop in @($Event.Properties)) { $name = ''; if ($null -ne $prop -and $null -ne $prop.PSObject.Properties['Name']) { $name = [string]$prop.Name }; if ([string]::IsNullOrWhiteSpace($name)) { $name = "Property$($props.Count)" }; $props[$name] = $prop.Value } } catch { }
    $xml = ''; try { $xml = [string]$Event.ToXml() } catch { }
    return [ordered]@{ tUtc = $Event.TimeCreated.ToUniversalTime().ToString('o'); TimeCreatedUtc = $Event.TimeCreated.ToUniversalTime().ToString('o'); LogName = $LogName; Id = [int]$Event.Id; RecordId = [long]$Event.RecordId; ProviderName = [string]$Event.ProviderName; Level = if ($null -ne $Event.Level) { [int]$Event.Level } else { $null }; LevelDisplayName = [string]$Event.LevelDisplayName; Task = [int]$Event.Task; Opcode = [int]$Event.Opcode; Keywords = [string]$Event.Keywords; Message = $message; Properties = $props; Xml = $xml }
}
function Test-VerboseAmdEvent {
    param($EventRecord)
    $provider = [string]$EventRecord.ProviderName; $message = [string]$EventRecord.Message
    if ($provider -match '(?i)amd|atik|radeon|display|dxgk|whea|kernel-power|bugcheck|eventlog|application error|windows error reporting') { return $true }
    if ($message -match '(?i)amdkmdag|amdwddmg|atikmdag|atidxx|amdxx|atio6axx|Radeon') { return $true }
    return $false
}
function Test-CriticalEventRecord {
    param($EventRecord)
    $provider = [string]$EventRecord.ProviderName; $id = [int]$EventRecord.Id; $level = if ($null -ne $EventRecord.Level) { [int]$EventRecord.Level } else { 99 }; $message = [string]$EventRecord.Message
    if ($provider -match '(?i)Display' -and $id -in @(4101, 4102, 4113)) { return $true }
    if ($provider -match '(?i)WHEA') { return $true }
    if ($provider -match '(?i)Kernel-Power' -and $id -eq 41) { return $true }
    if ($provider -match '(?i)EventLog' -and $id -eq 6008) { return $true }
    if ($id -eq 1001 -and $provider -match '(?i)BugCheck|WER-SystemErrorReporting') { return $true }
    if (($provider -match '(?i)amd|atik|radeon') -and $level -le 3) { return $true }
    if ($provider -match '(?i)Application Error|Windows Error Reporting' -and $message -match '(?i)amdkmdag|amdwddmg|atikmdag|atidxx|amdxx|atio6axx|Radeon') { return $true }
    return $false
}
function Get-CriticalEventReason {
    param($EventRecord)
    $provider = [string]$EventRecord.ProviderName; $id = [int]$EventRecord.Id
    if ($provider -match '(?i)Display') { return "display-tdr-$id" }
    if ($provider -match '(?i)WHEA') { return "whea-$id" }
    if ($provider -match '(?i)Kernel-Power' -and $id -eq 41) { return 'kernel-power-41' }
    if ($provider -match '(?i)EventLog' -and $id -eq 6008) { return 'unexpected-shutdown-6008' }
    if ($id -eq 1001 -and $provider -match '(?i)BugCheck|WER-SystemErrorReporting') { return "bugcheck-$id" }
    if ($provider -match '(?i)amd|atik|radeon') { return "amd-event-$id" }
    return "critical-event-$id"
}
function Get-EventKey { param($EventRecord) return ('{0}|{1}|{2}|{3}' -f $EventRecord.LogName, $EventRecord.RecordId, $EventRecord.ProviderName, $EventRecord.Id) }
function Get-RecentRelevantEvents {
    param([datetime]$StartUtc, [datetime]$EndUtc = (Get-UtcNow))
    $events = @()
    foreach ($logName in @('System', 'Application')) {
        try {
            $found = @(Get-WinEvent -FilterHashtable @{ LogName = $logName; StartTime = $StartUtc; EndTime = $EndUtc } -ErrorAction Stop)
            foreach ($event in $found) {
                if ($null -eq $event) { continue }
                $quickLevel = if ($null -ne $event.Level) { [int]$event.Level } else { 99 }
                $quickProvider = [string]$event.ProviderName
                if ($quickLevel -gt 3 -and $quickProvider -notmatch '(?i)amd|atik|radeon|display|dxgk|whea|kernel-power|bugcheck|eventlog|application error|windows error reporting') { continue }
                $events += Convert-EventRecord -Event $event -LogName $logName
            }
        } catch {
            $message = $_.Exception.Message
            if ($message -notmatch '(?i)no events were found|未找到') { Write-GpuWatchLog -Level WARN -Message "读取 $logName 事件日志失败。" -Data $message }
        }
    }
    return @($events | Sort-Object { ConvertFrom-UtcText $_.tUtc })
}
function Test-PostBootEvidence {
    param($EventRecord)
    $provider = [string]$EventRecord.ProviderName; $id = [int]$EventRecord.Id
    if ($provider -match '(?i)Kernel-Power' -and $id -eq 41) { return $true }
    if ($provider -match '(?i)EventLog' -and $id -eq 6008) { return $true }
    if ($id -eq 1001 -and $provider -match '(?i)BugCheck|WER-SystemErrorReporting') { return $true }
    return $false
}
function New-CaptureRequest {
    param([string]$Kind, [string]$CaptureReason, [datetime]$TriggerUtc, $TriggerEvent = $null, [datetime]$WindowStartUtc, [datetime]$WindowEndUtc = (Get-UtcNow), $PreviousSession = $null, [int]$DelaySeconds = 1, [string]$RequestId = $null)
    if ([string]::IsNullOrWhiteSpace($RequestId)) { $RequestId = [guid]::NewGuid().ToString('N') }
    return [ordered]@{ requestId = $RequestId; createdUtc = (Get-UtcNow).ToString('o'); kind = $Kind; reason = $CaptureReason; triggerUtc = $TriggerUtc.ToUniversalTime().ToString('o'); windowStartUtc = $WindowStartUtc.ToUniversalTime().ToString('o'); windowEndUtc = $WindowEndUtc.ToUniversalTime().ToString('o'); captureNotBeforeUtc = (Get-UtcNow).AddSeconds([math]::Max(0, $DelaySeconds)).ToString('o'); sessionId = $script:SessionId; dataRoot = $script:DataRoot; triggerEvent = $TriggerEvent; previousSession = $PreviousSession }
}
function Start-CaptureProcess {
    param([string]$RequestFile)
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $arguments = ('-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Mode Capture -RequestPath "{1}" -DataRoot "{2}" -ConfigPath "{3}"' -f $PSCommandPath, $RequestFile, $script:DataRoot, $script:ConfigPath)
    Start-Process -FilePath $ps -ArgumentList $arguments -WindowStyle Hidden | Out-Null
}
function Submit-CaptureRequest {
    param($Request, [switch]$IgnoreCooldown)
    $now = Get-UtcNow; $cooldown = Get-ConfigInt -Name 'incidentCooldownMinutes' -Default 8 -Min 0 -Max 1440
    if (-not $IgnoreCooldown) {
        $last = Read-JsonFileSafe $script:LastCaptureFile
        if ($null -ne $last) {
            $lastStarted = ConvertFrom-UtcText $last.startedUtc
            if ($null -ne $lastStarted -and ($now - $lastStarted).TotalMinutes -lt $cooldown) { Write-GpuWatchLog -Level INFO -Message "跳过重复现场抓取：$($Request.reason)，冷却中。" -Data @{ LastReason = $last.reason; LastStartedUtc = $last.startedUtc }; return $null }
        }
    }
    Ensure-GpuWatchDirectories
    $requestFile = Join-Path $script:RequestsRoot ($Request.requestId + '.json')
    Write-JsonFileSafe -Path $requestFile -Object $Request
    $lastState = [ordered]@{ startedUtc = $now.ToString('o'); requestId = $Request.requestId; reason = $Request.reason; kind = $Request.kind; triggerUtc = $Request.triggerUtc; requestFile = $requestFile }
    Write-JsonFileSafe -Path $script:LastCaptureFile -Object $lastState
    try { Start-CaptureProcess -RequestFile $requestFile; Write-GpuWatchLog -Level WARN -Message "已提交现场抓取：$($Request.reason)" -Data $lastState; return $Request }
    catch { Write-GpuWatchLog -Level ERROR -Message '启动现场抓取进程失败。' -Data $_.Exception.Message; return $null }
}
function Invoke-EventScan {
    param([datetime]$StartUtc = $script:LastEventCheckUtc)
    $endUtc = Get-UtcNow; $records = @(Get-RecentRelevantEvents -StartUtc $StartUtc -EndUtc $endUtc)
    foreach ($record in $records) {
        $key = Get-EventKey $record; if ($script:SeenEventKeys.Contains($key)) { continue }; [void]$script:SeenEventKeys.Add($key)
        $interesting = Test-VerboseAmdEvent $record; $level = if ($null -ne $record.Level) { [int]$record.Level } else { 99 }; if ($level -le 3) { $interesting = $true }; if (-not $interesting) { continue }
        $liveRecord = [ordered]@{ type = 'event'; tUtc = $record.tUtc; sessionId = $script:SessionId; LogName = $record.LogName; Id = $record.Id; RecordId = $record.RecordId; ProviderName = $record.ProviderName; Level = $record.Level; LevelDisplayName = $record.LevelDisplayName; Message = $record.Message }
        Write-JsonLine -Path (Get-EventLogPath) -Object $liveRecord
        if (Test-CriticalEventRecord $record) {
            $captureReason = Get-CriticalEventReason $record; $telemetryMinutes = Get-ConfigInt -Name 'incidentTelemetryMinutes' -Default 30 -Min 1 -Max 720
            $triggerUtc = ConvertFrom-UtcText $record.tUtc; if ($null -eq $triggerUtc) { $triggerUtc = Get-UtcNow }
            $request = New-CaptureRequest -Kind 'DriverEvent' -CaptureReason $captureReason -TriggerUtc $triggerUtc -TriggerEvent $record -WindowStartUtc $triggerUtc.AddMinutes(-$telemetryMinutes) -WindowEndUtc (Get-UtcNow) -DelaySeconds 2
            [void](Submit-CaptureRequest -Request $request)
        }
    }
    $script:LastEventCheckUtc = $endUtc.AddSeconds(-2)
    try { Write-JsonFileSafe -Path $script:EventCursorFile -Object ([ordered]@{ bootUtc = $script:BootUtc.ToString('o'); lastCheckUtc = $script:LastEventCheckUtc.ToString('o') }) } catch { }
}
function Update-SessionHeartbeat {
    param([string]$State = 'running')
    if ([string]::IsNullOrWhiteSpace($script:SessionId)) { return }
    $session = [ordered]@{ sessionId = $script:SessionId; bootUtc = $script:BootUtc.ToString('o'); startedUtc = $script:SessionStartedUtc.ToString('o'); lastHeartbeatUtc = (Get-UtcNow).ToString('o'); processId = $PID; machineName = $env:COMPUTERNAME; cleanShutdown = $false; state = $State; sampleSequence = [int]$script:SampleSequence; snapshotSequence = [int]$script:SnapshotSequence; lastEventCheckUtc = if ($script:LastEventCheckUtc) { $script:LastEventCheckUtc.ToString('o') } else { $null } }
    Write-JsonFileSafe -Path $script:SessionFile -Object $session
}
function Complete-MonitorSession {
    if ([string]::IsNullOrWhiteSpace($script:SessionId)) { return }
    $session = Read-JsonFileSafe $script:SessionFile
    if ($null -eq $session) { $started = $script:SessionStartedUtc; $boot = $script:BootUtc } else { $started = ConvertFrom-UtcText $session.startedUtc; $boot = ConvertFrom-UtcText $session.bootUtc }
    $final = [ordered]@{ sessionId = $script:SessionId; bootUtc = if ($boot) { $boot.ToString('o') } else { $script:BootUtc.ToString('o') }; startedUtc = if ($started) { $started.ToString('o') } else { (Get-UtcNow).ToString('o') }; lastHeartbeatUtc = (Get-UtcNow).ToString('o'); processId = $PID; machineName = $env:COMPUTERNAME; cleanShutdown = $true; cleanShutdownUtc = (Get-UtcNow).ToString('o'); state = 'stopped-cleanly'; sampleSequence = [int]$script:SampleSequence; snapshotSequence = [int]$script:SnapshotSequence }
    Write-JsonFileSafe -Path $script:SessionFile -Object $final
}
function Invoke-PostBootAssessment {
    $previous = Read-JsonFileSafe $script:SessionFile
    if ($null -eq $previous) { return }
    try {
        $previousBoot = ConvertFrom-UtcText $previous.bootUtc
        if ($null -eq $previousBoot -or $previousBoot -ge $script:BootUtc.AddSeconds(-10)) { return }
        Ensure-GpuWatchDirectories
        $archive = Join-Path $script:SessionsRoot ($previous.sessionId + '.json'); Write-JsonFileSafe -Path $archive -Object $previous
        $lastHeartbeat = ConvertFrom-UtcText $previous.lastHeartbeatUtc
        if ($null -eq $lastHeartbeat) { $lastHeartbeat = ConvertFrom-UtcText $previous.startedUtc }
        if ($null -eq $lastHeartbeat) { $lastHeartbeat = $previousBoot }
        $evidenceSince = $lastHeartbeat.AddMinutes(-5)
        $bootEvidenceFloor = $script:BootUtc.AddHours(-2)
        if ($evidenceSince -lt $bootEvidenceFloor) { $evidenceSince = $bootEvidenceFloor }
        $events = @(Get-RecentRelevantEvents -StartUtc $evidenceSince -EndUtc (Get-UtcNow))
        $evidence = @($events | Where-Object { Test-PostBootEvidence $_ })
        if ($evidence.Count -gt 0) {
            $primary = $evidence | Where-Object { $_.ProviderName -match '(?i)Kernel-Power' -and [int]$_.Id -eq 41 } | Select-Object -First 1
            if ($null -eq $primary) { $primary = $evidence[0] }
            $telemetryMinutes = Get-ConfigInt -Name 'incidentTelemetryMinutes' -Default 30 -Min 1 -Max 720
            $triggerUtc = ConvertFrom-UtcText $primary.tUtc; if ($null -eq $triggerUtc) { $triggerUtc = Get-UtcNow }
            $reason = 'unexpected-shutdown-' + $primary.Id
            $request = New-CaptureRequest -Kind 'PostBoot' -CaptureReason $reason -TriggerUtc $triggerUtc -TriggerEvent $primary -WindowStartUtc $lastHeartbeat.AddMinutes(-$telemetryMinutes) -WindowEndUtc (Get-UtcNow) -PreviousSession $previous -DelaySeconds 12
            Write-GpuWatchLog -Level WARN -Message '检测到上次启动存在异常关机证据，准备抓取重启后现场。' -Data @{ PreviousSession = $previous.sessionId; Evidence = $reason }
            [void](Submit-CaptureRequest -Request $request -IgnoreCooldown)
        } else { Write-GpuWatchLog -Level INFO -Message '检测到上一次监控会话，但没有发现 41/6008/BugCheck 异常关机证据。' -Data @{ PreviousSession = $previous.sessionId; CleanShutdown = $previous.cleanShutdown } }
    } catch { Write-GpuWatchLog -Level WARN -Message '重启后现场关联失败。' -Data $_.Exception.Message }
}
function Remove-OldGpuWatchData {
    try {
        $now = Get-UtcNow; $logDays = Get-ConfigInt -Name 'logRetentionDays' -Default 7 -Min 1 -Max 365; $incidentDays = Get-ConfigInt -Name 'incidentRetentionDays' -Default 90 -Min 1 -Max 3650
        $logCutoff = $now.AddDays(-$logDays); $incidentCutoff = $now.AddDays(-$incidentDays)
        $logsResolved = [System.IO.Path]::GetFullPath($script:LogsRoot).TrimEnd('\') + '\'
        foreach ($file in @(Get-ChildItem -LiteralPath $script:LogsRoot -File -ErrorAction SilentlyContinue)) { if ($file.LastWriteTimeUtc -lt $logCutoff -and $file.FullName.StartsWith($logsResolved, [StringComparison]::OrdinalIgnoreCase)) { Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue } }
        $incidentsResolved = [System.IO.Path]::GetFullPath($script:IncidentsRoot).TrimEnd('\') + '\'
        foreach ($dir in @(Get-ChildItem -LiteralPath $script:IncidentsRoot -Directory -ErrorAction SilentlyContinue)) { if ($dir.LastWriteTimeUtc -lt $incidentCutoff -and $dir.FullName.StartsWith($incidentsResolved, [StringComparison]::OrdinalIgnoreCase)) { Remove-Item -LiteralPath $dir.FullName -Recurse -Force -ErrorAction SilentlyContinue } }
    } catch { Write-GpuWatchLog -Level WARN -Message '清理过期数据失败。' -Data $_.Exception.Message }
}

function Invoke-CaptureCollector {
    param([string]$Name, [string]$FileName, [scriptblock]$Action, [string]$IncidentPath)
    Write-GpuWatchLog -Level DEBUG -Message "collector-start $Name"
    $sw = [System.Diagnostics.Stopwatch]::StartNew(); $path = Join-Path $IncidentPath $FileName
    $record = [ordered]@{ Name = $Name; File = $FileName; Success = $false; Error = $null; DurationSeconds = $null; SizeBytes = $null; Sha256 = $null }
    try {
        $value = & $Action
        if ($null -eq $value) { $value = @() }
        if ($value -is [string]) { [System.IO.File]::WriteAllText($path, $value, $script:Utf8NoBom) } else { Write-JsonFileSafe -Path $path -Object $value }
        $record.Success = $true
    } catch {
        $record.Error = $_.Exception.Message
        try { [System.IO.File]::WriteAllText((Join-Path $IncidentPath ($FileName + '.error.txt')), $_.Exception.ToString(), $script:Utf8NoBom) } catch { }
    } finally {
        $sw.Stop(); $record.DurationSeconds = [math]::Round($sw.Elapsed.TotalSeconds, 3)
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            try { $info = Get-Item -LiteralPath $path; $record.SizeBytes = $info.Length; $record.Sha256 = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash } catch { }
        }
        Write-GpuWatchLog -Level DEBUG -Message "collector-end $Name" -Data @{ Success=$record.Success; Seconds=$record.DurationSeconds; Bytes=$record.SizeBytes }
    }
    return [pscustomobject]$record
}
function Invoke-NativeCapture {
    param([string]$FilePath, [string[]]$Arguments)
    $output = & $FilePath @Arguments 2>&1 | Out-String
    $exit = $LASTEXITCODE
    return ("ExitCode: $exit" + [Environment]::NewLine + [Environment]::NewLine + $output)
}
function Collect-DriverRegistryFacts {
    Write-GpuWatchLog -Level DEBUG -Message 'driver-registry: begin'
    $base = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'; $keys = @()
    if (Test-Path $base) {
        foreach ($key in @(Get-ChildItem -LiteralPath $base -ErrorAction SilentlyContinue)) {
            try {
                $props = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction Stop
                if ($props.PSObject.Properties['DriverDesc'] -or $props.PSObject.Properties['MatchingDeviceId']) {
                    $values = [ordered]@{}
                    foreach ($prop in $props.PSObject.Properties) {
                        if ($prop.Name -match '^PS') { continue }
                        $value = $prop.Value
                        if ($value -is [byte[]]) { $values[$prop.Name] = @{ Type = 'Binary'; Length = $value.Length } }
                        elseif ($null -ne $value -and ([string]$value).Length -gt 4096) { $values[$prop.Name] = ([string]$value).Substring(0, 4096) + '...' }
                        else { $values[$prop.Name] = $value }
                    }
                    $keys += [pscustomobject]@{ Key = $key.PSPath; Values = $values }
                }
            } catch { }
        }
    }
    Write-GpuWatchLog -Level DEBUG -Message 'driver-registry: display keys done' -Data @{ Count=$keys.Count }
    $services = @()
    foreach ($name in @('amdkmdag', 'amdwddmg', 'AMD External Events Utility', 'amdgpio2', 'amdfendr')) {
        $path = "HKLM:\SYSTEM\CurrentControlSet\Services\$name"
        if (Test-Path $path) {
            try {
                $sp = Get-ItemProperty -LiteralPath $path -ErrorAction Stop
                $values = [ordered]@{ DisplayName = $sp.DisplayName; ImagePath = $sp.ImagePath; Start = $sp.Start; Type = $sp.Type; ErrorControl = $sp.ErrorControl; Description = $sp.Description; ObjectName = $sp.ObjectName; Group = $sp.Group; Tag = $sp.Tag; DependOnService = $sp.DependOnService; ServiceDll = $sp.ServiceDll }
                $services += [pscustomobject]@{ Name = $name; Values = $values }
            } catch { }
        }
    }
    Write-GpuWatchLog -Level DEBUG -Message 'driver-registry: services done' -Data @{ Count=$services.Count }
    $result = [pscustomobject]@{ DisplayClassKeys = $keys; Services = $services }
    Write-GpuWatchLog -Level DEBUG -Message 'driver-registry: object built'
    return $result
}
function Collect-InstalledAmdSoftware {
    $items = @(); $paths = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*')
    foreach ($pattern in $paths) {
        try { $items += @(Get-ItemProperty -Path $pattern -ErrorAction SilentlyContinue | Where-Object { ([string]$_.DisplayName -match '(?i)amd|radeon|adrenalin') -or ([string]$_.Publisher -match '(?i)advanced micro devices|amd') } | Select-Object DisplayName, DisplayVersion, Publisher, InstallDate, InstallLocation, UninstallString) } catch { }
    }
    return @($items | Sort-Object DisplayName -Unique)
}
function Collect-EventLogForIncident {
    param([string]$LogName, [datetime]$StartUtc, [datetime]$EndUtc)
    $records = @()
    try {
        $found = @(Get-WinEvent -FilterHashtable @{ LogName = $LogName; StartTime = $StartUtc; EndTime = $EndUtc } -ErrorAction Stop)
        foreach ($event in $found) { $records += Convert-EventRecord -Event $event -LogName $LogName }
    } catch { if ($_.Exception.Message -notmatch '(?i)no events were found|未找到') { throw } }
    return @($records | Sort-Object { ConvertFrom-UtcText $_.tUtc })
}
function Copy-CrashArtifacts {
    param([datetime]$WindowStartUtc, [string]$IncidentPath, [int]$MaxCopyMB)
    $dumpsDir = Join-Path $IncidentPath 'dumps'; $werDir = Join-Path $IncidentPath 'wer'
    New-Item -ItemType Directory -Path $dumpsDir -Force | Out-Null; New-Item -ItemType Directory -Path $werDir -Force | Out-Null
    $maxBytes = [int64]$MaxCopyMB * 1MB; $cutoff = $WindowStartUtc.AddDays(-1); $metadata = @(); $candidates = @()
    foreach ($path in @('C:\Windows\Minidump', 'C:\Windows\LiveKernelReports')) { if (Test-Path -LiteralPath $path -PathType Container) { $candidates += @(Get-ChildItem -LiteralPath $path -Recurse -File -Filter '*.dmp' -ErrorAction SilentlyContinue) } }
    if (Test-Path -LiteralPath 'C:\Windows\MEMORY.DMP' -PathType Leaf) { $candidates += @(Get-Item -LiteralPath 'C:\Windows\MEMORY.DMP' -ErrorAction SilentlyContinue) }
    $index = 0
    foreach ($file in $candidates) {
        $index++; if ($file.LastWriteTimeUtc -lt $cutoff) { continue }
        $item = [ordered]@{ Path = $file.FullName; SizeBytes = $file.Length; LastWriteTimeUtc = $file.LastWriteTimeUtc.ToString('o'); Copied = $false; Reason = $null }
        if ($file.Length -gt $maxBytes) { $item.Reason = "超过单文件复制上限 $MaxCopyMB MB" }
        elseif ($file.FullName -match '(?i)\\MEMORY\.DMP$' -and $file.Length -gt [int64]32MB) { $item.Reason = '完整内存转储过大，仅记录元数据；请直接从 C:\Windows\MEMORY.DMP 分析。' }
        else { $targetName = '{0:D2}_{1}' -f $index, $file.Name; try { Copy-Item -LiteralPath $file.FullName -Destination (Join-Path $dumpsDir $targetName); $item.Copied = $true; $item.CopiedAs = $targetName } catch { $item.Reason = $_.Exception.Message } }
        $metadata += [pscustomobject]$item
    }
    $werCount = 0
    foreach ($root in @('C:\ProgramData\Microsoft\Windows\WER\ReportArchive', 'C:\ProgramData\Microsoft\Windows\WER\ReportQueue')) {
        if (-not (Test-Path -LiteralPath $root -PathType Container)) { continue }
        foreach ($file in @(Get-ChildItem -LiteralPath $root -Recurse -File -Filter 'Report.wer' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTimeUtc -ge $cutoff } | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 100)) {
            $werCount++; $target = Join-Path $werDir ('{0:D3}_{1}_{2}' -f $werCount, $file.Directory.Name, $file.Name); try { Copy-Item -LiteralPath $file.FullName -Destination $target } catch { }
        }
    }
    return [pscustomobject]@{ MaxCopyMB = $MaxCopyMB; Dumps = @($metadata); WerReportFilesCopied = $werCount }
}
function Build-TelemetryWindow {
    param([datetime]$StartUtc, [datetime]$EndUtc, [string]$IncidentPath)
    $records = @(); $candidateFiles = @()
    if (Test-Path -LiteralPath $script:LogsRoot -PathType Container) { $candidateFiles = @(Get-ChildItem -LiteralPath $script:LogsRoot -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^(samples|events)-.+\.jsonl$' -and $_.LastWriteTimeUtc -ge $StartUtc.AddDays(-1) }) }
    foreach ($file in $candidateFiles) {
        foreach ($line in Get-Content -LiteralPath $file.FullName -Encoding UTF8 -ErrorAction SilentlyContinue) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try {
                $item = $line | ConvertFrom-Json; $timeValue = $null
                if ($item.tUtc) { $timeValue = ConvertFrom-UtcText $item.tUtc } elseif ($item.TimeCreatedUtc) { $timeValue = ConvertFrom-UtcText $item.TimeCreatedUtc }
                if ($null -ne $timeValue -and $timeValue -ge $StartUtc -and $timeValue -le $EndUtc) { $records += $item }
            } catch { }
        }
    }
    $sorted = @($records | Sort-Object { if ($_.tUtc) { ConvertFrom-UtcText $_.tUtc } else { ConvertFrom-UtcText $_.TimeCreatedUtc } } | Select-Object -Last 30000)
    $target = Join-Path $IncidentPath 'telemetry-window.jsonl'
    $json = ($sorted | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 12 }) -join [Environment]::NewLine
    [System.IO.File]::WriteAllText($target, $json + [Environment]::NewLine, $script:Utf8NoBom)
    return $sorted.Count
}
function Get-LatestTelemetryFile {
    $files = @(Get-ChildItem -LiteralPath $script:LogsRoot -File -Filter 'samples-*.jsonl' -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending)
    if ($files.Count -eq 0) { return $null }
    return $files[0]
}
function Invoke-CaptureEngine {
    param($Request)
    $mutex = $null; $incidentPath = $null
    try {
        $mutex = New-Object System.Threading.Mutex($false, 'Global\GpuWatch-Capture')
        if (-not $mutex.WaitOne(0)) { Write-GpuWatchLog -Level WARN -Message '已有现场抓取进程运行，跳过本次。' -Data $Request.reason; $mutex.Dispose(); $mutex = $null; return }
    } catch { Write-GpuWatchLog -Level WARN -Message '无法建立现场抓取互斥锁，继续执行。' -Data $_.Exception.Message }
    try {
        $notBefore = ConvertFrom-UtcText $Request.captureNotBeforeUtc
        if ($null -ne $notBefore) { $delay = ($notBefore - (Get-UtcNow)).TotalSeconds; if ($delay -gt 0) { Start-Sleep -Seconds ([math]::Ceiling($delay)) } }
        $triggerUtc = ConvertFrom-UtcText $Request.triggerUtc; if ($null -eq $triggerUtc) { $triggerUtc = Get-UtcNow }
        $windowStart = ConvertFrom-UtcText $Request.windowStartUtc; if ($null -eq $windowStart) { $windowStart = $triggerUtc.AddMinutes(-30) }
        $windowEnd = ConvertFrom-UtcText $Request.windowEndUtc; if ($null -eq $windowEnd) { $windowEnd = Get-UtcNow }
        $safeReason = ([string]$Request.reason -replace '[^A-Za-z0-9_.-]+', '-').Trim('-'); if ([string]::IsNullOrWhiteSpace($safeReason)) { $safeReason = 'capture' }
        $incidentId = '{0}_{1}_{2}' -f $triggerUtc.ToLocalTime().ToString('yyyyMMdd-HHmmss'), $Request.kind, $safeReason
        $incidentPath = Join-Path $script:IncidentsRoot $incidentId; $suffix = 1
        while (Test-Path -LiteralPath $incidentPath) { $incidentPath = Join-Path $script:IncidentsRoot ("$incidentId-$suffix"); $suffix++ }
        New-Item -ItemType Directory -Path $incidentPath -Force | Out-Null
        Write-JsonFileSafe -Path (Join-Path $incidentPath 'trigger.json') -Object $Request
        Write-GpuWatchLog -Level INFO -Message "开始抓取现场：$incidentPath" -Data @{ RequestId = $Request.requestId }
        $collectors = @()
        $collectors += Invoke-CaptureCollector -Name 'system-info' -FileName 'system-info.json' -IncidentPath $incidentPath -Action {
            $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
            [ordered]@{ CollectedUtc = (Get-UtcNow).ToString('o'); ComputerSystem = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop; OperatingSystem = $os; BIOS = Get-CimInstance Win32_BIOS -ErrorAction Stop; BaseBoard = Get-CimInstance Win32_BaseBoard -ErrorAction Stop; Processor = @(Get-CimInstance Win32_Processor -ErrorAction Stop); PhysicalMemory = @(Get-CimInstance Win32_PhysicalMemory -ErrorAction Stop); PageFiles = @(Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue); HotFixes = @(Get-HotFix -ErrorAction SilentlyContinue); TimeZone = Get-TimeZone -ErrorAction SilentlyContinue; UptimeSeconds = [math]::Round(((Get-UtcNow) - $os.LastBootUpTime.ToUniversalTime()).TotalSeconds, 1) }
        }
        $collectors += Invoke-CaptureCollector -Name 'gpu-info' -FileName 'gpu-info.json' -IncidentPath $incidentPath -Action { @(Get-CimInstance Win32_VideoController -ErrorAction Stop | Select-Object *) }
        $collectors += Invoke-CaptureCollector -Name 'pnp-display' -FileName 'pnp-display.json' -IncidentPath $incidentPath -Action { @(Get-PnpDisplayFacts) }
        $collectors += Invoke-CaptureCollector -Name 'amd-services' -FileName 'amd-services.json' -IncidentPath $incidentPath -Action { @(Get-AmdServices) }
        $collectors += Invoke-CaptureCollector -Name 'amd-processes' -FileName 'amd-processes.json' -IncidentPath $incidentPath -Action { @(Get-AmdProcesses) }
        $collectors += Invoke-CaptureCollector -Name 'amd-driver-files' -FileName 'amd-driver-files.json' -IncidentPath $incidentPath -Action { @(Get-AmdDriverFiles) }
        $collectors += Invoke-CaptureCollector -Name 'driver-registry' -FileName 'driver-registry.json' -IncidentPath $incidentPath -Action { Collect-DriverRegistryFacts }
        $collectors += Invoke-CaptureCollector -Name 'installed-amd-software' -FileName 'installed-amd-software.json' -IncidentPath $incidentPath -Action { @(Collect-InstalledAmdSoftware) }
        $collectors += Invoke-CaptureCollector -Name 'pnp-drivers' -FileName 'pnputil-drivers.txt' -IncidentPath $incidentPath -Action { Invoke-NativeCapture -FilePath (Join-Path $env:SystemRoot 'System32\pnputil.exe') -Arguments @('/enum-drivers') }
        $collectors += Invoke-CaptureCollector -Name 'pnp-devices' -FileName 'pnputil-devices.txt' -IncidentPath $incidentPath -Action { Invoke-NativeCapture -FilePath (Join-Path $env:SystemRoot 'System32\pnputil.exe') -Arguments @('/enum-devices', '/connected') }
        $collectors += Invoke-CaptureCollector -Name 'driverquery' -FileName 'driverquery.csv' -IncidentPath $incidentPath -Action { Invoke-NativeCapture -FilePath (Join-Path $env:SystemRoot 'System32\driverquery.exe') -Arguments @('/v', '/fo', 'csv') }
        $collectors += Invoke-CaptureCollector -Name 'powercfg' -FileName 'powercfg.txt' -IncidentPath $incidentPath -Action {
            $a = Invoke-NativeCapture -FilePath (Join-Path $env:SystemRoot 'System32\powercfg.exe') -Arguments @('/getactivescheme')
            $b = Invoke-NativeCapture -FilePath (Join-Path $env:SystemRoot 'System32\powercfg.exe') -Arguments @('/query')
            $a + [Environment]::NewLine + $b
        }
        $collectors += Invoke-CaptureCollector -Name 'bcdedit' -FileName 'bcdedit.txt' -IncidentPath $incidentPath -Action { Invoke-NativeCapture -FilePath (Join-Path $env:SystemRoot 'System32\bcdedit.exe') -Arguments @('/enum') }
        $collectors += Invoke-CaptureCollector -Name 'eventlog-config' -FileName 'eventlog-config.txt' -IncidentPath $incidentPath -Action {
            $we = Join-Path $env:SystemRoot 'System32\wevtutil.exe'
            $text = Invoke-NativeCapture -FilePath $we -Arguments @('gl', 'System')
            $text += [Environment]::NewLine + (Invoke-NativeCapture -FilePath $we -Arguments @('gl', 'Application'))
            $text += [Environment]::NewLine + (Invoke-NativeCapture -FilePath $we -Arguments @('gl', 'Microsoft-Windows-Kernel-Power/Debug'))
            $text
        }
        $collectors += Invoke-CaptureCollector -Name 'events-system' -FileName 'events-system.json' -IncidentPath $incidentPath -Action { @(Collect-EventLogForIncident -LogName 'System' -StartUtc $windowStart -EndUtc ((Get-UtcNow).AddMinutes(2))) }
        $collectors += Invoke-CaptureCollector -Name 'events-application' -FileName 'events-application.json' -IncidentPath $incidentPath -Action { @(Collect-EventLogForIncident -LogName 'Application' -StartUtc $windowStart -EndUtc ((Get-UtcNow).AddMinutes(2))) }
        $collectors += Invoke-CaptureCollector -Name 'gpu-counter-snapshot' -FileName 'gpu-counter-snapshot.json' -IncidentPath $incidentPath -Action { Get-TelemetrySample }
        $collectors += Invoke-CaptureCollector -Name 'storage' -FileName 'storage.json' -IncidentPath $incidentPath -Action {
            $physical = @()
            try { $physical = @(Get-PhysicalDisk -ErrorAction Stop | ForEach-Object { $disk = $_; $reliability = $null; try { $reliability = $disk | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue } catch { }; [pscustomobject]@{ Disk = $disk; Reliability = $reliability } }) } catch { }
            [ordered]@{ PhysicalDisks = $physical; Volumes = @(Get-Volume -ErrorAction SilentlyContinue); Disks = @(Get-Disk -ErrorAction SilentlyContinue) }
        }
        $collectors += Invoke-CaptureCollector -Name 'crash-artifacts' -FileName 'crash-artifacts.json' -IncidentPath $incidentPath -Action { Copy-CrashArtifacts -WindowStartUtc $windowStart -IncidentPath $incidentPath -MaxCopyMB (Get-ConfigInt -Name 'maxDumpCopyMB' -Default 128 -Min 1 -Max 4096) }
        if (Get-ConfigValue -Name 'runDxDiag' -Default $true) {
            $collectors += Invoke-CaptureCollector -Name 'dxdiag' -FileName 'dxdiag.txt' -IncidentPath $incidentPath -Action {
                $out = Join-Path $incidentPath 'dxdiag.tmp.txt'; $dx = Join-Path $env:SystemRoot 'System32\dxdiag.exe'
                $proc = Start-Process -FilePath $dx -ArgumentList ('/whql:off /t "{0}"' -f $out) -WindowStyle Hidden -PassThru -ErrorAction Stop
                if (-not $proc.WaitForExit(120000)) { try { $proc.Kill() } catch { }; throw 'DXDiag 120 秒内未完成。' }
                if (Test-Path -LiteralPath $out -PathType Leaf) {
                    $bytes = [System.IO.File]::ReadAllBytes($out)
                    if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) { $content = [System.Text.Encoding]::Unicode.GetString($bytes, 2, $bytes.Length - 2) }
                    elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) { $content = [System.Text.Encoding]::BigEndianUnicode.GetString($bytes, 2, $bytes.Length - 2) }
                    elseif ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { $content = [System.Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3) }
                    else { $content = [System.Text.Encoding]::Default.GetString($bytes) }
                    Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue
                    $content
                }
                else { throw "DXDiag 未生成输出文件（ExitCode=$($proc.ExitCode)）。" }
            }
        }
        $telemetryEnd = (Get-UtcNow).AddMinutes(1)
        $telemetryCount = Build-TelemetryWindow -StartUtc $windowStart -EndUtc $telemetryEnd -IncidentPath $incidentPath
        $manifest = [ordered]@{
            incidentId = $incidentId; incidentPath = $incidentPath; createdUtc = (Get-UtcNow).ToString('o'); kind = $Request.kind; reason = $Request.reason
            triggerUtc = $triggerUtc.ToString('o'); windowStartUtc = $windowStart.ToString('o'); windowEndUtc = $telemetryEnd.ToString('o')
            requestId = $Request.requestId; sessionId = $Request.sessionId; machineName = $env:COMPUTERNAME; telemetryRecordCount = $telemetryCount; collectors = @($collectors)
            environment = [ordered]@{ OSVersion = [Environment]::OSVersion.VersionString; Is64BitOS = [Environment]::Is64BitOperatingSystem; Is64BitProcess = [Environment]::Is64BitProcess; PowerShellVersion = $PSVersionTable.PSVersion.ToString() }
        }
        Write-JsonFileSafe -Path (Join-Path $incidentPath 'manifest.json') -Object $manifest
        $reportStatus = 'skipped'
        try {
            $modulePath = Join-Path $PSScriptRoot 'GpuWatch.Report.psm1'
            if (Test-Path -LiteralPath $modulePath -PathType Leaf) {
                Import-Module $modulePath -Force -ErrorAction Stop
                $markdown = New-GpuWatchReport -IncidentPath $incidentPath
                [System.IO.File]::WriteAllText((Join-Path $incidentPath 'report.md'), $markdown, $script:Utf8NoBom)
                $html = Convert-GpuWatchMarkdownToHtml -Markdown $markdown -Title $incidentId
                [System.IO.File]::WriteAllText((Join-Path $incidentPath 'report.html'), $html, $script:Utf8NoBom)
                $reportStatus = 'created'
            }
        } catch { $reportStatus = 'failed: ' + $_.Exception.Message; [System.IO.File]::WriteAllText((Join-Path $incidentPath 'report.error.txt'), $_.Exception.ToString(), $script:Utf8NoBom) }
        $manifest['reportStatus'] = $reportStatus
        Write-JsonFileSafe -Path (Join-Path $incidentPath 'manifest.json') -Object $manifest
        $indexRecord = [ordered]@{ tUtc = (Get-UtcNow).ToString('o'); incidentId = $incidentId; incidentPath = $incidentPath; kind = $Request.kind; reason = $Request.reason; triggerUtc = $triggerUtc.ToString('o'); reportStatus = $reportStatus; telemetryRecordCount = $telemetryCount }
        Write-JsonLine -Path (Join-Path $script:IncidentsRoot 'index.jsonl') -Object $indexRecord
        Write-GpuWatchLog -Level INFO -Message "现场抓取完成：$incidentPath" -Data @{ ReportStatus = $reportStatus; Collectors = $collectors.Count }
    } catch {
        Write-GpuWatchLog -Level ERROR -Message '现场抓取失败。' -Data $_.Exception.ToString()
        if ($null -ne $incidentPath -and (Test-Path -LiteralPath $incidentPath -PathType Container)) { try { [System.IO.File]::WriteAllText((Join-Path $incidentPath 'capture.error.txt'), $_.Exception.ToString(), $script:Utf8NoBom) } catch { } }
    } finally {
        if ($null -ne $mutex) { try { $mutex.ReleaseMutex() } catch { }; $mutex.Dispose() }
    }
}
function Invoke-MonitorLoop {
    $sampleInterval = Get-ConfigInt -Name 'sampleIntervalSeconds' -Default 5 -Min 2 -Max 300
    $snapshotInterval = Get-ConfigInt -Name 'fullSnapshotIntervalSeconds' -Default 300 -Min 10 -Max 3600
    $heartbeatInterval = Get-ConfigInt -Name 'heartbeatIntervalSeconds' -Default 30 -Min 5 -Max 3600
    $eventInterval = Get-ConfigInt -Name 'eventPollIntervalSeconds' -Default 10 -Min 2 -Max 300
    $lookback = Get-ConfigInt -Name 'eventLookbackMinutesAtStartup' -Default 15 -Min 0 -Max 1440
    $cursor = Read-JsonFileSafe $script:EventCursorFile
    $cursorBoot = if ($null -ne $cursor) { ConvertFrom-UtcText $cursor.bootUtc } else { $null }
    $cursorCheck = if ($null -ne $cursor) { ConvertFrom-UtcText $cursor.lastCheckUtc } else { $null }
    if ($null -ne $cursorBoot -and $null -ne $cursorCheck -and [math]::Abs(($cursorBoot - $script:BootUtc).TotalSeconds) -lt 10) { $script:LastEventCheckUtc = $cursorCheck.AddSeconds(-2) }
    else { $script:LastEventCheckUtc = (Get-UtcNow).AddMinutes(-$lookback) }
    $lastSampleUtc = $null; $lastSnapshotUtc = $null; $lastHeartbeatUtc = $null; $lastCleanupUtc = Get-UtcNow
    Write-GpuWatchLog -Level INFO -Message '后台监控循环启动。' -Data @{ SessionId = $script:SessionId; SampleInterval = $sampleInterval; EventInterval = $eventInterval }
    while ($true) {
        $now = Get-UtcNow
        try {
            if ($null -ne $lastSampleUtc -and ($now - $lastSampleUtc).TotalSeconds -gt [math]::Max(15, $sampleInterval * 3)) {
                $gapSeconds = [math]::Round(($now - $lastSampleUtc).TotalSeconds, 1)
                $gapRecord = [ordered]@{ type = 'monitor_gap'; tUtc = $now.ToString('o'); sessionId = $script:SessionId; fromUtc = $lastSampleUtc.ToString('o'); toUtc = $now.ToString('o'); gapSeconds = $gapSeconds }
                Write-JsonLine -Path (Get-SampleLogPath) -Object $gapRecord
                $telemetryMinutes = Get-ConfigInt -Name 'incidentTelemetryMinutes' -Default 30 -Min 1 -Max 720
                $request = New-CaptureRequest -Kind 'TelemetryGap' -CaptureReason ("telemetry-gap-{0}s" -f [math]::Round($gapSeconds)) -TriggerUtc $now -WindowStartUtc $lastSampleUtc.AddMinutes(-$telemetryMinutes) -WindowEndUtc $now -DelaySeconds 1
                [void](Submit-CaptureRequest -Request $request)
            }
            $sample = Get-TelemetrySample; $script:SampleSequence++; $sample.sequence = [int]$script:SampleSequence
            Write-JsonLine -Path (Get-SampleLogPath) -Object $sample; $lastSampleUtc = ConvertFrom-UtcText $sample.tUtc
            if ($null -eq $lastSnapshotUtc -or ($now - $lastSnapshotUtc).TotalSeconds -ge $snapshotInterval) {
                $snapshot = Get-FullSnapshot -Sample $sample; $script:SnapshotSequence++; $snapshot.sequence = [int]$script:SnapshotSequence
                Write-JsonLine -Path (Get-SampleLogPath) -Object $snapshot; $lastSnapshotUtc = $now
            }
            if (($now - $script:LastEventCheckUtc).TotalSeconds -ge $eventInterval) { Invoke-EventScan }
            if (($now - $lastCleanupUtc).TotalHours -ge 6) { Remove-OldGpuWatchData; $lastCleanupUtc = $now }
            if ($null -eq $lastHeartbeatUtc -or ($now - $lastHeartbeatUtc).TotalSeconds -ge $heartbeatInterval) { Update-SessionHeartbeat; $lastHeartbeatUtc = $now }
        } catch { Write-GpuWatchLog -Level ERROR -Message '监控循环发生异常，将继续运行。' -Data $_.Exception.ToString() }
        $elapsed = ((Get-UtcNow) - $now).TotalSeconds
        $sleepMilliseconds = [math]::Max(250, [math]::Floor((($sampleInterval - $elapsed) * 1000)))
        Start-Sleep -Milliseconds $sleepMilliseconds
    }
}
function Invoke-RunMode {
    Ensure-GpuWatchDirectories
    $monitorMutex = $null
    try { $monitorMutex = New-Object System.Threading.Mutex($false, 'Global\GpuWatch-Monitor'); if (-not $monitorMutex.WaitOne(0)) { Write-GpuWatchLog -Level WARN -Message '另一个 GpuWatch 监控实例已在运行，本实例退出。'; return } }
    catch { Write-GpuWatchLog -Level WARN -Message '无法建立监控互斥锁，继续执行。' -Data $_.Exception.Message }
    $script:BootUtc = Get-BootUtc
    Load-GpuWatchConfig
    Invoke-PostBootAssessment
    $script:SessionStartedUtc = Get-UtcNow
    $script:SessionId = '{0}_{1}' -f $script:SessionStartedUtc.ToString('yyyyMMddTHHmmssZ'), ([guid]::NewGuid().ToString('N').Substring(0, 8))
    Update-SessionHeartbeat
    Remove-OldGpuWatchData
    try { Invoke-MonitorLoop }
    finally {
        Complete-MonitorSession
        if ($null -ne $monitorMutex) { try { $monitorMutex.ReleaseMutex() } catch { }; $monitorMutex.Dispose() }
        Write-GpuWatchLog -Level INFO -Message '后台监控循环结束。' -Data @{ SessionId = $script:SessionId }
    }
}
function Invoke-CaptureMode {
    Ensure-GpuWatchDirectories
    Load-GpuWatchConfig
    $script:BootUtc = Get-BootUtc
    if ([string]::IsNullOrWhiteSpace($RequestPath)) {
        $now = Get-UtcNow; $telemetryMinutes = Get-ConfigInt -Name 'incidentTelemetryMinutes' -Default 30 -Min 1 -Max 720
        $request = New-CaptureRequest -Kind 'Manual' -CaptureReason $Reason -TriggerUtc $now -WindowStartUtc $now.AddMinutes(-$telemetryMinutes) -WindowEndUtc $now -DelaySeconds 0
        Invoke-CaptureEngine -Request $request; return
    }
    if (-not (Test-Path -LiteralPath $RequestPath -PathType Leaf)) { throw "找不到现场请求文件：$RequestPath" }
    $request = Read-JsonFileSafe $RequestPath
    if ($null -eq $request) { throw "无法读取现场请求文件：$RequestPath" }
    Invoke-CaptureEngine -Request $request
}
function Invoke-StatusMode {
    Load-GpuWatchConfig
    $task = $null; try { $task = Get-ScheduledTask -TaskName 'GpuWatch-Monitor' -ErrorAction Stop } catch { }
    $taskInfo = $null; if ($null -ne $task) { try { $taskInfo = Get-ScheduledTaskInfo -TaskName 'GpuWatch-Monitor' -ErrorAction Stop } catch { } }
    $session = Read-JsonFileSafe $script:SessionFile; $lastSample = $null; $sampleFile = Get-LatestTelemetryFile
    if ($null -ne $sampleFile) { try { $line = Get-Content -LiteralPath $sampleFile.FullName -Tail 1 -Encoding UTF8 -ErrorAction Stop; if (-not [string]::IsNullOrWhiteSpace($line)) { $lastSample = $line | ConvertFrom-Json } } catch { } }
    $latestIncident = $null
    $incidentDirs = @(Get-ChildItem -LiteralPath $script:IncidentsRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d{8}-\d{6}_' } | Sort-Object LastWriteTimeUtc -Descending)
    if ($incidentDirs.Count -gt 0) { $latestIncident = $incidentDirs[0].FullName }
    $dataSizeMB = 0; try { $dataSizeMB = [math]::Round(((Get-ChildItem -LiteralPath $script:DataRoot -Recurse -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum / 1MB), 1) } catch { }
    [pscustomobject]@{ TaskName = 'GpuWatch-Monitor'; TaskRegistered = ($null -ne $task); TaskState = if ($task) { [string]$task.State } else { 'NotInstalled' }; LastTaskResult = if ($taskInfo) { $taskInfo.LastTaskResult } else { $null }; SessionId = if ($session) { $session.sessionId } else { $null }; SessionState = if ($session) { $session.state } else { $null }; SessionLastHeartbeat = if ($session) { $session.lastHeartbeatUtc } else { $null }; LastSampleUtc = if ($lastSample) { $lastSample.tUtc } else { $null }; LastSampleType = if ($lastSample) { $lastSample.type } else { $null }; LatestIncident = $latestIncident; DataRoot = $script:DataRoot; DataSizeMB = $dataSizeMB } | Format-List
}
function Invoke-TestMode {
    Ensure-GpuWatchDirectories; Load-GpuWatchConfig; $script:BootUtc = Get-BootUtc
    $script:SessionId = 'test_' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $sample = Get-TelemetrySample; $snapshot = Get-FullSnapshot -Sample $sample; $video = @(Get-VideoControllerFacts)
    [pscustomobject]@{ Ok = $true; ConfigPath = $script:ConfigPath; DataRoot = $script:DataRoot; AMDAdapters = @($video | Where-Object { ([string]$_.Name -match '(?i)amd|radeon') -or ([string]$_.PNPDeviceID -match 'VEN_1002') } | Select-Object Name, DriverVersion, Status, PNPDeviceID); CpuPct = $sample.cpuPct; MemoryUsedPct = $sample.memoryUsedPct; EngineGroupCount = @($sample.engineGroups).Count; GpuMemoryGroupCount = @($sample.gpuMemoryMB).Count; TopGpuProcessCount = @($sample.topGpuProcesses).Count; GpuCounterError = $sample.gpuCounterError; AmdServiceCount = @($snapshot.amdServices).Count; AmdProcessCount = @($snapshot.amdProcesses).Count } | Format-List
}
try {
    switch ($Mode) {
        'Run' { Invoke-RunMode }
        'Capture' { Invoke-CaptureMode }
        'Status' { Invoke-StatusMode }
        'Test' { Invoke-TestMode }
    }
} catch {
    try { Write-GpuWatchLog -Level ERROR -Message "模式 $Mode 运行失败。" -Data $_.Exception.ToString() } catch { }
    if ($Mode -in @('Capture', 'Test')) { throw }
    exit 1
}
