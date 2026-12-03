﻿# 抓包链路构造层测试（不需要真实 ssh）
BeforeAll {
    . (Join-Path $PSScriptRoot '..\..\bin\Get-Log.ps1')

    $script:RemoteDir  = $script:DefaultRemoteDir
    $script:SrvName    = '10'
    $script:SrvHost    = '192.168.31.10'
    $script:RemotePcap = $script:RemoteDir + '/' + $script:SrvName + '.pcap'
    $script:RemotePid  = $script:RemoteDir + '/' + $script:SrvName + '.pid'
    $script:LocalPcap  = 'C:\logs\pcap\' + $script:SrvName + '.pcap'
}

Describe 'New-PcapStartScript' {
    It '生成 tcpdump 启动脚本' {
        $s = New-PcapStartScript -RemoteDir $script:RemoteDir -Iface 'eth0' -Filter '' `
            -RemotePath $script:RemotePcap -RemotePidPath $script:RemotePid
        $s | Should -Match ("mkdir -p '" + [regex]::Escape($script:RemoteDir) + "'")
        $s | Should -Match ("tcpdump -i 'eth0' -s 0 -U -w '" + [regex]::Escape($script:RemotePcap) + "'")
        $s | Should -Match ("echo \`$TP > '" + [regex]::Escape($script:RemotePid) + "'")
        $s | Should -Match 'trap "kill -INT'
    }
    It '附加过滤表达式并转义单引号' {
        $s = New-PcapStartScript -RemoteDir '/tmp' -Iface 'any' -Filter "port 12345 and host a'b" `
            -RemotePath "/tmp/x'y.pcap" -RemotePidPath '/tmp/x.pid'
        $s | Should -Match "'port 12345 and host a'\\''b'"
        $s | Should -Match "/tmp/x'\\''y\.pcap"
    }
}

Describe 'New-PcapStopScript' {
    It '含优雅结束、兜底与取文件大小' {
        $s = New-PcapStopScript -RemotePath $script:RemotePcap -RemotePidPath $script:RemotePid
        $s | Should -Match ("PIDF='" + [regex]::Escape($script:RemotePid) + "'")
        $s | Should -Match 'kill -INT'
        $s | Should -Match 'kill -9'
        $s | Should -Match ("stat -c %s '" + [regex]::Escape($script:RemotePcap) + "'")
        $s | Should -Match 'pgrep -f'
    }
}

