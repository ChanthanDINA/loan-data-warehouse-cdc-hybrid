# Applies the password policy to the shared PostgreSQL server, or removes it.
# The server restarts: every application using it, Airflow included, is
# disconnected for about a minute.
#   .\apply.ps1             apply
#   .\apply.ps1 -Remove     go back to the original server
param(
    [string]$ComposeFile = 'C:\DataEngineering\b. postgres-db\compose.yaml',
    [string]$Project = 'postgres-db',
    [string]$Container = 'postgres-lab',
    [string]$Image = 'postgres-lab-policy:17',
    [switch]$Remove,
    [switch]$Yes
)
$here = $PSScriptRoot
$overlay = Join-Path $here 'compose.policy.yaml'
$backups = Join-Path $here '..\..\backups'

function Stop-WithError([string]$Message) { Write-Host "STOPPED: $Message" -ForegroundColor Red; exit 1 }
function Invoke-Sql([string]$Sql) { docker exec $Container psql -U postgres -At -v ON_ERROR_STOP=1 -c $Sql }
function Wait-Ready {
    foreach ($i in 1..30) {
        docker exec $Container pg_isready -U postgres -q
        if ($LASTEXITCODE -eq 0) { return $true }
        Start-Sleep -Seconds 2
    }
    return $false
}
function Get-Volume { docker inspect $Container --format '{{range .Mounts}}{{if eq .Destination \"/var/lib/postgresql/data\"}}{{.Name}}{{end}}{{end}}' }
function Start-Original { docker compose -p $Project -f $ComposeFile up -d }

if (-not (Test-Path -LiteralPath $ComposeFile)) { Stop-WithError "Compose file not found: $ComposeFile" }
$volume = Get-Volume
# A different project name would silently create a new, empty database volume.
if ($volume -ne "${Project}_postgres_data") { Stop-WithError "Container uses volume '$volume', expected '${Project}_postgres_data'." }
$databases = Invoke-Sql 'SELECT count(*) FROM pg_database'

if (-not $Yes) {
    Write-Host "This restarts $Container and disconnects every application using it."
    if ((Read-Host 'Type APPLY to continue') -cne 'APPLY') { Stop-WithError 'Cancelled. Nothing changed.' }
}

if ($Remove) {
    Start-Original
    if (-not (Wait-Ready)) { Stop-WithError "Server did not start. Check: docker logs $Container" }
    Write-Host 'Policy removed. Passwords and data are unchanged.' -ForegroundColor Green
    exit 0
}

New-Item -ItemType Directory -Force $backups | Out-Null
$dump = Join-Path $backups ("{0}_all_{1}.sql" -f $Container, (Get-Date -Format 'yyyyMMdd_HHmmss'))
docker exec $Container pg_dumpall -U postgres -f /tmp/policy_backup.sql
if ($LASTEXITCODE -ne 0) { Stop-WithError 'Backup failed. Nothing changed.' }
docker cp "${Container}:/tmp/policy_backup.sql" $dump
$copied = $LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $dump) -and (Select-String -LiteralPath $dump -Pattern 'PostgreSQL database cluster dump complete' -Quiet)
docker exec $Container rm -f /tmp/policy_backup.sql
if (-not $copied) { Stop-WithError 'Backup is incomplete. Nothing changed.' }
Write-Host "Backup: $dump"

docker build -q -t $Image $here
if ($LASTEXITCODE -ne 0) { Stop-WithError 'Image build failed. Nothing changed.' }

docker compose -p $Project -f $ComposeFile -f $overlay up -d
$ok = $LASTEXITCODE -eq 0 -and (Wait-Ready) -and ((Get-Volume) -eq $volume) -and ((Invoke-Sql 'SELECT count(*) FROM pg_database') -eq $databases)
if ($ok) {
    Get-Content -LiteralPath (Join-Path $here 'password_policy.sql') -Raw | docker exec -i $Container psql -q -U postgres -v ON_ERROR_STOP=1 | Out-Null
    $ok = $LASTEXITCODE -eq 0 -and ((Invoke-Sql 'SHOW credcheck.password_min_length') -eq '14')
}
if (-not $ok) {
    Write-Host 'Verification failed. Restoring the original server.' -ForegroundColor Yellow
    Start-Original
    if (Wait-Ready) { Stop-WithError 'Original server restored.' }
    Stop-WithError "Original server did not start. Check: docker logs $Container"
}
Write-Host 'Password policy is active.' -ForegroundColor Green
