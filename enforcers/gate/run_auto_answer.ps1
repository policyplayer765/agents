# Auto-answer enforcer restart-on-crash loop. Stop: create D:\gate_bench\gate\state\STOP_AUTO_ANSWER
$ErrorActionPreference = 'Continue'
$env:PYTHONDONTWRITEBYTECODE = '1'; $env:TEMP = 'D:\gate_bench\tmp'; $env:TMP = 'D:\gate_bench\tmp'; $env:PYTHONUNBUFFERED = '1'
$G = 'D:\gate_bench\gate'; $log = "$G\logs\auto_answer_loop.log"
New-Item -ItemType Directory -Path "$G\logs","$G\state" -Force | Out-Null
Set-Content "$G\state\auto_answer_loop.pid" $PID
if (Test-Path "$G\state\STOP_AUTO_ANSWER") {
  Add-Content $log ("{0} STOP_AUTO_ANSWER present; not starting. Only the Enforcers page enable action removes it." -f (Get-Date).ToString('o'))
  exit 0
}
while (-not (Test-Path "$G\state\STOP_AUTO_ANSWER")) {
  $ts = (Get-Date).ToString('yyyyMMdd_HHmmss')
  $p = Start-Process -FilePath 'C:/Users/USER\miniconda3\python.exe' -ArgumentList @("`"$G\auto_answer_watcher.py`"",'run','--config',"`"$G\config.json`"") `
       -WindowStyle Hidden -PassThru -RedirectStandardOutput "$G\logs\auto_answer_$ts.out.log" -RedirectStandardError "$G\logs\auto_answer_$ts.err.log"
  Add-Content $log ("{0} started auto_answer_watcher pid {1}" -f (Get-Date).ToString('o'), $p.Id)
  Set-Content "$G\state\auto_answer.pid" $p.Id
  $p.WaitForExit()
  Add-Content $log ("{0} auto_answer_watcher pid {1} exited code {2}" -f (Get-Date).ToString('o'), $p.Id, $p.ExitCode)
  Start-Sleep -Seconds 5
}
Add-Content $log ("{0} STOP_AUTO_ANSWER present, loop exiting" -f (Get-Date).ToString('o'))
