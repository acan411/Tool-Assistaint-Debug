' Start the log panel without any console window.
Option Explicit
Dim fso, sh, root, ps1, logf, q, cmd, ts, f

Set fso = CreateObject("Scripting.FileSystemObject")
root = fso.GetParentFolderName(WScript.ScriptFullName)

If Not fso.FolderExists(root & "\logs") Then fso.CreateFolder root & "\logs"

ts = Now
Set f = fso.OpenTextFile(root & "\logs\console.log", 8, True)
f.WriteLine ""
f.WriteLine "==================== " & Right("0" & Hour(ts), 2) & ":" & Right("0" & Minute(ts), 2) & ":" & Right("0" & Second(ts), 2) & " START ===================="
f.Close

ps1 = root & "\bin\Get-Log.ps1"
logf = root & "\logs\console.log"
q = Chr(34)
cmd = "cmd /c powershell -NoProfile -ExecutionPolicy Bypass -File " & q & ps1 & q & " 2>>" & q & logf & q

Set sh = CreateObject("WScript.Shell")
sh.CurrentDirectory = root
sh.Run cmd, 0, False
