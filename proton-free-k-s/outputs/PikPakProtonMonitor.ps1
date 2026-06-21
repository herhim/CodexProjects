[CmdletBinding()]
param(
    [double]$MinimumMBps = 1.0,
    [double]$ActiveFloorMBps = 0.01,
    [int]$SampleIntervalSeconds = 2,
    [int]$ConsecutiveLowSamples = 5,
    [int]$ReconnectTimeoutSeconds = 90,
    [int]$PostSwitchCooldownSeconds = 60,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes

function Write-Status([string]$Message) {
    Write-Host ('[{0:HH:mm:ss}] {1}' -f (Get-Date), $Message)
}

function Get-ProtonRoot {
    $process = Get-Process -Name 'ProtonVPN.Client' -ErrorAction SilentlyContinue |
        Where-Object MainWindowHandle -ne 0 | Select-Object -First 1
    if (-not $process) {
        $client = 'C:\Program Files\Proton\VPN\v4.4.1\ProtonVPN.Client.exe'
        if (-not (Test-Path -LiteralPath $client)) { throw "找不到 $client" }
        Start-Process -FilePath $client
        $deadline = (Get-Date).AddSeconds(30)
        do {
            Start-Sleep 1
            $process = Get-Process -Name 'ProtonVPN.Client' -ErrorAction SilentlyContinue |
                Where-Object MainWindowHandle -ne 0 | Select-Object -First 1
        } until ($process -or (Get-Date) -ge $deadline)
    }
    if (-not $process) { throw 'Proton VPN 客户端窗口未就绪。' }
    [System.Windows.Automation.AutomationElement]::FromHandle($process.MainWindowHandle)
}

function Find-Button($Root, [string[]]$Names) {
    foreach ($name in $Names) {
        $nameCondition = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::NameProperty, $name)
        $typeCondition = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::Button)
        $condition = New-Object System.Windows.Automation.AndCondition($nameCondition, $typeCondition)
        $button = $Root.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
        if ($button) { return $button }
    }
    $null
}

function Get-ProtonState {
    $root = Get-ProtonRoot
    [pscustomobject]@{
        Connected = [bool](Find-Button $root @('断开连接', 'Disconnect'))
        ChangeButton = Find-Button $root @('切换服务器', '更换服务器', 'Change server')
    }
}

function Wait-Reconnect {
    $deadline = (Get-Date).AddSeconds($ReconnectTimeoutSeconds)
    $sawDisconnect = $false
    do {
        Start-Sleep 2
        try {
            $connected = (Get-ProtonState).Connected
            if (-not $connected) { $sawDisconnect = $true; continue }
            if ($sawDisconnect) { Start-Sleep 5; return }
        } catch { $sawDisconnect = $true }
    } until ((Get-Date) -ge $deadline)

    if ((Get-ProtonState).Connected) { Start-Sleep 5; return }
    throw '等待 Proton VPN 重新连接超时。'
}

function Get-PikPakState {
    $process = Get-Process -Name DownloadServer -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $process) {
        return $null
    }
    $sample = Get-Counter -Counter '\Process(DownloadServer)\IO Write Bytes/sec' `
        -SampleInterval 1 -MaxSamples 1
    $value = ($sample.CounterSamples | Measure-Object CookedValue -Sum).Sum
    $connections = @(Get-NetTCPConnection -OwningProcess $process.Id -State Established `
        -ErrorAction SilentlyContinue | Where-Object {
            $_.RemoteAddress -eq '127.0.0.1' -and $_.RemotePort -eq 7897
        }).Count
    [pscustomobject]@{
        SpeedMBps = [math]::Round(($value / 1MB), 2)
        ActiveConnections = $connections
    }
}

function Switch-ProtonServer {
    $state = Get-ProtonState
    if (-not $state.Connected) { throw 'Proton VPN 当前未连接。' }
    if (-not $state.ChangeButton) {
        throw '找不到“切换服务器”按钮，Proton 可能正处于换服冷却时间。'
    }
    if ($DryRun) {
        Write-Status '[DryRun] 已满足条件，但不执行换服。'
        return
    }
    $invoke = $state.ChangeButton.GetCurrentPattern(
        [System.Windows.Automation.InvokePattern]::Pattern)
    $invoke.Invoke()
    Write-Status '已点击“切换服务器”，等待重新连接。'
    Wait-Reconnect
    Write-Status "已重连，冷却 $PostSwitchCooldownSeconds 秒后继续监控。"
    Start-Sleep $PostSwitchCooldownSeconds
}

$lowCount = 0
Write-Status "开始监控 PikPak：低于 $MinimumMBps MB/s，连续 $ConsecutiveLowSamples 次后换服。"
Write-Status '完全没有下载流量时不会换服。按 Ctrl+C 停止。'

while ($true) {
    try {
        $pikpak = Get-PikPakState
        if ($null -eq $pikpak) {
            $lowCount = 0
            Write-Status 'PikPak 下载服务未运行，等待启动。'
        } elseif ($pikpak.SpeedMBps -lt $ActiveFloorMBps -and $pikpak.ActiveConnections -eq 0) {
            $lowCount = 0
            Write-Status 'PikPak 当前无活动下载。'
        } elseif ($pikpak.SpeedMBps -lt $MinimumMBps) {
            $lowCount++
            Write-Status "PikPak $($pikpak.SpeedMBps) MB/s，连接 $($pikpak.ActiveConnections)，低速计数 $lowCount/$ConsecutiveLowSamples"
            if ($lowCount -ge $ConsecutiveLowSamples) {
                Switch-ProtonServer
                $lowCount = 0
            }
        } else {
            $lowCount = 0
            Write-Status "PikPak $($pikpak.SpeedMBps) MB/s，速度正常。"
        }
    } catch {
        $lowCount = 0
        Write-Status "监控错误：$($_.Exception.Message)"
    }
    Start-Sleep $SampleIntervalSeconds
}
