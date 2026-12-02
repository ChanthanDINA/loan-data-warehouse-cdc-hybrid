# Gives etl_user, loan_demo_app and debezium_user new passwords that meet the
# policy and never expire, updates the project's secret files, restarts the
# services that use them, and checks them. If a check fails, the old passwords
# and files are put back. Passwords are never displayed.
param(
    [string]$Container = 'dlp-postgres-primary',
    [string]$EnvFile = (Join-Path $PSScriptRoot '..\..\.env'),
    [string]$ConnectorFile = (Join-Path $PSScriptRoot '..\..\cdc\connect\connector-secrets.properties'),
    [string]$PortalUrl = 'http://localhost:8000',
    [string]$ConnectUrl = 'http://localhost:8083',
    [scriptblock]$RestartServices = {
        docker compose --project-directory (Join-Path $PSScriptRoot '..\..') up -d --no-deps --no-build portal
        # The container name differs between Compose versions of this project.
        docker restart (docker ps -q --filter 'label=com.docker.compose.service=connect' --filter 'label=com.docker.compose.project=loan-data-warehouse-cdc-hybrid') | Out-Null
    },
    [switch]$Yes
)
$connector = 'loan-oltp-postgres-source'
$roles = 'etl_user', 'loan_demo_app', 'debezium_user'
$originalPassword = $env:PGPASSWORD
$utf8 = New-Object Text.UTF8Encoding $false