Describe 'Build-PcapDownloadArgs' {
    It '包含端口、远端路径与本地路径' {
        $line = Build-PcapDownloadArgs -Srv @{ host = $script:SrvHost; user = 'root'; port = 22; auth = 'key' } `
            -RemotePath $script:RemotePcap -LocalPath $script:LocalPcap
        $line | Should -Match '-P 22'
        $line | Should -Match ('root@' + [regex]::Escape($script:SrvHost) + ':' + [regex]::Escape($script:RemotePcap))
        $line | Should -Match ('"' + [regex]::Escape($script:LocalPcap) + '"')
    }
}

Describe 'Start-PcapDownload' {
    BeforeEach {
        Mock Start-Process { [pscustomobject]@{ Id = 4321 } }
        $script:local = Join-Path $env:TEMP ('pcap_' + [guid]::NewGuid().ToString('N') + '.pcap')
        $script:target = [pscustomobject]@{
            Entry      = [pscustomobject]@{ Name = $script:SrvName; LocalPath = $script:local; RemotePath = $script:RemotePcap }
            Srv        = @{ host = $script:SrvHost; user = 'root'; port = 22; auth = 'key'; password = '' }
            Size       = 100
            Stage      = 'pending'
            Row        = [pscustomobject]@{
                Bar   = [pscustomobject]@{ Style = ''; Value = 0; MarqueeAnimationSpeed = 0 }
                Label = [pscustomobject]@{ Text = '' }
            }
            ScpProc    = $null
            ScpErr     = ''
            FailReason = ''
        }
    }

    AfterEach {
        if (-not [string]::IsNullOrEmpty([string]$script:target.ScpErr)) {
            Remove-Item -LiteralPath $script:target.ScpErr -Force -ErrorAction SilentlyContinue
        }
        Remove-Item -LiteralPath $script:local -Force -ErrorAction SilentlyContinue
    }

    It '启动 scp 并进入 download 阶段' {
        $ok = Start-PcapDownload -Target $script:target -ScpExe ([pscustomobject]@{ Source = 'scp.exe' })
        $ok | Should -BeTrue
        $script:target.Stage | Should -Be 'download'
        $script:target.ScpProc.Id | Should -Be 4321
        $script:target.Row.Bar.Style | Should -Be 'Continuous'
        $script:target.Row.Label.Text | Should -Match '100 B'
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter {
            $FilePath -eq 'scp.exe' -and $ArgumentList -match ([regex]::Escape($script:SrvName) + '\.pcap')
        }
    }
}

Describe 'Invoke-PcapStopDownload 完整编排' {
    BeforeEach {
        $script:procSeq = 200
        Mock Start-Process {
            $script:procSeq++
            $arg = [string]$PesterBoundParameters['ArgumentList']
            $out = [string]$PesterBoundParameters['RedirectStandardOutput']
            if ($arg -match ' sh -s$') {
                if (-not [string]::IsNullOrEmpty($out) -and $out -ne 'NUL') {
                    [IO.File]::WriteAllText($out, '1024')
                }
            } elseif ($arg -match '"([^"]+)"\s*$') {
                $local = $matches[1]
                New-Item -ItemType File -Path $local -Force | Out-Null
                [IO.File]::WriteAllText($local, ('x' * 1024))
            }
            [pscustomobject]@{ Id = $script:procSeq; HasExited = $true }
        }
        $script:localPath = Join-Path $env:TEMP ('pcapfull_' + [guid]::NewGuid().ToString('N') + '.pcap')
        $script:entry = [pscustomobject]@{
            Name = $script:SrvName; Origin = 'cap'; LocalPath = $script:localPath
            RemotePath = $script:RemotePcap; RemotePidPath = $script:RemotePid
            Proc = [pscustomobject]@{ Id = 1; HasExited = $true }
            ErrFile = ''; StartScript = ''
        }
        $script:rc = @{ 's1' = $script:entry }
        $script:procs = New-Object System.Collections.Generic.List[object]
        $script:ticks = New-Object System.Collections.Generic.List[string]
        $script:target = [pscustomobject]@{
            Id = 's1'; Entry = $script:entry
            Srv = @{ host = $script:SrvHost; user = 'root'; port = 22; auth = 'key'; password = '' }
            Size = 0; LocalSize = 0; Stage = 'pending'
            KillStatProc = $null; KillStatErr = ''; SizeOut = ''
            Deadline = [datetime]::MinValue; ScpProc = $null; ScpErr = ''; FailReason = ''
            Row = [pscustomobject]@{
                Bar = [pscustomobject]@{ Style = ''; Value = 0; MarqueeAnimationSpeed = 0 }
                Label = [pscustomobject]@{ Text = '' }
            }
        }
    }

    AfterEach {
        Remove-Item -LiteralPath $script:localPath -Force -ErrorAction SilentlyContinue
        if (-not [string]::IsNullOrEmpty([string]$script:target.ScpErr)) { Remove-Item -LiteralPath $script:target.ScpErr -Force -ErrorAction SilentlyContinue }
        if (-not [string]::IsNullOrEmpty([string]$script:target.KillStatErr)) { Remove-Item -LiteralPath $script:target.KillStatErr -Force -ErrorAction SilentlyContinue }
    }

    It '结束抓包后下载完成' {
        $res = Invoke-PcapStopDownload -Targets @($script:target) -SshPath 'ssh.exe' -ScpPath 'scp.exe' `
            -RunningCap $script:rc -ScpProcs $script:procs `
            -IsCancelled { $false } -OnTick { param($d, $n) [void]$script:ticks.Add("$d/$n") }
        $res.Stopped | Should -Be 1
        $res.Failed.Count | Should -Be 0
        $res.Cancelled | Should -BeFalse
        $script:target.Stage | Should -Be 'done'
        (Get-Item -LiteralPath $script:localPath).Length | Should -Be 1024
        $script:rc.ContainsKey('s1') | Should -BeFalse
        $script:procs.Count | Should -Be 2
        $script:ticks.Count | Should -BeGreaterThan 0
    }

    It '取消时返回 Cancelled 且不产生文件' {
        $res = Invoke-PcapStopDownload -Targets @($script:target) -SshPath 'ssh.exe' -ScpPath 'scp.exe' `
            -RunningCap $script:rc -ScpProcs $script:procs -IsCancelled { $true }
        $res.Cancelled | Should -BeTrue
        $res.Stopped | Should -Be 0
        Test-Path -LiteralPath $script:localPath | Should -BeFalse
    }

    It '缺少 scp 时记为失败' {
        $res = Invoke-PcapStopDownload -Targets @($script:target) -SshPath 'ssh.exe' -ScpPath '' `
            -RunningCap $script:rc -ScpProcs $script:procs -IsCancelled { $false }
        $res.Stopped | Should -Be 0
        ($res.Failed -join ';') | Should -Match '未找到 ssh'
    }
}
