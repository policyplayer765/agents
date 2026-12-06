# Shared enforcer learning loop (gate\enforcer_learning.py), restart-on-crash. Stop: create D:\gate_bench\gate\state\STOP_LEARNING
# 2026-11-30: one self-healing correction loop for every enforcer. The stop file is respected (never removed here).
$ErrorActionPreference = 'Continue'
$env:PYTHONDONTWRITEBYTECODE = '1'; $env:TEMP = 'D:\gate_bench\tmp'; $env:TMP = 'D:\gate_bench\tmp'; $env:PYTHONUNBUFFERED = '1'
$G = 'D:\gate_bench\gate'; $log = "$G\logs\enforcer_learning_loop.log"
New-Item -ItemType Directory -Path "$G\logs","$G\state" -Force | Out-Null
Set-Content "$G\state\enforcer_learning_loop.pid" $PID
while (-not (Test-Path "$G\state\STOP_LEARNING")) {
  $ts = (Get-Date).ToString('yyyyMMdd_HHmmss')
  $p = Start-Process -FilePath 'C:/Users/USER\miniconda3\python.exe' -ArgumentList @("`"$G\enforcer_learning.py`"",'run') `
       -WindowStyle Hidden -PassThru -RedirectStandardOutput "$G\logs\enforcer_learning_$ts.out.log" -RedirectStandardError "$G\logs\enforcer_learning_$ts.err.log"
  Add-Content $log ("{0} started enforcer_learning pid {1}" -f (Get-Date).ToString('o'), $p.Id)
  Set-Content "$G\state\enforcer_learning.pid" $p.Id
  $p.WaitForExit()
  Add-Content $log ("{0} enforcer_learning pid {1} exited code {2}" -f (Get-Date).ToString('o'), $p.Id, $p.ExitCode)
  Start-Sleep -Seconds 5
}
Add-Content $log ("{0} STOP_LEARNING present, loop exiting" -f (Get-Date).ToString('o'))
