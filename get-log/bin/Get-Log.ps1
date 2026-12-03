#requires -Version 5.1
<#
  日志抓取面板
  配置模型：servers（服务器）+ services（服务定义）+ groups（分组，组内为 服务×服务器 组合）
  开始 = 对每个勾选的组合执行 ssh "exec tail -F <绝对路径>"；
  停止 = 结束对应 ssh 进程（等效 Ctrl+C，远端 tail 随之退出）。
#>

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:AppRoot = $PSScriptRoot
if ((Split-Path -Leaf $PSScriptRoot) -ieq 'bin') { $script:AppRoot = Split-Path -Parent $PSScriptRoot }

$script:ConfigPath = Join-Path (Join-Path $script:AppRoot 'config') 'config.psd1'
$script:Config     = $null
$script:Running    = @{}
$script:RunningCap = @{}
$script:DownloadCancelled = $false
$script:CurrentScpProcs = New-Object System.Collections.Generic.List[object]
$script:StopProgressLabel = $null
$script:Closing = $false
$script:LogDir     = Join-Path $script:AppRoot 'logs'
$script:LogConfigPath = Join-Path (Join-Path $script:AppRoot 'config') 'log.config.psd1'
# 抓包远端目录默认值（配置缺省时使用）
$script:DefaultRemoteDir = '/tmp'

function Get-LogOption {
    $opt = @{ maxSizeMB = 10; maxFiles = 2; appLog = 'logs/app.log'; consoleLog = 'logs/console.log' }
    if (Test-Path -LiteralPath $script:LogConfigPath) {
        try {
            $raw = Import-PowerShellDataFile -LiteralPath $script:LogConfigPath
            foreach ($k in @('maxSizeMB', 'maxFiles', 'appLog', 'consoleLog')) {
                if ($null -ne $raw[$k] -and [string]$raw[$k] -ne '') { $opt[$k] = $raw[$k] }
            }
        } catch {
        }
    }
    $opt['maxSizeMB'] = [double]$opt['maxSizeMB']
    if ($opt['maxSizeMB'] -le 0) { $opt['maxSizeMB'] = 10 }
    $opt['maxFiles'] = [int]$opt['maxFiles']
    if ($opt['maxFiles'] -lt 0) { $opt['maxFiles'] = 0 }
    foreach ($k in @('appLog', 'consoleLog')) {
        $p = [string]$opt[$k]
        if (-not [IO.Path]::IsPathRooted($p)) { $p = Join-Path $script:AppRoot $p }
        $opt[$k] = $p
    }
    return $opt
}

$script:LogOpt      = Get-LogOption
$script:LogFile     = [string]$script:LogOpt['appLog']
$script:ConsoleLog  = [string]$script:LogOpt['consoleLog']

function Invoke-LogRotate {
    param([string]$Path)
    try {
        if (-not (Test-Path -LiteralPath $Path)) { return }
        $maxBytes = [double]$script:LogOpt['maxSizeMB'] * 1MB
        $info = Get-Item -LiteralPath $Path
        if ($info.Length -lt $maxBytes) { return }
        $keepFiles = [int]$script:LogOpt['maxFiles']
        if ($keepFiles -le 0) {
            $content = @(Get-Content -LiteralPath $Path -Encoding UTF8)
            if ($content.Count -gt 1) {
                $start = [int]([Math]::Floor($content.Count / 2))
                $tail = $content[$start..($content.Count - 1)]
                [IO.File]::WriteAllLines($Path, $tail, (New-Object System.Text.UTF8Encoding($false)))
            }
            return
        }
        $oldest = $Path + '.' + $keepFiles
        if (Test-Path -LiteralPath $oldest) { Remove-Item -LiteralPath $oldest -Force -ErrorAction SilentlyContinue }
        for ($i = $keepFiles - 1; $i -ge 1; $i--) {
            $src = $Path + '.' + $i
            if (Test-Path -LiteralPath $src) {
                Move-Item -LiteralPath $src -Destination ($Path + '.' + ($i + 1)) -Force -ErrorAction SilentlyContinue
            }
        }
        Move-Item -LiteralPath $Path -Destination ($Path + '.1') -Force -ErrorAction SilentlyContinue
    } catch {
    }
}

