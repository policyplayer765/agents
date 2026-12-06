# Start the resident llama-server loop and the gate loop, detached (survive the launching shell).
# Never deletes a STOP_* file. If a stop file exists, that loop is skipped.
# Only the Enforcers page enable action removes a stop file.
$s = 'D:\gate_bench\gate\state'
foreach ($n in 'run_server.ps1', 'run_gate.ps1', 'run_heal.ps1', 'run_idle_agents.ps1') {
  $stop = switch ($n) {
    'run_server.ps1' { 'STOP_SERVER' }
    'run_gate.ps1' { 'STOP_GATE' }
    'run_heal.ps1' { 'STOP_HEAL' }
    'run_idle_agents.ps1' { 'STOP_IDLE_AGENTS' }
  }
  if (Test-Path "$s\$stop") {
    "$n skipped: $stop present. Only the Enforcers page enable action removes it."
    continue
  }
  $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"D:\gate_bench\gate\$n`""; CurrentDirectory = 'D:\gate_bench\gate' }
  "$n pid=$($r.ProcessId) rc=$($r.ReturnValue)"
  if ($n -eq 'run_server.ps1') { Start-Sleep 20 }   # let /health come up before the gate starts
}


# Agents group chat feed — do not stop. This is not the gate_bench/TIMED_GATE watchdog.
# Stop: D:\gate_bench\feedwatch\state\STOP_FEEDWATCH
# Never delete that stop file either.
if (Test-Path 'D:\gate_bench\feedwatch\state\STOP_FEEDWATCH') {
  "run_agents_group_chat_feed.ps1 skipped: STOP_FEEDWATCH present. Only the Enforcers page enable action removes it."
} else {
  $alive = [bool](Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -and $_.CommandLine -match 'run_agents_group_chat_feed\.ps1|run_feed_watchdog\.ps1' } | Select-Object -First 1)
  if (-not $alive) {
    $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = 'C:\Windows\System32\conhost.exe --headless powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "D:\gate_bench\feedwatch\run_agents_group_chat_feed.ps1"'; CurrentDirectory = 'D:\gate_bench\feedwatch' }
    "run_agents_group_chat_feed.ps1 pid=$($r.ProcessId) rc=$($r.ReturnValue)"
  } else { "run_agents_group_chat_feed.ps1 already running" }
}
