# [2026-11-02 qwen] TEST: serving unsloth Qwen3.8-27B-UD-IQ3_XXS (was Gemma heretic IQ3_M; restore from run_server.ps1.bak-20261102-qwen). Same port 8095, same flags (64K, q4_0 KV, GPU5 only, no offload).
# [2026-11-02 64k] ctx 65536 with quantized KV; q8_0/q4_0 left GPU5 free at ~495 MiB (<512) so K was dropped to q4_0 (-ctk q4_0 -ctv q4_0) ; originals: run_server.ps1.bak-20261102-64k
# Resident Gemma 4 26B-A4B Q3_K_M gate server, VRAM-only, locked to GPU 5 by UUID. Restart-on-crash loop.
# GPU 5 = UUID GPU-UUID, bus 00000000:C1:00.0 -- the ONLY card Gemma may ever use.
# Stop: create D:\gate_bench\gate\state\STOP_SERVER, then stop the llama-server PID in state\server.pid.
$ErrorActionPreference = 'Continue'
$GPU_UUID = 'GPU-UUID'; $GPU_BUS = '00000000:C1:00.0'
# Pin by UUID (not index): CUDA exposes only this card as CUDA0, so index reordering cannot move Gemma.
$env:CUDA_DEVICE_ORDER = 'PCI_BUS_ID'; $env:CUDA_VISIBLE_DEVICES = $GPU_UUID
$env:TEMP = 'D:\gate_bench\tmp'; $env:TMP = 'D:\gate_bench\tmp'; $env:HF_HOME = 'D:\gate_bench\hf'
$env:LLAMA_CACHE = 'D:\gate_bench\hf\llama'; $env:CUDA_CACHE_PATH = 'D:\gate_bench\tmp\cuda_cache'
$env:PYTHONDONTWRITEBYTECODE = '1'; $env:PYTHONIOENCODING = 'utf-8'
$G = 'D:\gate_bench\gate'; $log = "$G\logs\server_loop.log"; $py = 'C:/Users/USER\miniconda3\python.exe'
function L($m) { Add-Content $log ("{0} {1}" -f (Get-Date).ToString('o'), $m) }
Set-Content "$G\state\server_loop.pid" $PID
function EnsureProxy {
  if (Test-Path 'D:\gate_bench\chat_relay\state\STOP_PRIORITY_PROXY') { L 'priority proxy skipped: STOP_PRIORITY_PROXY present'; return }
  $listen = Get-NetTCPConnection -LocalPort 8095 -State Listen -ErrorAction SilentlyContinue
  if ($listen) { return }
  if (Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -and $_.CommandLine -match 'run_priority_proxy\.ps1|priority_proxy\.py' } | Select-Object -First 1) { return }
  $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = 'C:\Windows\System32\conhost.exe --headless powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "D:\gate_bench\chat_relay\run_priority_proxy.ps1"'; CurrentDirectory = 'D:\gate_bench\chat_relay' }
  L "run_priority_proxy.ps1 started pid=$($r.ProcessId) rc=$($r.ReturnValue)"
  Start-Sleep -Seconds 1
}
# VRAM-only: all layers on GPU, single device, no split, no auto-fit, no mmap, KV on GPU, no pinned host buffer.
# [2026-12-03 np3, LEDGER 55] slot 0 = main enforcer (its 39k-token rule prompt stays cached), slot 1 = operator,
# slot 2 = other background. [2026-12-03 np2] two slots on ONE shared KV cache (-kvu, same 64K, no extra VRAM): the operator's messages run beside
# the enforcer instead of queueing (front door measured 15.5 s waiting). Restore: run_server.ps1.bak-20261203-np2.
# llama-server listens on 8096; 8095 is the priority proxy (operator chat jumps the queue, in-flight enforcer calls are not cancelled).
$sargs = @('-m','D:\gate_bench\models\Qwen3.8-27B-UD-IQ3_XXS.gguf',
  '-dev','CUDA0','-ngl','999','-sm','none','-mg','0','-fit','off','-lm','none','-kvo','--no-host',
  '-c','65536','-fa','on','-ctk','q8_0','-ctv','q8_0','-np','3','-kvu','--cache-ram','0','--jinja','--host','127.0.0.1','--port','8096','--temp','0',
  '-lv','4','--chat-template-kwargs','"{\"enable_thinking\":false}"')
while (-not (Test-Path "$G\state\STOP_SERVER")) {
  EnsureProxy
  # Hard guard 1: the UUID must exist and sit on bus C1:00.0, else refuse (no other card, no CPU).
  $row = (& nvidia-smi --query-gpu=uuid,pci.bus_id --format=csv,noheader 2>$null | ? { $_ -match [regex]::Escape($GPU_UUID) } | select -First 1)
  if (-not $row -or ($row.Split(',')[1].Trim() -ne $GPU_BUS)) {
    L "REFUSED: GPU UUID $GPU_UUID not found on bus $GPU_BUS (nvidia-smi: '$row'); not starting, retry in 60 s"
    & $py -B "$G\server_guard.py" preflight *> $null   # posts the single UUID alert
    Start-Sleep -Seconds 60; continue }
  # Hard guard 2: VRAM pre-flight (UUID + bus + free >= model+KV+compute+CUDA+headroom). Exit 0 = OK.
  & $py -B "$G\server_guard.py" preflight *> $null
  if ($LASTEXITCODE -ne 0) { L "REFUSED by server_guard preflight (exit $LASTEXITCODE); not starting, retry in 60 s"; Start-Sleep -Seconds 60; continue }
  $ts = (Get-Date).ToString('yyyyMMdd_HHmmss'); $err = "$G\logs\server_$ts.err.log"
  $p = Start-Process -FilePath 'D:\gate_bench\bin\llama-server.exe' -ArgumentList $sargs -WindowStyle Hidden -PassThru `
       -RedirectStandardOutput "$G\logs\server_$ts.out.log" -RedirectStandardError $err
  Set-Content "$G\state\server.pid" $p.Id
  L "started llama-server pid $($p.Id) on $GPU_UUID ($GPU_BUS)"
  # Watchdog: verifies load log + process GPU UUID, then samples Shared Usage; kills the server on violation.
  $w = Start-Process -FilePath $py -ArgumentList @('-B',"$G\server_guard.py",'watch','--pid',"$($p.Id)",'--log',$err) -WindowStyle Hidden -PassThru `
       -RedirectStandardOutput "$G\logs\server_guard_watch.out.log" -RedirectStandardError "$G\logs\server_guard_watch.err.log"
  L "watchdog pid $($w.Id) for llama-server pid $($p.Id)"
  $p.WaitForExit()
  L "llama-server pid $($p.Id) exited code $($p.ExitCode)"
  if (-not $w.HasExited) { Start-Sleep -Seconds 3; if (-not $w.HasExited) { Stop-Process -Id $w.Id -Force -ErrorAction SilentlyContinue } }
  if (Test-Path "$G\state\server_guard_killed") { L "watchdog killed the server; backing off 60 s"; Remove-Item "$G\state\server_guard_killed" -ErrorAction SilentlyContinue; Start-Sleep -Seconds 50 }
  Start-Sleep -Seconds 10
}
L "STOP_SERVER present, loop exiting"