function Write-Log {
    param([string]$Level, [string]$Message)
    try {
        if (-not (Test-Path -LiteralPath $script:LogDir)) {
            New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null
        }
        Invoke-LogRotate -Path $script:LogFile
        $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff') + ' [' + $Level + '] ' + $Message
        [IO.File]::AppendAllText($script:LogFile, $line + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    } catch {
    }
}

function Resolve-Template {
    param([string]$Text, [string]$Service, [string]$Server)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $now = Get-Date
    $result = $Text
    $result = $result.Replace('{date}', $now.ToString('yyyyMMdd'))
    $result = $result.Replace('{time}', $now.ToString('HHmmss'))
    $result = $result.Replace('{service}', [string]$Service)
    $result = $result.Replace('{server}', [string]$Server)
    return $result
}

function Resolve-GroupRoot {
    param($Group, [string]$Service, [string]$Server)
    $raw = ''
    if ($null -ne $Group) { $raw = [string]$Group['root'] }
    if ([string]::IsNullOrEmpty($raw)) { $raw = [string]$script:Config['localRoot'] }
    return (Resolve-Template $raw $Service $Server)
}

function New-Id {
    param([string]$Prefix, $Existing)
    $set = @{}
    foreach ($x in @($Existing)) {
        if (-not [string]::IsNullOrEmpty([string]$x)) { $set[[string]$x] = $true }
    }
    $n = 1
    while ($set.ContainsKey($Prefix + '-' + $n)) { $n++ }
    return $Prefix + '-' + $n
}

function Find-Server {
    param($Cfg, [string]$Id)
    if ($null -eq $Cfg -or $null -eq $Cfg['servers']) { return $null }
    $servers = $Cfg['servers']
    if ($null -eq $servers) { return $null }
    if (-not $servers.Contains($Id)) { return $null }
    return $servers[$Id]
}

function Find-Service {
    param($Cfg, [string]$Id)
    foreach ($svc in @($Cfg['services'])) {
        if ([string]$svc['id'] -eq $Id) { return $svc }
    }
    return $null
}

function Find-Group {
    param($Cfg, [string]$Id)
    foreach ($g in @($Cfg['groups'])) {
        if ([string]$g['id'] -eq $Id) { return $g }
    }
    return $null
}

function Get-BindingKey {
    param([string]$GroupId, [string]$ServiceId, [string]$ServerId)
    return $GroupId + '|' + $ServiceId + '|' + $ServerId
}

function Add-BindingEntry {
    param($Bindings, $Seen, [string]$ServiceId, [string]$ServerId, [string]$Output)
    if ([string]::IsNullOrEmpty($ServiceId) -or [string]::IsNullOrEmpty($ServerId)) { return }
    $key = $ServiceId + '|' + $ServerId
    if ($Seen.ContainsKey($key)) { return }
    $Seen[$key] = $true
    $item = @{ service = $ServiceId; server = $ServerId }
    if (-not [string]::IsNullOrEmpty($Output)) { $item['output'] = $Output }
    [void]$Bindings.Add($item)
}

function Resolve-OutputFile {
    param($Binding, [string]$ServiceName, [string]$ServerName)
    $tpl = [string]$Binding['output']
    if ([string]::IsNullOrEmpty($tpl)) { $tpl = '{service}_{server}_{time}.log' }
    $file = Resolve-Template $tpl $ServiceName $ServerName
    if ([string]::IsNullOrEmpty([System.IO.Path]::GetExtension($file))) { $file = $file + '.log' }
    return $file
}

function Normalize-Config {
    param($Cfg)

    if ($null -eq $Cfg['localRoot']) { $Cfg['localRoot'] = '' }

    # 抓包配置：远端 pcap 目录、网卡、过滤表达式
    $capCfg = $Cfg['capture']
    if ($null -eq $capCfg) {
        $Cfg['capture'] = @{ remoteDir = $script:DefaultRemoteDir; iface = 'any'; filter = '' }
    } else {
        if ([string]::IsNullOrEmpty([string]$capCfg['remoteDir'])) { $capCfg['remoteDir'] = $script:DefaultRemoteDir }
        if ([string]::IsNullOrEmpty([string]$capCfg['iface'])) { $capCfg['iface'] = 'any' }
        if ($null -eq $capCfg['filter']) { $capCfg['filter'] = '' }
    }

    if ($null -ne $Cfg['servers']) {
        foreach ($key in @($Cfg['servers'].Keys)) {
            $srv = $Cfg['servers'][$key]
            if ([string]::IsNullOrEmpty([string]$srv['name'])) { $srv['name'] = [string]$key }
            $auth = [string]$srv['auth']
            if ($auth -ne 'key' -and $auth -ne 'password') {
                if ([string]::IsNullOrEmpty([string]$srv['password'])) { $srv['auth'] = 'key' } else { $srv['auth'] = 'password' }
            }
            if ([string]$srv['auth'] -eq 'key') { $srv['password'] = '' }
        }
    }

    $ids = @{}
    foreach ($svc in @($Cfg['services'])) {
        $id = [string]$svc['id']
        if ([string]::IsNullOrEmpty($id) -or $ids.ContainsKey($id)) {
            $id = New-Id -Prefix 'svc' -Existing @($ids.Keys)
            $svc['id'] = $id
        }
        $ids[$id] = $true
    }

    # 分组
    $groups = New-Object System.Collections.ArrayList
    $groupIds = @{}
    foreach ($g in @($Cfg['groups'])) {
        if ($null -eq $g) { continue }
        $gid = [string]$g['id']
        if ([string]::IsNullOrEmpty($gid) -or $groupIds.ContainsKey($gid)) {
            $gid = New-Id -Prefix 'grp' -Existing @($groupIds.Keys)
            $g['id'] = $gid
        }
        $groupIds[$gid] = $true

        $bindings = New-Object System.Collections.ArrayList
        $seen = @{}
        foreach ($b in @($g['bindings'])) {
            if ($null -eq $b) { continue }
            Add-BindingEntry $bindings $seen ([string]$b['service']) ([string]$b['server']) ([string]$b['output'])
        }

        $name = [string]$g['name']
        if ([string]::IsNullOrEmpty($name)) { $name = '分组' + ($groups.Count + 1) }
        [void]$groups.Add(@{ id = $gid; name = $name; root = [string]$g['root']; bindings = $bindings })
    }

    # 没有任何分组时，自动建一个「默认」空分组
    if ($groups.Count -eq 0) {
        $gid = New-Id -Prefix 'grp' -Existing @()
        [void]$groups.Add(@{ id = $gid; name = '默认'; root = ''; bindings = (New-Object System.Collections.ArrayList) })
    }

    $Cfg['groups'] = @($groups)
}

function Build-SshArgumentLine {
    param($Svc, $Srv)
    $remotePath = [string]$Svc['path']

    $escapedPath = $remotePath.Replace("'", "'\''")
    $remoteCmd = "exec tail -F '$escapedPath'"

    $parts = Build-SshOptionArgs $Srv '-p' -KeepAlive
    $parts.Add((Get-SshTarget $Srv))
    $parts.Add('"' + $remoteCmd + '"')
    return ($parts -join ' ')
}

function Test-Config {
    param($Cfg)
    $problems = @()
    $capCfg = $Cfg['capture']
    if ($null -ne $capCfg) {
        $capDir = [string]$capCfg['remoteDir']
        if ([string]::IsNullOrEmpty($capDir)) {
            $problems += '抓包远程目录不能为空'
        } elseif ($capDir -notmatch '^/') {
            $problems += '抓包远程目录必须是 Linux 绝对路径：' + $capDir
        }
        if ([string]::IsNullOrEmpty([string]$capCfg['iface'])) { $problems += '抓包网卡不能为空' }
    }
    if ([string]::IsNullOrEmpty([string]$Cfg['localRoot'])) { $problems += '缺少 localRoot' }
    if ($problems.Count -gt 0) { return @($problems) }

    $seenIds = @{}
    if ($null -ne $Cfg['servers']) {
        foreach ($sid in @($Cfg['servers'].Keys)) {
            $srv = $Cfg['servers'][$sid]
            if ([string]$srv['auth'] -eq 'password' -and [string]::IsNullOrEmpty([string]$srv['password'])) {
                $sn = [string]$srv['name']
                if ([string]::IsNullOrEmpty($sn)) { $sn = [string]$sid }
                $problems += "服务器 $sn 选择密码登录但密码为空"
            }
        }
    }
    foreach ($svc in @($Cfg['services'])) {
        $id = [string]$svc['id']
        $label = [string]$svc['name']
        if ([string]::IsNullOrEmpty($label)) { $label = $id }
        if ([string]::IsNullOrEmpty($id)) {
            $problems += "服务 $label 缺少 id"
        } elseif ($seenIds.ContainsKey($id)) {
            $problems += "服务 id 重复：$id"
        } else {
            $seenIds[$id] = $true
        }
        if ([string]::IsNullOrEmpty([string]$svc['path'])) { $problems += "服务 $label 缺少远程绝对路径" }
    }

    $gidSeen = @{}
    $gnameSeen = @{}
    $fileSeen = @{}
    foreach ($g in @($Cfg['groups'])) {
        $gid = [string]$g['id']
        $gname = [string]$g['name']
        if ([string]::IsNullOrEmpty($gname)) { $problems += '存在未命名分组' }
        if ([string]::IsNullOrEmpty($gid)) {
            $problems += "分组 $gname 缺少 id"
        } elseif ($gidSeen.ContainsKey($gid)) {
            $problems += "分组 id 重复：$gid"
        } else {
            $gidSeen[$gid] = $true
        }
        if (-not [string]::IsNullOrEmpty($gname)) {
            if ($gnameSeen.ContainsKey($gname)) { $problems += "分组名重复：$gname" } else { $gnameSeen[$gname] = $true }
        }

        $pairSeen = @{}
        foreach ($b in @($g['bindings'])) {
            $svc = Find-Service $Cfg ([string]$b['service'])
            if ($null -eq $svc) { $problems += "分组 $gname 引用了未定义的服务：$($b['service'])"; continue }
            $srv = Find-Server $Cfg ([string]$b['server'])
            if ($null -eq $srv) { $problems += "分组 $gname 引用了未定义的服务器：$($b['server'])"; continue }
            if ([string]::IsNullOrEmpty([string]$srv['host'])) { $problems += "服务器 $($b['server']) 缺少 host" }

            $label = [string]$svc['name']
            if ([string]::IsNullOrEmpty($label)) { $label = [string]$svc['id'] }
            $srvName = [string]$srv['name']
            if ([string]::IsNullOrEmpty($srvName)) { $srvName = [string]$b['server'] }

            $pairKey = [string]$b['service'] + '|' + [string]$b['server']
            if ($pairSeen.ContainsKey($pairKey)) {
                $problems += "分组 $gname 内组合重复：$label @ $srvName"
            } else {
                $pairSeen[$pairKey] = $true
            }

            $outFile = Resolve-OutputFile -Binding $b -ServiceName $label -ServerName $srvName
            if ($outFile -match '[<>:"|?*]') { $problems += "服务 $label 的输出文件名含非法字符：$outFile" }
            if ([System.IO.Path]::IsPathRooted($outFile)) { $problems += "服务 $label 的输出文件名只能写相对路径：$outFile" }

            $tpl = [string]$b['output']
            if ([string]::IsNullOrEmpty($tpl)) { $tpl = '{service}_{server}_{time}.log' }
            if ($tpl -notlike '*{time}*') {
                $rootText = [string]$g['root']
                if ([string]::IsNullOrEmpty($rootText)) { $rootText = [string]$Cfg['localRoot'] }
                $fileKey = (($rootText -replace '/', '\') + '\' + $outFile).ToLower()
                if ($fileSeen.ContainsKey($fileKey)) {
                    $problems += "输出文件重复：$outFile（分组 $gname / $label @ $srvName）"
                } else {
                    $fileSeen[$fileKey] = $true
                }
            }
        }
    }
    return @($problems)
}

function Update-ServiceTree {
    $script:ItemBase = @{}
    $treeView.BeginUpdate()
    try {
        $treeView.Nodes.Clear()
        foreach ($g in @($script:Config['groups'])) {
            $groupNode = New-Object System.Windows.Forms.TreeNode([string]$g['name'] + '（' + @($g['bindings']).Count + '）')
            $groupNode.Tag = 'group:' + [string]$g['id']

            foreach ($b in @($g['bindings'])) {
                $svc = Find-Service $script:Config ([string]$b['service'])
                $srv = Find-Server $script:Config ([string]$b['server'])
                if ($null -eq $svc -or $null -eq $srv) { continue }

                $svcName = [string]$svc['name']
                if ([string]::IsNullOrEmpty($svcName)) { $svcName = [string]$svc['id'] }
                $srvName = [string]$srv['name']
                if ([string]::IsNullOrEmpty($srvName)) { $srvName = [string]$b['server'] }

                $root = Resolve-GroupRoot $g $svcName $srvName
                $outFile = Resolve-OutputFile -Binding $b -ServiceName $svcName -ServerName $srvName
                $key = Get-BindingKey ([string]$g['id']) ([string]$b['service']) ([string]$b['server'])
                $base = $svcName + ' @ ' + $srvName + '  →  ' + (Join-Path $root $outFile)
                $script:ItemBase[$key] = $base

                $node = New-Object System.Windows.Forms.TreeNode($base + '  [未启动]')
                $node.Tag = $key
                $node.Name = $key
                $node.ForeColor = [System.Drawing.Color]::DimGray
                [void]$groupNode.Nodes.Add($node)
            }

            [void]$treeView.Nodes.Add($groupNode)
            $groupNode.Expand()
        }
    } finally {
        $treeView.EndUpdate()
    }
}

function New-DefaultConfig {
    $root = Join-Path (Join-Path $script:AppRoot 'logs') 'captured'
    return @{
        localRoot = $root
        capture   = @{ remoteDir = $script:DefaultRemoteDir; iface = 'any'; filter = '' }
        servers   = @{}
        services  = @()
        groups    = @(
            @{ id = 'grp-1'; name = '默认'; root = ''; bindings = @() }
        )
    }
}

function Import-LogConfig {
    Write-Log 'INFO' ('加载配置：' + $script:ConfigPath)
    if (-not (Test-Path -LiteralPath $script:ConfigPath)) {
        Write-Log 'INFO' ('配置文件不存在，生成默认配置：' + $script:ConfigPath)
        if (-not (Save-Config (New-DefaultConfig))) { return $false }
        [void][System.Windows.Forms.MessageBox]::Show("未找到配置文件，已生成默认配置：`r`n$($script:ConfigPath)`r`n`r`n请点击「编辑配置」添加服务器、服务与分组。", '已生成默认配置', 'OK', 'Information')
    }

    $cfg = $null
    try {
        $cfg = Import-PowerShellDataFile -LiteralPath $script:ConfigPath
    } catch {
        Write-Log 'ERROR' ('配置读取失败：' + $_.Exception.ToString())
        [void][System.Windows.Forms.MessageBox]::Show("配置文件读取失败：`r`n$($_.Exception.Message)", '配置错误', 'OK', 'Warning')
        return $false
    }

    Normalize-Config $cfg

    $problems = @(Test-Config $cfg)
    if ($problems.Count -gt 0) {
        Write-Log 'ERROR' ('配置校验未通过：' + ($problems -join ' | '))
        [void][System.Windows.Forms.MessageBox]::Show(($problems -join "`r`n"), '配置检查未通过', 'OK', 'Warning')
        return $false
    }

    $script:Config = $cfg
    Update-ServiceTree
    Update-CaptureTree
    Restore-UiState
    Write-Log 'INFO' ('配置加载成功：' + @($cfg['servers'].Keys).Count + ' 台服务器 / ' + @($cfg['services']).Count + ' 个服务 / ' + @($cfg['groups']).Count + ' 个分组')
    return $true
}

function Get-UiStatePath {
    $dir = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'GetLog'
    return (Join-Path $dir 'ui-state.json')
}

function Save-UiState {
    try {
        $bindings = New-Object System.Collections.Generic.List[string]
        if ($null -ne $script:treeView) {
            foreach ($g in $script:treeView.Nodes) {
                foreach ($n in $g.Nodes) {
                    if ($n.Checked) { $bindings.Add([string]$n.Tag) }
                }
            }
        }
        $caps = New-Object System.Collections.Generic.List[string]
        if ($null -ne $script:capTree) {
            foreach ($n in $script:capTree.Nodes) {
                $tag = [string]$n.Tag
                if ($n.Checked -and $tag.StartsWith('cap:')) { $caps.Add($tag.Substring(4)) }
            }
        }
        $state = [ordered]@{
            CheckedBindings   = @($bindings)
            CheckedCapServers = @($caps)
            SyncCapture       = [bool]($null -ne $script:chkSyncCapture -and $script:chkSyncCapture.Checked)
        }
        $path = Get-UiStatePath
        $dir = Split-Path -Parent $path
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $state | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $path -Encoding UTF8
    } catch {
        Write-Log 'WARN' ('保存界面状态失败：' + $_.Exception.Message)
    }
}

function Restore-UiState {
    $path = Get-UiStatePath
    if (-not (Test-Path -LiteralPath $path)) { return }
    try {
        $s = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
        $want = @{}
        foreach ($k in @($s.CheckedBindings)) {
            if (-not [string]::IsNullOrEmpty([string]$k)) { $want[[string]$k] = $true }
        }
        $script:SuppressCheck = $true
        try {
            if ($null -ne $script:treeView) {
                foreach ($g in $script:treeView.Nodes) {
                    $allChecked = $true
                    foreach ($n in $g.Nodes) {
                        $n.Checked = $want.ContainsKey([string]$n.Tag)
                        if (-not $n.Checked) { $allChecked = $false }
                    }
                    if ($g.Nodes.Count -gt 0) { $g.Checked = $allChecked }
                }
            }
            $wantCap = @{}
            foreach ($k in @($s.CheckedCapServers)) {
                if (-not [string]::IsNullOrEmpty([string]$k)) { $wantCap[[string]$k] = $true }
            }
            if ($null -ne $script:capTree) {
                foreach ($n in $script:capTree.Nodes) {
                    $tag = [string]$n.Tag
                    if (-not $tag.StartsWith('cap:')) { continue }
                    $n.Checked = $wantCap.ContainsKey($tag.Substring(4))
                }
            }
            if ($null -ne $script:chkSyncCapture) { $script:chkSyncCapture.Checked = [bool]$s.SyncCapture }
        } finally {
            $script:SuppressCheck = $false
        }
    } catch {
        Write-Log 'WARN' ('恢复界面状态失败：' + $_.Exception.Message)
    }
}

function Get-CaptureTargets {
    param($Cfg, [string[]]$Keys)

    $targets = New-Object System.Collections.Generic.List[object]
    foreach ($key in @($Keys)) {
        if ([string]::IsNullOrEmpty($key)) { continue }
        $parts = $key.Split('|')
        if ($parts.Count -ne 3) { continue }

        $group = Find-Group $Cfg $parts[0]
        $svc = Find-Service $Cfg $parts[1]
        $srv = Find-Server $Cfg $parts[2]
        if ($null -eq $group -or $null -eq $svc -or $null -eq $srv) { continue }

        $binding = $null
        foreach ($b in @($group['bindings'])) {
            if ([string]$b['service'] -eq $parts[1] -and [string]$b['server'] -eq $parts[2]) { $binding = $b; break }
        }
        if ($null -eq $binding) { continue }

        $svcName = [string]$svc['name']
        if ([string]::IsNullOrEmpty($svcName)) { $svcName = [string]$svc['id'] }
        $srvName = [string]$srv['name']
        if ([string]::IsNullOrEmpty($srvName)) { $srvName = $parts[2] }

        $root = Resolve-GroupRoot $group $svcName $srvName
        $root = $root -replace '/', '\'
        $outFile = Resolve-OutputFile -Binding $binding -ServiceName $svcName -ServerName $srvName
        $logFile = Join-Path $root ($outFile -replace '/', '\')

        $targets.Add([pscustomobject]@{
            Key         = $key
            GroupId     = $parts[0]
            ServiceId   = $parts[1]
            ServerId    = $parts[2]
            Group       = $group
            Svc         = $svc
            Srv         = $srv
            Binding     = $binding
            ServiceName = $svcName
            ServerName  = $srvName
            Label       = $svcName + ' @ ' + $srvName
            Root        = $root
            OutFile     = $outFile
            LogFile     = $logFile
            LogDir      = (Split-Path -Parent $logFile)
        })
    }
    return $targets
}

function Start-CaptureProcess {
    param([string]$SshPath, [string]$ArgumentLine, [string]$LogFile)

    return Start-Process -FilePath $SshPath -ArgumentList $ArgumentLine `
        -RedirectStandardOutput $LogFile -RedirectStandardError 'NUL' `
        -NoNewWindow -PassThru -ErrorAction Stop
}

function Invoke-CaptureStart {
    param($Cfg, [string[]]$Keys, [string]$SshPath, [hashtable]$Running)

    $result = [pscustomobject]@{
        Started     = 0
        Problems    = (New-Object System.Collections.Generic.List[string])
        SyncServers = (New-Object System.Collections.Generic.List[string])
    }

    foreach ($target in @(Get-CaptureTargets -Cfg $Cfg -Keys $Keys)) {
        try {
            if (-not (Test-Path -LiteralPath $target.Root)) { New-Item -ItemType Directory -Path $target.Root -Force | Out-Null }
            if (-not [string]::IsNullOrEmpty($target.LogDir) -and -not (Test-Path -LiteralPath $target.LogDir)) {
                New-Item -ItemType Directory -Path $target.LogDir -Force | Out-Null
            }
            $argLine = Build-SshArgumentLine -Svc $target.Svc -Srv $target.Srv

            [void](Set-SshAuthEnv $target.Srv)

            $proc = Start-CaptureProcess -SshPath $SshPath -ArgumentLine $argLine -LogFile $target.LogFile

            $Running[$target.Key] = [pscustomobject]@{ Proc = $proc }
            if (-not $result.SyncServers.Contains([string]$target.ServerId)) { $result.SyncServers.Add([string]$target.ServerId) }
            $result.Started++
            Write-Log 'INFO' ('开始抓取 ' + $target.Label + ' PID=' + $proc.Id + ' 输出=' + $target.LogFile)
            Write-Log 'DEBUG' ('ssh ' + $argLine)
        } catch {
            Write-Log 'ERROR' ('启动失败 ' + $target.Label + '：' + $_.Exception.ToString())
            $result.Problems.Add("$($target.Label)：$($_.Exception.Message)")
        }
    }

    return $result
}

function Invoke-CaptureStop {
    param([hashtable]$Running)

    $stopped = 0
    foreach ($key in @($Running.Keys)) {
        $proc = $Running[$key].Proc
        if ($null -ne $proc -and -not $proc.HasExited) {
            Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
            $stopped++
            Write-Log 'INFO' ('停止抓取 ' + $key + ' PID=' + $proc.Id)
        }
        $Running.Remove($key)
    }
    return $stopped
}

function Resolve-SshPath {
    $sshExe = Get-Command ssh.exe -ErrorAction SilentlyContinue
    if ($null -eq $sshExe) {
        [void][System.Windows.Forms.MessageBox]::Show('未找到 ssh.exe，请先安装 OpenSSH 客户端。', '缺少依赖', 'OK', 'Warning')
        return ''
    }
    return [string]$sshExe.Source
}

function Start-Capture {
    # -SshPath 仅供测试/自定义 ssh 客户端用途；留空时自动查找 ssh.exe
    param([string]$SshPath = '')

    if ($null -eq $script:Config) { return }

    if ([string]::IsNullOrEmpty($SshPath)) {
        $SshPath = Resolve-SshPath
        if ([string]::IsNullOrEmpty($SshPath)) { return }
    }

    $keys = New-Object System.Collections.Generic.List[string]
    foreach ($groupNode in $treeView.Nodes) {
        foreach ($item in $groupNode.Nodes) {
            if (-not $item.Checked) { continue }
            $key = [string]$item.Tag
            if ([string]::IsNullOrEmpty($key)) { continue }
            if ($script:Running.ContainsKey($key)) { continue }
            $keys.Add($key)
        }
    }

    $result = Invoke-CaptureStart -Cfg $script:Config -Keys $keys -SshPath $SshPath -Running $script:Running

    if ($result.Started -eq 0 -and $result.Problems.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show('请先勾选需要抓取的组合。', '提示', 'OK', 'Information')
    }
    if ($result.Problems.Count -gt 0) {
        [void][System.Windows.Forms.MessageBox]::Show(($result.Problems -join "`r`n"), '启动失败', 'OK', 'Warning')
    }
    if ($chkSyncCapture.Checked -and $result.SyncServers.Count -gt 0) {
        [void](Start-CaptureJob -ServerIds $result.SyncServers -Origin 'log')
    }
    Refresh-Status
    Refresh-CapStatus
}

function Stop-Capture {
    $stopped = Invoke-CaptureStop -Running $script:Running
    [void](Stop-CaptureEntries 'log')
    if ($stopped -gt 0) { Write-Log 'INFO' ('已停止 ' + $stopped + ' 个抓取进程') }
    Refresh-Status
    Refresh-CapStatus
}

function Refresh-Status {
    $running = 0
    $total = 0
    $pending = New-Object System.Collections.ArrayList
    foreach ($groupNode in $treeView.Nodes) {
        foreach ($item in $groupNode.Nodes) {
            $total++
            $key = [string]$item.Tag
            $base = [string]$script:ItemBase[$key]
            $state = '未启动'
            $color = [System.Drawing.Color]::DimGray
            if ($script:Running.ContainsKey($key)) {
                $entry = $script:Running[$key]
                if ($entry.Proc.HasExited) {
                    $state = '已断开 (code ' + $entry.Proc.ExitCode + ')'
                    $color = [System.Drawing.Color]::Firebrick
                    Write-Log 'WARN' ('抓取进程退出 ' + $key + ' code=' + $entry.Proc.ExitCode)
                    $script:Running.Remove($key)
                } else {
                    $state = '抓取中'
                    $color = [System.Drawing.Color]::ForestGreen
                    $running++
                }
            }
            $text = $base + '  [' + $state + ']'
            if ($item.Text -cne $text -or $item.ForeColor -ne $color) {
                [void]$pending.Add(@($item, $text, $color))
            }
        }
    }
    # 仅在节点确有变化时重绘，避免定时器每秒整树刷新造成闪烁
    if ($pending.Count -gt 0) {
        $treeView.BeginUpdate()
        try {
            foreach ($u in $pending) {
                $u[0].Text = $u[1]
                $u[0].ForeColor = $u[2]
            }
        } finally {
            $treeView.EndUpdate()
        }
    }
    $toggleText = if ($running -gt 0) { '停止' } else { '开始' }
    if ($btnToggle.Text -ne $toggleText) { $btnToggle.Text = $toggleText }
    $capRunning = $script:RunningCap.Count
    $capTotal = $script:CapBase.Count
    $msg = if ($total -eq 0 -and $capTotal -eq 0) {
        '暂无抓取组合与服务器，点击「编辑配置」添加'
    } else {
        '配置：' + $script:ConfigPath + '    日志：' + $running + ' / ' + $total + '    抓包：' + $capRunning + ' / ' + $capTotal
    }
    if ($lblMsg.Text -cne $msg) { $lblMsg.Text = $msg }
}

# ---------------- 抓包 ----------------

function Get-CaptureSettings {
    $cap = $null
    if ($null -ne $script:Config) { $cap = $script:Config['capture'] }
    $remoteDir = $script:DefaultRemoteDir
    $iface = 'any'
    $filter = ''
    if ($null -ne $cap) {
        if (-not [string]::IsNullOrEmpty([string]$cap['remoteDir'])) { $remoteDir = [string]$cap['remoteDir'] }
        if (-not [string]::IsNullOrEmpty([string]$cap['iface'])) { $iface = [string]$cap['iface'] }
        $filter = [string]$cap['filter']
    }
    return @{ remoteDir = $remoteDir.TrimEnd('/'); iface = $iface; filter = $filter }
}

function Get-CaptureLabel {
    param($Srv)
    $h = [string]$Srv['host']
    if ($h -match '^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$') { return $Matches[4] }
    $safe = $h -replace '[^0-9A-Za-z\-]', '_'
    if ([string]::IsNullOrEmpty($safe)) { $safe = 'host' }
    return $safe
}

function Get-LocalPcapDir {
    $rootText = ''
    if ($null -ne $script:Config) { $rootText = [string]$script:Config['localRoot'] }
    $rootText = Resolve-Template $rootText '' ''
    if ([string]::IsNullOrEmpty($rootText)) { $rootText = Join-Path $script:AppRoot 'logs\captured' }
    return (Join-Path ($rootText -replace '/', '\') 'pcap')
}

function Get-LocalPcapPath {
    param($Srv)
    return (Join-Path (Get-LocalPcapDir) ((Get-CaptureLabel $Srv) + '.pcap'))
}

function Get-RemotePcapPath {
    param($Srv)
    $cap = Get-CaptureSettings
    return ($cap['remoteDir'] + '/' + (Get-CaptureLabel $Srv) + '.pcap')
}

function Get-RemotePidPath {
    param($Srv)
    $cap = Get-CaptureSettings
    return ($cap['remoteDir'] + '/' + (Get-CaptureLabel $Srv) + '.pid')
}

function New-RemoteScriptFile {
    param([string]$Text)
    $path = [IO.Path]::Combine([IO.Path]::GetTempPath(), ('getlog_' + [guid]::NewGuid().ToString('N') + '.sh'))
    $unixText = $Text.Replace("`r`n", "`n")
    [IO.File]::WriteAllText($path, $unixText, (New-Object System.Text.UTF8Encoding($false)))
    return $path
}

function Set-SshAuthEnv {
    param($Srv)
    $usePassword = ([string]$Srv['auth'] -eq 'password') -and (-not [string]::IsNullOrEmpty([string]$Srv['password']))
    if ($usePassword) {
        $askpass = Join-Path $PSScriptRoot 'askpass.cmd'
        if (Test-Path -LiteralPath $askpass) {
            $env:SSH_ASKPASS = $askpass
            $env:SSH_ASKPASS_REQUIRE = 'force'
        }
        $env:LOGPASS = [string]$Srv['password']
        return $true
    }
    Remove-Item Env:LOGPASS -ErrorAction SilentlyContinue
    return $false
}

function Get-SshTarget {
    param($Srv)
    $target = [string]$Srv['host']
    if (-not [string]::IsNullOrEmpty([string]$Srv['user'])) { $target = [string]$Srv['user'] + '@' + $target }
    return $target
}

function Build-SshOptionArgs {
    param($Srv, [string]$PortFlag = '-p', [switch]$KeepAlive)
    $parts = New-Object System.Collections.Generic.List[string]
    $usePassword = ([string]$Srv['auth'] -eq 'password') -and (-not [string]::IsNullOrEmpty([string]$Srv['password']))
    if ($usePassword) {
        $parts.Add('-o'); $parts.Add('StrictHostKeyChecking=accept-new')
        $parts.Add('-o'); $parts.Add('NumberOfPasswordPrompts=1')
    } else {
        $parts.Add('-o'); $parts.Add('BatchMode=yes')
    }
    $parts.Add('-o'); $parts.Add('ConnectTimeout=10')
    if ($KeepAlive) {
        $parts.Add('-o'); $parts.Add('ServerAliveInterval=15')
        $parts.Add('-o'); $parts.Add('ServerAliveCountMax=3')
    }
    if ($null -ne $Srv['port'] -and [string]$Srv['port'] -ne '') {
        $parts.Add($PortFlag); $parts.Add([string]$Srv['port'])
    }
    if (-not [string]::IsNullOrEmpty([string]$Srv['identity'])) {
        $parts.Add('-i'); $parts.Add('"' + [string]$Srv['identity'] + '"')
    }
    return ,$parts
}

function Get-TempErrFile {
    return (Join-Path ([IO.Path]::GetTempPath()) ('getlog_' + [guid]::NewGuid().ToString('N') + '.err'))
}

function Get-ErrSummary {
    param([string]$Path)
    try {
        if ([string]::IsNullOrEmpty($Path) -or -not (Test-Path -LiteralPath $Path)) { return '' }
        $text = Get-Content -LiteralPath $Path -Raw -ErrorAction SilentlyContinue
        if ([string]::IsNullOrEmpty($text)) { return '' }
        $text = $text.Trim()
        if ($text.Length -gt 300) { $text = $text.Substring(0, 300) }
        return $text.Replace("`r", ' ').Replace("`n", ' ')
    } catch {
        return ''
    }
}

function Format-ByteSize {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N1} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N0} KB' -f ($Bytes / 1KB)) }
    return ('{0:N0} B' -f $Bytes)
}

function Test-ProcessExited {
    param($Proc)
    if ($null -eq $Proc) { return $true }
    try { return [bool]$Proc.HasExited } catch { return $true }
}

function Stop-ProcessQuiet {
    param($Proc)
    if ($null -eq $Proc) { return }
    try {
        if (-not $Proc.HasExited) { Stop-Process -Id $Proc.Id -Force -ErrorAction SilentlyContinue }
    } catch {
    }
}

function New-TransferDialog {
    param([string[]]$Names)

    $rowH = 40
    $panelH = [int]([Math]::Min(($Names.Count * $rowH), 280))
    if ($panelH -lt $rowH) { $panelH = $rowH }

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = '获取抓包文件'
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.ControlBox = $false
    $dlg.TopMost = $true
    $dlg.StartPosition = 'CenterScreen'
    $dlg.ShowInTaskbar = $false
    $dlg.ClientSize = New-Object System.Drawing.Size(500, (60 + $panelH + 46))

    $title = New-Object System.Windows.Forms.Label
    $title.Location = New-Object System.Drawing.Point(16, 12)
    $title.Size = New-Object System.Drawing.Size(468, 20)
    $title.Text = '正在结束服务器上的抓包…'

    $panel = New-Object System.Windows.Forms.Panel
    $panel.Location = New-Object System.Drawing.Point(12, 38)
    $panel.Size = New-Object System.Drawing.Size(476, $panelH)
    $panel.AutoScroll = $true

    $rows = @()
    $y = 0
    foreach ($name in $Names) {
        $lbl = New-Object System.Windows.Forms.Label
        $lbl.Location = New-Object System.Drawing.Point(4, $y)
        $lbl.Size = New-Object System.Drawing.Size(450, 16)
        $lbl.Text = [string]$name + '  等待中'

        $bar = New-Object System.Windows.Forms.ProgressBar
        $bar.Location = New-Object System.Drawing.Point(4, ($y + 18))
        $bar.Size = New-Object System.Drawing.Size(450, 14)
        $bar.Minimum = 0
        $bar.Maximum = 100
        $bar.Value = 0
        $bar.Style = 'Marquee'
        $bar.MarqueeAnimationSpeed = 30

        $panel.Controls.Add($lbl)
        $panel.Controls.Add($bar)
        $rows += [pscustomobject]@{ Label = $lbl; Bar = $bar }
        $y += $rowH
    }

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = '取消'
    $btnCancel.Size = New-Object System.Drawing.Size(80, 28)
    $btnCancel.Location = New-Object System.Drawing.Point(408, (44 + $panelH + 6))

    $dlg.Controls.Add($title)
    $dlg.Controls.Add($panel)
    $dlg.Controls.Add($btnCancel)

    return [pscustomobject]@{ Form = $dlg; Title = $title; Rows = $rows; Cancel = $btnCancel }
}

function New-PcapStartScript {
    param([string]$RemoteDir, [string]$Iface, [string]$Filter, [string]$RemotePath, [string]$RemotePidPath)

    $escapedDir = $RemoteDir.Replace("'", "'\''")
    $escapedPath = $RemotePath.Replace("'", "'\''")
    $escapedPid = $RemotePidPath.Replace("'", "'\''")
    $tcpCmd = "tcpdump -i '" + $Iface + "' -s 0 -U -w '" + $escapedPath + "'"
    if (-not [string]::IsNullOrEmpty($Filter)) {
        $tcpCmd = $tcpCmd + " '" + $Filter.Replace("'", "'\''") + "'"
    }
    $scriptTemplate = @'
mkdir -p '__DIR__' 2>/dev/null
__TCP__ &
TP=$!
echo $TP > '__PID__'
trap "kill -INT $TP; wait $TP; rm -f '__PID__'; exit 0" HUP INT TERM
wait $TP
rm -f '__PID__'
'@
    return $scriptTemplate.Replace('__TCP__', $tcpCmd).Replace('__DIR__', $escapedDir).Replace('__PID__', $escapedPid)
}

function New-PcapStopScript {
    param([string]$RemotePath, [string]$RemotePidPath)

    $pattern = '^tcpdump .*' + [regex]::Escape($RemotePath)
    $escapedPath = $RemotePath.Replace("'", "'\''")
    $escapedPid = $RemotePidPath.Replace("'", "'\''")
    $stopTemplate = @'
PIDF='__PIDF__'
if [ -f "$PIDF" ]; then
  TP=$(cat "$PIDF")
  kill -INT $TP 2>/dev/null
  for n in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 $TP 2>/dev/null || break
    sleep 0.3
  done
  kill -TERM $TP 2>/dev/null
  sleep 0.5
  kill -9 $TP 2>/dev/null
  rm -f "$PIDF"
fi
if pgrep -f '__PATTERN__' >/dev/null 2>&1; then
  pkill -INT -f '__PATTERN__' 2>/dev/null
  sleep 0.5
  pkill -9 -f '__PATTERN__' 2>/dev/null
fi
stat -c %s '__PATH__'
'@
    return $stopTemplate.Replace('__PIDF__', $escapedPid).Replace('__PATTERN__', $pattern).Replace('__PATH__', $escapedPath)
}

function Build-PcapDownloadArgs {
    param($Srv, [string]$RemotePath, [string]$LocalPath)

    $parts = Build-SshOptionArgs $Srv '-P'
    $parts.Add((Get-SshTarget $Srv) + ':' + $RemotePath)
    $parts.Add('"' + $LocalPath + '"')
    return ($parts -join ' ')
}

function Start-CaptureJob {
    # -SshPath 仅供测试/自定义 ssh 客户端用途；留空时自动查找 ssh.exe
    param($ServerIds, [string]$Origin = 'cap', [string]$SshPath = '')
    if ($null -eq $script:Config) { return 0 }

    if ([string]::IsNullOrEmpty($SshPath)) {
        $SshPath = Resolve-SshPath
        if ([string]::IsNullOrEmpty($SshPath)) { return 0 }
    }

    $cap = Get-CaptureSettings
    $started = 0
    $problems = New-Object System.Collections.Generic.List[string]

    foreach ($sid in @($ServerIds)) {
        $sid = [string]$sid
        if ([string]::IsNullOrEmpty($sid)) { continue }
        if ($script:RunningCap.ContainsKey($sid)) { continue }
        $srv = Find-Server $script:Config $sid
        if ($null -eq $srv) { continue }
        if ([string]::IsNullOrEmpty([string]$srv['host'])) { continue }

        $srvName = [string]$srv['name']
        if ([string]::IsNullOrEmpty($srvName)) { $srvName = $sid }

        $remotePath = Get-RemotePcapPath $srv
        $remotePidPath = Get-RemotePidPath $srv
        $localPath = Get-LocalPcapPath $srv
        $scriptText = New-PcapStartScript -RemoteDir ([string]$cap['remoteDir']) -Iface ([string]$cap['iface']) -Filter ([string]$cap['filter']) -RemotePath $remotePath -RemotePidPath $remotePidPath

        $scriptFile = ''
        try {
            [void](Set-SshAuthEnv $srv)
            $parts = Build-SshOptionArgs $srv '-p'
            $parts.Add((Get-SshTarget $srv))
            $parts.Add('sh -s')
            $scriptFile = New-RemoteScriptFile $scriptText
            $errFile = Get-TempErrFile
            $proc = Start-Process -FilePath $SshPath -ArgumentList ($parts -join ' ') `
                -RedirectStandardInput $scriptFile -RedirectStandardOutput 'NUL' -RedirectStandardError $errFile -NoNewWindow -PassThru -ErrorAction Stop
            $script:RunningCap[$sid] = [pscustomobject]@{
                Proc = $proc
                Origin = $Origin
                Name = $srvName
                RemotePath = $remotePath
                RemotePidPath = $remotePidPath
                LocalPath = $localPath
                ErrFile = $errFile
                StartScript = $scriptFile
            }
            $started++
            Write-Log 'INFO' ('开始抓包 ' + $srvName + ' PID=' + $proc.Id + ' 远端=' + $remotePath)
        } catch {
            if (-not [string]::IsNullOrEmpty($scriptFile)) { Remove-Item -LiteralPath $scriptFile -Force -ErrorAction SilentlyContinue }
            Write-Log 'ERROR' ('抓包启动失败 ' + $srvName + '：' + $_.Exception.ToString())
            $problems.Add($srvName + '：' + $_.Exception.Message)
        }
    }

    if ($problems.Count -gt 0) {
        [void][System.Windows.Forms.MessageBox]::Show(($problems -join "`r`n"), '抓包启动失败', 'OK', 'Warning')
    }
    return $started
}

function Start-PcapDownload {
    param($Target, $ScpExe)

    $leaf = ''
    if (-not [string]::IsNullOrEmpty([string]$Target.Entry.LocalPath)) { $leaf = Split-Path -Leaf ([string]$Target.Entry.LocalPath) }
    $localPath = [string]$Target.Entry.LocalPath
    $localDir = Split-Path -Parent $localPath
    try {
        if (-not [string]::IsNullOrEmpty($localDir) -and -not (Test-Path -LiteralPath $localDir)) {
            New-Item -ItemType Directory -Path $localDir -Force | Out-Null
        }
        [void](Set-SshAuthEnv $Target.Srv)
        $argLine = Build-PcapDownloadArgs -Srv $Target.Srv -RemotePath ([string]$Target.Entry.RemotePath) -LocalPath $localPath
        $errFile = Get-TempErrFile
        $proc = Start-Process -FilePath $ScpExe.Source -ArgumentList $argLine `
            -RedirectStandardOutput 'NUL' -RedirectStandardError $errFile -NoNewWindow -PassThru -ErrorAction Stop
        $Target.ScpProc = $proc
        $Target.ScpErr = $errFile
        $Target.Stage = 'download'
        if ($Target.Size -gt 0) {
            $Target.Row.Bar.Style = 'Continuous'
            $Target.Row.Bar.Value = 0
            $Target.Row.Label.Text = $leaf + '  0 B / ' + (Format-ByteSize ([double]$Target.Size)) + '  0%'
        } else {
            $Target.Row.Bar.Style = 'Marquee'
            $Target.Row.Bar.MarqueeAnimationSpeed = 30
            $Target.Row.Label.Text = $leaf + '  下载中…'
        }
        return $true
    } catch {
        Write-Log 'ERROR' ('启动下载失败 ' + $Target.Entry.Name + '：' + $_.Exception.ToString())
        $Target.Stage = 'failed'
        $Target.FailReason = $Target.Entry.Name + '：' + $_.Exception.Message
        $Target.Row.Label.Text = $leaf + '  启动失败'
        return $false
    }
}

function Invoke-PcapStopDownload {
    param(
        [object[]]$Targets,
        [string]$SshPath,
        [string]$ScpPath,
        [hashtable]$RunningCap,
        [System.Collections.Generic.List[object]]$ScpProcs,
        [scriptblock]$IsCancelled = { $false },
        [scriptblock]$OnTick = $null
    )

    $scpExe = [pscustomobject]@{ Source = $ScpPath }
    $cancelled = $false
    $stopped = 0
    $failed = New-Object System.Collections.Generic.List[string]
    $tempFiles = New-Object System.Collections.Generic.List[string]

    $total = $Targets.Count
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $leafMap = @{}

    try {
        # 每台各自独立推进：结束抓包 -> 取大小 -> 下载，互不等待
        foreach ($t in $Targets) {
            $leaf = ''
            if (-not [string]::IsNullOrEmpty([string]$t.Entry.LocalPath)) { $leaf = Split-Path -Leaf ([string]$t.Entry.LocalPath) }
            $leafMap[[string]$t.Id] = $leaf

            Stop-ProcessQuiet $t.Entry.Proc
            if (-not [string]::IsNullOrEmpty([string]$t.Entry.ErrFile)) { Remove-Item -LiteralPath $t.Entry.ErrFile -Force -ErrorAction SilentlyContinue }
            if (-not [string]::IsNullOrEmpty([string]$t.Entry.StartScript)) { $tempFiles.Add([string]$t.Entry.StartScript) }
            $RunningCap.Remove($t.Id)

            if ($null -eq $t.Srv) {
                $t.Stage = 'failed'
                $t.FailReason = $t.Entry.Name + '：服务器配置已不存在'
                $t.Row.Label.Text = $leaf + '  无法下载（服务器缺失）'
                continue
            }
            if ([string]::IsNullOrEmpty($SshPath) -or [string]::IsNullOrEmpty($ScpPath)) {
                $t.Stage = 'failed'
                $t.FailReason = $t.Entry.Name + '：未找到 ssh.exe 或 scp.exe'
                $t.Row.Label.Text = $leaf + '  缺少 ssh/scp'
                continue
            }

            $t.Row.Label.Text = $leaf + '  结束抓包中…'
            try {
                [void](Set-SshAuthEnv $t.Srv)
                $parts = Build-SshOptionArgs $t.Srv '-p'
                $parts.Add((Get-SshTarget $t.Srv))
                $pidPath = [string]$t.Entry.RemotePidPath
                if ([string]::IsNullOrEmpty($pidPath)) { $pidPath = Get-RemotePidPath $t.Srv }
                $stopScript = New-PcapStopScript -RemotePath ([string]$t.Entry.RemotePath) -RemotePidPath $pidPath
                $parts.Add('sh -s')
                $t.SizeOut = [IO.Path]::Combine([IO.Path]::GetTempPath(), ('getlog_' + [guid]::NewGuid().ToString('N') + '.out'))
                $t.KillStatErr = Get-TempErrFile
                $stopScriptFile = New-RemoteScriptFile $stopScript
                $tempFiles.Add($t.SizeOut)
                $tempFiles.Add($t.KillStatErr)
                $tempFiles.Add($stopScriptFile)
                $t.KillStatProc = Start-Process -FilePath $SshPath -ArgumentList ($parts -join ' ') `
                    -RedirectStandardInput $stopScriptFile -RedirectStandardOutput $t.SizeOut -RedirectStandardError $t.KillStatErr -NoNewWindow -PassThru -ErrorAction Stop
                $t.Deadline = (Get-Date).AddSeconds(8)
                $t.Stage = 'killstat'
                [void]$ScpProcs.Add($t.KillStatProc)
            } catch {
                Write-Log 'ERROR' ('结束抓包失败 ' + $t.Entry.Name + '：' + $_.Exception.ToString())
                $t.Stage = 'failed'
                $t.FailReason = $t.Entry.Name + '：' + $_.Exception.Message
                $t.Row.Label.Text = $leaf + '  结束失败'
            }
        }

        while ($true) {
            if (& $IsCancelled) { $cancelled = $true; break }
            $done = 0
            foreach ($t in $Targets) {
                $leaf = [string]$leafMap[[string]$t.Id]

                if ($t.Stage -eq 'killstat') {
                    $exited = Test-ProcessExited $t.KillStatProc
                    if (-not $exited -and (Get-Date) -gt $t.Deadline) {
                        Write-Log 'WARN' ('结束抓包超时：' + $t.Entry.Name)
                        Stop-ProcessQuiet $t.KillStatProc
                        $exited = $true
                    }
                    if ($exited) {
                        $txt = ''
                        try { if (Test-Path -LiteralPath $t.SizeOut) { $txt = ([IO.File]::ReadAllText($t.SizeOut)).Trim() } } catch { }
                        $val = 0L
                        if ([long]::TryParse($txt, [ref]$val) -and $val -gt 0) { $t.Size = $val }
                        if (Start-PcapDownload $t $scpExe) { [void]$ScpProcs.Add($t.ScpProc) }
                    }
                } elseif ($t.Stage -eq 'download') {
                    $exited = Test-ProcessExited $t.ScpProc
                    $bytes = 0
                    try {
                        if (-not [string]::IsNullOrEmpty([string]$t.Entry.LocalPath) -and (Test-Path -LiteralPath $t.Entry.LocalPath)) {
                            $bytes = (Get-Item -LiteralPath $t.Entry.LocalPath -ErrorAction Stop).Length
                        }
                    } catch { $bytes = 0 }
                    $t.LocalSize = $bytes
                    if (-not $exited) {
                        if ($t.Size -gt 0) {
                            $pct = [int][Math]::Floor($bytes * 100.0 / $t.Size)
                            if ($pct -gt 100) { $pct = 100 }
                            if ($pct -lt 0) { $pct = 0 }
                            $t.Row.Bar.Style = 'Continuous'
                            $t.Row.Bar.Value = $pct
                            $t.Row.Label.Text = $leaf + '  ' + (Format-ByteSize $bytes) + ' / ' + (Format-ByteSize ([double]$t.Size)) + '  ' + $pct + '%'
                        } else {
                            $t.Row.Label.Text = $leaf + '  已下载 ' + (Format-ByteSize $bytes)
                        }
                    } else {
                        $ok = $false
                        if ($bytes -gt 0) {
                            if ($t.Size -gt 0) { $ok = ($bytes -ge $t.Size) } else { $ok = $true }
                        }
                        $t.Row.Bar.Style = 'Continuous'
                        if ($ok) {
                            $t.Stage = 'done'
                            $t.Row.Bar.Value = 100
                            if ($t.Size -gt 0) { $t.Row.Label.Text = $leaf + '  ' + (Format-ByteSize ([double]$t.Size)) + '  完成' } else { $t.Row.Label.Text = $leaf + '  完成（' + (Format-ByteSize $bytes) + '）' }
                            $stopped++
                            Write-Log 'INFO' ('pcap 已下载：' + [string]$t.Entry.LocalPath + ' 大小=' + $bytes)
                        } else {
                            $t.Stage = 'failed'
                            $t.Row.Bar.Value = 0
                            $t.Row.Label.Text = $leaf + '  下载失败'
                            $t.FailReason = $t.Entry.Name + '（' + [string]$t.Entry.RemotePath + '）本地大小=' + $bytes + '/' + $t.Size + ' ' + (Get-ErrSummary $t.ScpErr)
                            Write-Log 'ERROR' ('下载 pcap 失败 ' + $t.Entry.Name + ' 本地大小=' + $bytes + '/' + $t.Size + ' ' + (Get-ErrSummary $t.ScpErr))
                        }
                    }
                }

                if ($t.Stage -eq 'done' -or $t.Stage -eq 'failed') { $done++ }
            }

            if ($null -ne $OnTick) { & $OnTick $done $total }
            if ($done -ge $total) { break }
            Start-Sleep -Milliseconds 150
        }

        if ($cancelled) {
            foreach ($t in $Targets) {
                Stop-ProcessQuiet $t.KillStatProc
                Stop-ProcessQuiet $t.ScpProc
                if ($t.Stage -eq 'download' -and -not [string]::IsNullOrEmpty([string]$t.Entry.LocalPath) -and (Test-Path -LiteralPath $t.Entry.LocalPath)) {
                    $sizeNow = 0
                    try { $sizeNow = (Get-Item -LiteralPath $t.Entry.LocalPath).Length } catch { $sizeNow = 0 }
                    $finished = ($t.Size -gt 0 -and $sizeNow -ge $t.Size)
                    if (-not $finished) { Remove-Item -LiteralPath $t.Entry.LocalPath -Force -ErrorAction SilentlyContinue }
                }
            }
        }
    } finally {
        foreach ($t in $Targets) {
            Stop-ProcessQuiet $t.KillStatProc
            Stop-ProcessQuiet $t.ScpProc
            Stop-ProcessQuiet $t.Entry.Proc
            if (-not [string]::IsNullOrEmpty([string]$t.Entry.ErrFile)) { Remove-Item -LiteralPath $t.Entry.ErrFile -Force -ErrorAction SilentlyContinue }
            if (-not [string]::IsNullOrEmpty([string]$t.FailReason)) { $failed.Add($t.FailReason) }
            $RunningCap.Remove($t.Id)
        }
        foreach ($f in $tempFiles) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
        Write-Log 'DEBUG' ('停止抓包总耗时 ' + $sw.ElapsedMilliseconds + ' ms')
    }

    if ($cancelled) { Write-Log 'WARN' '用户取消了 pcap 下载' }
    return [pscustomobject]@{ Stopped = $stopped; Failed = $failed; Cancelled = $cancelled }
}

function Stop-CaptureEntries {
    param([string]$Origin = '')

    $targets = New-Object System.Collections.Generic.List[object]
    foreach ($sid in @($script:RunningCap.Keys)) {
        $entry = $script:RunningCap[$sid]
        if ($null -eq $entry) { continue }
        if (-not [string]::IsNullOrEmpty($Origin) -and [string]$entry.Origin -ne $Origin) { continue }
        [void]$targets.Add([pscustomobject]@{
            Id = [string]$sid
            Entry = $entry
            Srv = (Find-Server $script:Config $sid)
            Size = 0
            LocalSize = 0
            Stage = 'pending'
            KillStatProc = $null
            KillStatErr = ''
            SizeOut = ''
            Deadline = [datetime]::MinValue
            ScpProc = $null
            ScpErr = ''
            FailReason = ''
            Row = $null
        })
    }
    if ($targets.Count -eq 0) { return 0 }

    $script:DownloadCancelled = $false
    $script:TransferFinished = $false
    $script:TransferForm = $null
    $script:CurrentScpProcs = New-Object System.Collections.Generic.List[object]
    $names = @($targets | ForEach-Object { [string]$_.Entry.Name })
    $ui = New-TransferDialog $names
    for ($i = 0; $i -lt $targets.Count; $i++) { $targets[$i].Row = $ui.Rows[$i] }
    $script:TransferForm = $ui.Form
    $script:StopProgressLabel = $ui.Title
    $ui.Cancel.Add_Click({
        try {
            if ($script:TransferFinished) {
                if ($null -ne $script:TransferForm) { $script:TransferForm.Close() }
                return
            }
            $script:DownloadCancelled = $true
            foreach ($p in $script:CurrentScpProcs.ToArray()) {
                if ($null -ne $p -and -not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
            }
            if ($null -ne $script:StopProgressLabel) { $script:StopProgressLabel.Text = '正在取消…' }
            [System.Windows.Forms.Application]::DoEvents()
        } catch {
            Write-Log 'ERROR' ('抓包弹窗回调异常：' + $_.Exception.ToString())
            if ($null -ne $script:TransferForm) {
                try { $script:TransferForm.Close() } catch { }
            }
        }
    })

    $wasEnabled = $form.Enabled
    $wasTimerEnabled = $timer.Enabled
    $timer.Stop()
    $form.Enabled = $false
    $ui.Form.Owner = $form
    $ui.Form.Show()
    [System.Windows.Forms.Application]::DoEvents()

    $sshExe = Get-Command ssh.exe -ErrorAction SilentlyContinue
    $scpExe = Get-Command scp.exe -ErrorAction SilentlyContinue
    $sshPath = ''
    if ($null -ne $sshExe) { $sshPath = [string]$sshExe.Source }
    $scpPath = ''
    if ($null -ne $scpExe) { $scpPath = [string]$scpExe.Source }

    $res = $null
    try {
        $res = Invoke-PcapStopDownload -Targets $targets -SshPath $sshPath -ScpPath $scpPath `
            -RunningCap $script:RunningCap -ScpProcs $script:CurrentScpProcs `
            -IsCancelled { $script:DownloadCancelled } `
            -OnTick { param($d, $n) $ui.Title.Text = '正在下载抓包文件（' + $d + '/' + $n + ' 已完成）'; [System.Windows.Forms.Application]::DoEvents() }
        if ($null -ne $res -and -not $res.Cancelled -and -not $script:Closing) {
            $script:TransferFinished = $true
            $ui.Title.Text = $(if ($res.Failed.Count -gt 0) { '下载结束（有失败项）' } else { '抓包文件下载完成' })
            $ui.Cancel.Text = '确定'
            $ui.Cancel.Enabled = $true
            Write-Log 'INFO' ('pcap 处理完成，等待确认：成功 ' + $res.Stopped + '，失败 ' + $res.Failed.Count)
            # 交给模态消息循环等待点击「确定」，由按钮 Click 直接关闭，避免自旋 DoEvents 导致点击失效
            $ui.Form.Hide()
            [void]$ui.Form.ShowDialog($form)
            Write-Log 'INFO' '抓包结果已确认，关闭弹窗'
        }
    } finally {
        $script:TransferFinished = $false
        $script:CurrentScpProcs = New-Object System.Collections.Generic.List[object]
        $script:StopProgressLabel = $null
        try { $ui.Form.Close() } catch { }
        try { $ui.Form.Dispose() } catch { }
        $script:TransferForm = $null
        $form.Enabled = $wasEnabled
        if ($wasTimerEnabled -and -not $script:Closing) { $timer.Start() }
        if (-not $script:Closing) {
            $form.BringToFront()
            $form.Activate()
        }
        [System.Windows.Forms.Application]::DoEvents()
    }

    if ($null -ne $res) {
        if ($res.Failed.Count -gt 0) {
            Write-Log 'WARN' ('pcap 下载失败：' + ($res.Failed -join '；'))
            if (-not $script:Closing) {
                [void][System.Windows.Forms.MessageBox]::Show(($res.Failed -join "`r`n"), '抓包文件下载失败', 'OK', 'Warning')
            }
        }
        return $res.Stopped
    }
    return 0
}

function Update-CaptureTree {
    if ($null -eq $capTree) { return }
    $script:CapBase = @{}
    $capTree.BeginUpdate()
    try {
        $capTree.Nodes.Clear()
        if ($null -eq $script:Config -or $null -eq $script:Config['servers']) { return }
        foreach ($sid in @($script:Config['servers'].Keys)) {
            $srv = $script:Config['servers'][$sid]
            $srvName = [string]$srv['name']
            if ([string]::IsNullOrEmpty($srvName)) { $srvName = [string]$sid }
            $base = $srvName + ' (' + [string]$srv['host'] + ')  →  ' + (Get-RemotePcapPath $srv)
            $script:CapBase[[string]$sid] = $base
            $node = New-Object System.Windows.Forms.TreeNode($base + '  [未启动]')
            $node.Tag = 'cap:' + [string]$sid
            $node.Name = [string]$sid
            $node.ForeColor = [System.Drawing.Color]::DimGray
            [void]$capTree.Nodes.Add($node)
        }
    } finally {
        $capTree.EndUpdate()
    }
}

function Refresh-CapStatus {
    if ($null -eq $capTree) { return }
    $pending = New-Object System.Collections.ArrayList
    foreach ($node in $capTree.Nodes) {
        $tag = [string]$node.Tag
        if (-not $tag.StartsWith('cap:')) { continue }
        $sid = $tag.Substring(4)
        $base = [string]$script:CapBase[$sid]
        $state = '未启动'
        $color = [System.Drawing.Color]::DimGray
        if ($script:RunningCap.ContainsKey($sid)) {
            $entry = $script:RunningCap[$sid]
            if ($entry.Proc.HasExited) {
                $state = '已断开 (code ' + $entry.Proc.ExitCode + ')'
                $color = [System.Drawing.Color]::Firebrick
                Write-Log 'WARN' ('抓包进程退出 ' + $sid + ' code=' + $entry.Proc.ExitCode + ' ' + (Get-ErrSummary ([string]$entry.ErrFile)))
                if (-not [string]::IsNullOrEmpty([string]$entry.ErrFile)) { Remove-Item -LiteralPath $entry.ErrFile -Force -ErrorAction SilentlyContinue }
                $script:RunningCap.Remove($sid)
            } else {
                $state = '抓包中'
                $color = [System.Drawing.Color]::ForestGreen
            }
        }
        $text = $base + '  [' + $state + ']'
        if ($node.Text -cne $text -or $node.ForeColor -ne $color) {
            [void]$pending.Add(@($node, $text, $color))
        }
    }
    # 仅在节点确有变化时重绘，避免定时器每秒整树刷新造成闪烁
    if ($pending.Count -gt 0) {
        $capTree.BeginUpdate()
        try {
            foreach ($u in $pending) {
                $u[0].Text = $u[1]
                $u[0].ForeColor = $u[2]
            }
        } finally {
            $capTree.EndUpdate()
        }
    }

    $ownRunning = 0
    foreach ($sid in @($script:RunningCap.Keys)) {
        if ([string]$script:RunningCap[$sid].Origin -eq 'cap') { $ownRunning++ }
    }
    $capText = if ($ownRunning -gt 0) { '停止' } else { '开始' }
    if ($null -ne $btnCapToggle -and $btnCapToggle.Text -ne $capText) { $btnCapToggle.Text = $capText }
}

# ---------------- 配置编辑 ----------------

function Format-Psd1Value {
    param($Value)
    if ($Value -is [bool]) {
        if ($Value) { return '$true' }
        return '$false'
    }
    if ($Value -is [int] -or $Value -is [long]) { return [string]$Value }
    $text = [string]$Value
    return "'" + $text.Replace("'", "''") + "'"
}

function ConvertTo-Psd1Text {
    param($Cfg)
    $lines = New-Object System.Collections.Generic.List[string]

    $lines.Add('@{')
    $lines.Add('    # 默认日志目录，支持 {date} {time} {service} {server} 占位符')
    $lines.Add('    localRoot = ' + (Format-Psd1Value ([string]$Cfg['localRoot'])))
    $lines.Add('')
    $lines.Add('    # 服务器：key 为 id，name 只用于显示；auth 为 key（密钥登录）或 password（密码登录）')
    $lines.Add('    servers = @{')
    foreach ($id in @($Cfg['servers'].Keys)) {
        $srv = $Cfg['servers'][$id]
        $lines.Add('        ' + (Format-Psd1Value ([string]$id)) + ' = @{')
        $lines.Add('            name = ' + (Format-Psd1Value ([string]$srv['name'])))
        $lines.Add('            host = ' + (Format-Psd1Value ([string]$srv['host'])))
        if (-not [string]::IsNullOrEmpty([string]$srv['user'])) { $lines.Add('            user = ' + (Format-Psd1Value ([string]$srv['user']))) }
        if ([string]$srv['port'] -ne '') { $lines.Add('            port = ' + [string][int]$srv['port']) }
        if (-not [string]::IsNullOrEmpty([string]$srv['identity'])) { $lines.Add('            identity = ' + (Format-Psd1Value ([string]$srv['identity']))) }
        $lines.Add('            auth = ' + (Format-Psd1Value ([string]$srv['auth'])))
        if ([string]$srv['auth'] -eq 'password' -and -not [string]::IsNullOrEmpty([string]$srv['password'])) { $lines.Add('            password = ' + (Format-Psd1Value ([string]$srv['password']))) }
        $lines.Add('        }')
    }
    $lines.Add('    }')
    $lines.Add('')
    $lines.Add('    # 服务定义：id 为主键（程序生成），path 为服务器上的日志绝对路径')
    $lines.Add('    services = @(')
    foreach ($svc in @($Cfg['services'])) {
        $lines.Add('        @{')
        $lines.Add('            id = ' + (Format-Psd1Value ([string]$svc['id'])))
        $lines.Add('            name = ' + (Format-Psd1Value ([string]$svc['name'])))
        $lines.Add('            path = ' + (Format-Psd1Value ([string]$svc['path'])))
        $lines.Add('        }')
    }
    $lines.Add('    )')
    $lines.Add('')
    $lines.Add('    # 分组：组内是 服务×服务器 组合，输出文件名按组合单独设置')
    $lines.Add('    groups = @(')
    foreach ($g in @($Cfg['groups'])) {
        $lines.Add('        @{')
        $lines.Add('            id = ' + (Format-Psd1Value ([string]$g['id'])))
        $lines.Add('            name = ' + (Format-Psd1Value ([string]$g['name'])))
        if (-not [string]::IsNullOrEmpty([string]$g['root'])) {
            $lines.Add('            root = ' + (Format-Psd1Value ([string]$g['root'])))
        }
        $entries = @($g['bindings'])
        if ($entries.Count -eq 0) {
            $lines.Add('            bindings = @()')
        } else {
            $lines.Add('            bindings = @(')
            foreach ($b in $entries) {
                $line = '                @{ service = ' + (Format-Psd1Value ([string]$b['service'])) + '; server = ' + (Format-Psd1Value ([string]$b['server']))
                if (-not [string]::IsNullOrEmpty([string]$b['output'])) { $line = $line + '; output = ' + (Format-Psd1Value ([string]$b['output'])) }
                $line = $line + ' }'
                $lines.Add($line)
            }
            $lines.Add('            )')
        }
        $lines.Add('        }')
    }
    $lines.Add('    )')
    $lines.Add('')
    $lines.Add('    # 抓包：远端 pcap 目录、网卡、过滤表达式（过滤留空表示全量）')
    $lines.Add('    capture = @{')
    $lines.Add('        remoteDir = ' + (Format-Psd1Value ([string]$Cfg['capture']['remoteDir'])))
    $lines.Add('        iface = ' + (Format-Psd1Value ([string]$Cfg['capture']['iface'])))
    $lines.Add('        filter = ' + (Format-Psd1Value ([string]$Cfg['capture']['filter'])))
    $lines.Add('    }')
    $lines.Add('}')

    return ($lines -join "`r`n")
}

function Save-Config {
    param($Cfg)
    $problems = @(Test-Config $Cfg)
    if ($problems.Count -gt 0) {
        Write-Log 'ERROR' ('保存前的配置校验未通过：' + ($problems -join ' | '))
        [void][System.Windows.Forms.MessageBox]::Show(($problems -join "`r`n"), '配置检查未通过', 'OK', 'Warning')
        return $false
    }
    try {
        $cfgDir = Split-Path -Parent $script:ConfigPath
        if (-not [string]::IsNullOrEmpty($cfgDir) -and -not (Test-Path -LiteralPath $cfgDir)) {
            New-Item -ItemType Directory -Path $cfgDir -Force | Out-Null
        }
        $text = ConvertTo-Psd1Text $Cfg
        [IO.File]::WriteAllText($script:ConfigPath, $text, (New-Object System.Text.UTF8Encoding($true)))
        Write-Log 'INFO' ('配置已保存：' + $script:ConfigPath)
    } catch {
        Write-Log 'ERROR' ('配置保存失败：' + $_.Exception.ToString())
        [void][System.Windows.Forms.MessageBox]::Show("保存失败：`r`n$($_.Exception.Message)", '保存失败', 'OK', 'Warning')
        return $false
    }
    return $true
}

function New-EditorCopy {
    param($Cfg)

    $servers = [ordered]@{}
    if ($null -ne $Cfg['servers']) {
        foreach ($id in @($Cfg['servers'].Keys)) {
            $s = $Cfg['servers'][$id]
            $auth = [string]$s['auth']
            if ($auth -ne 'key' -and $auth -ne 'password') { $auth = 'key' }
            $servers[$id] = @{
                name = [string]$s['name']
                host = [string]$s['host']
                user = [string]$s['user']
                port = [string]$s['port']
                identity = [string]$s['identity']
                auth = $auth
                password = [string]$s['password']
            }
        }
    }

    $services = New-Object System.Collections.ArrayList
    foreach ($sv in @($Cfg['services'])) {
        [void]$services.Add(@{
            id = [string]$sv['id']
            name = [string]$sv['name']
            path = [string]$sv['path']
        })
    }

    $groups = New-Object System.Collections.ArrayList
    foreach ($g in @($Cfg['groups'])) {
        $entries = New-Object System.Collections.ArrayList
        foreach ($b in @($g['bindings'])) {
            [void]$entries.Add(@{
                service = [string]$b['service']
                server = [string]$b['server']
                output = [string]$b['output']
            })
        }
        [void]$groups.Add(@{
            id = [string]$g['id']
            name = [string]$g['name']
            root = [string]$g['root']
            bindings = $entries
        })
    }

    $capCopy = @{ remoteDir = $script:DefaultRemoteDir; iface = 'any'; filter = '' }
    if ($null -ne $Cfg['capture']) {
        $capCopy['remoteDir'] = [string]$Cfg['capture']['remoteDir']
        $capCopy['iface'] = [string]$Cfg['capture']['iface']
        $capCopy['filter'] = [string]$Cfg['capture']['filter']
    }

    return @{
        localRoot = [string]$Cfg['localRoot']
        capture = $capCopy
        servers = $servers
        services = $services
        groups = $groups
    }
}

function Update-FieldDialogLayout {
    param($Dialog, $Fields, $Controls, $BtnOk, $BtnCancel, [int]$RowHeight = 34)

    $y = 16
    foreach ($f in $Fields) {
        $c = $Controls[$f.Key]
        $visible = $true
        if ($null -ne $f.ShowWhen) {
            $dep = $Controls[[string]$f.ShowWhen['Key']]
            if ($null -ne $dep) {
                $cur = ''
                if ($dep.Box -is [System.Windows.Forms.ComboBox]) {
                    if ($null -ne $dep.Box.SelectedItem) { $cur = [string]$dep.Box.SelectedItem }
                } else {
                    $cur = [string]$dep.Box.Text
                }
                if ($cur -ne [string]$f.ShowWhen['Value']) { $visible = $false }
            }
        }
        if (-not $visible) {
            if ($c.Box -is [System.Windows.Forms.ComboBox]) { $c.Box.SelectedIndex = -1 } else { $c.Box.Text = '' }
        }
        $c.Label.Visible = $visible
        $c.Box.Visible = $visible
        if ($visible) {
            $c.Label.Location = New-Object System.Drawing.Point(16, ($y + 4))
            $c.Box.Location = New-Object System.Drawing.Point(180, $y)
            $y += $RowHeight
        }
    }
    $BtnOk.Location = New-Object System.Drawing.Point(330, ($y + 6))
    $BtnCancel.Location = New-Object System.Drawing.Point(430, ($y + 6))
    $Dialog.ClientSize = New-Object System.Drawing.Size(560, ($y + 46))
}

function Show-FieldDialog {
    param([string]$Title, [array]$Fields)

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = $Title
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.StartPosition = 'CenterParent'

    $controls = @{}
    $y = 16
    foreach ($f in $Fields) {
        $lbl = New-Object System.Windows.Forms.Label
        $lbl.Text = [string]$f.Label
        $lbl.Location = New-Object System.Drawing.Point(16, ($y + 4))
        $lbl.Width = 160
        $dlg.Controls.Add($lbl)

        if ($null -ne $f.Choices) {
            $box = New-Object System.Windows.Forms.ComboBox
            $box.DropDownStyle = 'DropDownList'
            foreach ($c in @($f.Choices)) { [void]$box.Items.Add([string]$c) }
            if ($box.Items.Count -gt 0) {
                $idx = $box.Items.IndexOf([string]$f.Value)
                if ($idx -lt 0) { $idx = 0 }
                $box.SelectedIndex = $idx
            }
            $box.Location = New-Object System.Drawing.Point(180, $y)
            $box.Width = 350
        } else {
            $box = New-Object System.Windows.Forms.TextBox
            $box.Text = [string]$f.Value
            $box.Location = New-Object System.Drawing.Point(180, $y)
            $box.Width = 350
        }
        $dlg.Controls.Add($box)
        $controls[$f.Key] = @{ Label = $lbl; Box = $box }
    }

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = '确定'
    $btnOk.DialogResult = 'OK'
    $btnOk.Size = New-Object System.Drawing.Size(90, 30)
    $dlg.Controls.Add($btnOk)
    $dlg.AcceptButton = $btnOk

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = '取消'
    $btnCancel.DialogResult = 'Cancel'
    $btnCancel.Size = New-Object System.Drawing.Size(90, 30)
    $dlg.Controls.Add($btnCancel)
    $dlg.CancelButton = $btnCancel

    $script:FieldDialogState = @{ Dialog = $dlg; Fields = $Fields; Controls = $controls; BtnOk = $btnOk; BtnCancel = $btnCancel }
    Update-FieldDialogLayout @script:FieldDialogState

    foreach ($f in $Fields) {
        if ($null -eq $f.ShowWhen) { continue }
        $dep = $controls[[string]$f.ShowWhen['Key']]
        if ($null -ne $dep -and $dep.Box -is [System.Windows.Forms.ComboBox]) {
            $dep.Box.Add_SelectedIndexChanged({
                if ($null -ne $script:FieldDialogState) { Update-FieldDialogLayout @script:FieldDialogState }
            })
        }
    }

    $result = $null
    if ($dlg.ShowDialog() -eq 'OK') {
        $result = @{}
        foreach ($f in $Fields) {
            $box = $controls[$f.Key].Box
            if ($box -is [System.Windows.Forms.ComboBox]) {
                if ($null -eq $box.SelectedItem) { $result[$f.Key] = '' } else { $result[$f.Key] = [string]$box.SelectedItem }
            } else {
                $result[$f.Key] = $box.Text.Trim()
            }
        }
    }
    $script:FieldDialogState = $null
    $dlg.Dispose()
    return $result
}

function New-ServerFields {
    param($Srv)

    $authText = '密钥登录'
    if ($null -ne $Srv -and [string]$Srv['auth'] -eq 'password') { $authText = '密码登录' }

    return @(
        @{ Key = 'name'; Label = '名称'; Value = $(if ($null -ne $Srv) { [string]$Srv['name'] } else { '' }) },
        @{ Key = 'host'; Label = '主机 / IP'; Value = $(if ($null -ne $Srv) { [string]$Srv['host'] } else { '' }) },
        @{ Key = 'user'; Label = '用户名'; Value = $(if ($null -ne $Srv) { [string]$Srv['user'] } else { '' }) },
        @{ Key = 'port'; Label = '端口'; Value = $(if ($null -ne $Srv) { [string]$Srv['port'] } else { '22' }) },
        @{ Key = 'auth'; Label = '认证方式'; Value = $authText; Choices = @('密钥登录', '密码登录') },
        @{ Key = 'identity'; Label = '私钥路径'; Value = $(if ($null -ne $Srv) { [string]$Srv['identity'] } else { '' }); ShowWhen = @{ Key = 'auth'; Value = '密钥登录' } },
        @{ Key = 'password'; Label = '密码'; Value = $(if ($null -ne $Srv) { [string]$Srv['password'] } else { '' }); ShowWhen = @{ Key = 'auth'; Value = '密码登录' } }
    )
}

function ConvertFrom-ServerFields {
    param($Fields, [string]$SelfId)

    $name = [string]$Fields['name']
    if ([string]::IsNullOrEmpty($name)) { return '名称不能为空。' }
    foreach ($k in @($script:EditServers.Keys)) {
        if ($k -ne $SelfId -and [string]$script:EditServers[$k]['name'] -ieq $name) { return "名称已存在：$name" }
    }
    if ([string]::IsNullOrEmpty([string]$Fields['host'])) { return '主机不能为空。' }
    if ([string]$Fields['port'] -ne '' -and [string]$Fields['port'] -notmatch '^\d+$') { return '端口必须是数字。' }

    $authValue = 'key'
    if ([string]$Fields['auth'] -eq '密码登录') { $authValue = 'password' }
    $pwdValue = [string]$Fields['password']
    if ($authValue -eq 'key') { $pwdValue = '' }
    if ($authValue -eq 'password' -and [string]::IsNullOrEmpty($pwdValue)) { return '选择密码登录时，密码不能为空。' }

    return @{
        name = $name
        host = [string]$Fields['host']
        user = [string]$Fields['user']
        port = [string]$Fields['port']
        identity = [string]$Fields['identity']
        auth = $authValue
        password = $pwdValue
    }
}

function Update-EditorServerList {
    $list = $script:SrvList
    if ($null -eq $list) { return }
    $list.BeginUpdate()
    try {
        $list.Items.Clear()
        foreach ($id in @($script:EditServers.Keys)) {
            $s = $script:EditServers[$id]
            $item = New-Object System.Windows.Forms.ListViewItem([string]$s['name'])
            $item.Tag = [string]$id
            [void]$item.SubItems.Add([string]$s['host'])
            [void]$item.SubItems.Add([string]$s['user'])
            [void]$item.SubItems.Add([string]$s['port'])
            if ([string]$s['auth'] -eq 'password') { [void]$item.SubItems.Add('密码') } else { [void]$item.SubItems.Add('密钥') }
            [void]$list.Items.Add($item)
        }
    } finally {
        $list.EndUpdate()
    }
}

function Update-EditorServiceList {
    $list = $script:SvcList
    if ($null -eq $list) { return }
    $list.BeginUpdate()
    try {
        $list.Items.Clear()
        foreach ($sv in $script:EditServices) {
            $item = New-Object System.Windows.Forms.ListViewItem([string]$sv['name'])
            $item.Tag = [string]$sv['id']
            [void]$item.SubItems.Add([string]$sv['path'])
            [void]$list.Items.Add($item)
        }
    } finally {
        $list.EndUpdate()
    }
}

function Get-CurrentEditGroup {
    if ($null -eq $script:EditGroups) { return $null }
    if ($script:EditGroupIndex -lt 0 -or $script:EditGroupIndex -ge $script:EditGroups.Count) { return $null }
    return $script:EditGroups[$script:EditGroupIndex]
}

function Update-EditorGroupList {
    $list = $script:GroupList
    if ($null -eq $list) { return }
    $script:SuppressGroupSel = $true
    $list.BeginUpdate()
    try {
        $list.Items.Clear()
        foreach ($g in $script:EditGroups) {
            $item = New-Object System.Windows.Forms.ListViewItem([string]$g['name'])
            $item.Tag = [string]$g['id']
            [void]$list.Items.Add($item)
        }
        if ($list.Items.Count -gt 0) {
            if ($script:EditGroupIndex -lt 0 -or $script:EditGroupIndex -ge $list.Items.Count) { $script:EditGroupIndex = 0 }
            $list.Items[$script:EditGroupIndex].Selected = $true
            $list.Items[$script:EditGroupIndex].Focused = $true
        } else {
            $script:EditGroupIndex = -1
        }
    } finally {
        $list.EndUpdate()
        $script:SuppressGroupSel = $false
    }
}

function Update-EditorBindGrid {
    $grid = $script:BindGrid
    if ($null -eq $grid) { return }
    try { $grid.EndEdit() } catch { }

    $svcTable = New-Object System.Data.DataTable
    [void]$svcTable.Columns.Add('id', [string])
    [void]$svcTable.Columns.Add('name', [string])
    foreach ($s in $script:EditServices) {
        $n = [string]$s['name']
        if ([string]::IsNullOrEmpty($n)) { $n = [string]$s['id'] }
        [void]$svcTable.Rows.Add([string]$s['id'], $n)
    }

    $srvTable = New-Object System.Data.DataTable
    [void]$srvTable.Columns.Add('id', [string])
    [void]$srvTable.Columns.Add('name', [string])
    foreach ($k in @($script:EditServers.Keys)) {
        $n = [string]$script:EditServers[$k]['name']
        if ([string]::IsNullOrEmpty($n)) { $n = [string]$k }
        [void]$srvTable.Rows.Add([string]$k, $n)
    }

    $grid.Rows.Clear()
    $colSvc = $grid.Columns[0]
    $colSvc.DataSource = $svcTable
    $colSvc.DisplayMember = 'name'
    $colSvc.ValueMember = 'id'
    $colSrv = $grid.Columns[1]
    $colSrv.DataSource = $srvTable
    $colSrv.DisplayMember = 'name'
    $colSrv.ValueMember = 'id'

    $g = Get-CurrentEditGroup
    if ($null -eq $g) {
        if ($null -ne $script:GroupRootBox) {
            $script:SuppressGroupRoot = $true
            $script:GroupRootBox.Text = ''
            $script:SuppressGroupRoot = $false
        }
        return
    }
    foreach ($b in $g['bindings']) {
        $idx = $grid.Rows.Add([string]$b['service'], [string]$b['server'], [string]$b['output'])
        $grid.Rows[$idx].Tag = 'normal'
    }

    if ($null -ne $script:GroupRootBox) {
        $script:SuppressGroupRoot = $true
        $script:GroupRootBox.Text = [string]$g['root']
        $script:SuppressGroupRoot = $false
    }
}

function Update-BindingsFromGrid {
    $grid = $script:BindGrid
    if ($null -eq $grid) { return }
    $g = Get-CurrentEditGroup
    if ($null -eq $g) { return }
    try { $grid.EndEdit() } catch { }

    $list = New-Object System.Collections.ArrayList
    $seen = @{}
    $toRemove = New-Object System.Collections.ArrayList
    foreach ($row in $grid.Rows) {
        if ($row.IsNewRow) { continue }
        $svcId = ''
        if ($null -ne $row.Cells[0].Value) { $svcId = [string]$row.Cells[0].Value }
        $srvId = ''
        if ($null -ne $row.Cells[1].Value) { $srvId = [string]$row.Cells[1].Value }
        if ([string]::IsNullOrEmpty($svcId) -or [string]::IsNullOrEmpty($srvId)) {
            [void]$toRemove.Add($row.Index)
            continue
        }

        $key = $svcId + '|' + $srvId
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true

        $entry = @{ service = $svcId; server = $srvId }
        $out = ''
        if ($null -ne $row.Cells[2].Value) { $out = [string]$row.Cells[2].Value }
        if (-not [string]::IsNullOrEmpty($out)) { $entry['output'] = $out }
        [void]$list.Add($entry)
    }
    $g['bindings'] = $list

    $idxList = @($toRemove) | Sort-Object -Descending
    foreach ($i in $idxList) {
        if ($i -ge 0 -and $i -lt $grid.Rows.Count) { $grid.Rows.RemoveAt($i) }
    }
}

function Update-SelectedServer {
    $sel = $script:SrvList.SelectedItems
    if ($sel.Count -ne 1) {
        [void][System.Windows.Forms.MessageBox]::Show('请先选中一行服务器。', '提示', 'OK', 'Information')
        return
    }
    $id = [string]$sel[0].Tag
    $s = $script:EditServers[$id]
    if ($null -eq $s) { return }
    $r = Show-FieldDialog -Title ('编辑服务器 ' + [string]$s['name']) -Fields (New-ServerFields $s)
    if ($null -eq $r) { return }
    $entry = ConvertFrom-ServerFields $r $id
    if ($entry -is [string]) {
        [void][System.Windows.Forms.MessageBox]::Show($entry, '提示', 'OK', 'Information')
        return
    }
    $script:EditServers[$id] = $entry
    Update-EditorServerList
    Update-EditorBindGrid
}

function Update-SelectedService {
    $sel = $script:SvcList.SelectedItems
    if ($sel.Count -ne 1) {
        [void][System.Windows.Forms.MessageBox]::Show('请先选中一行服务。', '提示', 'OK', 'Information')
        return
    }
    $id = [string]$sel[0].Tag
    $idx = -1
    for ($i = 0; $i -lt $script:EditServices.Count; $i++) {
        if ([string]$script:EditServices[$i]['id'] -eq $id) { $idx = $i; break }
    }
    if ($idx -lt 0) { return }
    $sv = $script:EditServices[$idx]

    $fields = @(
        @{ Key = 'name'; Label = '名称'; Value = [string]$sv['name'] },
        @{ Key = 'path'; Label = '远程日志绝对路径'; Value = [string]$sv['path'] }
    )
    $r = Show-FieldDialog -Title ('编辑服务 ' + [string]$sv['name']) -Fields $fields
    if ($null -eq $r) { return }
    $name = [string]$r['name']
    if ([string]::IsNullOrEmpty($name)) {
        [void][System.Windows.Forms.MessageBox]::Show('服务名不能为空。', '提示', 'OK', 'Information')
        return
    }
    if ([string]::IsNullOrEmpty([string]$r['path'])) {
        [void][System.Windows.Forms.MessageBox]::Show('远程日志绝对路径不能为空。', '提示', 'OK', 'Information')
        return
    }
    $script:EditServices[$idx] = @{
        id = $id
        name = $name
        path = [string]$r['path']
    }
    Update-EditorServiceList
    Update-EditorBindGrid
}

function Update-CurrentGroupName {
    $g = Get-CurrentEditGroup
    if ($null -eq $g) {
        [void][System.Windows.Forms.MessageBox]::Show('请先选中一个分组。', '提示', 'OK', 'Information')
        return
    }
    $fields = @(
        @{ Key = 'name'; Label = '分组名称'; Value = [string]$g['name'] }
    )
    $r = Show-FieldDialog -Title '重命名分组' -Fields $fields
    if ($null -eq $r) { return }
    $name = [string]$r['name']
    if ([string]::IsNullOrEmpty($name)) {
        [void][System.Windows.Forms.MessageBox]::Show('分组名称不能为空。', '提示', 'OK', 'Information')
        return
    }
    foreach ($other in $script:EditGroups) {
        if ($other -ne $g -and [string]$other['name'] -ieq $name) {
            [void][System.Windows.Forms.MessageBox]::Show("分组已存在：$name", '提示', 'OK', 'Information')
            return
        }
    }
    $g['name'] = $name
    Update-EditorGroupList
}

# ---------------- 界面 ----------------

function New-GridPanel {
    param([string[]]$Columns, [string[]]$Rows)

    $panel = New-Object System.Windows.Forms.TableLayoutPanel
    $panel.Dock = 'Fill'
    $panel.ColumnCount = @($Columns).Count
    $panel.RowCount = @($Rows).Count
    foreach ($spec in @($Columns)) {
        $p = $spec.Split(':')
        [void]$panel.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]$p[0], [float]$p[1])))
    }
    foreach ($spec in @($Rows)) {
        $p = $spec.Split(':')
        [void]$panel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]$p[0], [float]$p[1])))
    }
    return $panel
}

