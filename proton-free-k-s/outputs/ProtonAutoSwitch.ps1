[CmdletBinding()]
param(
    [double]$MinimumMBps = 2.0,
    [int]$MaxSwitches = 5,
    [int]$TestSizeMB = 20,
    [int]$ReconnectTimeoutSeconds = 90,
    [switch]$Watch,
    [int]$WatchIntervalSeconds = 300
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
        $c1 = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::NameProperty, $name)
        $c2 = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::Button)
        $condition = New-Object System.Windows.Automation.AndCondition($c1, $c2)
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

function Measure-Speed {
    $bytes = $TestSizeMB * 1MB
    $url = "https://speed.cloudflare.com/__down?bytes=$bytes"
    $raw = & curl.exe --location --silent --fail --max-time 15 `
        --output NUL --write-out '%{size_download} %{time_total}' $url
    $curlExitCode = $LASTEXITCODE
    $values = $raw -split '\s+'
    if (($curlExitCode -notin @(0, 28)) -or $values.Count -ne 2) {
        throw "测速失败（curl 退出码 $curlExitCode）。"
    }

    $culture = [Globalization.CultureInfo]::InvariantCulture
    $downloaded = [double]::Parse($values[0], $culture)
    $seconds = [double]::Parse($values[1], $culture)
    if ($downloaded -le 0 -or $seconds -le 0) { throw '测速未收到任何数据。' }
    [math]::Round(($downloaded / $seconds / 1MB), 2)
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

function Optimize-Proton {
    Write-Status "测速包 $TestSizeMB MB，目标 $MinimumMBps MB/s"
    for ($i = 0; $i -le $MaxSwitches; $i++) {
        $state = Get-ProtonState
        if (-not $state.Connected) { throw '请先在 Proton VPN 客户端连接免费服务器。' }
        $speed = Measure-Speed
        Write-Status "实测 $speed MB/s"
        if ($speed -ge $MinimumMBps) { Write-Status '速度达标。'; return }
        if ($i -eq $MaxSwitches) { break }
        if (-not $state.ChangeButton) { throw '找不到“切换服务器”按钮，可能正处于冷却时间。' }
        Write-Status "速度未达标，第 $($i + 1)/$MaxSwitches 次换服。"
        $invoke = $state.ChangeButton.GetCurrentPattern(
            [System.Windows.Automation.InvokePattern]::Pattern)
        $invoke.Invoke()
        Wait-Reconnect
    }
    Write-Status '已达到最大换服次数。'
}

do {
    try { Optimize-Proton }
    catch { Write-Error $_; if (-not $Watch) { exit 1 } }
    if ($Watch) {
        Write-Status "$WatchIntervalSeconds 秒后再次检查，按 Ctrl+C 停止。"
        Start-Sleep $WatchIntervalSeconds
    }
} while ($Watch)
