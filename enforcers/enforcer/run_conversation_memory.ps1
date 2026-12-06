# Conversation memory feeder restart-on-crash loop (2026-12-06): posts every new agent/operator message
# from the local ntfy feed to Graphiti (enforcer\conversation_memory.py run). Stop: create D:\gate_bench\enforcer\state\STOP_CONVERSATION_MEMORY
$ErrorActionPreference = 'Continue'
$env:PYTHONDONTWRITEBYTECODE = '1'; $env:PYTHONUNBUFFERED = '1'
$E = 'D:\gate_bench\enforcer'; $log = "$E\logs\conversation_memory_loop.log"
New-Item -ItemType Directory -Path "$E\logs","$E\state" -Force | Out-Null
Set-Content "$E\state\conversation_memory_loop.pid" $PID
while (-not (Test-Path "$E\state\STOP_CONVERSATION_MEMORY")) {
  $ts = (Get-Date).ToString('yyyyMMdd_HHmmss')
  $p = Start-Process -FilePath 'C:/Users/USER\miniconda3/envs/agents\python.exe' -ArgumentList @("`"$E\conversation_memory.py`"",'run') `
       -WorkingDirectory $E -WindowStyle Hidden -PassThru -RedirectStandardOutput "$E\logs\conversation_memory_$ts.out.log" -RedirectStandardError "$E\logs\conversation_memory_$ts.err.log"
  Add-Content $log ("{0} started conversation_memory feeder pid {1}" -f (Get-Date).ToString('o'), $p.Id)
  Set-Content "$E\state\conversation_memory.pid" $p.Id
  $p.WaitForExit()
  Add-Content $log ("{0} feeder pid {1} exited code {2}" -f (Get-Date).ToString('o'), $p.Id, $p.ExitCode)
  Start-Sleep -Seconds 10
}
Add-Content $log ("{0} STOP_CONVERSATION_MEMORY present, loop exiting" -f (Get-Date).ToString('o'))
