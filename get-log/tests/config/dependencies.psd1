# 自动化测试依赖清单（get-log/tests）
# 校验/安装：  .\get-log\tests\bin\Install-TestDependencies.ps1
# 运行测试：    Invoke-Pester -Path .\get-log\tests
@{
    PowerShell = @{
        MinimumVersion = '5.1'
    }

    Modules = @(
        @{ Name = 'NuGet';  Type = 'PackageProvider'; MinimumVersion = '2.8.5.201'; Scope = 'CurrentUser' }
        @{ Name = 'Pester'; Type = 'Module';          MinimumVersion = '5.0.0';     Scope = 'CurrentUser' }
    )

    # 可选：静态代码检查，不影响测试运行
    OptionalModules = @(
        @{ Name = 'PSScriptAnalyzer'; MinimumVersion = '1.20.0' }
    )

    # 系统依赖：仅手动抓取日志/抓包时需要；自动化测试用 tests/stubs/ssh-stub.ps1，无需真实 ssh
    SystemDependencies = @(
        @{ Name = 'OpenSSH Client'; Required = $false; Note = '手动运行时需要 ssh.exe / scp.exe' }
    )
}
