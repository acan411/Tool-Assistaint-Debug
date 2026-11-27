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
$script:LogDir     = Join-Path $script:AppRoot 'logs'
$script:LogConfigPath = Join-Path (Join-Path $script:AppRoot 'config') 'log.config.psd1'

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

    $parts = New-Object System.Collections.Generic.List[string]
    $usePassword = ([string]$Srv['auth'] -eq 'password') -and (-not [string]::IsNullOrEmpty([string]$Srv['password']))
    if ($usePassword) {
        $parts.Add('-o'); $parts.Add('StrictHostKeyChecking=accept-new')
        $parts.Add('-o'); $parts.Add('NumberOfPasswordPrompts=1')
    } else {
        $parts.Add('-o'); $parts.Add('BatchMode=yes')
    }
    $parts.Add('-o'); $parts.Add('ConnectTimeout=10')
    $parts.Add('-o'); $parts.Add('ServerAliveInterval=15')
    $parts.Add('-o'); $parts.Add('ServerAliveCountMax=3')
    if ($null -ne $Srv['port'] -and [string]$Srv['port'] -ne '') {
        $parts.Add('-p'); $parts.Add([string]$Srv['port'])
    }
    if (-not [string]::IsNullOrEmpty([string]$Srv['identity'])) {
        $parts.Add('-i'); $parts.Add('"' + [string]$Srv['identity'] + '"')
    }
    $target = [string]$Srv['host']
    if (-not [string]::IsNullOrEmpty([string]$Srv['user'])) {
        $target = [string]$Srv['user'] + '@' + $target
    }
    $parts.Add($target)
    $parts.Add('"' + $remoteCmd + '"')
    return ($parts -join ' ')
}

function Test-Config {
    param($Cfg)
    $problems = @()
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

function Fill-ServiceList {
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
        servers   = @{}
        services  = @()
        groups    = @(
            @{ id = 'grp-1'; name = '默认'; root = ''; bindings = @() }
        )
    }
}

function Load-Config {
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
    Fill-ServiceList
    Write-Log 'INFO' ('配置加载成功：' + @($cfg['servers'].Keys).Count + ' 台服务器 / ' + @($cfg['services']).Count + ' 个服务 / ' + @($cfg['groups']).Count + ' 个分组')
    return $true
}

