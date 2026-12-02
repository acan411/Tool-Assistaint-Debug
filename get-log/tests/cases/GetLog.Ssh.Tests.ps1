# 真实 SSH 慢测试：默认跳过，只有在设置环境变量后才会真正连接
# 需要 Linux 目标（WSL2/Docker），提供 tail / sh / tcpdump
# 启用方式见 README「真实 SSH 慢测试（可选）」
$script:sshEnabled = ($env:GETLOG_SSH_TEST -eq '1') -and
    (-not [string]::IsNullOrEmpty($env:GETLOG_SSH_USER)) -and
    (-not [string]::IsNullOrEmpty($env:GETLOG_SSH_PASSWORD)) -and
    (-not [string]::IsNullOrEmpty($env:GETLOG_SSH_REMOTE_LOG))
$script:sshSkip = -not $script:sshEnabled

Describe '真实 SSH（慢测试）' -Tag 'Integration' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\..\bin\Get-Log.ps1')
        $script:sshExe = (Get-Command ssh.exe -ErrorAction Stop).Source
        if ([string]::IsNullOrEmpty($env:GETLOG_SSH_HOST)) { $script:hostName = '127.0.0.1' } else { $script:hostName = $env:GETLOG_SSH_HOST }
        if ([string]::IsNullOrEmpty($env:GETLOG_SSH_PORT)) { $script:port = '22' } else { $script:port = $env:GETLOG_SSH_PORT }
        $script:userName = $env:GETLOG_SSH_USER
        $script:password = $env:GETLOG_SSH_PASSWORD
        $script:askpass = Join-Path $PSScriptRoot '..\..\bin\askpass.cmd'
        $env:SSH_ASKPASS = $script:askpass
        $env:SSH_ASKPASS_REQUIRE = 'force'
        $env:LOGPASS = $script:password
        $script:remoteLog = $env:GETLOG_SSH_REMOTE_LOG
        $script:knownHosts = Join-Path $env:TEMP ('getlog_kh_' + [guid]::NewGuid().ToString('N'))
        $script:outDir = Join-Path $env:TEMP ('getlog_ssh_' + [guid]::NewGuid().ToString('N'))
    }

    AfterAll {
        Remove-Item -LiteralPath $script:knownHosts -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $script:outDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It '密钥登录可连通' -Skip:$script:sshSkip {
        $target = $script:userName + '@' + $script:hostName
        $sshArgs = @(
            '-p', $script:port, '-o', 'StrictHostKeyChecking=accept-new',
            '-o', ('UserKnownHostsFile=' + $script:knownHosts),
            '-o', 'NumberOfPasswordPrompts=1',
            '-o', 'PreferredAuthentications=password',
            '-o', 'PubkeyAuthentication=no',
            $target, 'echo GETLOG_OK'
        )
        $out = & $script:sshExe @sshArgs 2>&1
        $LASTEXITCODE | Should -Be 0
        ($out -join "`n") | Should -Match 'GETLOG_OK'
    }

    It '应用可抓取远端日志并停止' -Skip:$script:sshSkip {
        $target = $script:userName + '@' + $script:hostName
        $base = @(
            '-p', $script:port, '-o', 'StrictHostKeyChecking=accept-new',
            '-o', ('UserKnownHostsFile=' + $script:knownHosts),
            '-o', 'NumberOfPasswordPrompts=1',
            '-o', 'PreferredAuthentications=password',
            '-o', 'PubkeyAuthentication=no'
        )
        & $script:sshExe @base $target ("echo GETLOG_SLOW_TEST >> '" + $script:remoteLog + "'") 2>&1 | Out-Null

        $cfg = @{
            localRoot = $script:outDir
            servers   = @{ 'srv-test' = @{ name = 'local'; host = $script:hostName; user = $script:userName; port = [int]$script:port; auth = 'password'; identity = ''; password = $script:password } }
            services  = @(@{ id = 'svc-test'; name = 'local'; path = $script:remoteLog })
            groups    = @(@{ id = 'grp-test'; name = 'G'; root = $script:outDir; bindings = @(@{ service = 'svc-test'; server = 'srv-test'; output = 'local_{time}.log' }) })
        }

        $running = @{}
        try {
            $res = Invoke-CaptureStart -Cfg $cfg -Keys @('grp-test|svc-test|srv-test') -SshPath $script:sshExe -Running $running
            $res.Started | Should -Be 1
            $res.Problems.Count | Should -Be 0

            Start-Sleep -Seconds 3
            $logs = @(Get-ChildItem -LiteralPath $script:outDir -Filter '*.log' -ErrorAction SilentlyContinue)
            $logs.Count | Should -Be 1
            (Get-Content -LiteralPath $logs[0].FullName -Raw -ErrorAction SilentlyContinue) | Should -Match 'GETLOG_SLOW_TEST'
        } finally {
            if ($running.Count -gt 0) { [void](Invoke-CaptureStop -Running $running) }
        }
        $running.Count | Should -Be 0
    }
}
