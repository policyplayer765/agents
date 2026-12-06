# AGENTS.md enforcer restart-on-crash loop (same pattern as run_gate.ps1). Suggestions only.
# Stop: create D:\gate_bench\enforcer\state\STOP_ENFORCER (python exits at its next check; the loop then exits).
$ErrorActionPreference = 'Continue'
$env:PYTHONDONTWRITEBYTECODE = '1'; $env:TEMP = 'D:\gate_bench\tmp'; $env:TMP = 'D:\gate_bench\tmp'; $env:PYTHONUNBUFFERED = '1'
$E = 'D:\gate_bench\enforcer'; $log = "$E\logs\enforcer_loop.log"
Set-Content "$E\state\enforcer_loop.pid" $PID
while (-not (Test-Path "$E\state\STOP_ENFORCER")) {
  $ts = (Get-Date).ToString('yyyyMMdd_HHmmss')
  $p = Start-Process -FilePath 'C:/Users/USER\miniconda3/envs/agents\python.exe' -ArgumentList @("`"$E\enforcer.py`"",'run','--config',"`"$E\config.json`"") `
       -WindowStyle Hidden -PassThru -RedirectStandardOutput "$E\logs\enforcer_$ts.out.log" -RedirectStandardError "$E\logs\enforcer_$ts.err.log"
  Add-Content $log ("{0} started enforcer pid {1}" -f (Get-Date).ToString('o'), $p.Id)
  $p.WaitForExit()
  Add-Content $log ("{0} enforcer pid {1} exited code {2}" -f (Get-Date).ToString('o'), $p.Id, $p.ExitCode)
  Start-Sleep -Seconds 10
}
Add-Content $log ("{0} STOP_ENFORCER present, loop exiting" -f (Get-Date).ToString('o'))