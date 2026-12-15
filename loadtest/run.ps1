# Запуск навантажувального тесту однією командою (Windows PowerShell):
#   .\loadtest\run.ps1 -Tag cache-on
#   .\loadtest\run.ps1 -Tag cache-off -Vus 150
# URL сервісу береться з terraform output, k6 шукається в PATH або в D:\cloud\tools\k6.
param(
  [string]$Tag = "run",
  [int]$Vus = 150,
  [string]$BaseUrl = ""
)
$ErrorActionPreference = "Stop"
$repo = Split-Path -Parent $PSScriptRoot

if (-not $BaseUrl) {
  Push-Location "$repo\terraform"
  $BaseUrl = "http://" + (terraform output -raw alb_dns_name)
  Pop-Location
}

$k6 = (Get-Command k6 -ErrorAction SilentlyContinue).Source
if (-not $k6) { $k6 = "D:\cloud\tools\k6\k6.exe" }

New-Item -ItemType Directory -Force "$repo\loadtest\results" | Out-Null
Push-Location $repo
& $k6 run -e BASE_URL=$BaseUrl -e TAG=$Tag -e VUS=$Vus loadtest\script.js 2>&1 |
  Tee-Object -FilePath "loadtest\results\console-$Tag.txt"
Pop-Location