function New-ToolbarButton {
    param([string]$Text, [int]$Width)
    $btn = New-Object System.Windows.Forms.Button
    $btn.Text = $Text
    $btn.Width = $Width
    $btn.Height = 30
    $btn.Margin = New-Object System.Windows.Forms.Padding(4, 4, 4, 4)
    return $btn
}

function New-ConfigEditorForm {
    param($Copy)

    $editor = New-Object System.Windows.Forms.Form
    $editor.Text = '编辑配置'
    $editor.Size = New-Object System.Drawing.Size(980, 660)
    $editor.MinimumSize = New-Object System.Drawing.Size(820, 560)
    $editor.StartPosition = 'CenterParent'
    $editor.ShowInTaskbar = $false

    $layout = New-GridPanel -Columns @('Percent:100') -Rows @('Absolute:46', 'Percent:100', 'Absolute:46')
    $top = New-GridPanel -Columns @('Absolute:110', 'Percent:100') -Rows @('Absolute:32')

    $lblRoot = New-Object System.Windows.Forms.Label
    $lblRoot.Text = '默认日志目录'
    $lblRoot.TextAlign = 'MiddleLeft'
    $top.Controls.Add($lblRoot, 0, 0)

    $txtRoot = New-Object System.Windows.Forms.TextBox
    $txtRoot.Dock = 'Fill'
    $txtRoot.Text = [string]$Copy['localRoot']
    $txtRoot.Margin = New-Object System.Windows.Forms.Padding(3, 4, 60, 4)
    $top.Controls.Add($txtRoot, 1, 0)

    $tabs = New-Object System.Windows.Forms.TabControl
    $tabs.Dock = 'Fill'

    $bottomBar = New-Object System.Windows.Forms.FlowLayoutPanel
    $bottomBar.Dock = 'Fill'
    $bottomBar.WrapContents = $false
    $bottomBar.Padding = New-Object System.Windows.Forms.Padding(8, 6, 8, 6)
    $btnSave = New-ToolbarButton '保存' 90
    $btnEditorCancel = New-ToolbarButton '取消' 90
    $lblHint = New-Object System.Windows.Forms.Label
    $lblHint.Text = '保存会重写 config.psd1（注释为固定模板）'
    $lblHint.AutoSize = $true
    $lblHint.ForeColor = [System.Drawing.Color]::DimGray
    $lblHint.Margin = New-Object System.Windows.Forms.Padding(12, 10, 0, 0)
    $bottomBar.Controls.Add($btnSave)
    $bottomBar.Controls.Add($btnEditorCancel)
    $bottomBar.Controls.Add($lblHint)

    $layout.Controls.Add($top, 0, 0)
    $layout.Controls.Add($tabs, 0, 1)
    $layout.Controls.Add($bottomBar, 0, 2)
    $editor.Controls.Add($layout)

    return [pscustomobject]@{
        Form    = $editor
        Tabs    = $tabs
        TxtRoot = $txtRoot
        Save    = $btnSave
        Cancel  = $btnEditorCancel
    }
}

