# Full lab 2 run: deploy -> load test without cache -> wait for scale-in ->
# deploy with cache -> load test with cache -> wait for scale-in ->
# export dashboard graphs (PNG) and alarm / scaling history.
#
# Run from any folder (Windows PowerShell 5.1+):
#   powershell -ExecutionPolicy Bypass -File D:\cloud\lab1\loadtest\run-all.ps1
#
# Everything (k6, temp files, results) stays on drive D.
param(
  [int]$Vus = 150,
  [int]$ScaleInTimeoutMin = 40,
  [switch]$SkipCacheOff,
  [switch]$SkipCacheOn,
  [switch]$ExportOnly     # only re-export graphs/history (no deploy, no tests)
)
if ($ExportOnly) { $SkipCacheOff = $true; $SkipCacheOn = $true }

$ErrorActionPreference = "Continue"   # native tools write progress to stderr; errors are checked via $LASTEXITCODE
$Repo    = Split-Path -Parent $PSScriptRoot
$TfDir   = Join-Path $Repo "terraform"
$Results = Join-Path $Repo "loadtest\results"
$ImgDir  = Join-Path $Repo "docs\img"
$Tools   = "D:\cloud\tools"
$Region  = "eu-central-1"
$Cluster = "petfeeder-cluster"
$Service = "petfeeder-api-service"

New-Item -ItemType Directory -Force $Results, $ImgDir, $Tools, "D:\cloud\tmp" | Out-Null
$env:TEMP = "D:\cloud\tmp"; $env:TMP = "D:\cloud\tmp"            # temp files on D, not C
$env:TF_PLUGIN_CACHE_DIR = "D:\cloud\tools\tf-plugin-cache"
New-Item -ItemType Directory -Force $env:TF_PLUGIN_CACHE_DIR | Out-Null
$env:AWS_DEFAULT_REGION = $Region
$env:AWS_PAGER = ""

Start-Transcript -Path (Join-Path $Results "run-all.log") -Append | Out-Null
$Timeline = Join-Path $Results "timeline.csv"
if (-not (Test-Path $Timeline)) { "utc,event" | Out-File $Timeline -Encoding ascii }

