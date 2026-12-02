#Requires -Version 5.1
<#
  按 dependencies.psd1 校验并安装自动化测试依赖（幂等）。
  用法：  .\Install-TestDependencies.ps1
  说明：  非管理员环境必须使用 -Scope CurrentUser（脚本已默认）。
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$manifestPath = Join-Path $PSScriptRoot '..\config\dependencies.psd1'
$manifest = Import-PowerShellDataFile -LiteralPath $manifestPath

function Test-VersionAtLeast {
    param([string]$Current, [string]$Minimum)
    try { return ([version]$Current -ge [version]$Minimum) } catch { return $false }
}

# 1. PowerShell 版本
$minPs = [string]$manifest.PowerShell.MinimumVersion
if ($PSVersionTable.PSVersion -lt [version]$minPs) {
    throw "需要 PowerShell $minPs 或更高，当前为 $($PSVersionTable.PSVersion)。"
}
Write-Host "[OK] PowerShell $($PSVersionTable.PSVersion)"

# 2. 包提供程序（NuGet）
foreach ($pp in @($manifest.Modules | Where-Object { [string]$_['Type'] -eq 'PackageProvider' })) {
    $name = [string]$pp['Name']
    $minVer = [string]$pp['MinimumVersion']
    $scope = [string]$pp['Scope']
    if ([string]::IsNullOrEmpty($scope)) { $scope = 'CurrentUser' }

    $installed = Get-PackageProvider -Name $name -ErrorAction SilentlyContinue
    if ($null -ne $installed -and (Test-VersionAtLeast ([string]$installed.Version) $minVer)) {
        Write-Host "[OK] $name $($installed.Version)"
        continue
    }
    Write-Host "[..] 安装 $name >= $minVer"
    Install-PackageProvider -Name $name -MinimumVersion $minVer -Force -Scope $scope -Confirm:$false
    Write-Host "[OK] $name 已安装"
}

# 3. 模块
foreach ($m in @($manifest.Modules | Where-Object { [string]$_['Type'] -ne 'PackageProvider' })) {
    $name = [string]$m['Name']
    $minVer = [string]$m['MinimumVersion']
    $scope = [string]$m['Scope']
    if ([string]::IsNullOrEmpty($scope)) { $scope = 'CurrentUser' }

    $installed = Get-Module -ListAvailable -Name $name |
        Sort-Object Version -Descending | Select-Object -First 1
    if ($null -ne $installed -and (Test-VersionAtLeast ([string]$installed.Version) $minVer)) {
        Write-Host "[OK] $name $($installed.Version)"
        continue
    }
    Write-Host "[..] 安装 $name >= $minVer"
    Install-Module -Name $name -MinimumVersion $minVer -Scope $scope -Force -SkipPublisherCheck -AllowClobber -Confirm:$false
    Write-Host "[OK] $name 已安装"
}

Write-Host ''
Write-Host '依赖已就绪，运行测试：'
Write-Host '  Import-Module Pester'
Write-Host ('  Invoke-Pester -Path ''' + (Split-Path -Parent $PSScriptRoot) + '''')
