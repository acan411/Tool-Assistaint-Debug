#Requires -Version 5.1
<#
  自动化测试启动器（WinForms）
  子进程脚本：读取 JSON 配置后执行 Invoke-Pester，并把输出与结果写入文件。
#>
param([string]$ConfigFile)

$ErrorActionPreference = 'Continue'

if (-not (Test-Path -LiteralPath $ConfigFile)) { return }
$cfg = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
$paths = @($cfg.Paths)
$tag = [string]$cfg.Tag
$log = [string]$cfg.LogFile
$result = [string]$cfg.ResultFile

$global:__GetLogPesterResult = $null
& {
    Import-Module Pester -MinimumVersion 5.0
    $p = @{ Path = $paths; PassThru = $true; Output = 'Detailed' }
    if (-not [string]::IsNullOrEmpty($tag)) { $p['Tag'] = $tag }
    $global:__GetLogPesterResult = Invoke-Pester @p
} *>&1 | Out-File -LiteralPath $log -Encoding UTF8

$r = $global:__GetLogPesterResult
$summary = [ordered]@{ Passed = 0; Failed = 0; Skipped = 0 }
if ($null -ne $r) {
    $summary.Passed = [int]$r.PassedCount
    $summary.Failed = [int]$r.FailedCount
    $summary.Skipped = [int]$r.SkippedCount
}
$summary | ConvertTo-Json | Set-Content -LiteralPath $result -Encoding UTF8
