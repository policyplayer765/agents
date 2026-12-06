# Start exactly ONE enforcer loop, but NEVER clear Satoshi's off switch.
# If state\STOP_ENFORCER exists, exit without starting. Only the Enforcers page enable action removes it.
$ErrorActionPreference = "Continue"
$s = "D:\gate_bench\enforcer\state"
$E = "D:\gate_bench\enforcer"
New-Item -ItemType Directory -Force -Path $s | Out-Null
if (Test-Path "$s\STOP_ENFORCER") {
  "STOP_ENFORCER present; not starting. Only the Enforcers page enable action removes it."
  exit 0
}
# Bounce a running copy (no stop file): kill only enforcer.py so run_enforcer.ps1 restarts it.
# If the loop is not running, start it. Never create or delete STOP_ENFORCER.
Get-CimInstance Win32_Process -Filter "Name='python.exe'" | Where-Object { $_.CommandLine -match 'enforcer\enforcer\.py|enforcer\.py' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Start-Sleep 1
$loop = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -match 'run_enforcer\.ps1' } | Select-Object -First 1
if ($loop) {
  "run_enforcer.ps1 already running pid=$($loop.ProcessId); bounced enforcer.py only"
  exit 0
}
Remove-Item "$s\enforcer.lock", "$s\enforcer.pid" -ErrorAction SilentlyContinue
$r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$E\run_enforcer.ps1`""; CurrentDirectory = $E }
"run_enforcer.ps1 pid=$($r.ProcessId) rc=$($r.ReturnValue)"
