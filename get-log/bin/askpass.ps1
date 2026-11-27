# SSH_ASKPASS helper: prints the password from the LOGPASS environment variable.
# Invoked by ssh when password authentication is required.
$pwd = $env:LOGPASS
if ([string]::IsNullOrEmpty($pwd)) { exit 1 }
$bytes = [System.Text.Encoding]::UTF8.GetBytes($pwd)
$out = [System.Console]::OpenStandardOutput()
$out.Write($bytes, 0, $bytes.Length)
$out.Flush()
exit 0