function New-ServerTab {
    $tab = New-Object System.Windows.Forms.TabPage
    $tab.Text = '服务器'

    $layout = New-GridPanel -Columns @('Percent:100') -Rows @('Percent:100', 'Absolute:46')

    $list = New-Object System.Windows.Forms.ListView
    $list.Dock = 'Fill'
    $list.View = 'Details'
    $list.FullRowSelect = $true
    $list.GridLines = $true
    $list.MultiSelect = $false
    [void]$list.Columns.Add('名称', 140)
    [void]$list.Columns.Add('主机', 160)
    [void]$list.Columns.Add('用户', 110)
    [void]$list.Columns.Add('端口', 70)
    [void]$list.Columns.Add('认证', 70)

    $btns = New-Object System.Windows.Forms.FlowLayoutPanel
    $btns.Dock = 'Fill'
    $btns.WrapContents = $false
    $btns.Padding = New-Object System.Windows.Forms.Padding(6, 6, 6, 6)
    $btnAdd = New-ToolbarButton '新增' 90
    $btnEdit = New-ToolbarButton '编辑' 90
    $btnDel = New-ToolbarButton '删除' 90
    $btns.Controls.Add($btnAdd)
    $btns.Controls.Add($btnEdit)
    $btns.Controls.Add($btnDel)

    $layout.Controls.Add($list, 0, 0)
    $layout.Controls.Add($btns, 0, 1)
    $tab.Controls.Add($layout)

    $script:SrvList = $list
    return [pscustomobject]@{ Page = $tab; Add = $btnAdd; Edit = $btnEdit; Del = $btnDel }
}

