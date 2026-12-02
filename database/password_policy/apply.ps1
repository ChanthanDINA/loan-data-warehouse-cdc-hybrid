# Applies the password policy to the shared PostgreSQL server, or removes it.
# The server restarts: every application using it, Airflow included, is
# disconnected for about a minute.
#   .\apply.ps1             apply
#   .\apply.ps1 -Remove     go back to the original server
param(
    [string]$ComposeFile = 'C:\DataEngineering\postgres-cluster\compose.yaml',
    [string]$Project = 'dlp-postgres',
    [string]$Container = 'dlp-postgres-primary',
    [string]$Image = 'dlp-postgres:17',
    [switch]$Remove,
    [switch]$Yes
)
$here = $PSScriptRoot
$overlay = Join-Path $here 'compose.policy.yaml'
$backups = Join-Path $here '..\..\backups'

function Stop-WithError([string]$Message) { $env:PGPASSWORD = $originalPassword; Write-Host "STOPPED: $Message" -ForegroundColor Red; exit 1 }
function Invoke-Sql([string]$Sql) { docker exec -e PGPASSWORD $Container psql -U postgres -w -At -v ON_ERROR_STOP=1 -c $Sql }
function Wait-Ready {
    foreach ($i in 1..30) {
        docker exec $Container pg_isready -U postgres -q
        if ($LASTEXITCODE -eq 0) { return $true }
        Start-Sleep -Seconds 2
    }
    return $false
}
function Get-Volume { docker inspect $Container --format '{{range .Mounts}}{{if eq .Destination \"/var/lib/postgresql/data\"}}{{.Name}}{{end}}{{end}}' }
# With the cluster enabled, its settings and current primary volume must stay in use.
$stackDir = Split-Path -Parent $ComposeFile
$stackEnv = Join-Path $stackDir '.env'
$settings = @(if (Test-Path -LiteralPath $stackEnv) { [IO.File]::ReadAllLines($stackEnv) })
$cluster = ($settings -match '^COMPOSE_FILE=.*compose\.cluster\.yaml').Count -gt 0
$primaryVolume = ($settings -match '^PRIMARY_VOLUME=') -replace '^PRIMARY_VOLUME=', '' | Select-Object -First 1
if (-not $primaryVolume) { $primaryVolume = "${Project}_postgres_data" }
$clusterFiles = if ($cluster) { '-f', (Join-Path $here '..\cluster\compose.cluster.yaml') } else { @() }
function Start-Original {
    if ($cluster) { docker compose --project-directory $stackDir -p $Project -f $ComposeFile -f $overlay @clusterFiles up -d }
    else { docker compose -p $Project -f $ComposeFile up -d }
}

# Local connections need the administrator password. It is passed by environment
# variable name only, so it never appears on a command line or on disk.
function Initialize-AdminPassword {
    docker exec -e PGPASSWORD $Container psql -U postgres -w -Atc 'SELECT 1' 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) { return }
    $secure = Read-Host "Password for the postgres administrator on $Container" -AsSecureString
    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { $env:PGPASSWORD = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
    docker exec -e PGPASSWORD $Container psql -U postgres -w -Atc 'SELECT 1' 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        $env:PGPASSWORD = $originalPassword
        Write-Host "STOPPED: Cannot sign in to $Container as postgres. Nothing changed." -ForegroundColor Red
        exit 1
    }
}
$originalPassword = $env:PGPASSWORD

if (-not (Test-Path -LiteralPath $ComposeFile)) { Stop-WithError "Compose file not found: $ComposeFile" }
$volume = Get-Volume
# A different project name would silently create a new, empty database volume.
if ($volume -ne $primaryVolume) { Stop-WithError "Container uses volume '$volume', expected '$primaryVolume'." }
if ($Remove -and $cluster) { Stop-WithError 'The cluster uses the policy image. The policy cannot be removed while compose.cluster.yaml is loaded.' }
Initialize-AdminPassword
$databases = Invoke-Sql 'SELECT count(*) FROM pg_database'

if (-not $Yes) {
    Write-Host "This restarts $Container and disconnects every application using it."
    if ((Read-Host 'Type APPLY to continue') -cne 'APPLY') { Stop-WithError 'Cancelled. Nothing changed.' }
}

if ($Remove) {
    Start-Original
    if (-not (Wait-Ready)) { Stop-WithError "Server did not start. Check: docker logs $Container" }
    if (Invoke-Sql 'SHOW shared_preload_libraries') { Stop-WithError "The policy is still loaded. Remove its options from $ComposeFile." }
    $env:PGPASSWORD = $originalPassword
    Write-Host 'Policy removed. Passwords and data are unchanged.' -ForegroundColor Green
    exit 0
}

New-Item -ItemType Directory -Force $backups | Out-Null
$dump = Join-Path $backups ("{0}_all_{1}.sql" -f $Container, (Get-Date -Format 'yyyyMMdd_HHmmss'))
docker exec -e PGPASSWORD $Container pg_dumpall -U postgres -w -f /tmp/policy_backup.sql
if ($LASTEXITCODE -ne 0) { Stop-WithError 'Backup failed. Nothing changed.' }
docker cp "${Container}:/tmp/policy_backup.sql" $dump
$copied = $LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $dump) -and (Select-String -LiteralPath $dump -Pattern 'PostgreSQL database cluster dump complete' -Quiet)
docker exec $Container rm -f /tmp/policy_backup.sql
if (-not $copied) { Stop-WithError 'Backup is incomplete. Nothing changed.' }
Write-Host "Backup: $dump"
# Encrypted with security/backup.ps1 once its certificate exists.
$protect = Join-Path $PSScriptRoot '..\..\security\backup.ps1'
if (Test-Path -LiteralPath (Join-Path $PSScriptRoot '..\..\security\certs\backup.crt')) { & powershell -NoProfile -ExecutionPolicy Bypass -File $protect -Protect $dump | Out-Host }

docker build -q -t $Image $here
if ($LASTEXITCODE -ne 0) { Stop-WithError 'Image build failed. Nothing changed.' }

docker compose --project-directory $stackDir -p $Project -f $ComposeFile -f $overlay @clusterFiles up -d
$ok = $LASTEXITCODE -eq 0 -and (Wait-Ready) -and ((Get-Volume) -eq $volume) -and ((Invoke-Sql 'SELECT count(*) FROM pg_database') -eq $databases)
if ($ok) {
    Get-Content -LiteralPath (Join-Path $here 'password_policy.sql') -Raw | docker exec -i -e PGPASSWORD $Container psql -q -U postgres -w -v ON_ERROR_STOP=1 | Out-Null
    $ok = $LASTEXITCODE -eq 0 -and ((Invoke-Sql 'SHOW credcheck.password_min_length') -eq '14')
}
if (-not $ok) {
    Write-Host 'Verification failed. Restoring the original server.' -ForegroundColor Yellow
    Start-Original
    if (Wait-Ready) { Stop-WithError 'Original server restored.' }
    Stop-WithError "Original server did not start. Check: docker logs $Container"
}
$env:PGPASSWORD = $originalPassword
Write-Host 'Password policy is active.' -ForegroundColor Green
