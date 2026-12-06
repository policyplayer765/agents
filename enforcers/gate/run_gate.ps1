# Mail gate daemon restart-on-crash loop. Stop: create D:\gate_bench\gate\state\STOP_GATE, then stop the PID in state\gate.pid.
$ErrorActionPreference = 'Continue'
$env:PYTHONDONTWRITEBYTECODE = '1'; $env:TEMP = 'D:\gate_bench\tmp'; $env:TMP = 'D:\gate_bench\tmp'; $env:PYTHONUNBUFFERED = '1'
$G = 'D:\gate_bench\gate'; $log = "$G\logs\gate_loop.log"
Set-Content "$G\state\gate_loop.pid" $PID
while (-not (Test-Path "$G\state\STOP_GATE")) {
  $ts = (Get-Date).ToString('yyyyMMdd_HHmmss')
  $p = Start-Process -FilePath 'C:/Users/USER\miniconda3\python.exe' -ArgumentList @("`"$G\gate_daemon.py`"",'run','--config',"`"$G\config.json`"") `
       -WindowStyle Hidden -PassThru -RedirectStandardOutput "$G\logs\gate_$ts.out.log" -RedirectStandardError "$G\logs\gate_$ts.err.log"
  Add-Content $log ("{0} started gate_daemon pid {1}" -f (Get-Date).ToString('o'), $p.Id)
  $p.WaitForExit()
  Add-Content $log ("{0} gate_daemon pid {1} exited code {2}" -f (Get-Date).ToString('o'), $p.Id, $p.ExitCode)
  Start-Sleep -Seconds 5
}
Add-Content $log ("{0} STOP_GATE present, loop exiting" -f (Get-Date).ToString('o'))
