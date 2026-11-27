' ????????????????? / ?????
Option Explicit
Dim fso, sh, root, ps1, logf, q, cmd

Set fso = CreateObject("Scripting.FileSystemObject")
root = fso.GetParentFolderName(fso.GetParentFolderName(WScript.ScriptFullName))
ps1 = root & "\bin\Get-Log.ps1"
logf = root & "\logs\console.log"

q = Chr(34)
cmd = "cmd /c powershell -NoProfile -ExecutionPolicy Bypass -File " & q & ps1 & q & " 2>>" & q & logf & q

Set sh = CreateObject("WScript.Shell")
sh.CurrentDirectory = root
sh.Run cmd, 0, False
