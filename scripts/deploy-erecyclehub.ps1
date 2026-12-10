<#
.SYNOPSIS
  One-command deploy of eRecycleHub on the Windows server. Copy to C:\Tools and run:
    powershell -ExecutionPolicy Bypass -File C:\Tools\deploy-erecyclehub.ps1

.DESCRIPTION
  git pull -> build API into a staging folder (site untouched if this fails) -> back up the live API + web build
  -> stop services -> swap API -> migrate (optional) -> build web -> start services -> health check.
  Any failure after the stop rolls back the API folder, the web build and the git commit, then restarts the services.

  Settings below are defaults; override on the command line, e.g.  -Branch main -WebPort 3110
  Migration: runs only when the machine env var ERECYCLEHUB_MIGRATION_CONNECTION (privileged connection string) is set.
#>
[CmdletBinding()]
param(
  [string]$SiteRoot      = 'C:\inetpub\sites\erecyclehub.com',
  [string]$Branch        = 'main',
  [string]$ApiLive       = 'C:\inetpub\sites\erecyclehubapi.oneit.website',  # IIS site folder of the API (127.0.0.1:5080)
  [string]$ApiAppPool    = 'ERecycleHubApiPool',   # IIS app pool of the API
  [string]$WebTask       = 'StagingWeb-eRecycleHub',  # scheduled task that runs the Next.js process
  [string]$NodeDir       = '',                     # folder with node.exe/npm.cmd; auto-detected if empty and not in PATH
  [int]   $WebPort       = 3110,                   # Next.js (next start) listens here; IIS site erecyclehub.com proxies to it
  [string]$ApiInternal   = 'http://127.0.0.1:5080',
  [string]$ApiHealthUrl  = 'http://127.0.0.1:5080/api/health',
  [string]$WebHealthUrl  = 'http://127.0.0.1:3110/',
  [int]   $KeepBackups   = 5,
  [switch]$Force,        # deploy even if already up to date; discard local changes to tracked files
  [switch]$SkipWeb,
  [switch]$SkipApi,
  [switch]$SkipMigrate
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
$ts      = Get-Date -Format 'yyyyMMdd-HHmmss'
$logDir  = Join-Path $SiteRoot 'logs'
$bakDir  = Join-Path $SiteRoot 'backups'
$apiLive = $ApiLive
$apiNew  = Join-Path $SiteRoot "publish\api.new-$ts"
$webDir  = Join-Path $SiteRoot 'apps\web'
$apiProj = Join-Path $SiteRoot 'apps\api\src\ERecycleHub.Api\ERecycleHub.Api.csproj'
$lock    = Join-Path $SiteRoot 'deploy.lock'
$marker  = Join-Path $SiteRoot 'logs\last-deployed.txt'
$script:nodeExe = $null; $script:prevCommit = $null; $script:apiBak = $null; $script:webBak = $null
$script:ownLock = $false; $script:stopped = $false;   $script:swappedApi = $false; $script:builtWeb = $false

function Log($m, $c = 'Gray') { Write-Host ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $m) -ForegroundColor $c }
function Step($m) { Log "== $m" 'Cyan' }

# Run a native command; throw on non-zero exit.
function Run([string]$Exe, [string[]]$Arguments, [string]$Dir = $SiteRoot) {
  Push-Location $Dir
  try {
    $ErrorActionPreference = 'Continue'   # native stderr is progress noise, not failure
    & $Exe @Arguments
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    if ($code -ne 0) { throw "'$Exe $($Arguments -join ' ')' exited with $code" }
  } finally { Pop-Location; $ErrorActionPreference = 'Stop' }
}
function GitCmd([string[]]$a) { Run 'git' (@('-c', 'safe.directory=*') + $a) }
function GitOut([string[]]$a) {
  Push-Location $SiteRoot
  try { $o = & git -c safe.directory=* @a; if ($LASTEXITCODE -ne 0) { throw "git $($a -join ' ') failed" }; ($o | Out-String).Trim() }
  finally { Pop-Location }
}

# Mirror a folder; robocopy exit codes < 8 are success.
function Mirror($from, $to, [string[]]$extra = @()) {
  & robocopy $from $to /MIR /NFL /NDL /NJH /NJS /NP /R:3 /W:2 @extra | Out-Null
  if ($LASTEXITCODE -ge 8) { throw "robocopy $from -> $to failed ($LASTEXITCODE)" }
  $global:LASTEXITCODE = 0
}

