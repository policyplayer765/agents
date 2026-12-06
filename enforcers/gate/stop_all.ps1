# Stop the mail gate + Drift and the resident llama-server (GPU 5). Touches only D:\gate_bench\gate processes.
# Mail keeps flowing while stopped: send_mail.py sees a stale heartbeat and delivers direct (unchecked sidecar);
# notifiers surface raw inbox files after 15 s.
$s = 'D:\gate_bench\gate\state'
New-Item -ItemType File -Force "$s\STOP_GATE", "$s\STOP_SERVER" | Out-Null
foreach ($f in 'gate.pid', 'server.pid') {
  $p = Get-Content "$s\$f" -ErrorAction SilentlyContinue
  if ($p) { $pr = Get-Process -Id $p -ErrorAction SilentlyContinue
    if ($pr -and $pr.Path -match 'python|llama-server') { Stop-Process -Id $p -Force; "stopped $f $p ($($pr.Path))" } }
}
"loops exit on their own (they check STOP_* within ~10 s). GPU 5 VRAM is released when llama-server exits."