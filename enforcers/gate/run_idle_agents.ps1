# Idle-agents nudge daemon restart-on-crash loop. Stop: create D:\gate_bench\gate\state\STOP_IDLE_AGENTS
$ErrorActionPreference = 'Continue'
$env:PYTHONDONTWRITEBYTECODE = '1'; $env:TEMP = 'D:\gate_bench\tmp'; $env:TMP = 'D:\gate_bench\tmp'; $env:PYTHONUNBUFFERED = '1'
$G = 'D:\gate_bench\gate'; $log = "$G\logs\idle_agents_loop.log"
Set-Content "$G\state\idle_agents_loop.pid" $PID
New-Item -ItemType Directory -Path "$G\logs","$G\state" -Force | Out-Null
if (Test-Path "$G\state\STOP_IDLE_AGENTS") {
  Add-Content $log ("{0} STOP_IDLE_AGENTS present; not starting. Only the Enforcers page enable action removes it." -f (Get-Date).ToString('o'))
  exit 0
}
while (-not (Test-Path "$G\state\STOP_IDLE_AGENTS")) {
  $ts = (Get-Date).ToString('yyyyMMdd_HHmmss')
  $p = Start-Process -FilePath 'C:/Users/USER\miniconda3\python.exe' -ArgumentList @("`"$G\idle_agents_watcher.py`"",'run','--config',"`"$G\config.json`"") `
       -WindowStyle Hidden -PassThru -RedirectStandardOutput "$G\logs\idle_agents_$ts.out.log" -RedirectStandardError "$G\logs\idle_agents_$ts.err.log"
  Add-Content $log ("{0} started idle_agents_watcher pid {1}" -f (Get-Date).ToString('o'), $p.Id)
  Set-Content "$G\state\idle_agents.pid" $p.Id
  $p.WaitForExit()
  Add-Content $log ("{0} idle_agents_watcher pid {1} exited code {2}" -f (Get-Date).ToString('o'), $p.Id, $p.ExitCode)
  Start-Sleep -Seconds 5
}
Add-Content $log ("{0} STOP_IDLE_AGENTS present, loop exiting" -f (Get-Date).ToString('o'))
