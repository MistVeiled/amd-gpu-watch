# GpuWatch for Windows / AMD Radeon

`GpuWatch` 是一个只在本地运行的 Windows 后台监控工具，用于记录 AMD 显卡掉驱动、TDR、黑屏、WHEA、异常重启等情况发生前后的现场。

## 它能做什么

- 开机后以隐藏计划任务运行，不需要保持某个窗口打开。
- 每 5 秒记录一次 GPU 引擎利用率、显存占用、CPU、内存等状态。
- 每 5 分钟记录一次完整快照，包括显卡驱动、PnP 设备、AMD 服务和进程。
- 实时监听 Windows 事件日志中的显示驱动重置、WHEA、Kernel-Power 41、意外关机、BugCheck、AMD 驱动报错等事件。
- 命中事件后自动建立 `incidents` 现场目录，收集事件日志、DXDiag、驱动信息、系统信息、最近 30 分钟遥测和可用的崩溃转储。
- 重启后会把上一次未正常结束的会话与 Kernel-Power 41/6008 等进行关联，自动生成“异常关机”现场包。
- 生成中文 `report.md` 和可直接打开的 `report.html`，并提供分析脚本。

## 重要限制

如果黑屏时整个 Windows 内核都已经冻死，任何运行在这台电脑上的脚本都无法在那个瞬间继续执行。GpuWatch 的应对方式是**持续把数据和计数器刷到磁盘**，重启后保留冻死前的最后状态；随后根据 Windows 留下的 Kernel-Power 41、EventLog 6008、WHEA、BugCheck 等事件判断是驱动重置还是整机异常关机。

若想获得显卡温度、功耗、频率等更完整数据，建议同时开启 HWiNFO64 的 CSV 日志；出现异常后请把同一时间段的 CSV 一并保存在现场目录。GpuWatch 不依赖、也不会自动安装第三方软件。

## 安装

在目标电脑上，以**管理员身份**打开 PowerShell，然后执行：

```powershell
Set-ExecutionPolicy -Scope Process Bypass
cd D:\work\code\amd
.\Install-GpuWatch.ps1
```

安装程序会：

1. 将程序复制到 `C:\ProgramData\GpuWatch\app`。
2. 建立数据目录 `C:\ProgramData\GpuWatch\data`。
3. 注册名为 `GpuWatch-Monitor` 的计划任务，开机 20 秒后以 `SYSTEM` 身份隐藏运行。
4. 立即启动一次监控并执行基本检查。

安装后无需每次手动启动。重启电脑即可完成完整验证。

## 查看状态

```powershell
.\GpuWatch.ps1 -Mode Status
```

## 手动抓取现场

如果已经出现异常但电脑仍可操作，可执行：

```powershell
.\GpuWatch.ps1 -Mode Capture -Reason manual-check
```

它会在 `C:\ProgramData\GpuWatch\data\incidents` 下建立现场目录。

## 分析最近一次现场

```powershell
.\Analyze-GpuWatch.ps1
```

或分析指定现场：

```powershell
.\Analyze-GpuWatch.ps1 -Path 'C:\ProgramData\GpuWatch\data\incidents\20261216-210000_Manual_manual-check'
```

分析结果默认写入现场目录中的 `report.md` 和 `report.html`。加 `-Open` 可自动打开 HTML 报告。

## 数据位置

- 连续遥测：`C:\ProgramData\GpuWatch\data\logs\samples-YYYYMMDD.jsonl`
- 事件记录：`C:\ProgramData\GpuWatch\data\logs\events-YYYYMMDD.jsonl`
- 运行状态：`C:\ProgramData\GpuWatch\data\state`
- 现场包：`C:\ProgramData\GpuWatch\data\incidents`
- 分析报告：`C:\ProgramData\GpuWatch\data\reports`

默认保留 7 天连续遥测、90 天现场包。可在 `C:\ProgramData\GpuWatch\app\config.json` 中调整。

## 卸载

仅移除计划任务和程序，保留现场数据：

```powershell
.\Uninstall-GpuWatch.ps1
```

同时删除全部数据：

```powershell
.\Uninstall-GpuWatch.ps1 -RemoveData
```

## 建议配合的硬件排查

监控不会修改显卡驱动、BIOS、超频或电源设置。出现结果后，建议优先检查：

- AMD 驱动版本是否有已知的 RX 7800 XT 黑屏问题，必要时用 DDU 在安全模式做一次干净安装。
- 是否开启 EXPO/XMP、PBO、显卡超频或降压；先恢复 BIOS 默认值测试。
- 显卡供电线是否使用两根独立的 8-pin PCIe 线，而不是一根线分叉。
- BIOS、AMD 芯片组驱动、主板管理引擎和 SSD 固件是否最新。
- 必要时把 PCIe 链路速度从 Auto/Gen4 临时设为 Gen3 做隔离测试。
- 若报告中出现 WHEA 或多次 BugCheck，应把重点转向内存、PCIe、供电、主板/CPU 或显卡硬件本身，而不只是显卡驱动。

## 安全说明

- 所有数据只写入本机，不上传网络。
- 不启用 Driver Verifier。Driver Verifier 可能导致启动循环，需要单独、谨慎地手工开展。
- 不改 AMD 驱动设置，不强制重启，不结束游戏进程。
