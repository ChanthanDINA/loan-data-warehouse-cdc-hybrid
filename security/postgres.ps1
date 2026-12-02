# Turns on TLS for every node of the PostgreSQL cluster, refuses unencrypted
# network connections, and prepares the customers table for encrypted fields.
# Then switches the portal and Debezium to verified TLS and encrypts existing
# customer rows. Needs the postgres administrator password; it is not stored.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\security\postgres.ps1
param(
    [string]$StackDir = 'C:\DataEngineering\postgres-cluster',
    [string]$Container = 'dlp-postgres-primary',
    [string]$Database = 'loan_oltp',
    [string]$ProjectDir = (Join-Path $PSScriptRoot '..'),
    [string]$ConnectUrl = 'http://localhost:8083',
    [string]$PortalUrl = 'http://localhost:8000',
    [string]$Connector = 'loan-oltp-postgres-source',
    [switch]$Yes
)
$certs = Join-Path $PSScriptRoot 'certs'
$data = '/var/lib/postgresql/data'
$projectEnv = Join-Path $ProjectDir '.env'
$utf8 = New-Object Text.UTF8Encoding $false
$originalPassword = $env:PGPASSWORD

function Stop-WithError([string]$Message) { $env:PGPASSWORD = $originalPassword; Write-Host "STOPPED: $Message" -ForegroundColor Red; exit 1 }
function Write-Step([string]$Message) { Write-Host $Message -ForegroundColor Cyan }
function Invoke-Sql([string]$Sql, [string]$On = $Container, [string]$Db = 'postgres') {
    $output = $Sql | docker exec -i -e PGPASSWORD $On psql -U postgres -w -d $Db -At -q -v ON_ERROR_STOP=1 2>&1 | ForEach-Object { "$_" }
    [pscustomobject]@{ Ok = ($LASTEXITCODE -eq 0); Text = (($output -join "`n").Trim()) }
}
function Get-Value([string]$Sql, [string]$On = $Container, [string]$Db = 'postgres') {
    $r = Invoke-Sql $Sql $On $Db
    if (-not $r.Ok) { throw "SQL failed on ${On}: $($r.Text -replace "'[^']*'", "'***'")" }
    $r.Text
}
function Wait-Until([scriptblock]$Check, [int]$Seconds = 90) {
    $end = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $end) { try { if (& $Check) { return $true } } catch { }; Start-Sleep -Seconds 2 }
    $false
}
function Get-StackSetting([string]$Name, [string]$Default) {
    $file = Join-Path $StackDir '.env'
    if (Test-Path -LiteralPath $file) { foreach ($l in [IO.File]::ReadAllLines($file)) { if ($l -match "^\s*$Name=(.*)$") { return $Matches[1].Trim() } } }
    $Default
}
function Set-ProjectSetting([string]$Name, [string]$Value) {
    $lines = New-Object Collections.Generic.List[string]
    $lines.AddRange([string[]][IO.File]::ReadAllLines($projectEnv))
    $i = $lines.FindIndex([Predicate[string]] { param($l) $l -match "^\s*$Name=" })
    if ($i -ge 0) { $lines[$i] = "$Name=$Value" } else { $lines.Add("$Name=$Value") }
    [IO.File]::WriteAllText("$projectEnv.new", (($lines -join "`r`n") + "`r`n"), $utf8)
    Move-Item -LiteralPath "$projectEnv.new" -Destination $projectEnv -Force
}
function Invoke-Project {
    Push-Location -LiteralPath $ProjectDir
    try {
        $out = docker compose @args 2>&1 | ForEach-Object { "$_" }
        if ($LASTEXITCODE -ne 0) { $out | Select-Object -Last 15 | Out-Host; return $false }
        $true
    }
    finally { Pop-Location }
}
function Test-Portal { try { (Invoke-RestMethod "$PortalUrl/health" -TimeoutSec 5).status -eq 'ok' } catch { $false } }
function Get-Connector { Invoke-RestMethod "$ConnectUrl/connectors/$Connector/config" -TimeoutSec 10 }
function Set-Connector($Config) { Invoke-RestMethod "$ConnectUrl/connectors/$Connector/config" -Method Put -ContentType 'application/json' -Body ($Config | ConvertTo-Json) -TimeoutSec 30 | Out-Null }
function Test-Connector {
    $s = Invoke-RestMethod "$ConnectUrl/connectors/$Connector/status" -TimeoutSec 5
    $states = @($s.connector.state) + @($s.tasks | ForEach-Object { $_.state })
    if ($states -contains 'FAILED') { Invoke-RestMethod "$ConnectUrl/connectors/$Connector/restart?includeTasks=true&onlyFailed=true" -Method Post -ContentType 'application/json' -TimeoutSec 10 | Out-Null; return $false }
    ($states -join ',') -eq 'RUNNING,RUNNING' -and (Get-Value "SELECT bool_or(active) FROM pg_replication_slots WHERE slot_type = 'logical' AND database = '$Database';") -eq 't'
}

