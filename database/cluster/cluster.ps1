# One primary and two standbys. A commit is confirmed only after at least one
# standby has also written it to disk, so losing the primary loses no confirmed data.
#
#   cluster.ps1 -Action enable      set it up (restarts the server once)
#   cluster.ps1 -Action status      show the nodes, delay and any problem
#   cluster.ps1 -Action test        check that data reaches both standbys
#   cluster.ps1 -Action failover    make a standby the primary
#   cluster.ps1 -Action rebuild -Node standby1     copy a standby again
#   cluster.ps1 -Action mode -Mode async|sync      stop or resume waiting for standbys
#   cluster.ps1 -Action slots       prepare CDC for a failover, or restart it when it failed
#   cluster.ps1 -Action disable     back to a single server
#
# Volumes are never deleted. The postgres password is asked for and not stored.
param(
    [Parameter(Mandatory = $true)][ValidateSet('enable', 'status', 'test', 'failover', 'rebuild', 'mode', 'slots', 'disable')][string]$Action,
    [ValidateSet('standby1', 'standby2')][string]$Node,
    [ValidateSet('sync', 'async')][string]$Mode,
    [switch]$AllowDataLoss,
    [switch]$Yes,
    [string]$StackDir = 'C:\DataEngineering\b. postgres-db',
    [string]$Container = 'postgres-lab',
    [string]$Image = 'postgres-lab-policy:17',
    [string]$ConnectUrl = 'http://localhost:8083'
)
$policyDir = Join-Path $PSScriptRoot '..\password_policy'
$clusterFile = Join-Path $PSScriptRoot 'compose.cluster.yaml'
$backups = Join-Path $PSScriptRoot '..\..\backups'
$envFile = Join-Path $StackDir '.env'
$utf8 = New-Object Text.UTF8Encoding $false
$originalPassword = $env:PGPASSWORD
$nodes = 'standby1', 'standby2'
$syncNames = 'ANY 1 (standby1, standby2)'
$stopped = @()

function Stop-WithError([string]$Message) { $env:PGPASSWORD = $originalPassword; Write-Host "STOPPED: $Message" -ForegroundColor Red; exit 1 }
function Write-Step([string]$Message) { Write-Host $Message -ForegroundColor Cyan }
function Confirm-Word([string]$Word, [string]$Message) {
    if ($Yes) { return }
    Write-Host $Message
    if ((Read-Host "Type $Word to continue") -cne $Word) { Stop-WithError 'Cancelled. Nothing changed.' }
}

# ---------- settings file ----------
function Get-Setting([string]$Name, [string]$Default = '') {
    if (Test-Path -LiteralPath $envFile) {
        foreach ($line in [IO.File]::ReadAllLines($envFile)) { if ($line -match "^\s*$Name=(.*)$") { return $Matches[1].Trim() } }
    }
    return $Default
}
function Set-Settings([hashtable]$Values) {
    $lines = New-Object Collections.Generic.List[string]
    if (Test-Path -LiteralPath $envFile) { $lines.AddRange([string[]][IO.File]::ReadAllLines($envFile)) }
    foreach ($name in $Values.Keys) {
        $index = $lines.FindIndex([Predicate[string]] { param($l) $l -match "^\s*$name=" })
        if ($index -ge 0) { $lines[$index] = "$name=$($Values[$name])" } else { $lines.Add("$name=$($Values[$name])") }
    }
    # Written beside the file first, so a crash cannot leave half a settings file.
    [IO.File]::WriteAllText("$envFile.new", (($lines -join "`r`n") + "`r`n"), $utf8)
    Move-Item -LiteralPath "$envFile.new" -Destination $envFile -Force
}
function Test-Enabled { (Get-Setting 'COMPOSE_FILE') -like '*compose.cluster.yaml*' }
function Get-NodeName([string]$Name) { Get-Setting ($Name.ToUpper() + '_NAME') "postgres-$Name" }

