﻿# Get-Log.ps1 单元测试（Pester 5/6 语法）
BeforeAll {
    . (Join-Path $PSScriptRoot '..\..\bin\Get-Log.ps1')

    $script:TestLocalRoot = 'C:\logs'
    $script:TestGroupRoot = $script:TestLocalRoot + '\g1'
    $script:TestSrvName   = '10'
    $script:TestSrvHost   = '192.168.31.10'

    function New-TestConfig {
        return @{
            localRoot = $script:TestLocalRoot
            capture   = @{ remoteDir = $script:DefaultRemoteDir; iface = 'any'; filter = '' }
            servers   = @{
                'srv-1' = @{ name = $script:TestSrvName; host = $script:TestSrvHost; user = 'root'; port = 22; auth = 'key'; password = '' }
            }
            services  = @(
                @{ id = 'svc-1'; name = 'demo'; path = '/tmp/demo.log' }
            )
            groups    = @(
                @{ id = 'grp-1'; name = 'G1'; root = $script:TestGroupRoot; bindings = @(
                    @{ service = 'svc-1'; server = 'srv-1'; output = 'demo_{time}.log' }
                ) }
            )
        }
    }
}

Describe 'Resolve-Template' {
    It '替换 service 与 server 占位符' {
        Resolve-Template 'x-{service}-{server}' 'a' 'b' | Should -Be 'x-a-b'
    }
    It '替换 date 与 time 占位符' {
        Resolve-Template '/r/{date}/{time}' '' '' | Should -Match '^/r/\d{8}/\d{6}$'
    }
    It '空输入返回空串' {
        Resolve-Template '' 'a' 'b' | Should -Be ''
    }
}

Describe 'Resolve-OutputFile' {
    It 'output 为空时使用默认模板' {
        Resolve-OutputFile -Binding @{} -ServiceName 'demo' -ServerName $script:TestSrvName | Should -Match ("^demo_" + $script:TestSrvName + "_\d{6}\.log$")
    }
    It '无扩展名时补 .log' {
        Resolve-OutputFile -Binding @{ output = 'abc' } -ServiceName 's' -ServerName 'h' | Should -Be 'abc.log'
    }
    It '保留显式扩展名' {
        Resolve-OutputFile -Binding @{ output = 'upper.log' } -ServiceName 's' -ServerName 'h' | Should -Be 'upper.log'
    }
}

Describe 'Normalize-Config' {
    It '规范化认证方式、id、绑定与抓包默认值' {
        $cfg = @{
            localRoot = 'C:\t'
            servers   = @{
                's1' = @{ name = 'n1'; auth = ''; password = '' }
                's2' = @{ name = 'n2'; auth = ''; password = 'pw' }
            }
            services  = @(@{ id = ''; name = 'a'; path = '/a.log' }, @{ id = ''; name = 'b'; path = '/b.log' })
            groups    = @(@{ id = ''; name = ''; bindings = @(@{ service = 'x'; server = 'y' }, @{ service = 'x'; server = 'y' }) })
            capture   = @{}
        }
        Normalize-Config $cfg

        $cfg['servers']['s1']['auth'] | Should -Be 'key'
        $cfg['servers']['s2']['auth'] | Should -Be 'password'
        @($cfg['services'])[0]['id'] | Should -Be 'svc-1'
        @($cfg['services'])[1]['id'] | Should -Be 'svc-2'
        @(@($cfg['groups'])[0]['bindings']).Count | Should -Be 1
        $cfg['capture']['remoteDir'] | Should -Be $script:DefaultRemoteDir
    }
}

Describe 'Test-Config' {
    It '合法配置无问题' {
        @(Test-Config (New-TestConfig)).Count | Should -Be 0
    }
    It '引用未定义服务器时报错' {
        $cfg = New-TestConfig
        $cfg['groups'][0]['bindings'][0]['server'] = 'srv-x'
        ((Test-Config $cfg) -join ';') | Should -Match 'srv-x'
    }
    It '缺少 localRoot 时报错' {
        $cfg = New-TestConfig
        $cfg['localRoot'] = ''
        ((Test-Config $cfg) -join ';') | Should -Match 'localRoot'
    }
}