# ---------- checks ----------
foreach ($f in 'ca.crt', 'postgres.crt', 'postgres.key') { if (-not (Test-Path -LiteralPath (Join-Path $certs $f))) { Stop-WithError "security\certs\$f is missing. Run security\init.ps1 first." } }
if (-not (Test-Path -LiteralPath $projectEnv)) { Stop-WithError ".env not found in $ProjectDir" }
$nodes = @($Container) + @('STANDBY1', 'STANDBY2' | ForEach-Object { Get-StackSetting "${_}_NAME" ('dlp-postgres-' + $_.ToLower()) } | Where-Object { docker ps -q --filter "name=^$_`$" })
if ((Invoke-Sql 'SELECT 1;').Ok -eq $false) {
    $secure = Read-Host 'Password for the postgres administrator' -AsSecureString
    $p = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { $env:PGPASSWORD = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($p) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($p) }
    if (-not (Invoke-Sql 'SELECT 1;').Ok) { Stop-WithError "Cannot sign in to $Container as postgres. Nothing changed." }
}
foreach ($n in $nodes) { if (-not (Invoke-Sql 'SELECT 1;' $n).Ok) { Stop-WithError "Cannot sign in to $n. Nothing changed." } }
if ((Get-Value 'SELECT pg_is_in_recovery();') -ne 'f') { Stop-WithError "$Container is not the primary." }
if (-not $Yes) {
    Write-Host "Nodes: $($nodes -join ', '). Unencrypted network connections will be refused. The portal restarts once (about 20 seconds)."
    if ((Read-Host 'Type ENCRYPT to continue') -cne 'ENCRYPT') { Stop-WithError 'Cancelled. Nothing changed.' }
}

# ---------- 1. TLS on every node ----------
$changed = @()
function Undo-Tls {
    Write-Host 'Restoring the previous connection rules.' -ForegroundColor Yellow
    foreach ($n in $changed) {
        docker exec -u postgres $n sh -c "[ -f $data/pg_hba.conf.before_tls ] && cp $data/pg_hba.conf.before_tls $data/pg_hba.conf" | Out-Null
        Invoke-Sql "ALTER SYSTEM RESET ssl; SELECT pg_reload_conf();" $n | Out-Null
    }
}
try {
    foreach ($n in $nodes) {
        Write-Step "TLS on $n"
        foreach ($pair in @(@('postgres.crt', 'server.crt'), @('postgres.key', 'server.key'), @('ca.crt', 'root.crt'))) {
            docker cp (Join-Path $certs $pair[0]) "${n}:$data/$($pair[1])" | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "Copy to $n failed." }
        }
        docker exec -u root $n sh -c "chown postgres:postgres $data/server.crt $data/server.key $data/root.crt && chmod 600 $data/server.key && chmod 644 $data/server.crt $data/root.crt" | Out-Null
        $changed += $n
        # The previous rules are kept once, from before the first run.
        docker exec -u postgres $n sh -c "[ -f $data/pg_hba.conf.before_tls ] || cp $data/pg_hba.conf $data/pg_hba.conf.before_tls" | Out-Null
        Get-Value "ALTER SYSTEM SET ssl = 'on'; ALTER SYSTEM SET ssl_cert_file = 'server.crt'; ALTER SYSTEM SET ssl_key_file = 'server.key'; ALTER SYSTEM SET ssl_min_protocol_version = 'TLSv1.2'; SELECT pg_reload_conf();" $n | Out-Null
        if (-not (Wait-Until { (Get-Value 'SHOW ssl;' $n) -eq 'on' } 20)) { throw "TLS did not start on $n. Check: docker logs $n" }
    }
    # Network connections must be encrypted: every "host" rule becomes "hostssl".
    foreach ($n in $nodes) {
        docker exec -u postgres $n sh -c "sed -E -i 's/^host([[:space:]])/hostssl\1/' $data/pg_hba.conf" | Out-Null
        Get-Value 'SELECT pg_reload_conf();' $n | Out-Null
        if ((Get-Value 'SELECT count(*) FROM pg_hba_file_rules WHERE error IS NOT NULL;' $n) -ne '0') { throw "pg_hba.conf on $n has an error." }
    }
    # Standbys check the primary's certificate.
    foreach ($n in $nodes | Where-Object { $_ -ne $Container }) {
        $info = Get-Value 'SHOW primary_conninfo;' $n
        $info = ($info -replace '\s*sslmode=\S+', '' -replace '\s*sslrootcert=\S+', '') + " sslmode=verify-full sslrootcert=$data/root.crt"
        Get-Value "ALTER SYSTEM SET primary_conninfo = '$($info.Replace("'", "''"))'; SELECT pg_reload_conf();" $n | Out-Null
    }
    if ($nodes.Count -gt 1 -and -not (Wait-Until { (Get-Value "SELECT count(*) FROM pg_stat_replication r JOIN pg_stat_ssl s USING (pid) WHERE s.ssl AND r.state = 'streaming' AND r.application_name LIKE 'standby%';") -eq [string]($nodes.Count - 1) } 60)) {
        throw 'The standbys did not reconnect over TLS.'
    }
}
catch { Write-Host $_.Exception.Message -ForegroundColor Yellow; Undo-Tls; Stop-WithError 'TLS was not enabled.' }