# ---------- docker and SQL ----------
function Invoke-Compose { Push-Location -LiteralPath $StackDir; try { docker compose @args | Out-Host; $script:composeOk = ($LASTEXITCODE -eq 0) } finally { Pop-Location } }
function Test-Running([string]$Name) { (docker ps -q --filter "name=^$Name`$") -ne $null }
function Invoke-Sql([string]$Sql, [string]$On = $Container, [string]$Database = 'postgres', [int]$Timeout = 0) {
    $connection = "dbname=$Database"
    if ($Timeout) { $Sql = "SET statement_timeout = '${Timeout}s';`n$Sql" }
    $output = $Sql | docker exec -i -e PGPASSWORD $On psql -U postgres -w -d $connection -At -q -v ON_ERROR_STOP=1 2>&1 | ForEach-Object { "$_" }
    [pscustomobject]@{ Ok = ($LASTEXITCODE -eq 0); Text = (($output -join "`n").Trim()) }
}
function Get-Value([string]$Sql, [string]$On = $Container, [string]$Database = 'postgres') {
    $result = Invoke-Sql $Sql $On $Database
    if (-not $result.Ok) { throw "SQL failed on ${On}: $($result.Text -replace "'[^']*'", "'***'")" }
    $result.Text
}
function Initialize-AdminPassword([string]$On = $Container) {
    if ((Invoke-Sql 'SELECT 1;' $On).Ok) { return }
    $secure = Read-Host "Password for the postgres administrator" -AsSecureString
    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { $env:PGPASSWORD = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
    if (-not (Invoke-Sql 'SELECT 1;' $On).Ok) { Stop-WithError "Cannot sign in to $On as postgres. Nothing changed." }
}
function Wait-Until([scriptblock]$Check, [int]$Seconds = 90) {
    $end = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $end) { try { if (& $Check) { return $true } } catch { }; Start-Sleep -Seconds 2 }
    return $false
}
function Wait-Ready([string]$On = $Container) { Wait-Until { (Invoke-Sql 'SELECT 1;' $On).Ok } }
function New-Secret {
    $alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnpqrstuvwxyz23456789'
    $bytes = New-Object byte[] 28
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    'Rp7-' + (-join ($bytes | ForEach-Object { $alphabet[$_ % $alphabet.Length] }))
}
function Get-Network { docker inspect $Container --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' | ForEach-Object { ($_ -split '\s+')[0] } }
function New-Volume([string]$Name) {
    $volume = '{0}_{1}_{2}' -f (Get-Setting 'CLUSTER_PREFIX' 'postgres-db'), $Name, (Get-Date -Format 'yyyyMMddHHmmss')
    docker volume create $volume | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Docker could not create a volume.' }
    $volume
}

# ---------- replication ----------
# Server settings are not replicated, so every node gets the same value. Otherwise
# a promoted standby would stop waiting for confirmation without any warning.
function Set-NodeSync([string]$On, [string]$Names) {
    Get-Value "ALTER SYSTEM SET synchronous_standby_names = '$Names';" $On | Out-Null
    Get-Value 'SELECT pg_reload_conf();' $On | Out-Null
}
# CDC may not read a change before both standbys have it. Otherwise, after a failover,
# it would hold a position the new primary never had and skip new changes.
function Set-CdcLimit([string]$Names) {
    Get-Value "ALTER SYSTEM SET synchronized_standby_slots = '$(if ($Names) { $nodes -join ', ' })';" | Out-Null
    Get-Value 'SELECT pg_reload_conf();' | Out-Null
}
function Set-Sync([string]$Names) {
    Set-Settings @{ SYNC_MODE = $(if ($Names) { 'sync' } else { 'async' }) }
    Set-NodeSync $Container $Names
    Set-CdcLimit $Names
    foreach ($name in $nodes) { if (Test-Running (Get-NodeName $name)) { Set-NodeSync (Get-NodeName $name) $Names } }
}
function Get-Streaming { Get-Value "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming' AND application_name IN ('standby1','standby2');" }
function Set-Slot([string]$Name) {
    Get-Value "SELECT pg_create_physical_replication_slot('$Name', true) WHERE NOT EXISTS (SELECT 1 FROM pg_replication_slots WHERE slot_name = '$Name');" | Out-Null
}
# Copies the primary into a new volume and starts it as the named standby.
function Copy-Node([string]$Name, [string]$Volume) {
    Write-Step "Copying the primary to $Name"
    $nodeName = Get-NodeName $Name
    docker rm -f $nodeName 2>&1 | Out-Null
    if ((Get-Value "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$Name' AND NOT active;") -eq '1') { Get-Value "SELECT pg_drop_replication_slot('$Name');" | Out-Null }
    Set-Slot $Name
    $saved = $env:PGPASSWORD
    try {
        $env:PGPASSWORD = Get-Setting 'REPLICATION_PASSWORD'
        docker run --rm --network (Get-Network) -e PGPASSWORD -v "${Volume}:/var/lib/postgresql/data" --user postgres --entrypoint pg_basebackup $Image -d "host=$Container user=replicator dbname=postgres application_name=$Name" -w -D /var/lib/postgresql/data -R -X stream -S $Name -c fast 2>&1 | ForEach-Object { "$_" } | Out-Host
        $copied = $LASTEXITCODE -eq 0
    }
    finally { $env:PGPASSWORD = $saved }
    if (-not $copied) { throw "The copy to $Name failed." }
    Set-Settings @{ ($Name.ToUpper() + '_VOLUME') = $Volume; STANDBY_COUNT = '1' }
    Invoke-Compose up -d --no-deps $Name
    if (-not $composeOk) { throw "$Name did not start." }
    if (-not (Wait-Until { (Get-Value "SELECT count(*) FROM pg_stat_replication WHERE application_name = '$Name' AND state = 'streaming';") -eq '1' })) { throw "$Name is not receiving changes. Check: docker logs $nodeName" }
}
# Logical slots (Debezium) are copied to the standbys only when marked for failover,
# and only after they move. A slot can be marked only while unused, so its connector
# is stopped for a moment. A message every minute keeps the slot moving when the
# captured tables are quiet; Debezium reads it and publishes nothing for it.
function Set-FailoverSlots {
    $rows = Get-Value "SELECT slot_name || '|' || database || '|' || failover FROM pg_replication_slots WHERE slot_type = 'logical' AND NOT temporary AND NOT synced;"
    if (-not $rows) { return }
    $used = @{}
    try {
        foreach ($c in @(Invoke-RestMethod "$ConnectUrl/connectors" -TimeoutSec 5 | ForEach-Object { $_ })) {
            $config = Invoke-RestMethod "$ConnectUrl/connectors/$c/config" -TimeoutSec 5
            if ($config.'slot.name') { $used[[string]$config.'slot.name'] = @{ Name = $c; Config = $config } }
        }
    }
    catch { Write-Host "Kafka Connect is not answering at $ConnectUrl. Run later: cluster.ps1 -Action slots" -ForegroundColor Yellow }
    foreach ($row in $rows -split "`n") {
        $slot, $database, $marked = $row.Trim() -split '\|'
        $connector = $used[$slot]
        try {
            $change = $connector -and $connector.Config.'message.prefix.exclude.list' -ne 'heartbeat'
            if ($connector -and ($change -or $marked -ne 'true')) {
                Invoke-RestMethod "$ConnectUrl/connectors/$($connector.Name)/stop" -Method Put -TimeoutSec 10 | Out-Null
                $connector.Stopped = $true
                Wait-Until { (Get-Value "SELECT active FROM pg_replication_slots WHERE slot_name = '$slot';") -eq 'f' } 40 | Out-Null
                if ($change) {
                    $connector.Config | Add-Member -NotePropertyName 'message.prefix.exclude.list' -NotePropertyValue 'heartbeat' -Force
                    $connector.Config | Add-Member -NotePropertyName 'slot.failover' -NotePropertyValue 'true' -Force
                    Invoke-RestMethod "$ConnectUrl/connectors/$($connector.Name)/config" -Method Put -ContentType 'application/json' -Body ($connector.Config | ConvertTo-Json) -TimeoutSec 20 | Out-Null
                }
            }
            if ($marked -ne 'true') {
                $done = Invoke-Sql "ALTER_REPLICATION_SLOT $slot (FAILOVER true);" $Container "$database replication=database"
                if (-not $done.Ok) { Write-Host "Slot $slot could not be marked for failover: $($done.Text)" -ForegroundColor Yellow }
            }
            if ($connector) { Get-Value "SELECT cron.schedule_in_database('cdc-heartbeat-$database', '* * * * *', `$`$SELECT pg_logical_emit_message(true, 'heartbeat', '')`$`$, '$database');" | Out-Null }
        }
        finally { if ($connector.Stopped) { try { Invoke-RestMethod "$ConnectUrl/connectors/$($connector.Name)/resume" -Method Put -TimeoutSec 10 | Out-Null } catch { Write-Host "Resume connector $($connector.Name) by hand." -ForegroundColor Yellow } } }
    }
}
function Get-SlotConnectors {
    $list = @()
    foreach ($c in @(Invoke-RestMethod "$ConnectUrl/connectors" -TimeoutSec 5 | ForEach-Object { $_ })) {
        $slot = (Invoke-RestMethod "$ConnectUrl/connectors/$c/config" -TimeoutSec 5).'slot.name'
        if ($slot) { $list += [pscustomobject]@{ Name = $c; Slot = [string]$slot; State = [string](Invoke-RestMethod "$ConnectUrl/connectors/$c/status" -TimeoutSec 5).connector.state } }
    }
    $list
}
# Stopped during a switch: a running connector that does not find its slot creates a
# new one and silently skips everything in between.
function Stop-Connectors {
    try {
        foreach ($c in @(Get-SlotConnectors)) {
            if ($c.State -in 'STOPPED', 'PAUSED') { continue }
            Invoke-RestMethod "$ConnectUrl/connectors/$($c.Name)/stop" -Method Put -TimeoutSec 10 | Out-Null
            $script:stopped += $c
        }
        if ($script:stopped) { if (-not (Wait-Until { @(Get-SlotConnectors | Where-Object { $_.Name -in $script:stopped.Name -and $_.State -ne 'STOPPED' }).Count -eq 0 } 40)) { throw 'not stopped' } }
        return $true
    }
    catch { return $false }
}
function Resume-Connectors { foreach ($c in $script:stopped) { try { Invoke-RestMethod "$ConnectUrl/connectors/$($c.Name)/resume" -Method Put -TimeoutSec 10 | Out-Null } catch { Write-Host "Resume connector $($c.Name) by hand." -ForegroundColor Yellow } } }
# The standby must hold a usable copy of every CDC slot.
function Test-SlotCopies([string]$On, [string[]]$Slots) {
    foreach ($slot in $Slots) { if ((Invoke-Sql "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$slot' AND (synced OR NOT pg_is_in_recovery()) AND NOT temporary AND invalidation_reason IS NULL;" $On).Text -ne '1') { return $false } }
    return $true
}
# Restarts connectors that failed during a switch, until each one using a slot runs.
function Restore-Connectors {
    try { $names = @(Invoke-RestMethod "$ConnectUrl/connectors" -TimeoutSec 5 | ForEach-Object { $_ }) }
    catch { Write-Host "Kafka Connect is not answering at $ConnectUrl. Check CDC." -ForegroundColor Yellow; return }
    foreach ($c in $names) {
        $slot = (Invoke-RestMethod "$ConnectUrl/connectors/$c/config" -TimeoutSec 5).'slot.name'
        if (-not $slot) { continue }
        Write-Step "Waiting for CDC ($c)"
        $script:stable = 0
        $running = Wait-Until {
            $status = Invoke-RestMethod "$ConnectUrl/connectors/$c/status" -TimeoutSec 5
            $states = @($status.connector.state) + @($status.tasks | ForEach-Object { $_.state })
            if ($states -contains 'STOPPED' -or $states -contains 'PAUSED') { return $true }
            if ($states -contains 'FAILED') { $script:stable = 0; Invoke-RestMethod "$ConnectUrl/connectors/$c/restart?includeTasks=true&onlyFailed=true" -Method Post -ContentType "application/json" -TimeoutSec 10 | Out-Null; Start-Sleep -Seconds 8; return $false }
            # A task reports RUNNING while it is still connecting, so the slot decides.
            if ((Get-Value "SELECT active FROM pg_replication_slots WHERE slot_name = '$slot';") -eq 't') { $script:stable++ } else { $script:stable = 0 }
            $script:stable -ge 5
        } 180
        if (-not $running) { Write-Host "CDC ($c) is not running. Restart it in the CDC Control Room." -ForegroundColor Yellow }
    }
}

# ---------- actions ----------
function Enable-Cluster {
    $base = Join-Path $StackDir 'compose.yaml'
    foreach ($file in $base, $clusterFile) { if (-not (Test-Path -LiteralPath $file)) { Stop-WithError "File not found: $file" } }
    if ((Get-Setting 'COMPOSE_FILE') -notlike '*compose.policy.yaml*') { Stop-WithError 'Apply the password policy first (apply.ps1).' }
    $volume = docker inspect $Container --format '{{range .Mounts}}{{if eq .Destination \"/var/lib/postgresql/data\"}}{{.Name}}{{end}}{{end}}'
    $expected = Get-Setting 'PRIMARY_VOLUME' "$(Get-Setting 'CLUSTER_PREFIX' 'postgres-db')_postgres_data"
    if ($volume -ne $expected) { Stop-WithError "$Container uses volume '$volume', expected '$expected'." }
    Initialize-AdminPassword
    if ((Get-Value 'SHOW wal_level;') -ne 'logical') { Stop-WithError 'wal_level must be logical.' }
    $databases = Get-Value 'SELECT count(*) FROM pg_database;'
    Confirm-Word 'ENABLE' "$Container restarts once: every application is disconnected for about a minute. Check that no Airflow job is running."

    Write-Step 'Backing up every database'
    New-Item -ItemType Directory -Force $backups | Out-Null
    $dump = Join-Path $backups ('{0}_before_cluster_{1}.sql' -f $Container, (Get-Date -Format 'yyyyMMdd_HHmmss'))
    docker exec -e PGPASSWORD $Container pg_dumpall -U postgres -w -f /tmp/cluster_backup.sql
    if ($LASTEXITCODE -ne 0) { Stop-WithError 'Backup failed. Nothing changed.' }
    docker cp "${Container}:/tmp/cluster_backup.sql" $dump | Out-Null
    $copied = (Test-Path -LiteralPath $dump) -and (Select-String -LiteralPath $dump -Pattern 'PostgreSQL database cluster dump complete' -Quiet)
    docker exec $Container rm -f /tmp/cluster_backup.sql
    if (-not $copied) { Stop-WithError 'Backup is incomplete. Nothing changed.' }
    Write-Host "Backup: $dump"

    Write-Step 'Building the server image'
    docker build -q -t $Image $policyDir | Out-Null
    if ($LASTEXITCODE -ne 0) { Stop-WithError 'Image build failed. Nothing changed.' }

    $envBytes = [IO.File]::ReadAllBytes($envFile)
    $savedEnv = "$envFile.before_cluster_$(Get-Date -Format 'yyyyMMdd_HHmmss')"
    $restarted = $false
    try {
        Write-Step 'Preparing the primary'
        $secret = New-Secret
        Get-Value "DO `$`$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'replicator') THEN CREATE ROLE replicator; END IF; END `$`$;" | Out-Null
        Get-Value "ALTER ROLE replicator LOGIN REPLICATION PASSWORD '$secret' VALID UNTIL 'infinity';" | Out-Null
        foreach ($setting in "wal_log_hints = 'on'", "hot_standby_feedback = 'on'", "sync_replication_slots = 'on'", "wal_keep_size = '1GB'", "max_slot_wal_keep_size = '20GB'") { Get-Value "ALTER SYSTEM SET $setting;" | Out-Null }
        # Replication signs in with a password from every address.
        $hba = @'
f="$PGDATA/pg_hba.conf"
cp "$f" "$f.before_cluster" &&
sed -E -i 's/^((local|host)[[:space:]]+replication[[:space:]].*)[[:space:]]trust[[:space:]]*$/\1 scram-sha-256/' "$f" &&
{ grep -qE '^host[[:space:]]+replication[[:space:]]+replicator' "$f" || echo 'host replication replicator samenet scram-sha-256' >> "$f"; }
#
'@ -replace "`r", ''
        $hba | docker exec -i -u postgres $Container sh
        if ($LASTEXITCODE -ne 0) { throw 'pg_hba.conf could not be changed.' }
        Get-Value 'SELECT pg_reload_conf();' | Out-Null
        if ((Get-Value 'SELECT count(*) FROM pg_hba_file_rules WHERE error IS NOT NULL;') -ne '0') { throw 'pg_hba.conf has an error.' }

        [IO.File]::WriteAllBytes($savedEnv, $envBytes)
        $compose = Get-Setting 'COMPOSE_FILE'
        if (-not (Test-Enabled)) { $compose = "$compose;$([IO.Path]::GetFullPath($clusterFile))" }
        Set-Settings @{ COMPOSE_FILE = $compose; POLICY_FILE = ([IO.Path]::GetFullPath((Join-Path $policyDir 'compose.policy.yaml')).Replace([char]92, [char]47)); PRIMARY_VOLUME = $volume; STANDBY1_VOLUME = (New-Volume 'standby1'); STANDBY2_VOLUME = (New-Volume 'standby2'); STANDBY_COUNT = '0'; REPLICATION_PASSWORD = $secret }
        Write-Step "Restarting $Container"
        $restarted = $true
        Invoke-Compose up -d --no-deps postgres
        if (-not $composeOk -or -not (Wait-Ready)) { throw "$Container did not start." }
        if ((Get-Value 'SELECT count(*) FROM pg_database;') -ne $databases -or (Get-Value 'SHOW wal_log_hints;') -ne 'on') { throw "$Container did not start with the expected data." }

        foreach ($name in $nodes) { Copy-Node $name (Get-Setting ($name.ToUpper() + '_VOLUME')) }
        Set-FailoverSlots
        Write-Step 'Turning on confirmed commits'
        Set-Sync $syncNames
        if (-not (Wait-Until { (Get-Value "SELECT count(*) FROM pg_stat_replication WHERE sync_state = 'quorum';") -eq '2' } 30)) { throw 'The standbys are not confirming commits.' }
        if (-not (Invoke-Sql 'SELECT txid_current();' -Timeout 10).Ok) { throw 'A test commit was not confirmed.' }
    }
    catch {
        Write-Host $_.Exception.Message -ForegroundColor Yellow
        Write-Host 'Going back to a single server.' -ForegroundColor Yellow
        try { Get-Value "ALTER SYSTEM SET synchronous_standby_names = '';" | Out-Null; Get-Value "ALTER SYSTEM SET synchronized_standby_slots = '';" | Out-Null; Get-Value 'SELECT pg_reload_conf();' | Out-Null } catch { }
        foreach ($name in $nodes) { docker rm -f (Get-NodeName $name) 2>&1 | Out-Null; try { Wait-Until { (Get-Value "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$name' AND active;") -eq '0' } 20 | Out-Null; Get-Value "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE slot_name = '$name';" | Out-Null } catch { } }
        [IO.File]::WriteAllBytes($envFile, $envBytes)
        if ($restarted) { Invoke-Compose up -d --no-deps postgres; if (-not (Wait-Ready)) { Stop-WithError "The server did not start. Check: docker logs $Container. Backup: $dump" } }
        Stop-WithError 'The cluster was not enabled. The single server is running.'
    }
    Write-Host 'The cluster is running: one primary, two standbys.' -ForegroundColor Green
    Show-Status
}

function Show-Status {
    $problems = @()
    $sync = Get-Value 'SHOW synchronous_standby_names;'
    Write-Host ("Primary   {0}  {1}  volume {2}" -f $Container, (Get-Value 'SELECT pg_current_wal_lsn();'), (Get-Setting 'PRIMARY_VOLUME'))
    if ((Get-Value 'SELECT pg_is_in_recovery();') -ne 'f') { $problems += "$Container is not a primary." }
    foreach ($name in $nodes) {
        $row = Get-Value "SELECT state || '|' || sync_state || '|' || COALESCE(pg_wal_lsn_diff(pg_current_wal_lsn(), flush_lsn), 0) || '|' || COALESCE(round(extract(epoch FROM replay_lag) * 1000), 0) FROM pg_stat_replication WHERE application_name = '$name';"
        if ($row) { $f = $row -split '\|'; Write-Host ("{0}  {1}  {2}  behind {3} bytes  delay {4} ms  volume {5}" -f $name, $f[0], $f[1], $f[2], $f[3], (Get-Setting ($name.ToUpper() + '_VOLUME'))) }
        else { Write-Host "$name  not connected" -ForegroundColor Yellow; $problems += "$name is not connected, so CDC waits for it. Check: docker logs $(Get-NodeName $name). If it cannot recover: cluster.ps1 -Action rebuild -Node $name" }
        if ($row -and $row -notlike 'streaming*') { $problems += "$name is still catching up." }
    }
    foreach ($name in $nodes) { if (Test-Running (Get-NodeName $name)) { $value = Invoke-Sql 'SHOW synchronous_standby_names;' (Get-NodeName $name); if ($value.Text -ne $sync) { $problems += "$name has a different commit mode. Run: cluster.ps1 -Action mode -Mode $(if ($sync) { 'sync' } else { 'async' })" } } }
    Write-Host ("Commits   {0}" -f $(if ($sync) { 'confirmed by at least one standby' } else { 'NOT confirmed by a standby' }))
    if (-not $sync) { $problems += 'Commits do not wait for a standby: data can be lost. Run: cluster.ps1 -Action mode -Mode sync' }
    elseif ((Get-Streaming) -eq '0') { $problems += 'No standby is connected: writes are waiting. Start a standby, or run: cluster.ps1 -Action mode -Mode async' }
    foreach ($row in (Get-Value "SELECT slot_name || '|' || slot_type || '|' || active || '|' || COALESCE(wal_status, '') || '|' || failover || '|' || pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) FROM pg_replication_slots ORDER BY 1;") -split "`n") {
        if (-not $row.Trim()) { continue }
        $f = $row.Trim() -split '\|'
        Write-Host ("Slot      {0}  {1}  active {2}  keeps {3}" -f $f[0], $f[1], $f[2], $f[5])
        if ($f[3] -eq 'lost') { $problems += "Slot $($f[0]) has lost changes it needs." }
        if ($f[1] -eq 'logical') {
            if ($f[4] -ne 'true') { $problems += "Slot $($f[0]) will not survive a failover. Run: cluster.ps1 -Action slots" }
            else { foreach ($name in $nodes) { if (Test-Running (Get-NodeName $name)) { $copy = Invoke-Sql "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$($f[0])' AND synced AND NOT temporary;" (Get-NodeName $name); if ($copy.Text -ne '1') { $problems += "Slot $($f[0]) is not yet copied to $name. Allow five minutes." } } } }
        }
    }
    try {
        foreach ($c in @(Get-SlotConnectors)) {
            $status = Invoke-RestMethod "$ConnectUrl/connectors/$($c.Name)/status" -TimeoutSec 5
            if ((@($status.connector.state) + @($status.tasks | ForEach-Object { $_.state })) -contains 'FAILED') { $problems += "CDC ($($c.Name)) has failed. Run: cluster.ps1 -Action slots" }
        }
    }
    catch { $problems += "Kafka Connect is not answering at $ConnectUrl." }
    if ($problems) { foreach ($p in $problems) { Write-Host "PROBLEM: $p" -ForegroundColor Yellow }; $script:exitCode = 1 } else { Write-Host 'No problems.' -ForegroundColor Green }
}

function Test-Cluster {
    $script:failed = 0
    function Check([string]$Name, [bool]$Ok) { if ($Ok) { Write-Host "PASS  $Name" -ForegroundColor Green } else { Write-Host "FAIL  $Name" -ForegroundColor Red; $script:failed++ } }
    $table = 'cluster_test_' + (Get-Random -Maximum 1000000)
    Check 'The primary accepts writes' ((Get-Value 'SELECT pg_is_in_recovery();') -eq 'f')
    Check 'Commits wait for a standby' ((Get-Value 'SHOW synchronous_standby_names;') -eq $syncNames -and (Get-Value 'SHOW synchronous_commit;') -in 'on', 'remote_apply')
    Check 'CDC does not read ahead of the standbys' ((Get-Value 'SHOW synchronized_standby_slots;') -eq ($nodes -join ', '))
    Check 'Two standbys confirm commits' ((Get-Value "SELECT count(*) FROM pg_stat_replication WHERE sync_state = 'quorum' AND state = 'streaming';") -eq '2')
    try {
        Check 'A test row is written' ((Invoke-Sql "CREATE TABLE $table AS SELECT 'ok' AS v;" -Timeout 15).Ok)
        foreach ($name in $nodes) {
            $on = Get-NodeName $name
            Check "$name receives it" (Wait-Until { (Get-Value "SELECT v FROM $table;" $on) -eq 'ok' } 15)
            Check "$name would confirm commits after a failover" ((Get-Value 'SHOW synchronous_standby_names;' $on) -eq $syncNames)
            Check "$name refuses writes" (-not (Invoke-Sql "INSERT INTO $table VALUES ('no');" $on).Ok)
            Check "$name has every database" ((Get-Value 'SELECT count(*) FROM pg_database;' $on) -eq (Get-Value 'SELECT count(*) FROM pg_database;'))
            Check "$name enforces the password policy" ((Get-Value 'SHOW credcheck.password_min_length;' $on) -eq '14')
            Check "$name keeps its own change position" ((Get-Value "SELECT active FROM pg_replication_slots WHERE slot_name = '$name';") -eq 't')
        }
    }
    finally { Invoke-Sql "DROP TABLE IF EXISTS $table;" | Out-Null }
    foreach ($slot in (Get-Value "SELECT slot_name FROM pg_replication_slots WHERE slot_type = 'logical' AND NOT temporary;") -split "`n") {
        if (-not $slot.Trim()) { continue }
        foreach ($name in $nodes) { Check "Slot $($slot.Trim()) is copied to $name" (Wait-Until { (Get-Value "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$($slot.Trim())' AND synced AND NOT temporary;" (Get-NodeName $name)) -eq '1' } 300) }
    }
    Check 'Replication needs a password' ((Get-Value "SELECT count(*) FROM pg_hba_file_rules WHERE auth_method = 'trust';") -eq '0')
    if ($script:failed) { $script:exitCode = 1; Write-Host "$($script:failed) failed" -ForegroundColor Red } else { Write-Host 'All checks passed' -ForegroundColor Green }
}

function Invoke-Failover {
    $running = @($nodes | Where-Object { Test-Running (Get-NodeName $_) })
    if (-not $running) { Stop-WithError 'No standby is running.' }
    Initialize-AdminPassword (Get-NodeName $running[0])
    $primaryUp = (Test-Running $Container) -and (Invoke-Sql 'SELECT 1;').Ok
    $state = if ($primaryUp) { 'The primary is running: this is a planned switch.' } else { 'The primary is not answering.' }
    Confirm-Word 'FAILOVER' "$state Applications are disconnected for about a minute."

    $cdcStopped = Stop-Connectors
    if (-not $cdcStopped) {
        if (-not $AllowDataLoss) { Resume-Connectors; Stop-WithError "CDC could not be stopped at $ConnectUrl. Start Kafka Connect, or stop it completely and use -AllowDataLoss (CDC only: check it afterwards). Nothing changed." }
        Write-Host 'CDC could not be stopped. Check it afterwards.' -ForegroundColor Yellow
    }
    $slots = @($script:stopped | ForEach-Object { $_.Slot })
    if ($primaryUp -and -not $AllowDataLoss) {
        foreach ($name in $running) { if (-not (Test-SlotCopies (Get-NodeName $name) $slots)) { Resume-Connectors; Stop-WithError "The CDC position is not copied to $name yet. Wait five minutes, then try again (see status). Nothing changed." } }
    }
    # The old primary is stopped first, so two servers never accept writes.
    Write-Step 'Stopping the old primary'
    docker stop -t 60 $Container | Out-Null
    if (Test-Running $Container) { Resume-Connectors; Stop-WithError "$Container could not be stopped. Nothing changed." }
    $oldVolume = Get-Setting 'PRIMARY_VOLUME'
    $undo = { if ($primaryUp) { docker start $Container | Out-Null; Wait-Ready | Out-Null }; Resume-Connectors }

    $positions = @()
    foreach ($name in $running) {
        $on = Get-NodeName $name
        # Wait until everything received has also been applied.
        $script:last = ''
        Wait-Until {
            $now = Get-Value 'SELECT pg_last_wal_replay_lsn();' $on
            $same = $now -eq $script:last; $script:last = $now
            $same -and (Get-Value 'SELECT pg_last_wal_receive_lsn() IS NULL OR pg_last_wal_replay_lsn() >= pg_last_wal_receive_lsn();' $on) -eq 't'
        } 60 | Out-Null
        $value = Invoke-Sql "SELECT pg_wal_lsn_diff(GREATEST(COALESCE(pg_last_wal_receive_lsn(), '0/0'), pg_last_wal_replay_lsn()), '0/0');" $on
        if ($value.Ok -and $value.Text -match '^\d+$') { $positions += [pscustomobject]@{ Name = $name; Position = [decimal]$value.Text; Cdc = (Test-SlotCopies $on $slots) } }
    }
    if (-not $positions) { & $undo; Stop-WithError 'No standby can be read. Nothing changed.' }
    # With one standby missing, the missing one may be the only holder of the last commits.
    if ($positions.Count -lt 2 -and -not $AllowDataLoss -and -not $primaryUp) {
        Resume-Connectors
        Stop-WithError "Only $($positions[0].Name) can be read, so the last confirmed commits may be missing from it. Start the other standby, or start $Container again (docker start $Container). Use -AllowDataLoss only if neither can be recovered. Nothing changed."
    }
    # A primary that stopped cleanly has sent everything to the connected standbys; check it.
    if ($primaryUp) {
        $control = docker run --rm -v "${oldVolume}:/var/lib/postgresql/data:ro" --entrypoint pg_controldata $Image -D /var/lib/postgresql/data
        $clean = ($control -match 'Database cluster state:\s+shut down$').Count -gt 0
        $last = (($control | Where-Object { $_ -match '^Latest checkpoint location:' }) -split ':\s+')[1]
        $best = $positions | Sort-Object Position -Descending | Select-Object -First 1
        $parts = $last.Trim() -split '/'
        $end = [decimal]([Convert]::ToUInt64($parts[0], 16)) * 4294967296 + [decimal]([Convert]::ToUInt64($parts[1], 16))
        if ((-not $clean -or $best.Position -lt $end) -and -not $AllowDataLoss) { & $undo; Stop-WithError 'The standby has not received everything. The old primary was started again. Try later.' }
    }
    $chosen = ($positions | Sort-Object Position, Cdc -Descending | Select-Object -First 1).Name
    $chosenContainer = Get-NodeName $chosen
    # Set before the promotion, so the new primary never accepts an unconfirmed commit.
    try { Set-NodeSync $chosenContainer $(if ((Get-Setting 'SYNC_MODE') -eq 'async') { '' } else { $syncNames }) } catch { & $undo; Stop-WithError $_.Exception.Message }
    Write-Step "Promoting $chosen"
    docker exec -u postgres $chosenContainer pg_ctl promote -w -t 60 -D /var/lib/postgresql/data | Out-Null
    if ($LASTEXITCODE -ne 0) { & $undo; Stop-WithError "$chosen could not be promoted. $(if ($primaryUp) {'The old primary was started again.'})" }
    docker stop -t 60 $chosenContainer | Out-Null
    docker rm $chosenContainer | Out-Null
    $newVolume = Get-Setting ($chosen.ToUpper() + '_VOLUME')
    try { $empty = New-Volume $chosen } catch { Stop-WithError "Docker could not create a volume. The promoted data is in $newVolume." }
    Set-Settings @{ PRIMARY_VOLUME = $newVolume; ($chosen.ToUpper() + '_VOLUME') = $empty }
    Invoke-Compose up -d --no-deps postgres
    if (-not $composeOk -or -not (Wait-Ready)) { Stop-WithError "$Container did not start on $newVolume. Check: docker logs $Container" }
    foreach ($name in $nodes) { Set-Slot $name }
    if ((Get-Value 'SELECT pg_is_in_recovery();') -ne 'f') { Stop-WithError "$Container is not a primary." }
    $other = $nodes | Where-Object { $_ -ne $chosen }
    if (Test-Running (Get-NodeName $other)) {
        if (-not (Wait-Until { (Get-Streaming) -eq '1' } 60)) { Write-Host "$other has not reconnected. Rebuild it: cluster.ps1 -Action rebuild -Node $other" -ForegroundColor Yellow }
    }
    if ((Get-Setting 'SYNC_MODE') -ne 'async') { Set-CdcLimit $syncNames }
    foreach ($c in $script:stopped) {
        if (Test-SlotCopies $Container @($c.Slot)) { continue }
        # Without the position CDC reads the tables again. Deletes made in between are missed.
        Write-Host "The CDC position ($($c.Name)) was not on the new primary: CDC reads its tables again." -ForegroundColor Yellow
        try { Invoke-RestMethod "$ConnectUrl/connectors/$($c.Name)/offsets" -Method Delete -TimeoutSec 30 | Out-Null } catch { Write-Host "The stored position could not be reset: $($_.Exception.Message). Reset it before resuming CDC." -ForegroundColor Red; $script:stopped = @($script:stopped | Where-Object { $_.Name -ne $c.Name }) }
    }
    Resume-Connectors
    Restore-Connectors
    Write-Host "$chosen is now the primary, still named $Container." -ForegroundColor Green
    Write-Host "The old primary data is kept in volume $oldVolume."
    Write-Host "Next: cluster.ps1 -Action rebuild -Node $chosen"
    Write-Host 'CDC waits until both standbys run again.'
    if ((Get-Streaming) -eq '0') { Write-Host 'No standby is connected, so writes wait. Rebuild now, or run: cluster.ps1 -Action mode -Mode async' -ForegroundColor Yellow }
}

function Invoke-Rebuild {
    if (-not $Node) { Stop-WithError 'Give -Node standby1 or -Node standby2.' }
    Confirm-Word 'REBUILD' "$Node is copied again from the primary into a new volume. The old volume is kept."
    $old = Get-Setting ($Node.ToUpper() + '_VOLUME')
    try { Copy-Node $Node (New-Volume $Node) } catch { Stop-WithError $_.Exception.Message }
    Write-Host "$Node is running. Old volume, if it holds anything: $old" -ForegroundColor Green
}

function Disable-Cluster {
    if ((Get-Value 'SELECT pg_is_in_recovery();') -ne 'f') { Stop-WithError "$Container is not a primary." }
    Confirm-Word 'DISABLE' 'The standbys are removed and data is kept on one server only. Volumes are kept.'
    Set-Sync ''
    Set-Settings @{ STANDBY_COUNT = '0' }
    foreach ($name in $nodes) {
        docker rm -f (Get-NodeName $name) 2>&1 | Out-Null
        Wait-Until { (Get-Value "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$name' AND active;") -eq '0' } 60 | Out-Null
        Get-Value "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE slot_name = '$name';" | Out-Null
    }
    Write-Host 'Single server. The cluster can be enabled again.' -ForegroundColor Green
}

$exitCode = 0
if ($Action -ne 'enable' -and -not (Test-Enabled)) { Stop-WithError 'The cluster is not enabled.' }
if ($Action -notin 'enable', 'failover') { Initialize-AdminPassword }
try {
    switch ($Action) {
        'enable' { Enable-Cluster }
        'status' { Show-Status }
        'test' { Test-Cluster }
        'failover' { Invoke-Failover }
        'rebuild' { Invoke-Rebuild }
        'mode' {
            if (-not $Mode) { Stop-WithError 'Give -Mode sync or -Mode async.' }
            if ($Mode -eq 'async') { Confirm-Word 'ASYNC' 'Commits stop waiting for a standby. If the primary is lost, the latest data can be lost.'; Set-Sync '' }
            elseif ((Get-Streaming) -eq '0') { Stop-WithError 'No standby is connected: writes would wait.' }
            else { Set-Sync $syncNames }
            Write-Host "Mode: $Mode" -ForegroundColor Green
        }
        'slots' { Set-FailoverSlots; Restore-Connectors; Write-Host 'Done.' -ForegroundColor Green }
        'disable' { Disable-Cluster }
    }
}
catch { Stop-WithError $_.Exception.Message }
$env:PGPASSWORD = $originalPassword
exit $exitCode
