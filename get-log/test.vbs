' Start the automated test UI without any console window.
Option Explicit
Dim fso, sh, root, logDir, ps1, logf, q, cmd, ts, f

Set fso = CreateObject("Scripting.FileSystemObject")
root = fso.GetParentFolderName(WScript.ScriptFullName)

logDir = root & "\tests\logs"
If Not fso.FolderExists(logDir) Then fso.CreateFolder logDir

ts = Now
Set f = fso.OpenTextFile(logDir & "\console.log", 8, True)
f.WriteLine ""
f.WriteLine "==================== " & Right("0" & Hour(ts), 2) & ":" & Right("0" & Minute(ts), 2) & ":" & Right("0" & Second(ts), 2) & " START ===================="
f.Close

ps1 = root & "\tests\bin\Run-Tests.ps1"
logf = logDir & "\console.log"
q = Chr(34)
cmd = "cmd /c powershell -NoProfile -ExecutionPolicy Bypass -File " & q & ps1 & q & " 2>>" & q & logf & q

Set sh = CreateObject("WScript.Shell")
sh.CurrentDirectory = root
sh.Run cmd, 0, False
