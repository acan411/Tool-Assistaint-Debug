# 假 ssh 桩：持续输出，模拟远端 tail -F；被 Stop-Process 结束即退出
$i = 0
while ($true) {
    $i++
    Write-Output ('[FAKE] {0:HH:mm:ss} line {1}' -f (Get-Date), $i)
    [Console]::Out.Flush()
    Start-Sleep -Milliseconds 300
}