function New-ServiceTab {
    $tab = New-Object System.Windows.Forms.TabPage
    $tab.Text = '服务'

    $layout = New-GridPanel -Columns @('Percent:100') -Rows @('Percent:100', 'Absolute:46')

    $list = New-Object System.Windows.Forms.ListView
    $list.Dock = 'Fill'
    $list.View = 'Details'
    $list.FullRowSelect = $true
    $list.GridLines = $true
    $list.MultiSelect = $false
    [void]$list.Columns.Add('名称', 130)
    [void]$list.Columns.Add('远程日志绝对路径', 340)

    $btns = New-Object System.Windows.Forms.FlowLayoutPanel
    $btns.Dock = 'Fill'
    $btns.WrapContents = $false
    $btns.Padding = New-Object System.Windows.Forms.Padding(6, 6, 6, 6)
    $btnAdd = New-ToolbarButton '新增' 90
    $btnEdit = New-ToolbarButton '编辑' 90
    $btnDel = New-ToolbarButton '删除' 90
    $btns.Controls.Add($btnAdd)
    $btns.Controls.Add($btnEdit)
    $btns.Controls.Add($btnDel)

    $layout.Controls.Add($list, 0, 0)
    $layout.Controls.Add($btns, 0, 1)
    $tab.Controls.Add($layout)

    $script:SvcList = $list
    return [pscustomobject]@{ Page = $tab; Add = $btnAdd; Edit = $btnEdit; Del = $btnDel }
}