function Now { (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ") }
function Mark([string]$what) {
  $t = Now
  "$t,$what" | Out-File $Timeline -Append -Encoding ascii
  Write-Host "[$t] $what" -ForegroundColor Cyan
}

function Get-Counts {
  $o = aws ecs describe-services --cluster $Cluster --services $Service `
        --query "services[0].[desiredCount,runningCount]" --output text
  $p = ($o -split "\s+") | Where-Object { $_ -ne "" }
  return @([int]$p[0], [int]$p[1])
}

function Wait-Stable {
  Write-Host "Waiting for ECS service to become stable..."
  aws ecs wait services-stable --cluster $Cluster --services $Service
  if ($LASTEXITCODE -ne 0) { aws ecs wait services-stable --cluster $Cluster --services $Service }
}

function Wait-ScaleIn([string]$tag) {
  Mark "$tag-scale-in-wait-start"
  $deadline = (Get-Date).AddMinutes($ScaleInTimeoutMin)
  $log = Join-Path $Results "tasks-$tag.csv"
  "utc,desired,running" | Out-File $log -Encoding ascii
  while ((Get-Date) -lt $deadline) {
    $c = Get-Counts
    "$(Now),$($c[0]),$($c[1])" | Out-File $log -Append -Encoding ascii
    Write-Host "  desired=$($c[0]) running=$($c[1])"
    if ($c[0] -eq 1 -and $c[1] -eq 1) { Mark "$tag-back-to-min"; return }
    Start-Sleep -Seconds 60
  }
  Mark "$tag-scale-in-timeout"
}

function Http-Json([string]$url) {
  try { return Invoke-RestMethod -Uri $url -TimeoutSec 10 } catch { return $null }
}

# ------------------------------------------------------------------ 1. preflight
if (-not $ExportOnly) {
Mark "preflight"
$who = aws sts get-caller-identity --output json
if ($LASTEXITCODE -ne 0) { throw "AWS CLI is not configured. Run 'aws configure' first." }
Write-Host "AWS account: $(($who | ConvertFrom-Json).Account)"
terraform -version | Select-Object -First 1
if ($LASTEXITCODE -ne 0) { throw "terraform not found in PATH" }

$k6 = (Get-Command k6 -ErrorAction SilentlyContinue).Source
if (-not $k6) { $k6 = Get-ChildItem "$Tools\k6" -Recurse -Filter k6.exe -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName }
if (-not $k6) {
  Write-Host "Downloading k6 to $Tools\k6 ..."
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  $rel = Invoke-RestMethod "https://api.github.com/repos/grafana/k6/releases/latest" -Headers @{ "User-Agent" = "lab2" }
  $asset = $rel.assets | Where-Object { $_.name -like "*windows-amd64.zip" } | Select-Object -First 1
  $zip = Join-Path $Tools $asset.name
  Invoke-WebRequest $asset.browser_download_url -OutFile $zip -UseBasicParsing
  Expand-Archive $zip -DestinationPath "$Tools\k6" -Force
  Remove-Item $zip
  $k6 = Get-ChildItem "$Tools\k6" -Recurse -Filter k6.exe | Select-Object -First 1 -ExpandProperty FullName
}
& $k6 version

# alert_email: if missing in terraform.tfvars, take the git commit e-mail
$tfvars = Join-Path $TfDir "terraform.tfvars"
if (-not (Select-String -Path $tfvars -Pattern "^\s*alert_email" -Quiet)) {
  $mail = (git -C $Repo config user.email)
  if (-not $mail) { throw "Add alert_email = ""you@example.com"" to terraform\terraform.tfvars" }
  Add-Content $tfvars "`r`nalert_email = `"$mail`""
  Write-Host "alert_email = $mail added to terraform.tfvars"
}
}  # end preflight

# ------------------------------------------------------------------ helpers: terraform
function Tf-Apply([string]$cache) {
  Push-Location $TfDir
  try {
    terraform init -input=false | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "terraform init failed" }
    terraform plan -input=false -var "cache_enabled=$cache" -out tfplan | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "terraform plan failed" }
    # Safety: refuse to continue if the plan deletes anything except task definitions
    $plan = terraform show -json tfplan | ConvertFrom-Json
    $danger = $plan.resource_changes | Where-Object {
      $_.change.actions -contains "delete" -and $_.type -ne "aws_ecs_task_definition" }
    if ($danger) {
      $danger | ForEach-Object { Write-Host "  WILL DELETE: $($_.address)" -ForegroundColor Red }
      throw "Plan deletes/replaces resources (see above). Stopped for safety."
    }
    terraform apply -input=false tfplan | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "terraform apply failed" }
    Remove-Item tfplan -ErrorAction SilentlyContinue
    $script:BaseUrl = "http://" + (terraform output -raw alb_dns_name)
  } finally { Pop-Location }
}

