# Mirror every agent's chat history onto D: so it exists twice (LEDGER 21, DESIGN.md 8).
# Append-only: robocopy /E /XO copies new and newer files and NEVER deletes anything at either end (no /MIR, no /PURGE).
# Sources are read only. Destination: D:\gate_bench\training\history\raw\<agent>\. Probe/test session folders skipped.
$ErrorActionPreference = 'Continue'
$dst = 'D:\gate_bench\training\history\raw'
$jobs = @(
  @{ name = 'codex';           src = 'C:/Users/USER\.codex\sessions' },
  @{ name = 'codex_archived';  src = 'C:/Users/USER\.codex\archived_sessions' },
  @{ name = 'claude';          src = 'C:/Users/USER\.claude\projects\D--project-project---Copy' },
  @{ name = 'grok_project';    src = 'C:/Users/USER\.grok\sessions\D%3A%5Cproject%20-%20Copy' },
  @{ name = 'grok_home';       src = 'C:/Users/USER\.grok\sessions\C%3A%5CUsers%5CUSER' }
)
$log = Join-Path $dst '_mirror.log'
New-Item -ItemType Directory -Force -Path $dst | Out-Null
foreach ($j in $jobs) {
  if (-not (Test-Path -LiteralPath $j.src)) { Add-Content $log ("{0} skip {1}: source missing" -f (Get-Date -Format o), $j.name); continue }
  $to = Join-Path $dst $j.name
  & robocopy.exe $j.src $to /E /XO /R:1 /W:1 /NFL /NDL /NJH /NP /XJ | Out-Null
  Add-Content $log ("{0} {1} rc={2}" -f (Get-Date -Format o), $j.name, $LASTEXITCODE)
}