# ---------- 2. customers table for encrypted fields ----------
Write-Step 'Preparing the customers table'
$schema = @'
ALTER TABLE public.customers ALTER COLUMN customer_name TYPE text, ALTER COLUMN phone TYPE text;
ALTER TABLE public.customers ADD COLUMN IF NOT EXISTS phone_digest char(64);
CREATE UNIQUE INDEX IF NOT EXISTS customers_phone_digest_key ON public.customers (phone_digest);
-- The portal's account makes the encrypted backups (security/backup.ps1), so it must read every sequence.
GRANT SELECT ON ALL SEQUENCES IN SCHEMA public TO etl_user;
-- Product naming (1.0): the live demo table's name column.
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'cdc_demo_events' AND column_name = 'student_name') THEN
    ALTER TABLE public.cdc_demo_events RENAME COLUMN student_name TO name;
  END IF;
END $$;
'@
$r = Invoke-Sql $schema $Container $Database
if (-not $r.Ok) { Stop-WithError "The customers table could not be changed: $($r.Text). TLS is on; the portal still stores data as before." }

# ---------- 3. clients use verified TLS; existing rows are encrypted ----------
Write-Step 'Restarting the portal with verified TLS'
$before = [IO.File]::ReadAllBytes($projectEnv)
Set-ProjectSetting 'PG_SSLMODE' 'verify-full'
if (-not (Invoke-Project up -d --no-deps portal) -or -not (Wait-Until { Test-Portal } 120)) {
    [IO.File]::WriteAllBytes($projectEnv, $before)
    Invoke-Project up -d --no-deps portal | Out-Null
    Stop-WithError 'The portal did not start with verified TLS. It was started as before. Check: docker compose logs portal'
}
$plain = Get-Value "SELECT count(*) FROM public.customers WHERE phone NOT LIKE 'enc:v1:%' OR customer_name NOT LIKE 'enc:v1:%' OR phone_digest IS NULL;" $Container $Database
if ($plain -ne '0') { Stop-WithError "$plain customers are not encrypted yet. Check: docker compose logs portal" }
# Phone numbers are now unique through their keyed hash.
Get-Value 'ALTER TABLE public.customers DROP CONSTRAINT IF EXISTS customers_phone_key; ALTER TABLE public.customers ALTER COLUMN phone_digest SET NOT NULL;' $Container $Database | Out-Null
# Old row versions still hold the plain values: rewrite both tables so only ciphertext
# remains in their files (and, through replication, on the standbys).
Write-Step 'Rewriting the customer tables without plain copies'
Get-Value 'VACUUM (FULL, ANALYZE) public.customers; VACUUM (FULL, ANALYZE) public.app_privileged_approvals; CHECKPOINT;' $Container $Database | Out-Null

Write-Step 'Switching Debezium to verified TLS'
try {
    $config = Get-Connector
    if ($config.'database.sslmode' -ne 'verify-full') {
        $config | Add-Member -NotePropertyName 'database.sslmode' -NotePropertyValue 'verify-full' -Force
        $config | Add-Member -NotePropertyName 'database.sslrootcert' -NotePropertyValue '/kafka/tls/ca.crt' -Force
        Set-Connector $config
    }
    if (-not (Wait-Until { Test-Connector } 120)) { Write-Host 'Debezium is not running yet. Check the CDC Control Room.' -ForegroundColor Yellow }
}
catch { Write-Host "Debezium could not be updated: $($_.Exception.Message)" -ForegroundColor Yellow }

# ---------- 4. report ----------
$open = Get-Value "SELECT COALESCE(string_agg(DISTINCT a.usename || ' (' || COALESCE(NULLIF(a.application_name, ''), 'no name') || ')', ', '), '') FROM pg_stat_activity a JOIN pg_stat_ssl s USING (pid) WHERE a.client_addr IS NOT NULL AND NOT s.ssl;"
$env:PGPASSWORD = $originalPassword
Write-Host 'PostgreSQL accepts encrypted network connections only. Customer names and phones are encrypted.' -ForegroundColor Green
if ($open) { Write-Host "Still connected without TLS from before the change (they are refused when they reconnect): $open" -ForegroundColor Yellow }
Write-Host 'DBeaver: in the connection, SSL tab, tick "Use SSL" (mode require, or verify-full with security\certs\ca.crt).'