function Ensure-Image {
  # The app image must contain lab 2 code (pushed by GitHub Actions as :latest)
  $pushed = aws ecr describe-images --repository-name petfeeder-api --image-ids imageTag=latest `
              --query "imageDetails[0].imagePushedAt" --output text 2>$null
  $ok = ($LASTEXITCODE -eq 0 -and $pushed -and $pushed -ne "None")
  if ($ok) { $ok = ([DateTimeOffset]::Parse($pushed) -gt [DateTimeOffset]::Parse("2026-12-15T09:17:00Z")) }
  if (-not $ok) {
    Write-Host ""
    Write-Host "ECR has no image with lab 2 code yet." -ForegroundColor Yellow
    Write-Host "Open https://github.com/ostaprepiuk/cloud-lab1/actions -> last run -> 'Re-run all jobs'." -ForegroundColor Yellow
    Write-Host "Waiting for the new image (checking every 30 s)..." -ForegroundColor Yellow
    do {
      Start-Sleep 30
      $pushed = aws ecr describe-images --repository-name petfeeder-api --image-ids imageTag=latest `
                  --query "imageDetails[0].imagePushedAt" --output text 2>$null
    } until ($LASTEXITCODE -eq 0 -and $pushed -and $pushed -ne "None" -and
             [DateTimeOffset]::Parse($pushed) -gt [DateTimeOffset]::Parse("2026-12-15T09:17:00Z"))
    Mark "image-ready"
    aws ecs update-service --cluster $Cluster --service $Service --force-new-deployment | Out-Null
  }
}

function Wait-App([bool]$expectCache) {
  Wait-Stable
  for ($i = 0; $i -lt 40; $i++) {
    $s = Http-Json "$BaseUrl/stats"
    if ($s -and $s.cache_enabled -eq $expectCache) { Write-Host "App OK: $BaseUrl (cache_enabled=$($s.cache_enabled))"; return }
    Start-Sleep 15
  }
  throw "App at $BaseUrl did not answer /stats with cache_enabled=$expectCache"
}

function Wait-SnsConfirmed {
  $topic = aws sns list-topics --query "Topics[?ends_with(TopicArn, ':petfeeder-alerts')].TopicArn | [0]" --output text
  $warned = $false
  while ($true) {
    $sub = aws sns list-subscriptions-by-topic --topic-arn $topic --query "Subscriptions[0].SubscriptionArn" --output text
    if ($sub -and $sub -ne "PendingConfirmation" -and $sub -ne "None") { Mark "sns-confirmed"; return }
    if (-not $warned) {
      Write-Host "Confirm the e-mail 'AWS Notification - Subscription Confirmation' (click the link). Waiting..." -ForegroundColor Yellow
      $warned = $true
    }
    Start-Sleep 20
  }
}

function Run-Test([string]$tag) {
  Mark "$tag-k6-start"
  Push-Location $Repo
  & $k6 run -q -e BASE_URL=$BaseUrl -e TAG=$tag -e VUS=$Vus loadtest\script.js 2>&1 |
    Tee-Object -FilePath (Join-Path $Results "console-$tag.txt")
  Pop-Location
  Mark "$tag-k6-end"
}

# ------------------------------------------------------------------ 2. test WITHOUT cache
if (-not $SkipCacheOff) {
  Mark "apply-cache-off"
  Tf-Apply "false"
  Ensure-Image
  Wait-App $false
  Wait-SnsConfirmed
  $c = Get-Counts; if ($c[0] -ne 1) { Wait-ScaleIn "pre-cache-off" }
  Run-Test "cache-off"
  Wait-ScaleIn "cache-off"
}

# ------------------------------------------------------------------ 3. test WITH cache
if (-not $SkipCacheOn) {
  Mark "apply-cache-on"
  Tf-Apply "true"
  Ensure-Image
  Wait-App $true
  Wait-SnsConfirmed
  $c = Get-Counts; if ($c[0] -ne 1) { Wait-ScaleIn "pre-cache-on" }
  Run-Test "cache-on"
  Wait-ScaleIn "cache-on"
}

# ------------------------------------------------------------------ 4. export graphs and history
Mark "export"
$lbArn = aws elbv2 describe-load-balancers --names petfeeder-alb --query "LoadBalancers[0].LoadBalancerArn" --output text
$lbDns = aws elbv2 describe-load-balancers --names petfeeder-alb --query "LoadBalancers[0].DNSName" --output text