function New-GroupTab {
    $tab = New-Object System.Windows.Forms.TabPage
    $tab.Text = '分组'

    $layout = New-GridPanel -Columns @('Absolute:230', 'Percent:100') -Rows @('Percent:100')
    $leftLayout = New-GridPanel -Columns @('Percent:100') -Rows @('Percent:100', 'Absolute:46')

    $groupList = New-Object System.Windows.Forms.ListView
    $groupList.Dock = 'Fill'
    $groupList.View = 'Details'
    $groupList.FullRowSelect = $true
    $groupList.GridLines = $true
    $groupList.MultiSelect = $false
    [void]$groupList.Columns.Add('分组', 190)

    $groupBtns = New-Object System.Windows.Forms.FlowLayoutPanel
    $groupBtns.Dock = 'Fill'
    $groupBtns.WrapContents = $false
    $groupBtns.Padding = New-Object System.Windows.Forms.Padding(4, 6, 4, 6)
    $btnGroupAdd = New-ToolbarButton '新增' 64
    $btnGroupRename = New-ToolbarButton '改名' 64
    $btnGroupDel = New-ToolbarButton '删除' 64
    $groupBtns.Controls.Add($btnGroupAdd)
    $groupBtns.Controls.Add($btnGroupRename)
    $groupBtns.Controls.Add($btnGroupDel)

    $leftLayout.Controls.Add($groupList, 0, 0)
    $leftLayout.Controls.Add($groupBtns, 0, 1)

    $rightLayout = New-GridPanel -Columns @('Percent:100') -Rows @('Absolute:62', 'Percent:100', 'Absolute:46')

    $rootBar = New-GridPanel -Columns @('Absolute:90', 'Percent:100') -Rows @('Absolute:32', 'Percent:100')
    $rootBar.Padding = New-Object System.Windows.Forms.Padding(6, 4, 6, 0)

    $lblGroupRoot = New-Object System.Windows.Forms.Label
    $lblGroupRoot.Text = '分组输出目录'
    $lblGroupRoot.AutoSize = $true
    $lblGroupRoot.TextAlign = 'MiddleLeft'
    $lblGroupRoot.Margin = New-Object System.Windows.Forms.Padding(0, 6, 8, 0)

    $rootBox = New-Object System.Windows.Forms.TextBox
    $rootBox.Dock = 'Fill'
    $rootBox.Margin = New-Object System.Windows.Forms.Padding(0, 3, 8, 0)

    $lblGroupRootHint = New-Object System.Windows.Forms.Label
    $lblGroupRootHint.Text = '留空沿用默认日志目录，支持 {date} {time} {service} {server} 占位符'
    $lblGroupRootHint.AutoSize = $true
    $lblGroupRootHint.ForeColor = [System.Drawing.Color]::DimGray
    $lblGroupRootHint.Margin = New-Object System.Windows.Forms.Padding(0, 2, 0, 0)

    $rootBar.Controls.Add($lblGroupRoot, 0, 0)
    $rootBar.Controls.Add($rootBox, 1, 0)
    $rootBar.Controls.Add($lblGroupRootHint, 1, 1)

    $grid = New-Object System.Windows.Forms.DataGridView
    $grid.Dock = 'Fill'
    $grid.AllowUserToAddRows = $false
    $grid.AllowUserToDeleteRows = $false
    $grid.RowHeadersVisible = $false
    $grid.CellBorderStyle = 'Single'
    $grid.AutoSizeColumnsMode = 'Fill'
    $grid.SelectionMode = 'FullRowSelect'
    $grid.MultiSelect = $true
    $grid.EditMode = 'EditOnEnter'

    $colSvc = New-Object System.Windows.Forms.DataGridViewComboBoxColumn
    $colSvc.HeaderText = '服务'
    $colSvc.Name = 'svc'
    $colSvc.FillWeight = 30
    $colSvc.FlatStyle = 'Flat'
    [void]$grid.Columns.Add($colSvc)

    $colSrv = New-Object System.Windows.Forms.DataGridViewComboBoxColumn
    $colSrv.HeaderText = '服务器'
    $colSrv.Name = 'srv'
    $colSrv.FillWeight = 25
    $colSrv.FlatStyle = 'Flat'
    [void]$grid.Columns.Add($colSrv)

    $colOut = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
    $colOut.HeaderText = '输出文件名（留空用默认）'
    $colOut.Name = 'out'
    $colOut.FillWeight = 45
    [void]$grid.Columns.Add($colOut)

    $grid.Add_DataError({
        param($sender, $e)
        $e.ThrowException = $false
    })

    $grid.Add_CellEndEdit({
        param($sender, $e)
        if ($e.RowIndex -lt 0) { return }
        $row = $sender.Rows[$e.RowIndex]
        if ($row.IsNewRow) { return }
        if ([string]$row.Tag -eq 'new') {
            $svcId = ''
            if ($null -ne $row.Cells[0].Value) { $svcId = [string]$row.Cells[0].Value }
            $srvId = ''
            if ($null -ne $row.Cells[1].Value) { $srvId = [string]$row.Cells[1].Value }
            if ([string]::IsNullOrEmpty($svcId) -or [string]::IsNullOrEmpty($srvId)) { return }
            $row.Tag = 'normal'
        }
    })

    $bindBtns = New-Object System.Windows.Forms.FlowLayoutPanel
    $bindBtns.Dock = 'Fill'
    $bindBtns.WrapContents = $false
    $bindBtns.Padding = New-Object System.Windows.Forms.Padding(6, 6, 6, 6)
    $btnBindAdd = New-ToolbarButton '新增组合' 110
    $btnBindDel = New-ToolbarButton '删除选中' 110
    $lblBindHint = New-Object System.Windows.Forms.Label
    $lblBindHint.Text = '点「新增组合」新增一行；已有行可直接改服务、服务器和输出文件名'
    $lblBindHint.AutoSize = $true
    $lblBindHint.ForeColor = [System.Drawing.Color]::DimGray
    $lblBindHint.Margin = New-Object System.Windows.Forms.Padding(12, 10, 0, 0)
    $bindBtns.Controls.Add($btnBindAdd)
    $bindBtns.Controls.Add($btnBindDel)
    $bindBtns.Controls.Add($lblBindHint)

    $rightLayout.Controls.Add($rootBar, 0, 0)
    $rightLayout.Controls.Add($grid, 0, 1)
    $rightLayout.Controls.Add($bindBtns, 0, 2)

    $layout.Controls.Add($leftLayout, 0, 0)
    $layout.Controls.Add($rightLayout, 1, 0)
    $tab.Controls.Add($layout)

    $script:GroupList = $groupList
    $script:GroupRootBox = $rootBox
    $script:BindGrid = $grid
    return [pscustomobject]@{
        Page        = $tab
        GroupAdd    = $btnGroupAdd
        GroupRename = $btnGroupRename
        GroupDel    = $btnGroupDel
        BindAdd     = $btnBindAdd
        BindDel     = $btnBindDel
    }
}