Describe 'Build-SshArgumentLine' {
    It '密钥登录使用 BatchMode，含端口、目标与远端 tail 命令' {
        $line = Build-SshArgumentLine -Svc @{ path = '/tmp/a.log' } -Srv @{ auth = 'key'; host = '192.168.31.11'; user = 'root'; port = 2222 }
        $line | Should -Match 'BatchMode=yes'
        $line | Should -Match '-p 2222'
        $line | Should -Match 'root@192\.168\.31\.11'
        $line | Should -Match "exec tail -F '/tmp/a\.log'"
    }
    It '密码登录使用密码提示且不用 BatchMode' {
        $line = Build-SshArgumentLine -Svc @{ path = '/a.log' } -Srv @{ auth = 'password'; password = 'pw'; host = 'h'; user = 'u' }
        $line | Should -Match 'NumberOfPasswordPrompts=1'
        $line | Should -Not -Match 'BatchMode=yes'
    }
    It '远端路径中的单引号被转义' {
        $line = Build-SshArgumentLine -Svc @{ path = "/tmp/a'b.log" } -Srv @{ auth = 'key'; host = 'h'; user = 'u' }
        $line.Contains("a'\''b.log") | Should -BeTrue
    }
}

Describe 'Get-CaptureTargets' {
    It '解析出名称、根目录与日志文件' {
        $t = @(Get-CaptureTargets -Cfg (New-TestConfig) -Keys @('grp-1|svc-1|srv-1'))
        $t.Count | Should -Be 1
        $t[0].Key | Should -Be 'grp-1|svc-1|srv-1'
        $t[0].ServiceName | Should -Be 'demo'
        $t[0].ServerName | Should -Be $script:TestSrvName
        $t[0].LogDir | Should -Be $script:TestGroupRoot
        $t[0].LogFile | Should -Be (Join-Path $script:TestGroupRoot $t[0].OutFile)
    }
    It '跳过未知引用与非法 key' {
        $t = @(Get-CaptureTargets -Cfg (New-TestConfig) -Keys @('grp-1|svc-1|srv-x', 'bad-key'))
        $t.Count | Should -Be 0
    }
}

Describe 'Format-ByteSize' {
    It '格式化字节' { Format-ByteSize 512 | Should -Be '512 B' }
    It '格式化 KB' { Format-ByteSize 2048 | Should -Be '2 KB' }
    It '格式化 MB' { Format-ByteSize 1048576 | Should -Be '1.0 MB' }
    It '格式化 GB' { Format-ByteSize 1073741824 | Should -Be '1.0 GB' }
}

Describe 'Start-CaptureProcess' {
    It '启动进程并把标准输出重定向到日志文件' {
        $out = Join-Path $env:TEMP ('getlog_test_' + [guid]::NewGuid().ToString('N') + '.log')
        try {
            $p = Start-CaptureProcess -SshPath $env:ComSpec -ArgumentLine '/c echo hello' -LogFile $out
            [void]$p.WaitForExit(5000)
            $p.HasExited | Should -BeTrue
            (Get-Content -LiteralPath $out -Raw) | Should -Match 'hello'
        } finally {
            Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe 'ConvertTo-Psd1Text' {
    It '经 Import-PowerShellDataFile 往返，含带引号的值' {
        $cfg = New-TestConfig
        $cfg['servers']['srv-1']['auth'] = 'password'
        $cfg['servers']['srv-1']['password'] = "p'w"
        $text = ConvertTo-Psd1Text $cfg
        $tmp = Join-Path $env:TEMP ('getlog_cfg_' + [guid]::NewGuid().ToString('N') + '.psd1')
        [IO.File]::WriteAllText($tmp, $text, (New-Object System.Text.UTF8Encoding($true)))
        try {
            $loaded = Import-PowerShellDataFile -LiteralPath $tmp
            $loaded['localRoot'] | Should -Be $script:TestLocalRoot
            $loaded['servers']['srv-1']['password'] | Should -Be "p'w"
        } finally {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
    }
}