# The timeline is written with the laptop clock. CloudWatch uses AWS time.
# Measure the difference via the HTTP Date header of the load balancer and correct the annotations.
$Skew = 0
try {
  $t0 = (Get-Date).ToUniversalTime()
  $resp = Invoke-WebRequest "http://$lbDns/health" -UseBasicParsing -TimeoutSec 10
  $t1 = (Get-Date).ToUniversalTime()
  $server = [DateTime]::Parse($resp.Headers["Date"]).ToUniversalTime().AddMilliseconds(500)
  $Skew = [Math]::Round(($server - $t0.AddTicks(($t1 - $t0).Ticks / 2)).TotalSeconds)
} catch { Write-Host "Could not measure clock skew: $_" -ForegroundColor Yellow }
Write-Host "Laptop clock vs AWS: correction $Skew s"
"laptop_clock_correction_sec=$Skew (add to laptop times to get AWS time)" | Out-File (Join-Path $Results "clock-skew.txt") -Encoding ascii
function Fix([string]$utc) { ([DateTime]::Parse($utc).ToUniversalTime().AddSeconds($Skew)).ToString("yyyy-MM-ddTHH:mm:ssZ") }
Import-Csv $Timeline | ForEach-Object { [pscustomobject]@{ utc_aws = (Fix $_.utc); event = $_.event } } |
  Export-Csv (Join-Path $Results "timeline-corrected.csv") -NoTypeInformation -Encoding ascii
$lb = $lbArn.Substring($lbArn.IndexOf("loadbalancer/") + 13)
$ecs = '"ClusterName","' + $Cluster + '","ServiceName","' + $Service + '"'

$widgets = [ordered]@{
  "tasks"   = '"title":"Desired vs running tasks","stat":"Average","yAxis":{"left":{"min":0,"max":5}},"metrics":[["ECS/ContainerInsights","DesiredTaskCount",' + $ecs + ',{"label":"Desired"}],["ECS/ContainerInsights","RunningTaskCount",' + $ecs + ',{"label":"Running"}]]'
  "cpu"     = '"title":"Service CPU, %","yAxis":{"left":{"min":0,"max":100}},"metrics":[["AWS/ECS","CPUUtilization",' + $ecs + ',{"stat":"Average","label":"Average"}],["AWS/ECS","CPUUtilization",' + $ecs + ',{"stat":"Maximum","label":"Maximum"}]],"annotations":{"horizontal":[{"label":"target 60%","value":60},{"label":"alarm 70%","value":70,"color":"#d62728"}]VERTICAL}'
  "requests"= '"title":"Requests per minute (ALB)","stat":"Sum","metrics":[["AWS/ApplicationELB","RequestCount","LoadBalancer","' + $lb + '",{"label":"Requests/min"}]]'
  "latency" = '"title":"Target response time, s (p50/p95/p99)","metrics":[["AWS/ApplicationELB","TargetResponseTime","LoadBalancer","' + $lb + '",{"stat":"p50","label":"p50"}],["AWS/ApplicationELB","TargetResponseTime","LoadBalancer","' + $lb + '",{"stat":"p95","label":"p95"}],["AWS/ApplicationELB","TargetResponseTime","LoadBalancer","' + $lb + '",{"stat":"p99","label":"p99"}]]'
  "5xx"     = '"title":"5xx per minute","stat":"Sum","metrics":[["AWS/ApplicationELB","HTTPCode_Target_5XX_Count","LoadBalancer","' + $lb + '",{"label":"Target 5xx"}],["AWS/ApplicationELB","HTTPCode_ELB_5XX_Count","LoadBalancer","' + $lb + '",{"label":"ELB 5xx"}]]'
  "rds"     = '"title":"RDS CPU % and connections","stat":"Average","metrics":[["AWS/RDS","CPUUtilization","DBInstanceIdentifier","petfeeder-db",{"label":"RDS CPU %"}],["AWS/RDS","DatabaseConnections","DBInstanceIdentifier","petfeeder-db",{"label":"Connections","yAxis":"right"}]]'
  "redis"   = '"title":"Redis hits / misses per minute","stat":"Sum","metrics":[["AWS/ElastiCache","CacheHits","CacheClusterId","petfeeder-redis",{"label":"Hits"}],["AWS/ElastiCache","CacheMisses","CacheClusterId","petfeeder-redis",{"label":"Misses"}]]'
}

