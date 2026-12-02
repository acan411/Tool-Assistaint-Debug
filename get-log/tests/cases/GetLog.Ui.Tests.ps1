# 主界面冒烟：启动后应出现主窗口（无桌面的环境自动跳过）
Describe '主界面冒烟' {
    It '启动后出现主窗口并可关闭' -Skip:(-not [Environment]::UserInteractive) {
        $exe = (Get-Process -Id $PID).Path
        $main = Join-Path $PSScriptRoot '..\..\bin\Get-Log.ps1'
        $proc = Start-Process -FilePath $exe `
            -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $main -PassThru
        try {
            $deadline = (Get-Date).AddSeconds(20)
            do {
                Start-Sleep -Milliseconds 300
                $proc.Refresh()
            } while (-not $proc.HasExited -and $proc.MainWindowHandle -eq 0 -and (Get-Date) -lt $deadline)

            $proc.HasExited | Should -BeFalse
            $proc.MainWindowTitle | Should -Be '日志抓取面板'
        } finally {
            if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }
        }
    }
}
