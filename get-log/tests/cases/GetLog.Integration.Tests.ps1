﻿# 全链路集成测试：Invoke-CaptureStart -> 假 ssh -> Invoke-CaptureStop
BeforeAll {
    . (Join-Path $PSScriptRoot '..\..\bin\Get-Log.ps1')

    $script:TestSrvName = '10'
    $script:TestSrvHost = '192.168.31.10'
}

Describe '抓取全链路（假 ssh）' {
    BeforeEach {
        $script:outDir  = Join-Path $env:TEMP ('getlog_it_' + [guid]::NewGuid().ToString('N'))
        $script:stub    = Join-Path $PSScriptRoot '..\stubs\ssh-stub.ps1'
        $script:psExe   = (Get-Process -Id $PID).Path
        $script:running = @{}
        $script:cfg = @{
            localRoot = $script:outDir
            capture   = @{ remoteDir = $script:DefaultRemoteDir; iface = 'any'; filter = '' }
            servers   = @{ 'srv-1' = @{ name = $script:TestSrvName; host = $script:TestSrvHost; user = 'root'; port = 22; auth = 'key'; password = '' } }
            services  = @(@{ id = 'svc-1'; name = 'demo'; path = '/tmp/demo.log' })
            groups    = @(@{ id = 'grp-1'; name = 'G1'; root = $script:outDir; bindings = @(@{ service = 'svc-1'; server = 'srv-1'; output = 'demo_{time}.log' }) })
        }

        Mock Start-CaptureProcess {
            param($SshPath, $ArgumentLine, $LogFile)
            Start-Process -FilePath $script:psExe `
                -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + $script:stub + '"') `
                -RedirectStandardOutput $LogFile -RedirectStandardError 'NUL' -NoNewWindow -PassThru
        }
    }

    AfterEach {
        if ($script:running.Count -gt 0) { [void](Invoke-CaptureStop -Running $script:running) }
        Remove-Item -LiteralPath $script:outDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It '启动后持续输出，停止后进程退出' {
        $result = Invoke-CaptureStart -Cfg $script:cfg -Keys @('grp-1|svc-1|srv-1') -SshPath 'fake-ssh' -Running $script:running

        $result.Started | Should -Be 1
        $result.Problems.Count | Should -Be 0
        $result.SyncServers | Should -Contain 'srv-1'
        $script:running.Count | Should -Be 1
        Should -Invoke Start-CaptureProcess -Times 1 -Exactly -ParameterFilter { $SshPath -eq 'fake-ssh' }

        Start-Sleep -Milliseconds 1500
        $logs = @(Get-ChildItem -LiteralPath $script:outDir -Filter '*.log' -ErrorAction SilentlyContinue)
        $logs.Count | Should -Be 1
        (Get-Content -LiteralPath $logs[0].FullName -Raw -ErrorAction SilentlyContinue) | Should -Match '\[FAKE\]'

        $proc = $script:running['grp-1|svc-1|srv-1'].Proc
        $stopped = Invoke-CaptureStop -Running $script:running

        $stopped | Should -Be 1
        $script:running.Count | Should -Be 0
        Start-Sleep -Milliseconds 400
        $proc.Refresh()
        $proc.HasExited | Should -BeTrue
    }

    It '启动失败时收集问题而不抛异常' {
        Mock Start-CaptureProcess { throw 'boom' }
        $result = Invoke-CaptureStart -Cfg $script:cfg -Keys @('grp-1|svc-1|srv-1') -SshPath 'fake-ssh' -Running $script:running

        $result.Started | Should -Be 0
        $result.Problems.Count | Should -Be 1
        $script:running.Count | Should -Be 0
    }
}