function Register-ServerTabEvents {
    param($Ui)

    $Ui.Add.Add_Click({
        $r = Show-FieldDialog -Title '新增服务器' -Fields (New-ServerFields $null)
        if ($null -eq $r) { return }
        $entry = ConvertFrom-ServerFields $r ''
        if ($entry -is [string]) {
            [void][System.Windows.Forms.MessageBox]::Show($entry, '提示', 'OK', 'Information')
            return
        }
        $newId = New-Id -Prefix 'srv' -Existing @($script:EditServers.Keys)
        $script:EditServers[$newId] = $entry
        Update-EditorServerList
    })

    $Ui.Edit.Add_Click({ Update-SelectedServer })

    $script:SrvList.Add_MouseDoubleClick({
        param($sender, $e)
        if ($null -eq $sender.HitTest($e.Location).Item) { return }
        Update-SelectedServer
    })

    $Ui.Del.Add_Click({
        $sel = $script:SrvList.SelectedItems
        if ($sel.Count -ne 1) {
            [void][System.Windows.Forms.MessageBox]::Show('请先选中一行服务器。', '提示', 'OK', 'Information')
            return
        }
        $id = [string]$sel[0].Tag
        $inUse = $false
        foreach ($g in $script:EditGroups) {
            foreach ($b in $g['bindings']) { if ([string]$b['server'] -eq $id) { $inUse = $true; break } }
        }
        if ($inUse) {
            [void][System.Windows.Forms.MessageBox]::Show('该服务器还出现在分组组合里，请先删除对应组合。', '无法删除', 'OK', 'Warning')
            return
        }
        $script:EditServers.Remove($id)
        Update-EditorServerList
    })
}

function Register-ServiceTabEvents {
    param($Ui)

    $Ui.Add.Add_Click({
        $newId = New-Id -Prefix 'svc' -Existing @($script:EditServices | ForEach-Object { [string]$_['id'] })
        $fields = @(
            @{ Key = 'name'; Label = '名称'; Value = '' },
            @{ Key = 'path'; Label = '远程日志绝对路径'; Value = '' }
        )
        $r = Show-FieldDialog -Title '新增服务' -Fields $fields
        if ($null -eq $r) { return }
        $name = [string]$r['name']
        if ([string]::IsNullOrEmpty($name)) {
            [void][System.Windows.Forms.MessageBox]::Show('服务名不能为空。', '提示', 'OK', 'Information')
            return
        }
        if ([string]::IsNullOrEmpty([string]$r['path'])) {
            [void][System.Windows.Forms.MessageBox]::Show('远程日志绝对路径不能为空。', '提示', 'OK', 'Information')
            return
        }
        [void]$script:EditServices.Add(@{
            id   = $newId
            name = $name
            path = [string]$r['path']
        })
        Update-EditorServiceList
        Update-EditorBindGrid
    })

    $Ui.Edit.Add_Click({ Update-SelectedService })

    $script:SvcList.Add_MouseDoubleClick({
        param($sender, $e)
        if ($null -eq $sender.HitTest($e.Location).Item) { return }
        Update-SelectedService
    })

    $Ui.Del.Add_Click({
        $sel = $script:SvcList.SelectedItems
        if ($sel.Count -ne 1) {
            [void][System.Windows.Forms.MessageBox]::Show('请先选中一行服务。', '提示', 'OK', 'Information')
            return
        }
        $id = [string]$sel[0].Tag
        $inUse = $false
        foreach ($g in $script:EditGroups) {
            foreach ($b in $g['bindings']) { if ([string]$b['service'] -eq $id) { $inUse = $true; break } }
        }
        if ($inUse) {
            [void][System.Windows.Forms.MessageBox]::Show('该服务还出现在分组组合里，请先删除对应组合。', '无法删除', 'OK', 'Warning')
            return
        }
        for ($i = $script:EditServices.Count - 1; $i -ge 0; $i--) {
            if ([string]$script:EditServices[$i]['id'] -eq $id) { $script:EditServices.RemoveAt($i) }
        }
        Update-EditorServiceList
        Update-EditorBindGrid
    })
}

function Register-GroupTabEvents {
    param($Ui)

    $script:GroupRootBox.Add_TextChanged({
        if ($script:SuppressGroupRoot) { return }
        $g = Get-CurrentEditGroup
        if ($null -eq $g) { return }
        $g['root'] = [string]$script:GroupRootBox.Text
    })

    $script:GroupList.Add_SelectedIndexChanged({
        if ($script:SuppressGroupSel) { return }
        $sel = $script:GroupList.SelectedItems
        if ($sel.Count -ne 1) { return }
        if ($sel[0].Index -eq $script:EditGroupIndex) { return }
        $cur = Get-CurrentEditGroup
        if ($null -ne $cur -and $null -ne $script:GroupRootBox) { $cur['root'] = [string]$script:GroupRootBox.Text }
        Update-BindingsFromGrid
        $script:EditGroupIndex = $sel[0].Index
        Update-EditorBindGrid
    })

    $Ui.GroupAdd.Add_Click({
        $fields = @(
            @{ Key = 'name'; Label = '分组名称'; Value = '' }
        )
        $r = Show-FieldDialog -Title '新增分组' -Fields $fields
        if ($null -eq $r) { return }
        $name = [string]$r['name']
        if ([string]::IsNullOrEmpty($name)) {
            [void][System.Windows.Forms.MessageBox]::Show('分组名称不能为空。', '提示', 'OK', 'Information')
            return
        }
        foreach ($g in $script:EditGroups) {
            if ([string]$g['name'] -ieq $name) {
                [void][System.Windows.Forms.MessageBox]::Show("分组已存在：$name", '提示', 'OK', 'Information')
                return
            }
        }
        $newId = New-Id -Prefix 'grp' -Existing @($script:EditGroups | ForEach-Object { [string]$_['id'] })
        Update-BindingsFromGrid
        [void]$script:EditGroups.Add(@{
            id       = $newId
            name     = $name
            root     = ''
            bindings = (New-Object System.Collections.ArrayList)
        })
        $script:EditGroupIndex = $script:EditGroups.Count - 1
        Update-EditorGroupList
        Update-EditorBindGrid
    })

    $Ui.GroupRename.Add_Click({ Update-CurrentGroupName })

    $script:GroupList.Add_MouseDoubleClick({
        param($sender, $e)
        if ($null -eq $sender.HitTest($e.Location).Item) { return }
        Update-CurrentGroupName
    })

    $Ui.GroupDel.Add_Click({
        $g = Get-CurrentEditGroup
        if ($null -eq $g) {
            [void][System.Windows.Forms.MessageBox]::Show('请先选中一个分组。', '提示', 'OK', 'Information')
            return
        }
        $script:EditGroups.RemoveAt($script:EditGroupIndex)
        $script:EditGroupIndex = 0
        Update-EditorGroupList
        Update-EditorBindGrid
    })

    $Ui.BindAdd.Add_Click({
        $g = Get-CurrentEditGroup
        if ($null -eq $g) {
            [void][System.Windows.Forms.MessageBox]::Show('请先在左侧选中一个分组。', '提示', 'OK', 'Information')
            return
        }
        if ($script:EditServices.Count -eq 0) {
            [void][System.Windows.Forms.MessageBox]::Show('请先在「服务」页新增服务。', '提示', 'OK', 'Information')
            return
        }
        if ($script:EditServers.Count -eq 0) {
            [void][System.Windows.Forms.MessageBox]::Show('请先在「服务器」页新增服务器。', '提示', 'OK', 'Information')
            return
        }

        foreach ($row in $script:BindGrid.Rows) {
            if ([string]$row.Tag -eq 'new') {
                $script:BindGrid.CurrentCell = $row.Cells[0]
                $script:BindGrid.BeginEdit($true)
                return
            }
        }

        $idx = $script:BindGrid.Rows.Add()
        $script:BindGrid.Rows[$idx].Tag = 'new'
        $script:BindGrid.Rows[$idx].Cells[0].ReadOnly = $false
        $script:BindGrid.Rows[$idx].Cells[1].ReadOnly = $false
        $script:BindGrid.CurrentCell = $script:BindGrid.Rows[$idx].Cells[0]
        $script:BindGrid.BeginEdit($true)
    })

    $Ui.BindDel.Add_Click({
        $g = Get-CurrentEditGroup
        if ($null -eq $g) { return }
        if ($script:BindGrid.SelectedRows.Count -eq 0) {
            [void][System.Windows.Forms.MessageBox]::Show('请先选中要删除的行。', '提示', 'OK', 'Information')
            return
        }
        foreach ($row in @($script:BindGrid.SelectedRows)) {
            if (-not $row.IsNewRow) { $script:BindGrid.Rows.Remove($row) }
        }
        Update-BindingsFromGrid
    })
}