function Stop-WithError([string]$Message) { $env:PGPASSWORD = $originalPassword; Write-Host "STOPPED: $Message" -ForegroundColor Red; exit 1 }
function Invoke-Sql([string]$Sql) {
    $output = $Sql | docker exec -i -e PGPASSWORD $Container psql -U postgres -w -d postgres -At -q -v ON_ERROR_STOP=1 2>&1 | ForEach-Object { "$_" }
    [pscustomobject]@{ Ok = ($LASTEXITCODE -eq 0); Text = (($output -join "`n").Trim()) }
}
function Initialize-AdminPassword {
    if ((Invoke-Sql 'SELECT 1;').Ok) { return }
    $secure = Read-Host "Password for the postgres administrator on $Container" -AsSecureString
    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { $env:PGPASSWORD = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
    if (-not (Invoke-Sql 'SELECT 1;').Ok) { Stop-WithError "Cannot sign in to $Container as postgres. Nothing changed." }
}
# Symbols are limited to - and _, which need no escaping in URLs, .env or .properties.
function New-Password {
    $sets = 'ABCDEFGHJKLMNPQRSTUVWXYZ', 'abcdefghijkmnpqrstuvwxyz', '23456789', '-_'
    $all = -join $sets
    $random = [Security.Cryptography.RandomNumberGenerator]::Create()
    $bytes = New-Object byte[] 4
    $next = { param($Max) $random.GetBytes($bytes); [int]([BitConverter]::ToUInt32($bytes, 0) % $Max) }
    $chars = @($sets | ForEach-Object { $_[(& $next $_.Length)] }) + @(1..28 | ForEach-Object { $all[(& $next $all.Length)] })
    for ($i = $chars.Count - 1; $i -gt 0; $i--) { $j = & $next ($i + 1); $chars[$i], $chars[$j] = $chars[$j], $chars[$i] }
    # A letter first, so no tool reads the value as an option.
    'P' + (-join $chars)
}
function Wait-Healthy {
    foreach ($i in 1..30) {
        Start-Sleep -Seconds 3
        try {
            if ((Invoke-RestMethod "$PortalUrl/health" -TimeoutSec 5).status -ne 'ok') { continue }
            $status = Invoke-RestMethod "$ConnectUrl/connectors/$connector/status" -TimeoutSec 5
            $states = @($status.connector.state) + @($status.tasks | ForEach-Object { $_.state })
            if ($states -contains 'FAILED') { Invoke-RestMethod "$ConnectUrl/connectors/$connector/restart?includeTasks=true&onlyFailed=true" -Method Post -ContentType "application/json" -TimeoutSec 5 | Out-Null; continue }
            if (($states -join ',') -ne 'RUNNING,RUNNING') { continue }
            if ((Invoke-Sql "SELECT active FROM pg_replication_slots WHERE slot_name = 'loan_dw_debezium';").Text -eq 't') { return $true }
        }
        catch { }
    }
    return $false
}

foreach ($file in $EnvFile, $ConnectorFile) { if (-not (Test-Path -LiteralPath $file)) { Stop-WithError "File not found: $file" } }
$EnvFile = (Resolve-Path -LiteralPath $EnvFile).ProviderPath
$ConnectorFile = (Resolve-Path -LiteralPath $ConnectorFile).ProviderPath
$envBytes = [IO.File]::ReadAllBytes($EnvFile)
$connectorBytes = [IO.File]::ReadAllBytes($ConnectorFile)
$envText = $utf8.GetString($envBytes)
$connectorText = $utf8.GetString($connectorBytes)
if ([regex]::Matches($envText, '://etl_user:[^@\s]+@').Count -lt 2) { Stop-WithError '.env must contain DATABASE_URL and PG_DSN for etl_user. Nothing changed.' }
if ($envText -notmatch '(?m)^DEMO_PG_PASSWORD=') { Stop-WithError '.env must contain DEMO_PG_PASSWORD. Nothing changed.' }
if ($connectorText -notmatch '(?m)^database\.password=') { Stop-WithError 'connector-secrets.properties must contain database.password. Nothing changed.' }

Initialize-AdminPassword
$old = @{}
foreach ($role in $roles) {
    $row = Invoke-Sql "SELECT rolpassword FROM pg_authid WHERE rolname = '$role';"
    if (-not $row.Ok -or $row.Text -notlike 'SCRAM-SHA-256*') { Stop-WithError "Cannot read $role. Nothing changed." }
    $old[$role] = $row.Text
}
if (-not $Yes) {
    Write-Host "New passwords for: $($roles -join ', '). The portal and CDC restart (about a minute)."
    if ((Read-Host 'Type ROTATE to continue') -cne 'ROTATE') { Stop-WithError 'Cancelled. Nothing changed.' }
}

$new = @{}
$sql = 'BEGIN;'
foreach ($role in $roles) { $new[$role] = New-Password; $sql += "`nALTER ROLE $role PASSWORD '$($new[$role])' VALID UNTIL 'infinity';" }
$result = Invoke-Sql ($sql + "`nCOMMIT;")
if (-not $result.Ok) { Stop-WithError ('PostgreSQL refused the change. Nothing changed. ' + ($result.Text -replace "'[^']*'", "'***'")) }

$envText = [regex]::Replace($envText, '(://etl_user:)[^@\s]+(@)', { param($m) $m.Groups[1].Value + $new['etl_user'] + $m.Groups[2].Value })
$envText = [regex]::Replace($envText, '(?m)^(DEMO_PG_PASSWORD=)[^\r\n]*', { param($m) $m.Groups[1].Value + $new['loan_demo_app'] })
$connectorText = [regex]::Replace($connectorText, '(?m)^(database\.password=)[^\r\n]*', { param($m) $m.Groups[1].Value + $new['debezium_user'] })
$ok = $false
try {
    [IO.File]::WriteAllText($EnvFile, $envText, $utf8)
    [IO.File]::WriteAllText($ConnectorFile, $connectorText, $utf8)
    & $RestartServices
    $ok = Wait-Healthy
}
catch { Write-Host $_.Exception.Message -ForegroundColor Yellow }
if (-not $ok) {
    Write-Host 'Check failed. Putting the old passwords back.' -ForegroundColor Yellow
    [IO.File]::WriteAllBytes($EnvFile, $envBytes)
    [IO.File]::WriteAllBytes($ConnectorFile, $connectorBytes)
    # The stored hashes are restored in a session that may skip the checks.
    $sql = "SET credcheck.encrypted_password_allowed = on; SET credcheck.password_reuse_history = 0; SET credcheck.password_reuse_interval = 0;`nBEGIN;"
    foreach ($role in $roles) { $sql += "`nALTER ROLE $role PASSWORD '$($old[$role])' VALID UNTIL 'infinity';" }
    $restore = Invoke-Sql ($sql + "`nCOMMIT;")
    & $RestartServices
    if ($restore.Ok -and (Wait-Healthy)) { Stop-WithError 'Old passwords restored. Services are running.' }
    Stop-WithError 'Old passwords could not be fully restored. Check the portal and connector logs.'
}
$env:PGPASSWORD = $originalPassword
Write-Host 'Passwords rotated. The portal and CDC are running.' -ForegroundColor Green
Write-Host 'Update DBeaver: edit the etl_user connections and copy the password from PG_DSN in .env.'
