# Mail self-heal daemon restart-on-crash loop. Stop: create D:\gate_bench\gate\state\STOP_HEAL.
$ErrorActionPreference = 'Continue'
$env:PYTHONDONTWRITEBYTECODE = '1'; $env:TEMP = 'D:\gate_bench\tmp'; $env:TMP = 'D:\gate_bench\tmp'; $env:PYTHONUNBUFFERED = '1'
$G = 'D:\gate_bench\gate'; $log = "$G\logs\heal_loop.log"
Set-Content "$G\state\heal_loop.pid" $PID
New-Item -ItemType Directory -Path "$G\logs","$G\state" -Force | Out-Null
while (-not (Test-Path "$G\state\STOP_HEAL")) {
  $ts = (Get-Date).ToString('yyyyMMdd_HHmmss')
  $p = Start-Process -FilePath 'C:/Users/USER\miniconda3\python.exe' -ArgumentList @("`"$G\mail_self_heal.py`"",'run','--config',"`"$G\config.json`"") `
       -WindowStyle Hidden -PassThru -RedirectStandardOutput "$G\logs\heal_$ts.out.log" -RedirectStandardError "$G\logs\heal_$ts.err.log"
  Add-Content $log ("{0} started mail_self_heal pid {1}" -f (Get-Date).ToString('o'), $p.Id)
  $p.WaitForExit()
  Add-Content $log ("{0} mail_self_heal pid {1} exited code {2}" -f (Get-Date).ToString('o'), $p.Id, $p.ExitCode)
  Start-Sleep -Seconds 5
}
Add-Content $log ("{0} STOP_HEAL present, loop exiting" -f (Get-Date).ToString('o'))