function Show-ConfigEditor {
    $copy = New-EditorCopy $script:Config
    $script:EditServers = $copy['servers']
    $script:EditServices = $copy['services']
    $script:EditGroups = $copy['groups']
    $script:EditCapture = $copy['capture']
    $script:EditGroupIndex = 0
    $script:EditSaved = $false
    $script:SuppressGroupSel = $false
    $script:SuppressGroupRoot = $false

    $ui = New-ConfigEditorForm $copy
    $srvUi = New-ServerTab
    $svcUi = New-ServiceTab
    $grpUi = New-GroupTab
    $ui.Tabs.TabPages.Add($srvUi.Page)
    $ui.Tabs.TabPages.Add($svcUi.Page)
    $ui.Tabs.TabPages.Add($grpUi.Page)

    Register-ServerTabEvents $srvUi
    Register-ServiceTabEvents $svcUi
    Register-GroupTabEvents $grpUi

    $editor = $ui.Form
    $txtRoot = $ui.TxtRoot
    $btnSave = $ui.Save
    $btnEditorCancel = $ui.Cancel

    $btnSave.Add_Click({
        Update-BindingsFromGrid
        $curGroup = Get-CurrentEditGroup
        if ($null -ne $curGroup -and $null -ne $script:GroupRootBox) { $curGroup['root'] = [string]$script:GroupRootBox.Text }
        $cfg = @{
            localRoot = $txtRoot.Text.Trim()
            capture   = $script:EditCapture
            servers   = $script:EditServers
            services  = @($script:EditServices)
            groups    = @($script:EditGroups)
        }
        if (Save-Config $cfg) {
            $script:EditSaved = $true
            $editor.Close()
        }
    })

    $btnEditorCancel.Add_Click({ $editor.Close() })

    Update-EditorServerList
    Update-EditorServiceList
    Update-EditorGroupList
    Update-EditorBindGrid

    [void]$editor.ShowDialog()
    $editor.Dispose()
    return $script:EditSaved
}

function New-MainForm {
    $form = New-Object System.Windows.Forms.Form
    $form.Text = '日志抓取面板'
    $form.Size = New-Object System.Drawing.Size(1040, 560)
    $form.MinimumSize = New-Object System.Drawing.Size(800, 400)
    $form.StartPosition = 'CenterScreen'
    $script:form = $form

    $root = New-GridPanel -Columns @('Percent:100') -Rows @('Percent:100', 'Absolute:26')

    $tabs = New-Object System.Windows.Forms.TabControl
    $tabs.Dock = 'Fill'
    $tabs.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

    # ---------- 抓日志页 ----------
    $tabLog = New-Object System.Windows.Forms.TabPage
    $tabLog.Text = '抓日志'
    $tabLog.Padding = New-Object System.Windows.Forms.Padding(4)

    $logLayout = New-GridPanel -Columns @('Percent:100') -Rows @('Percent:100', 'Absolute:52')

    $treeView = New-Object System.Windows.Forms.TreeView
    $treeView.Dock = 'Fill'
    $treeView.CheckBoxes = $true
    $treeView.FullRowSelect = $true
    $treeView.HideSelection = $false
    $treeView.ShowLines = $true
    $treeView.ShowRootLines = $true
    $treeView.ShowNodeToolTips = $true
    $treeView.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $script:treeView = $treeView

    $script:SuppressCheck = $false

    $treeView.Add_AfterCheck({
        param($sender, $e)
        if ($script:SuppressCheck) { return }

        $tag = [string]$e.Node.Tag
        if ($tag.StartsWith('group:')) {
            $script:SuppressCheck = $true
            try {
                foreach ($child in $e.Node.Nodes) { $child.Checked = $e.Node.Checked }
            } finally {
                $script:SuppressCheck = $false
            }
            return
        }

        $parent = $e.Node.Parent
        if ($null -ne $parent) {
            $allChecked = $true
            foreach ($child in $parent.Nodes) {
                if (-not $child.Checked) { $allChecked = $false; break }
            }
            $script:SuppressCheck = $true
            try {
                $parent.Checked = $allChecked
            } finally {
                $script:SuppressCheck = $false
            }
        }
    })

    $logBottom = New-Object System.Windows.Forms.FlowLayoutPanel
    $logBottom.Dock = 'Fill'
    $logBottom.FlowDirection = 'LeftToRight'
    $logBottom.WrapContents = $false
    $logBottom.Padding = New-Object System.Windows.Forms.Padding(8, 8, 8, 8)

    $btnToggle = New-ToolbarButton '开始' 90
    $script:btnToggle = $btnToggle
    $chkSyncCapture = New-Object System.Windows.Forms.CheckBox
    $chkSyncCapture.Text = '同时抓包'
    $chkSyncCapture.AutoSize = $true
    $chkSyncCapture.Margin = New-Object System.Windows.Forms.Padding(10, 10, 10, 4)
    $script:chkSyncCapture = $chkSyncCapture
    $btnEdit = New-ToolbarButton '编辑配置' 100
    $btnOpen = New-ToolbarButton '打开日志目录' 120
    $btnLog = New-ToolbarButton '本工具日志' 110

    $logBottom.Controls.Add($btnToggle)
    $logBottom.Controls.Add($chkSyncCapture)
    $logBottom.Controls.Add($btnEdit)
    $logBottom.Controls.Add($btnOpen)
    $logBottom.Controls.Add($btnLog)

    $logLayout.Controls.Add($treeView, 0, 0)
    $logLayout.Controls.Add($logBottom, 0, 1)
    $tabLog.Controls.Add($logLayout)

    # ---------- 抓包页 ----------
    $tabCap = New-Object System.Windows.Forms.TabPage
    $tabCap.Text = '抓包'
    $tabCap.Padding = New-Object System.Windows.Forms.Padding(4)

    $capLayout = New-GridPanel -Columns @('Percent:100') -Rows @('Percent:100', 'Absolute:52')

    $capTree = New-Object System.Windows.Forms.TreeView
    $capTree.Dock = 'Fill'
    $capTree.CheckBoxes = $true
    $capTree.FullRowSelect = $true
    $capTree.HideSelection = $false
    $capTree.ShowLines = $false
    $capTree.ShowRootLines = $false
    $capTree.ShowNodeToolTips = $true
    $capTree.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $script:capTree = $capTree
    $script:CapBase = @{}

    $capBottom = New-Object System.Windows.Forms.FlowLayoutPanel
    $capBottom.Dock = 'Fill'
    $capBottom.FlowDirection = 'LeftToRight'
    $capBottom.WrapContents = $false
    $capBottom.Padding = New-Object System.Windows.Forms.Padding(8, 8, 8, 8)

    $btnCapToggle = New-ToolbarButton '开始' 90
    $script:btnCapToggle = $btnCapToggle
    $btnOpenPcap = New-ToolbarButton '打开 pcap 目录' 130
    $capBottom.Controls.Add($btnCapToggle)
    $capBottom.Controls.Add($btnOpenPcap)

    $capLayout.Controls.Add($capTree, 0, 0)
    $capLayout.Controls.Add($capBottom, 0, 1)
    $tabCap.Controls.Add($capLayout)

    $tabs.TabPages.Add($tabLog)
    $tabs.TabPages.Add($tabCap)

    # 抓取运行中禁止切到另一页：日志在跑不许进抓包页，抓包在跑不许进抓日志页
    $tabs.Add_Selecting({
        param($sender, $e)
        if ($null -eq $e) { return }
        $target = [string]$e.TabPage.Text
        if ($target -eq '抓包' -and $script:Running.Count -gt 0) {
            $e.Cancel = $true
            [void][System.Windows.Forms.MessageBox]::Show('日志抓取中，请先点击「停止」后再切换到抓包页。', '提示', 'OK', 'Information')
        } elseif ($target -eq '抓日志' -and $script:RunningCap.Count -gt 0) {
            $e.Cancel = $true
            [void][System.Windows.Forms.MessageBox]::Show('抓包进行中，请先点击「停止」后再切换到抓日志页。', '提示', 'OK', 'Information')
        }
    })

    $lblMsg = New-Object System.Windows.Forms.Label
    $lblMsg.Dock = 'Fill'
    $lblMsg.TextAlign = 'MiddleLeft'
    $lblMsg.Padding = New-Object System.Windows.Forms.Padding(12, 0, 0, 0)
    $lblMsg.ForeColor = [System.Drawing.Color]::DimGray
    $script:lblMsg = $lblMsg

    $root.Controls.Add($tabs, 0, 0)
    $root.Controls.Add($lblMsg, 0, 1)
    $form.Controls.Add($root)

    $btnToggle.Add_Click({
        if ($script:Running.Count -gt 0) { Stop-Capture } else { Start-Capture }
    })

    $btnEdit.Add_Click({
        if ($null -eq $script:Config) {
            [void][System.Windows.Forms.MessageBox]::Show('请先加载配置。', '提示', 'OK', 'Information')
            return
        }
        if ($script:Running.Count -gt 0 -or $script:RunningCap.Count -gt 0) {
            [void][System.Windows.Forms.MessageBox]::Show('请先点击「停止」再编辑配置。', '提示', 'OK', 'Information')
            return
        }
        if (Show-ConfigEditor) {
            [void](Import-LogConfig)
            Refresh-Status
        }
    })

    $btnOpen.Add_Click({
        if ($null -eq $script:Config) { return }

        $dir = ''
        $node = $treeView.SelectedNode
        if ($null -ne $node) {
            $tag = [string]$node.Tag
            if ($tag.StartsWith('group:')) {
                $group = Find-Group $script:Config $tag.Substring(6)
                if ($null -ne $group) {
                    $first = $null
                    $svcName = ''
                    $srvName = ''
                    foreach ($b in @($group['bindings'])) {
                        $svc = Find-Service $script:Config ([string]$b['service'])
                        $srv = Find-Server $script:Config ([string]$b['server'])
                        if ($null -eq $svc -or $null -eq $srv) { continue }
                        $first = $b
                        $svcName = [string]$svc['name']
                        if ([string]::IsNullOrEmpty($svcName)) { $svcName = [string]$svc['id'] }
                        $srvName = [string]$srv['name']
                        if ([string]::IsNullOrEmpty($srvName)) { $srvName = [string]$b['server'] }
                        break
                    }
                    if ($null -ne $first) {
                        $dir = Resolve-GroupRoot $group $svcName $srvName
                    } else {
                        $raw = [string]$group['root']
                        if ([string]::IsNullOrEmpty($raw)) { $raw = [string]$script:Config['localRoot'] }
                        $dir = Resolve-Template $raw '' ''
                    }
                }
            } else {
                $parts = $tag.Split('|')
                if ($parts.Count -eq 3) {
                    $group = Find-Group $script:Config $parts[0]
                    $svc = Find-Service $script:Config $parts[1]
                    $srv = Find-Server $script:Config $parts[2]
                    if ($null -ne $group -and $null -ne $svc -and $null -ne $srv) {
                        $svcName = [string]$svc['name']
                        if ([string]::IsNullOrEmpty($svcName)) { $svcName = [string]$svc['id'] }
                        $srvName = [string]$srv['name']
                        if ([string]::IsNullOrEmpty($srvName)) { $srvName = [string]$parts[2] }
                        $dir = Resolve-GroupRoot $group $svcName $srvName
                    }
                }
            }
        }

        if ([string]::IsNullOrEmpty($dir)) { $dir = Resolve-Template ([string]$script:Config['localRoot']) '' '' }
        if ([string]::IsNullOrEmpty($dir)) { return }
        $dir = $dir -replace '/', '\'

        try {
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            Invoke-Item -LiteralPath $dir
            Write-Log 'INFO' ('打开日志目录：' + $dir)
        } catch {
            Write-Log 'ERROR' ('打开日志目录失败 ' + $dir + '：' + $_.Exception.ToString())
            [void][System.Windows.Forms.MessageBox]::Show(("打开目录失败：`r`n" + $_.Exception.Message), '提示', 'OK', 'Warning')
        }
    })

    $btnLog.Add_Click({
        if (-not (Test-Path -LiteralPath $script:LogDir)) { New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null }
        Invoke-Item -LiteralPath $script:LogDir
    })

    $btnCapToggle.Add_Click({
        $ownRunning = 0
        foreach ($sid in @($script:RunningCap.Keys)) {
            if ([string]$script:RunningCap[$sid].Origin -eq 'cap') { $ownRunning++ }
        }
        if ($ownRunning -gt 0) {
            [void](Stop-CaptureEntries 'cap')
        } else {
            $ids = New-Object System.Collections.Generic.List[string]
            foreach ($node in $capTree.Nodes) {
                if (-not $node.Checked) { continue }
                $tag = [string]$node.Tag
                if (-not $tag.StartsWith('cap:')) { continue }
                $sid = $tag.Substring(4)
                if (-not $ids.Contains($sid)) { $ids.Add($sid) }
            }
            if ($ids.Count -eq 0) {
                [void][System.Windows.Forms.MessageBox]::Show('请先勾选需要抓包的服务器。', '提示', 'OK', 'Information')
                return
            }
            $pending = 0
            foreach ($sid in $ids) {
                if (-not $script:RunningCap.ContainsKey($sid)) { $pending++ }
            }
            if ($pending -eq 0) {
                [void][System.Windows.Forms.MessageBox]::Show('所选服务器已在抓包中。', '提示', 'OK', 'Information')
                return
            }
            [void](Start-CaptureJob -ServerIds $ids -Origin 'cap')
        }
        Refresh-CapStatus
        Refresh-Status
    })

    $btnOpenPcap.Add_Click({
        try {
            $dir = Get-LocalPcapDir
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            Invoke-Item -LiteralPath $dir
            Write-Log 'INFO' ('打开 pcap 目录：' + $dir)
        } catch {
            Write-Log 'ERROR' ('打开 pcap 目录失败：' + $_.Exception.ToString())
            [void][System.Windows.Forms.MessageBox]::Show(("打开目录失败：`r`n" + $_.Exception.Message), '提示', 'OK', 'Warning')
        }
    })

    [System.Windows.Forms.Application]::add_ThreadException({
        param($sender, $e)
        Write-Log 'ERROR' ('界面线程异常：' + $e.Exception.ToString())
        [void][System.Windows.Forms.MessageBox]::Show(("程序发生异常：`r`n" + $e.Exception.Message + "`r`n`r`n日志：" + $script:LogFile), '异常', 'OK', 'Error')
    })

    [System.AppDomain]::CurrentDomain.add_UnhandledException({
        param($sender, $e)
        Write-Log 'ERROR' ('未处理异常：' + $e.ExceptionObject.ToString())
    })

    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 1000
    $timer.Add_Tick({
        # 两个 Refresh 内部只对确有变化的节点重绘，这里无条件刷新，避免某条路径漏刷后状态残留
        Refresh-Status
        Refresh-CapStatus
    })
    $script:timer = $timer

    $form.Add_Shown({
        Invoke-LogRotate -Path $script:ConsoleLog
        Write-Log 'INFO' ('日志策略：maxSizeMB=' + $script:LogOpt['maxSizeMB'] + ' maxFiles=' + $script:LogOpt['maxFiles'] + ' appLog=' + $script:LogFile)
        if (Import-LogConfig) { Refresh-Status }
        $timer.Start()
    })

    $form.Add_FormClosing({
        $script:Closing = $true
        Save-UiState
        $timer.Stop()
        Stop-Capture
        [void](Stop-CaptureEntries 'cap')
    })

    [void]$form.ShowDialog()
}

# 入口守卫：仅在直接执行（powershell -File / 双击启动）时构建界面；
# 被 dot-source（如 Pester 测试）时只加载函数，不创建窗口。
$isDotSourced = $MyInvocation.InvocationName -eq '.'
if (-not $isDotSourced) { New-MainForm }
