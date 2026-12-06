# Stop only the enforcer: STOP file, then the python process and the loop exit on their own.
$s = 'D:\gate_bench\enforcer\state'
New-Item -ItemType File -Force "$s\STOP_ENFORCER" | Out-Null
Start-Sleep 5
$pid1 = Get-Content "$s\enforcer.pid" -ErrorAction SilentlyContinue
if ($pid1 -and (Get-Process -Id $pid1 -ErrorAction SilentlyContinue)) { "enforcer pid $pid1 still running (exits after its current model call)" } else { "enforcer stopped" }