$events = Import-Csv $Timeline
foreach ($tag in @("cache-off", "cache-on")) {
  $start = ($events | Where-Object { $_.event -eq "$tag-k6-start" } | Select-Object -Last 1).utc
  $end   = ($events | Where-Object { $_.event -eq "$tag-k6-end" }   | Select-Object -Last 1).utc
  if (-not $start) { continue }
  $back  = ($events | Where-Object { $_.event -like "$tag-back-to-min" -or $_.event -like "$tag-scale-in-timeout" } | Select-Object -Last 1).utc
  if (-not $back) { $back = $end }
  $start = Fix $start; $end = Fix $end; $back = Fix $back
  $from = ([DateTime]::Parse($start).ToUniversalTime().AddMinutes(-5)).ToString("yyyy-MM-ddTHH:mm:ssZ")
  $to   = ([DateTime]::Parse($back).ToUniversalTime().AddMinutes(3)).ToString("yyyy-MM-ddTHH:mm:ssZ")
  $rampEnd = ([DateTime]::Parse($start).ToUniversalTime().AddMinutes(2)).ToString("yyyy-MM-ddTHH:mm:ssZ")
  $holdEnd = ([DateTime]::Parse($start).ToUniversalTime().AddMinutes(7)).ToString("yyyy-MM-ddTHH:mm:ssZ")
  $vertical = '"vertical":[{"label":"k6 start","value":"' + $start + '"},{"label":"ramp done","value":"' + $rampEnd + '"},{"label":"ramp-down","value":"' + $holdEnd + '"},{"label":"k6 end","value":"' + $end + '"}]'
  foreach ($name in $widgets.Keys) {
    $body = $widgets[$name]
    if ($body.Contains("VERTICAL")) { $body = $body.Replace("VERTICAL", "," + $vertical) }
    else { $body = $body + ',"annotations":{' + $vertical + '}' }
    $json = '{' + $body + ',"view":"timeSeries","period":60,"region":"' + $Region + '","width":1000,"height":360,"start":"' + $from + '","end":"' + $to + '","timezone":"+0200"}'
    $wf = Join-Path $env:TEMP "widget.json"
    [IO.File]::WriteAllText($wf, $json)
    $b64 = aws cloudwatch get-metric-widget-image --metric-widget "file://$wf" --query MetricWidgetImage --output text
    if ($LASTEXITCODE -eq 0 -and $b64) {
      [IO.File]::WriteAllBytes((Join-Path $ImgDir "$tag-$name.png"), [Convert]::FromBase64String($b64))
      Write-Host "  docs\img\$tag-$name.png"
    }
  }
}

aws cloudwatch describe-alarm-history --alarm-name petfeeder-api-cpu-high --history-item-type StateUpdate `
  --max-records 50 --output json | Out-File (Join-Path $Results "alarm-history.json") -Encoding utf8
aws application-autoscaling describe-scaling-activities --service-namespace ecs `
  --resource-id "service/$Cluster/$Service" --max-results 50 --output json | Out-File (Join-Path $Results "scaling-activities.json") -Encoding utf8
aws ecs describe-services --cluster $Cluster --services $Service --query "services[0].events[0:60]" --output json |
  Out-File (Join-Path $Results "ecs-events.json") -Encoding utf8

Mark "done"
Write-Host ""
Write-Host "DONE. Results: $Results ; graphs: $ImgDir" -ForegroundColor Green
Write-Host "Infrastructure is still running. After the defense: cd $TfDir; terraform destroy" -ForegroundColor Yellow
Stop-Transcript | Out-Null
