﻿#Requires -Version 5.1
<#
  自动化测试启动器（WinForms）
  双击 run-tests.bat 打开；勾选要运行的项目，可选真实 SSH 慢测试（WSL 或自定义服务器）。
  不会自动安装任何组件：检测到 WSL 缺少 sshd 时仅提示用户自行安装。
#>
param([switch]$ValidateOnly)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:Here = $PSScriptRoot
$script:ConfigPath = Join-Path $script:Here '..\config\runner.config.json'
$script:Proc = $null
$script:LogFile = ''
$script:ResultFile = ''
$script:LastLogText = ''
$script:WslDefaultHost = '127.0.0.1'

function Show-Msg {
    param([string]$Text, [string]$Caption = '自动化测试', [bool]$Warn = $false)
    $icon = [System.Windows.Forms.MessageBoxIcon]::Information
    if ($Warn) { $icon = [System.Windows.Forms.MessageBoxIcon]::Warning }
    [void][System.Windows.Forms.MessageBox]::Show($Text, $Caption, [System.Windows.Forms.MessageBoxButtons]::OK, $icon)
}

function Get-TestFile {
    param([string]$Name)
    return (Join-Path $script:Here ('..\cases\' + $Name))
}

# 配置持久化 -----------------------------------------------------------------
function Save-RunnerConfig {
    $cfg = [ordered]@{
        Unit        = [bool]$chkUnit.Checked
        Integration = [bool]$chkIntegration.Checked
        Pcap        = [bool]$chkPcap.Checked
        Ui          = [bool]$chkUi.Checked
        Ssh         = [bool]$chkSsh.Checked
        Mode        = $(if ($rbWsl.Checked) { 'wsl' } else { 'custom' })
        Host        = [string]$txtHost.Text
        Port        = [string]$txtPort.Text
        User        = [string]$txtUser.Text
        Password    = [string]$txtPassword.Text
        RemoteLog   = [string]$txtRemoteLog.Text
    }
    try { $cfg | ConvertTo-Json | Set-Content -LiteralPath $script:ConfigPath -Encoding UTF8 } catch { return $false }
    return $true
}

function Load-RunnerConfig {
    if (-not (Test-Path -LiteralPath $script:ConfigPath)) { return }
    try {
        $c = Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $chkUnit.Checked = [bool]$c.Unit
        $chkIntegration.Checked = [bool]$c.Integration
        $chkPcap.Checked = [bool]$c.Pcap
        $chkUi.Checked = [bool]$c.Ui
        $chkSsh.Checked = [bool]$c.Ssh
        if ([string]$c.Mode -eq 'custom') { $rbCustom.Checked = $true } else { $rbWsl.Checked = $true }
        if (-not [string]::IsNullOrEmpty([string]$c.Host)) { $txtHost.Text = [string]$c.Host }
        if (-not [string]::IsNullOrEmpty([string]$c.Port)) { $txtPort.Text = [string]$c.Port }
        $txtUser.Text = [string]$c.User
        $txtPassword.Text = [string]$c.Password
        $txtRemoteLog.Text = [string]$c.RemoteLog
    } catch { }
}

# 界面 -----------------------------------------------------------------------
$form = New-Object System.Windows.Forms.Form
$form.Text = '自动化测试'
$form.ClientSize = New-Object System.Drawing.Size(780, 626)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false

$gbTests = New-Object System.Windows.Forms.GroupBox
$gbTests.Text = '选择要运行的测试'
$gbTests.Location = New-Object System.Drawing.Point(12, 12)
$gbTests.Size = New-Object System.Drawing.Size(300, 230)
$form.Controls.Add($gbTests)

function New-TestCheckBox {
    param([string]$Text, [int]$Y)
    $cb = New-Object System.Windows.Forms.CheckBox
    $cb.Text = $Text
    $cb.Location = New-Object System.Drawing.Point(16, $Y)
    $cb.Size = New-Object System.Drawing.Size(270, 24)
    $gbTests.Controls.Add($cb)
    return $cb
}

$chkUnit = New-TestCheckBox '单元测试（GetLog.Tests）' 24
$chkIntegration = New-TestCheckBox '集成测试（假 ssh）' 52
$chkPcap = New-TestCheckBox '抓包编排（GetLog.Pcap.Tests）' 80
$chkUi = New-TestCheckBox '界面冒烟（GetLog.Ui.Tests）' 108
$chkSsh = New-TestCheckBox '真实 SSH 慢测试（需要 Linux）' 136

$gbSlow = New-Object System.Windows.Forms.GroupBox
$gbSlow.Text = '真实 SSH 慢测试配置'
$gbSlow.Location = New-Object System.Drawing.Point(324, 12)
$gbSlow.Size = New-Object System.Drawing.Size(444, 230)
$form.Controls.Add($gbSlow)

$rbWsl = New-Object System.Windows.Forms.RadioButton
$rbWsl.Text = 'WSL'
$rbWsl.Location = New-Object System.Drawing.Point(16, 22)
$rbWsl.Size = New-Object System.Drawing.Size(70, 24)
$rbWsl.Checked = $true
$gbSlow.Controls.Add($rbWsl)

$rbCustom = New-Object System.Windows.Forms.RadioButton
$rbCustom.Text = '自定义服务器'
$rbCustom.Location = New-Object System.Drawing.Point(96, 22)
$rbCustom.Size = New-Object System.Drawing.Size(120, 24)
$gbSlow.Controls.Add($rbCustom)

function New-FieldLabel {
    param([string]$Text, [int]$X, [int]$Y, [int]$W)
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $Text
    $l.Location = New-Object System.Drawing.Point($X, $Y)
    $l.Size = New-Object System.Drawing.Size($W, 20)
    $gbSlow.Controls.Add($l)
}

function New-FieldBox {
    param([int]$X, [int]$Y, [int]$W)
    $t = New-Object System.Windows.Forms.TextBox
    $t.Location = New-Object System.Drawing.Point($X, $Y)
    $t.Size = New-Object System.Drawing.Size($W, 24)
    $gbSlow.Controls.Add($t)
    return $t
}

New-FieldLabel '主机' 16 60 40
$txtHost = New-FieldBox 56 56 120
New-FieldLabel '端口' 186 60 40
$txtPort = New-FieldBox 226 56 70
New-FieldLabel '用户' 16 92 40
$txtUser = New-FieldBox 56 88 120
New-FieldLabel '密码' 16 124 40
$txtPassword = New-FieldBox 56 120 330
$txtPassword.UseSystemPasswordChar = $true
New-FieldLabel '远端日志' 16 156 64
$txtRemoteLog = New-FieldBox 84 152 302

$btnCheckWsl = New-Object System.Windows.Forms.Button
$btnCheckWsl.Text = '检测 WSL'
$btnCheckWsl.Location = New-Object System.Drawing.Point(16, 190)
$btnCheckWsl.Size = New-Object System.Drawing.Size(110, 28)
$gbSlow.Controls.Add($btnCheckWsl)

$btnTestConn = New-Object System.Windows.Forms.Button
$btnTestConn.Text = '测试连接'
$btnTestConn.Location = New-Object System.Drawing.Point(134, 190)
$btnTestConn.Size = New-Object System.Drawing.Size(110, 28)
$gbSlow.Controls.Add($btnTestConn)

$btnSaveConfig = New-Object System.Windows.Forms.Button
$btnSaveConfig.Text = '保存配置'
$btnSaveConfig.Location = New-Object System.Drawing.Point(252, 190)
$btnSaveConfig.Size = New-Object System.Drawing.Size(110, 28)
$gbSlow.Controls.Add($btnSaveConfig)

$gbRun = New-Object System.Windows.Forms.GroupBox
$gbRun.Text = '运行'
$gbRun.Location = New-Object System.Drawing.Point(12, 252)
$gbRun.Size = New-Object System.Drawing.Size(756, 356)
$form.Controls.Add($gbRun)

$btnStart = New-Object System.Windows.Forms.Button
$btnStart.Text = '开始'
$btnStart.Location = New-Object System.Drawing.Point(12, 14)
$btnStart.Size = New-Object System.Drawing.Size(90, 28)
$gbRun.Controls.Add($btnStart)

$btnStop = New-Object System.Windows.Forms.Button
$btnStop.Text = '停止'
$btnStop.Location = New-Object System.Drawing.Point(110, 14)
$btnStop.Size = New-Object System.Drawing.Size(90, 28)
$btnStop.Enabled = $false
$gbRun.Controls.Add($btnStop)

$btnClear = New-Object System.Windows.Forms.Button
$btnClear.Text = '清空'
$btnClear.Location = New-Object System.Drawing.Point(208, 14)
$btnClear.Size = New-Object System.Drawing.Size(90, 28)
$gbRun.Controls.Add($btnClear)

$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Text = '就绪'
$lblStatus.Location = New-Object System.Drawing.Point(312, 19)
$lblStatus.Size = New-Object System.Drawing.Size(430, 20)
$gbRun.Controls.Add($lblStatus)

$txtOut = New-Object System.Windows.Forms.TextBox
$txtOut.Multiline = $true
$txtOut.ReadOnly = $true
$txtOut.ScrollBars = 'Vertical'
$txtOut.WordWrap = $false
$txtOut.Font = New-Object System.Drawing.Font('Consolas', 9)
$txtOut.Location = New-Object System.Drawing.Point(12, 50)
$txtOut.Size = New-Object System.Drawing.Size(732, 292)
$gbRun.Controls.Add($txtOut)

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 300

# 模式切换 -------------------------------------------------------------------
function Update-Mode {
    if ($rbWsl.Checked) {
        $txtHost.Text = $script:WslDefaultHost
        $txtPort.Text = '22'
        $txtHost.ReadOnly = $true
        $txtPort.ReadOnly = $true
    } else {
        $txtHost.ReadOnly = $false
        $txtPort.ReadOnly = $false
    }
}
$rbWsl.Add_CheckedChanged({ Update-Mode })
$rbCustom.Add_CheckedChanged({ Update-Mode })

# 事件 -----------------------------------------------------------------------
$btnClear.Add_Click({ $txtOut.Text = '' })

$btnCheckWsl.Add_Click({
    $wsl = Get-Command wsl.exe -ErrorAction SilentlyContinue
    if ($null -eq $wsl) {
        Show-Msg '未检测到 wsl.exe，请先自行安装 WSL。' 'WSL 检测' $true
        return
    }
    $raw = ''
    try { $raw = (& wsl.exe -l -q 2>$null) -join "`n" } catch { }
    $dists = @($raw -replace "`0", '' -split "`r?`n" | Where-Object { $_.Trim() -ne '' })
    if ($dists.Count -eq 0) {
        Show-Msg '未安装 WSL 发行版，请自行安装后再试。' 'WSL 检测' $true
        return
    }
    $lines = @()
    foreach ($d in $dists) {
        $name = $d.Trim()
        $sshd = ''
        try { $sshd = ((& wsl.exe -d $name -u root sh -c 'command -v /usr/sbin/sshd || command -v sshd' 2>$null) -join '').Trim() } catch { }
        if ([string]::IsNullOrEmpty($sshd)) {
            $state = '未检测到 openssh-server，请自行在该发行版中安装'
        } else {
            $run = ''
            try { $run = ((& wsl.exe -d $name -u root sh -c 'pgrep -x sshd >/dev/null 2>&1 && echo RUN || echo STOP' 2>$null) -join '').Trim() } catch { }
            if ($run -match 'RUN') {
                $state = '已安装，sshd 运行中'
            } else {
                $state = '已安装，sshd 未运行（可执行：wsl -d ' + $name + ' -u root service ssh start）'
            }
        }
        $lines += ($name + '：' + $state)
    }
    Show-Msg ($lines -join "`r`n") 'WSL 检测' $false
})

$btnSaveConfig.Add_Click({
    if (Save-RunnerConfig) {
        Show-Msg '配置已保存。' '保存配置' $false
    } else {
        Show-Msg ('配置保存失败：' + $script:ConfigPath) '保存配置' $true
    }
})

$btnTestConn.Add_Click({
    if ([string]::IsNullOrWhiteSpace($txtUser.Text) -or [string]::IsNullOrWhiteSpace($txtPassword.Text)) {
        Show-Msg '请先填写用户名和密码。' '测试连接' $true
        return
    }
    $ssh = Get-Command ssh.exe -ErrorAction SilentlyContinue
    if ($null -eq $ssh) {
        Show-Msg '未找到 ssh.exe。' '测试连接' $true
        return
    }
    try {
        $knownHosts = Join-Path $env:TEMP 'getlog_gui_known_hosts'
        $env:SSH_ASKPASS = (Join-Path $script:Here '..\..\bin\askpass.cmd')
        $env:SSH_ASKPASS_REQUIRE = 'force'
        $env:LOGPASS = $txtPassword.Text
        $sshArgs = @(
            '-p', $txtPort.Text.Trim(), '-o', 'StrictHostKeyChecking=accept-new',
            '-o', ('UserKnownHostsFile=' + $knownHosts),
            '-o', 'NumberOfPasswordPrompts=1',
            '-o', 'PreferredAuthentications=password',
            '-o', 'PubkeyAuthentication=no',
            ($txtUser.Text.Trim() + '@' + $txtHost.Text.Trim()), 'echo GETLOG_OK'
        )
        $out = & $ssh.Source @sshArgs 2>&1
        if ($LASTEXITCODE -eq 0 -and (($out -join "`n") -match 'GETLOG_OK')) {
            Show-Msg '连接成功。' '测试连接' $false
        } else {
            Show-Msg ("连接失败：`r`n" + ($out -join "`r`n")) '测试连接' $true
        }
    } catch {
        Show-Msg ('连接失败：' + $_.Exception.Message) '测试连接' $true
    }
})

$btnStart.Add_Click({
    if ($null -ne $script:Proc -and -not $script:Proc.HasExited) {
        Show-Msg '已有测试在运行。' '自动化测试' $true
        return
    }

    $paths = @()
    if ($chkUnit.Checked) { $paths += (Get-TestFile 'GetLog.Tests.ps1') }
    if ($chkIntegration.Checked) { $paths += (Get-TestFile 'GetLog.Integration.Tests.ps1') }
    if ($chkPcap.Checked) { $paths += (Get-TestFile 'GetLog.Pcap.Tests.ps1') }
    if ($chkUi.Checked) { $paths += (Get-TestFile 'GetLog.Ui.Tests.ps1') }
    if ($chkSsh.Checked) { $paths += (Get-TestFile 'GetLog.Ssh.Tests.ps1') }
    if ($paths.Count -eq 0) {
        Show-Msg '请至少勾选一项测试。' '自动化测试' $true
        return
    }

    if ($chkSsh.Checked) {
        if ([string]::IsNullOrWhiteSpace($txtUser.Text) -or [string]::IsNullOrWhiteSpace($txtPassword.Text) -or [string]::IsNullOrWhiteSpace($txtRemoteLog.Text)) {
            Show-Msg '真实 SSH 测试需要填写用户名、密码和远端日志路径。' '自动化测试' $true
            return
        }
        $env:GETLOG_SSH_TEST = '1'
        $env:GETLOG_SSH_HOST = $txtHost.Text.Trim()
        $env:GETLOG_SSH_PORT = $txtPort.Text.Trim()
        $env:GETLOG_SSH_USER = $txtUser.Text.Trim()
        $env:GETLOG_SSH_PASSWORD = $txtPassword.Text
        $env:GETLOG_SSH_REMOTE_LOG = $txtRemoteLog.Text.Trim()
    } else {
        Remove-Item Env:GETLOG_SSH_TEST -ErrorAction SilentlyContinue
        Remove-Item Env:GETLOG_SSH_HOST -ErrorAction SilentlyContinue
        Remove-Item Env:GETLOG_SSH_PORT -ErrorAction SilentlyContinue
        Remove-Item Env:GETLOG_SSH_USER -ErrorAction SilentlyContinue
        Remove-Item Env:GETLOG_SSH_PASSWORD -ErrorAction SilentlyContinue
        Remove-Item Env:GETLOG_SSH_REMOTE_LOG -ErrorAction SilentlyContinue
    }

    $script:LogFile = Join-Path $env:TEMP ('getlog_run_' + [guid]::NewGuid().ToString('N') + '.log')
    $script:ResultFile = [IO.Path]::ChangeExtension($script:LogFile, '.json')
    $cfgFile = [IO.Path]::ChangeExtension($script:LogFile, '.cfg.json')
    @{ Paths = $paths; Tag = ''; LogFile = $script:LogFile; ResultFile = $script:ResultFile } |
        ConvertTo-Json | Set-Content -LiteralPath $cfgFile -Encoding UTF8

    $psExe = (Get-Process -Id $PID).Path
    $child = Join-Path $script:Here 'Invoke-TestRun.ps1'
    $script:LastLogText = ''
    $txtOut.Text = ''
    $lblStatus.Text = '运行中…'
    $btnStart.Enabled = $false
    $btnStop.Enabled = $true
    try {
        $script:Proc = Start-Process -FilePath $psExe `
            -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + $child + '" -ConfigFile "' + $cfgFile + '"') `
            -PassThru -WindowStyle Hidden
        $timer.Start()
    } catch {
        $btnStart.Enabled = $true
        $btnStop.Enabled = $false
        Show-Msg ('启动失败：' + $_.Exception.Message) '自动化测试' $true
    }
})

$btnStop.Add_Click({
    if ($null -ne $script:Proc -and -not $script:Proc.HasExited) {
        try { Stop-Process -Id $script:Proc.Id -Force -ErrorAction SilentlyContinue } catch { }
    }
    $timer.Stop()
    $btnStart.Enabled = $true
    $btnStop.Enabled = $false
    $lblStatus.Text = '已停止'
})

$timer.Add_Tick({
    if (-not [string]::IsNullOrEmpty($script:LogFile) -and (Test-Path -LiteralPath $script:LogFile)) {
        try {
            $text = [IO.File]::ReadAllText($script:LogFile, [Text.Encoding]::UTF8)
            if ($text -ne $script:LastLogText) {
                $script:LastLogText = $text
                $txtOut.Text = $text
                $txtOut.SelectionStart = $txtOut.TextLength
                $txtOut.ScrollToCaret()
            }
        } catch { }
    }
    if ($null -ne $script:Proc -and $script:Proc.HasExited) {
        $timer.Stop()
        $btnStart.Enabled = $true
        $btnStop.Enabled = $false
        $passed = 0; $failed = 0; $skipped = 0
        try {
            if (Test-Path -LiteralPath $script:ResultFile) {
                $r = Get-Content -LiteralPath $script:ResultFile -Raw -Encoding UTF8 | ConvertFrom-Json
                $passed = [int]$r.Passed; $failed = [int]$r.Failed; $skipped = [int]$r.Skipped
            }
        } catch { }
        $lblStatus.Text = ('通过 ' + $passed + ' / 失败 ' + $failed + ' / 跳过 ' + $skipped)
        Show-Msg ('测试结束：通过 ' + $passed + '，失败 ' + $failed + '，跳过 ' + $skipped) '自动化测试' ($failed -gt 0)
    }
})

$form.Add_FormClosing({
    $timer.Stop()
    if ($null -ne $script:Proc -and -not $script:Proc.HasExited) {
        try { Stop-Process -Id $script:Proc.Id -Force -ErrorAction SilentlyContinue } catch { }
    }
})

# 初始化 ---------------------------------------------------------------------
if (Test-Path -LiteralPath $script:ConfigPath) {
    Load-RunnerConfig
} else {
    $chkUnit.Checked = $true
    $chkIntegration.Checked = $true
    $chkPcap.Checked = $true
    $chkUi.Checked = $true
    $txtHost.Text = $script:WslDefaultHost
    $txtPort.Text = '22'
}
Update-Mode

if ($ValidateOnly) {
    $form.Dispose()
    Write-Output 'FORM_OK'
    return
}

[void]$form.ShowDialog()