# Folder of an .exe under the usual install roots (for tools missing from the service/RDP user's PATH).
function Find-ToolDir([string]$exe) {
  foreach ($r in 'C:\Program Files', 'C:\Program Files (x86)', 'C:\Tools') {
    if (-not (Test-Path $r)) { continue }
    $f = Get-ChildItem $r -Filter $exe -Recurse -Depth 4 -File -ErrorAction SilentlyContinue | Sort-Object { $_.FullName.Length } | Select-Object -First 1
    if ($f) { return $f.DirectoryName }
  }
}
function Get-WebProcs { Get-CimInstance Win32_Process -Filter "Name='node.exe'" | Where-Object { $_.CommandLine -like "*$webDir*" } }
function Test-Port([int]$p) { [bool](Get-NetTCPConnection -LocalPort $p -State Listen -ErrorAction SilentlyContinue) }

function Stop-App {
  Import-Module WebAdministration
  if ((Get-WebAppPoolState $ApiAppPool).Value -ne 'Stopped') { Log "stopping IIS pool $ApiAppPool"; Stop-WebAppPool $ApiAppPool; Start-Sleep 3 }
  if (Get-ScheduledTask $WebTask -ErrorAction SilentlyContinue) { Log "stopping task $WebTask"; Stop-ScheduledTask $WebTask -ErrorAction SilentlyContinue }
  foreach ($p in @(Get-WebProcs)) { $script:nodeExe = $p.ExecutablePath; Log "stopping web (node pid $($p.ProcessId))"; Stop-Process -Id $p.ProcessId -Force }
  for ($i = 0; $i -lt 15 -and (Test-Port $WebPort); $i++) { Start-Sleep 1 }
}
function Start-App {
  Import-Module WebAdministration
  if ((Get-WebAppPoolState $ApiAppPool).Value -ne 'Started') { Log "starting IIS pool $ApiAppPool"; Start-WebAppPool $ApiAppPool }
  if (Get-ScheduledTask $WebTask -ErrorAction SilentlyContinue) { Log "starting task $WebTask"; Start-ScheduledTask $WebTask }
  for ($i = 0; $i -lt 20 -and -not (Test-Port $WebPort); $i++) { Start-Sleep 1 }
  if (Test-Port $WebPort) { Log "web listening on $WebPort"; return }
  Log "task did not bring web up - starting node directly (fallback)" 'Yellow'
  $node = if ($script:nodeExe) { $script:nodeExe } else { (Get-Command node).Source }
  $next = Join-Path $webDir 'node_modules\next\dist\bin\next'
  $env:NODE_ENV = 'production'; if (-not $env:API_INTERNAL_URL) { $env:API_INTERNAL_URL = $ApiInternal }
  Log "starting web: $node next start -p $WebPort"
  Start-Process -FilePath $node -ArgumentList @("`"$next`"", 'start', '--hostname', '127.0.0.1', '--port', $WebPort) -WorkingDirectory $webDir `
    -WindowStyle Hidden -RedirectStandardOutput (Join-Path $logDir "web-$ts.out.log") -RedirectStandardError (Join-Path $logDir "web-$ts.err.log")
}
function Wait-Healthy([string]$Url, [string]$Name, [int]$Tries = 30) {
  for ($i = 1; $i -le $Tries; $i++) {
    try { $r = Invoke-WebRequest $Url -UseBasicParsing -TimeoutSec 10; if ($r.StatusCode -ge 200 -and $r.StatusCode -lt 400) { Log "$Name healthy ($Url)" 'Green'; return } }
    catch { Start-Sleep -Seconds 2 }
  }
  throw "$Name did not become healthy at $Url"
}

function Rollback {
  Log '!! rolling back' 'Red'
  $errs = @()
  try { Stop-App } catch { $errs += "stop: $_" }
  if ($script:swappedApi -and $script:apiBak -and (Test-Path $script:apiBak)) {
    try { Mirror $script:apiBak $apiLive @('/XD', 'App_Data'); Log 'API folder restored' 'Yellow' } catch { $errs += "restore api: $_" }
  }
  if ($script:builtWeb -and $script:webBak -and (Test-Path $script:webBak)) {
    try { Mirror $script:webBak (Join-Path $webDir '.next'); Log 'web build restored' 'Yellow' } catch { $errs += "restore web: $_" }
  }
  if ($script:prevCommit) {
    try { GitCmd @('reset', '--hard', $script:prevCommit); Log "git reset to $($script:prevCommit.Substring(0,8))" 'Yellow' } catch { $errs += "git reset: $_" }
  }
  try { Start-App; Log 'services restarted on the previous version' 'Yellow' } catch { $errs += "restart: $_" }
  if ($errs) { Log ("ROLLBACK PROBLEMS - fix by hand:`n  " + ($errs -join "`n  ")) 'Red' }
}

# ---------------------------------------------------------------- main
$exit = 0
try {
  New-Item -ItemType Directory -Force $logDir, $bakDir | Out-Null
  Start-Transcript -Path (Join-Path $logDir "deploy-$ts.log") | Out-Null

  # single deploy at a time; a lock older than 2h is considered stale
  if ((Test-Path $lock) -and ((Get-Date) - (Get-Item $lock).LastWriteTime).TotalHours -lt 2) { throw "another deploy is running (or crashed): delete $lock if sure" }
  Set-Content $lock "$PID $ts"; $script:ownLock = $true

  Step 'Preflight'
  if (-not (Test-Path (Join-Path $SiteRoot '.git'))) { throw "$SiteRoot is not a git checkout" }
  if (-not (Get-Command node -ErrorAction SilentlyContinue)) {
    $cands = @($NodeDir) + @(Get-WebProcs | ForEach-Object { Split-Path $_.ExecutablePath }) +
      @(Get-ChildItem 'C:\Program Files\TGSiteMigration\Node-*', 'C:\Program Files\nodejs' -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending | ForEach-Object FullName)
    $found = $cands | Where-Object { $_ -and (Test-Path (Join-Path $_ 'node.exe')) } | Select-Object -First 1
    if ($found) { $env:Path = "$found;$env:Path"; Log "node not in PATH - using $found" 'Yellow' }
  }
  foreach ($t in 'git', 'dotnet') {
    if (-not (Get-Command $t -CommandType Application -ErrorAction SilentlyContinue)) {
      $dir = Find-ToolDir "$t.exe"
      if ($dir) { $env:Path = "$dir;$env:Path"; Log "$t not in PATH - using $dir" 'Yellow' }
    }
  }
  foreach ($t in 'git', 'dotnet', 'node', 'npm') { if (-not (Get-Command $t -CommandType Application -ErrorAction SilentlyContinue)) { throw "'$t' not found - install it or add its folder to PATH" } }
  if (-not $SkipApi -and -not (@(& dotnet --list-sdks) -match '^10\.')) {
    throw ".NET 10 SDK not found (the server only has the runtime). Install the .NET 10 SDK (x64) from https://dotnet.microsoft.com/download/dotnet/10.0 - or deploy with -SkipApi."
  }
  if ((Get-PSDrive C).Free -lt 3GB) { throw 'less than 3 GB free on C:' }
  # files the API build rewrites on every publish: always safe to reset before pulling
  try { GitCmd @('checkout', '--', 'apps/api/openapi/erecyclehub.json') } catch { Log "could not reset generated openapi file: $_" 'Yellow' }
  $dirty = GitOut @('status', '--porcelain', '--untracked-files=no')
  if ($dirty -and -not $Force) { throw "tracked files changed on the server (use -Force to discard):`n$dirty" }

  Step "Fetch $Branch"
  $script:prevCommit = GitOut @('rev-parse', 'HEAD')
  $fetched = $false
  foreach ($try in 1..3) { try { GitCmd @('fetch', 'origin', $Branch); $fetched = $true; break } catch { Log "fetch failed (try $try): $_" 'Yellow'; Start-Sleep 5 } }
  if (-not $fetched) { throw 'git fetch failed 3 times' }
  $remote = GitOut @('rev-parse', "origin/$Branch")
  $deployed = if (Test-Path $marker) { (Get-Content $marker -Raw).Trim() }   # last commit that was fully deployed
  if ($remote -eq $deployed -and -not $Force) { Log "already up to date at $($remote.Substring(0,8)) (use -Force to redeploy)" 'Green'; return }

  Step "Update code $($script:prevCommit.Substring(0,8)) -> $($remote.Substring(0,8))"
  try { GitCmd @('checkout', $Branch); GitCmd @('merge', '--ff-only', "origin/$Branch") }
  catch { if ($Force) { Log "ff-only failed, -Force: hard reset" 'Yellow'; GitCmd @('reset', '--hard', "origin/$Branch") } else { throw } }

  # Build the API into a staging folder first: a failed build leaves the live site untouched.
  if (-not $SkipApi) {
    Step 'Build API (staging)'
    Run 'dotnet' @('publish', $apiProj, '-c', 'Release', '-o', $apiNew, '--nologo',
      '-p:WarningsNotAsErrors=NU1901%3BNU1902%3BNU1903%3BNU1904')  # NuGet advisories stay warnings: TreatWarningsAsErrors would block deploys
    if (-not (Test-Path (Join-Path $apiNew 'ERecycleHub.Api.dll'))) { throw 'publish produced no ERecycleHub.Api.dll' }
  }

  Step 'Back up current deployment'
  if (-not $SkipApi -and (Test-Path $apiLive)) { $script:apiBak = Join-Path $bakDir "api-$ts"; Mirror $apiLive $script:apiBak @('/XD', 'App_Data') }
  if (-not $SkipWeb -and (Test-Path (Join-Path $webDir '.next'))) { $script:webBak = Join-Path $bakDir "web-next-$ts"; Mirror (Join-Path $webDir '.next') $script:webBak }

  Step 'Stop services'
  Stop-App; $script:stopped = $true

  if (-not $SkipApi) {
    Step 'Swap API'
    # keep server-only config and uploaded data that live inside the publish folder
    Mirror $apiNew $apiLive @('/XD', 'App_Data', '/XF', 'appsettings.Production.json', '.env', 'web.config')
    $script:swappedApi = $true
    if (-not (Test-Path (Join-Path $apiLive 'web.config'))) { Copy-Item (Join-Path $apiNew 'web.config') $apiLive -ErrorAction SilentlyContinue }
  }

  if (-not $SkipApi -and -not $SkipMigrate) {
    $mig = [Environment]::GetEnvironmentVariable('ERECYCLEHUB_MIGRATION_CONNECTION', 'Machine')
    if ($mig) {
      Step 'Migrate database'
      $old = $env:ConnectionStrings__Default
      try { $env:ConnectionStrings__Default = $mig; Run 'dotnet' @((Join-Path $apiLive 'ERecycleHub.Api.dll'), 'migrate') }
      finally { $env:ConnectionStrings__Default = $old }
    } else { Log 'ERECYCLEHUB_MIGRATION_CONNECTION not set - migration skipped' 'Yellow' }
  }

  if (-not $SkipWeb) {
    Step 'Build web'
    $script:builtWeb = $true
    Run 'npm.cmd' @('ci', '--no-audit', '--no-fund') $webDir
    Run 'npm.cmd' @('run', 'build') $webDir
  }

  Step 'Start services'
  Start-App
  if (-not $SkipApi) { Wait-Healthy $ApiHealthUrl 'API' }
  if (-not $SkipWeb) { Wait-Healthy $WebHealthUrl 'Web' }

  Step 'Cleanup'
  Remove-Item $apiNew -Recurse -Force -ErrorAction SilentlyContinue
  foreach ($p in 'api-*', 'web-next-*') {
    Get-ChildItem $bakDir -Directory -Filter $p | Sort-Object Name -Descending | Select-Object -Skip $KeepBackups |
      ForEach-Object { Remove-Item $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
  }
  Get-ChildItem $logDir -Filter 'deploy-*.log' | Sort-Object Name -Descending | Select-Object -Skip 30 | Remove-Item -Force -ErrorAction SilentlyContinue
  Set-Content $marker (GitOut @('rev-parse', 'HEAD'))
  Log "DEPLOY OK  $($script:prevCommit.Substring(0,8)) -> $((GitOut @('rev-parse','--short','HEAD')))" 'Green'
}
catch {
  $exit = 1
  Log "DEPLOY FAILED: $_" 'Red'
  if ($script:stopped -or $script:swappedApi -or $script:builtWeb) { Rollback; Log 'Rolled back - the site is on the previous version.' 'Yellow' }
  else { Log 'Failed before touching the live site - nothing to roll back.' 'Yellow' }
}
finally {
  if ($apiNew -and (Test-Path $apiNew)) { Remove-Item $apiNew -Recurse -Force -ErrorAction SilentlyContinue }
  if ($script:ownLock) { Remove-Item $lock -Force -ErrorAction SilentlyContinue }
  try { Stop-Transcript | Out-Null } catch {}
}
exit $exit