function Start-Capture {
    if ($null -eq $script:Config) { return }

    $sshExe = Get-Command ssh.exe -ErrorAction SilentlyContinue
    if ($null -eq $sshExe) {
        [void][System.Windows.Forms.MessageBox]::Show('未找到 ssh.exe，请先安装 OpenSSH 客户端。', '缺少依赖', 'OK', 'Warning')
        return
    }

    $started = 0
    $problems = New-Object System.Collections.Generic.List[string]

    foreach ($groupNode in $treeView.Nodes) {
        foreach ($item in $groupNode.Nodes) {
        if (-not $item.Checked) { continue }
        $key = [string]$item.Tag
        if ([string]::IsNullOrEmpty($key)) { continue }
        if ($script:Running.ContainsKey($key)) { continue }

        $parts = $key.Split('|')
        if ($parts.Count -ne 3) { continue }
        $group = Find-Group $script:Config $parts[0]
        $svc = Find-Service $script:Config $parts[1]
        $srv = Find-Server $script:Config $parts[2]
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
        $label = $svcName + ' @ ' + $srvName

        $root = Resolve-GroupRoot $group $svcName $srvName
        $root = $root -replace '/', '\'
        $outFile = Resolve-OutputFile -Binding $binding -ServiceName $svcName -ServerName $srvName
        $logFile = Join-Path $root ($outFile -replace '/', '\')
        $logDir = Split-Path -Parent $logFile

        try {
            if (-not (Test-Path -LiteralPath $root)) { New-Item -ItemType Directory -Path $root -Force | Out-Null }
            if (-not [string]::IsNullOrEmpty($logDir) -and -not (Test-Path -LiteralPath $logDir)) {
                New-Item -ItemType Directory -Path $logDir -Force | Out-Null
            }
            $argLine = Build-SshArgumentLine -Svc $svc -Srv $srv

            $usePassword = ([string]$srv['auth'] -eq 'password') -and (-not [string]::IsNullOrEmpty([string]$srv['password']))
            if ($usePassword) {
                $askpass = Join-Path $PSScriptRoot 'askpass.cmd'
                if (Test-Path -LiteralPath $askpass) {
                    $env:SSH_ASKPASS = $askpass
                    $env:SSH_ASKPASS_REQUIRE = 'force'
                }
                $env:LOGPASS = [string]$srv['password']
            } else {
                Remove-Item Env:LOGPASS -ErrorAction SilentlyContinue
            }

            $proc = Start-Process -FilePath $sshExe.Source -ArgumentList $argLine `
                -RedirectStandardOutput $logFile -RedirectStandardError 'NUL' `
                -NoNewWindow -PassThru -ErrorAction Stop

            $script:Running[$key] = [pscustomobject]@{ Proc = $proc }
            $started++
            Write-Log 'INFO' ('开始抓取 ' + $label + ' PID=' + $proc.Id + ' 输出=' + $logFile)
            Write-Log 'DEBUG' ('ssh ' + $argLine)
        } catch {
            Write-Log 'ERROR' ('启动失败 ' + $label + '：' + $_.Exception.ToString())
            $problems.Add("$label：$($_.Exception.Message)")
        }
        }
    }

    if ($started -eq 0 -and $problems.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show('请先勾选需要抓取的组合。', '提示', 'OK', 'Information')
    }
    if ($problems.Count -gt 0) {
        [void][System.Windows.Forms.MessageBox]::Show(($problems -join "`r`n"), '启动失败', 'OK', 'Warning')
    }
    Refresh-Status
}

function Stop-Capture {
    $stopped = 0
    foreach ($key in @($script:Running.Keys)) {
        $proc = $script:Running[$key].Proc
        if ($null -ne $proc -and -not $proc.HasExited) {
            Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
            $stopped++
            Write-Log 'INFO' ('停止抓取 ' + $key + ' PID=' + $proc.Id)
        }
        $script:Running.Remove($key)
    }
    if ($stopped -gt 0) { Write-Log 'INFO' ('已停止 ' + $stopped + ' 个抓取进程') }
    Refresh-Status
}

function Refresh-Status {
    $running = 0
    $total = 0
    $treeView.BeginUpdate()
    try {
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
                if ($item.Text -cne $text) { $item.Text = $text }
                if ($item.ForeColor -ne $color) { $item.ForeColor = $color }
            }
        }
    } finally {
        $treeView.EndUpdate()
    }
    $toggleText = if ($running -gt 0) { '停止' } else { '开始' }
    if ($btnToggle.Text -ne $toggleText) { $btnToggle.Text = $toggleText }
    if ($total -eq 0) {
        $lblMsg.Text = '暂无抓取组合，点击「编辑配置」到「分组」页添加'
        return
    }
    $lblMsg.Text = '配置：' + $script:ConfigPath + '    运行中：' + $running + ' / ' + $total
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

    return @{
        localRoot = [string]$Cfg['localRoot']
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

function Sync-BindingsFromGrid {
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

function Show-ConfigEditor {
    $copy = New-EditorCopy $script:Config
    $script:EditServers = $copy['servers']
    $script:EditServices = $copy['services']
    $script:EditGroups = $copy['groups']
    $script:EditGroupIndex = 0
    $script:EditSaved = $false
    $script:SuppressGroupSel = $false

    $editor = New-Object System.Windows.Forms.Form
    $editor.Text = '编辑配置'
    $editor.Size = New-Object System.Drawing.Size(980, 660)
    $editor.MinimumSize = New-Object System.Drawing.Size(820, 560)
    $editor.StartPosition = 'CenterParent'
    $editor.ShowInTaskbar = $false

    $layout = New-Object System.Windows.Forms.TableLayoutPanel
    $layout.Dock = 'Fill'
    $layout.ColumnCount = 1
    $layout.RowCount = 3
    [void]$layout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 46)))
    [void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 46)))

    $top = New-Object System.Windows.Forms.TableLayoutPanel
    $top.Dock = 'Fill'
    $top.ColumnCount = 2
    $top.RowCount = 1
    [void]$top.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Absolute, 110)))
    [void]$top.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$top.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 32)))

    $lblRoot = New-Object System.Windows.Forms.Label
    $lblRoot.Text = '默认日志目录'
    $lblRoot.TextAlign = 'MiddleLeft'
    $top.Controls.Add($lblRoot, 0, 0)

    $txtRoot = New-Object System.Windows.Forms.TextBox
    $txtRoot.Dock = 'Fill'
    $txtRoot.Text = [string]$copy['localRoot']
    $txtRoot.Margin = New-Object System.Windows.Forms.Padding(3, 4, 60, 4)
    $top.Controls.Add($txtRoot, 1, 0)

    $tabs = New-Object System.Windows.Forms.TabControl
    $tabs.Dock = 'Fill'

    $tabSrv = New-Object System.Windows.Forms.TabPage
    $tabSrv.Text = '服务器'
    $tabSvc = New-Object System.Windows.Forms.TabPage
    $tabSvc.Text = '服务'
    $tabGroup = New-Object System.Windows.Forms.TabPage
    $tabGroup.Text = '分组'
    $tabs.TabPages.Add($tabSrv)
    $tabs.TabPages.Add($tabSvc)
    $tabs.TabPages.Add($tabGroup)

    # --- 服务器页 ---
    $srvLayout = New-Object System.Windows.Forms.TableLayoutPanel
    $srvLayout.Dock = 'Fill'
    $srvLayout.ColumnCount = 1
    $srvLayout.RowCount = 2
    [void]$srvLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$srvLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$srvLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 46)))

    $script:SrvList = New-Object System.Windows.Forms.ListView
    $script:SrvList.Dock = 'Fill'
    $script:SrvList.View = 'Details'
    $script:SrvList.FullRowSelect = $true
    $script:SrvList.GridLines = $true
    $script:SrvList.MultiSelect = $false
    [void]$script:SrvList.Columns.Add('名称', 140)
    [void]$script:SrvList.Columns.Add('主机', 160)
    [void]$script:SrvList.Columns.Add('用户', 110)
    [void]$script:SrvList.Columns.Add('端口', 70)
    [void]$script:SrvList.Columns.Add('认证', 70)

    $srvBtns = New-Object System.Windows.Forms.FlowLayoutPanel
    $srvBtns.Dock = 'Fill'
    $srvBtns.WrapContents = $false
    $srvBtns.Padding = New-Object System.Windows.Forms.Padding(6, 6, 6, 6)
    $btnSrvAdd = New-ToolbarButton '新增' 90
    $btnSrvEdit = New-ToolbarButton '编辑' 90
    $btnSrvDel = New-ToolbarButton '删除' 90
    $srvBtns.Controls.Add($btnSrvAdd)
    $srvBtns.Controls.Add($btnSrvEdit)
    $srvBtns.Controls.Add($btnSrvDel)

    $srvLayout.Controls.Add($script:SrvList, 0, 0)
    $srvLayout.Controls.Add($srvBtns, 0, 1)
    $tabSrv.Controls.Add($srvLayout)

    # --- 服务页 ---
    $svcLayout = New-Object System.Windows.Forms.TableLayoutPanel
    $svcLayout.Dock = 'Fill'
    $svcLayout.ColumnCount = 1
    $svcLayout.RowCount = 2
    [void]$svcLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$svcLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$svcLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 46)))

    $script:SvcList = New-Object System.Windows.Forms.ListView
    $script:SvcList.Dock = 'Fill'
    $script:SvcList.View = 'Details'
    $script:SvcList.FullRowSelect = $true
    $script:SvcList.GridLines = $true
    $script:SvcList.MultiSelect = $false
    [void]$script:SvcList.Columns.Add('名称', 130)
    [void]$script:SvcList.Columns.Add('远程日志绝对路径', 340)

    $svcBtns = New-Object System.Windows.Forms.FlowLayoutPanel
    $svcBtns.Dock = 'Fill'
    $svcBtns.WrapContents = $false
    $svcBtns.Padding = New-Object System.Windows.Forms.Padding(6, 6, 6, 6)
    $btnSvcAdd = New-ToolbarButton '新增' 90
    $btnSvcEdit = New-ToolbarButton '编辑' 90
    $btnSvcDel = New-ToolbarButton '删除' 90
    $svcBtns.Controls.Add($btnSvcAdd)
    $svcBtns.Controls.Add($btnSvcEdit)
    $svcBtns.Controls.Add($btnSvcDel)

    $svcLayout.Controls.Add($script:SvcList, 0, 0)
    $svcLayout.Controls.Add($svcBtns, 0, 1)
    $tabSvc.Controls.Add($svcLayout)

    # --- 分组页 ---
    $groupLayout = New-Object System.Windows.Forms.TableLayoutPanel
    $groupLayout.Dock = 'Fill'
    $groupLayout.ColumnCount = 2
    $groupLayout.RowCount = 1
    [void]$groupLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Absolute, 230)))
    [void]$groupLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$groupLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))

    $leftLayout = New-Object System.Windows.Forms.TableLayoutPanel
    $leftLayout.Dock = 'Fill'
    $leftLayout.ColumnCount = 1
    $leftLayout.RowCount = 2
    [void]$leftLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$leftLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$leftLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 46)))

    $script:GroupList = New-Object System.Windows.Forms.ListView
    $script:GroupList.Dock = 'Fill'
    $script:GroupList.View = 'Details'
    $script:GroupList.FullRowSelect = $true
    $script:GroupList.GridLines = $true
    $script:GroupList.MultiSelect = $false
    [void]$script:GroupList.Columns.Add('分组', 190)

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

    $leftLayout.Controls.Add($script:GroupList, 0, 0)
    $leftLayout.Controls.Add($groupBtns, 0, 1)

    $rightLayout = New-Object System.Windows.Forms.TableLayoutPanel
    $rightLayout.Dock = 'Fill'
    $rightLayout.ColumnCount = 1
    $rightLayout.RowCount = 3
    [void]$rightLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$rightLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 62)))
    [void]$rightLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$rightLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 46)))

    $rootBar = New-Object System.Windows.Forms.TableLayoutPanel
    $rootBar.Dock = 'Fill'
    $rootBar.ColumnCount = 2
    $rootBar.RowCount = 2
    [void]$rootBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Absolute, 90)))
    [void]$rootBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$rootBar.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 32)))
    [void]$rootBar.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    $rootBar.Padding = New-Object System.Windows.Forms.Padding(6, 4, 6, 0)

    $lblGroupRoot = New-Object System.Windows.Forms.Label
    $lblGroupRoot.Text = '分组输出目录'
    $lblGroupRoot.AutoSize = $true
    $lblGroupRoot.TextAlign = 'MiddleLeft'
    $lblGroupRoot.Margin = New-Object System.Windows.Forms.Padding(0, 6, 8, 0)

    $script:GroupRootBox = New-Object System.Windows.Forms.TextBox
    $script:GroupRootBox.Dock = 'Fill'
    $script:GroupRootBox.Margin = New-Object System.Windows.Forms.Padding(0, 3, 8, 0)

    $lblGroupRootHint = New-Object System.Windows.Forms.Label
    $lblGroupRootHint.Text = '留空沿用默认日志目录，支持 {date} {time} {service} {server} 占位符'
    $lblGroupRootHint.AutoSize = $true
    $lblGroupRootHint.ForeColor = [System.Drawing.Color]::DimGray
    $lblGroupRootHint.Margin = New-Object System.Windows.Forms.Padding(0, 2, 0, 0)

    $rootBar.Controls.Add($lblGroupRoot, 0, 0)
    $rootBar.Controls.Add($script:GroupRootBox, 1, 0)
    $rootBar.Controls.Add($lblGroupRootHint, 1, 1)

    $script:BindGrid = New-Object System.Windows.Forms.DataGridView
    $script:BindGrid.Dock = 'Fill'
    $script:BindGrid.AllowUserToAddRows = $false
    $script:BindGrid.AllowUserToDeleteRows = $false
    $script:BindGrid.RowHeadersVisible = $false
    $script:BindGrid.CellBorderStyle = 'Single'
    $script:BindGrid.AutoSizeColumnsMode = 'Fill'
    $script:BindGrid.SelectionMode = 'FullRowSelect'
    $script:BindGrid.MultiSelect = $true
    $script:BindGrid.EditMode = 'EditOnEnter'

    $colSvc = New-Object System.Windows.Forms.DataGridViewComboBoxColumn
    $colSvc.HeaderText = '服务'
    $colSvc.Name = 'svc'
    $colSvc.FillWeight = 30
    $colSvc.FlatStyle = 'Flat'
    [void]$script:BindGrid.Columns.Add($colSvc)

    $colSrv = New-Object System.Windows.Forms.DataGridViewComboBoxColumn
    $colSrv.HeaderText = '服务器'
    $colSrv.Name = 'srv'
    $colSrv.FillWeight = 25
    $colSrv.FlatStyle = 'Flat'
    [void]$script:BindGrid.Columns.Add($colSrv)

    $colOut = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
    $colOut.HeaderText = '输出文件名（留空用默认）'
    $colOut.Name = 'out'
    $colOut.FillWeight = 45
    [void]$script:BindGrid.Columns.Add($colOut)

    $script:BindGrid.Add_DataError({
        param($sender, $e)
        $e.ThrowException = $false
    })

    $script:BindGrid.Add_CellEndEdit({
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
    $rightLayout.Controls.Add($script:BindGrid, 0, 1)
    $rightLayout.Controls.Add($bindBtns, 0, 2)

    $groupLayout.Controls.Add($leftLayout, 0, 0)
    $groupLayout.Controls.Add($rightLayout, 1, 0)
    $tabGroup.Controls.Add($groupLayout)

    # --- 底部 ---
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

    # --- 服务器事件 ---
    $btnSrvAdd.Add_Click({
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

    $btnSrvEdit.Add_Click({ Update-SelectedServer })

    $script:SrvList.Add_MouseDoubleClick({
        param($sender, $e)
        if ($null -eq $sender.HitTest($e.Location).Item) { return }
        Update-SelectedServer
    })

    $btnSrvDel.Add_Click({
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

    # --- 服务事件 ---
    $btnSvcAdd.Add_Click({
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
            id = $newId
            name = $name
            path = [string]$r['path']
        })
        Update-EditorServiceList
        Update-EditorBindGrid
    })

    $btnSvcEdit.Add_Click({ Update-SelectedService })

    $script:SvcList.Add_MouseDoubleClick({
        param($sender, $e)
        if ($null -eq $sender.HitTest($e.Location).Item) { return }
        Update-SelectedService
    })

    $btnSvcDel.Add_Click({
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

    # --- 分组事件 ---
    $script:SuppressGroupRoot = $false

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
        Sync-BindingsFromGrid
        $script:EditGroupIndex = $sel[0].Index
        Update-EditorBindGrid
    })

    $btnGroupAdd.Add_Click({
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
        Sync-BindingsFromGrid
        [void]$script:EditGroups.Add(@{
            id = $newId
            name = $name
            root = ''
            bindings = (New-Object System.Collections.ArrayList)
        })
        $script:EditGroupIndex = $script:EditGroups.Count - 1
        Update-EditorGroupList
        Update-EditorBindGrid
    })

    $btnGroupRename.Add_Click({ Update-CurrentGroupName })

    $script:GroupList.Add_MouseDoubleClick({
        param($sender, $e)
        if ($null -eq $sender.HitTest($e.Location).Item) { return }
        Update-CurrentGroupName
    })

    $btnGroupDel.Add_Click({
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

    $btnBindAdd.Add_Click({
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

    $btnBindDel.Add_Click({
        $g = Get-CurrentEditGroup
        if ($null -eq $g) { return }
        if ($script:BindGrid.SelectedRows.Count -eq 0) {
            [void][System.Windows.Forms.MessageBox]::Show('请先选中要删除的行。', '提示', 'OK', 'Information')
            return
        }
        foreach ($row in @($script:BindGrid.SelectedRows)) {
            if (-not $row.IsNewRow) { $script:BindGrid.Rows.Remove($row) }
        }
        Sync-BindingsFromGrid
    })

    $btnSave.Add_Click({
        Sync-BindingsFromGrid
        $curGroup = Get-CurrentEditGroup
        if ($null -ne $curGroup -and $null -ne $script:GroupRootBox) { $curGroup['root'] = [string]$script:GroupRootBox.Text }
        $cfg = @{
            localRoot = $txtRoot.Text.Trim()
            servers = $script:EditServers
            services = @($script:EditServices)
            groups = @($script:EditGroups)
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

# ---------------- 界面 ----------------

function New-ToolbarButton {
    param([string]$Text, [int]$Width)
    $btn = New-Object System.Windows.Forms.Button
    $btn.Text = $Text
    $btn.Width = $Width
    $btn.Height = 30
    $btn.Margin = New-Object System.Windows.Forms.Padding(4, 4, 4, 4)
    return $btn
}

$form = New-Object System.Windows.Forms.Form
$form.Text = '日志抓取面板'
$form.Size = New-Object System.Drawing.Size(1040, 560)
$form.MinimumSize = New-Object System.Drawing.Size(800, 400)
$form.StartPosition = 'CenterScreen'

$root = New-Object System.Windows.Forms.TableLayoutPanel
$root.Dock = 'Fill'
$root.ColumnCount = 1
$root.RowCount = 3
[void]$root.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 52)))
[void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 26)))

$treeView = New-Object System.Windows.Forms.TreeView
$treeView.Dock = 'Fill'
$treeView.CheckBoxes = $true
$treeView.FullRowSelect = $true
$treeView.HideSelection = $false
$treeView.ShowLines = $true
$treeView.ShowRootLines = $true
$treeView.ShowNodeToolTips = $true
$treeView.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

$script:SuppressCheck = $false
$script:ItemBase = @{}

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

$bottom = New-Object System.Windows.Forms.FlowLayoutPanel
$bottom.Dock = 'Fill'
$bottom.FlowDirection = 'LeftToRight'
$bottom.WrapContents = $false
$bottom.Padding = New-Object System.Windows.Forms.Padding(8, 8, 8, 8)

$btnToggle    = New-ToolbarButton '开始' 90
$btnEdit      = New-ToolbarButton '编辑配置' 100
$btnOpen      = New-ToolbarButton '打开日志目录' 120
$btnLog       = New-ToolbarButton '本工具日志' 110

$lblMsg = New-Object System.Windows.Forms.Label
$lblMsg.Dock = 'Fill'
$lblMsg.TextAlign = 'MiddleLeft'
$lblMsg.Padding = New-Object System.Windows.Forms.Padding(12, 0, 0, 0)
$lblMsg.ForeColor = [System.Drawing.Color]::DimGray

$bottom.Controls.Add($btnToggle)
$bottom.Controls.Add($btnEdit)
$bottom.Controls.Add($btnOpen)
$bottom.Controls.Add($btnLog)

$root.Controls.Add($treeView, 0, 0)
$root.Controls.Add($bottom, 0, 1)
$root.Controls.Add($lblMsg, 0, 2)
$form.Controls.Add($root)

$btnToggle.Add_Click({
    if ($script:Running.Count -gt 0) { Stop-Capture } else { Start-Capture }
})

$btnEdit.Add_Click({
    if ($null -eq $script:Config) {
        [void][System.Windows.Forms.MessageBox]::Show('请先加载配置。', '提示', 'OK', 'Information')
        return
    }
    if ($script:Running.Count -gt 0) {
        [void][System.Windows.Forms.MessageBox]::Show('请先点击「停止」再编辑配置。', '提示', 'OK', 'Information')
        return
    }
    if (Show-ConfigEditor) {
        [void](Load-Config)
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
$timer.Add_Tick({ Refresh-Status })

$form.Add_Shown({
    Invoke-LogRotate -Path $script:ConsoleLog
    Write-Log 'INFO' ('日志策略：maxSizeMB=' + $script:LogOpt['maxSizeMB'] + ' maxFiles=' + $script:LogOpt['maxFiles'] + ' appLog=' + $script:LogFile)
    if (Load-Config) { Refresh-Status }
    $timer.Start()
})

$form.Add_FormClosing({
    $timer.Stop()
    Stop-Capture
})

[void]$form.ShowDialog()
