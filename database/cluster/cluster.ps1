# One primary and two standbys. A commit is confirmed only after a standby has also
# written it to disk, so losing the primary loses no confirmed data.
#
#   cluster.ps1 -Action auto        keep working by itself while one node is left
#   cluster.ps1 -Action manual      turn that off
#   cluster.ps1 -Action pause       hold the watchdog before maintenance (resume ends it)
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
    [Parameter(Mandatory = $true)][ValidateSet('enable', 'status', 'test', 'failover', 'rebuild', 'mode', 'slots', 'disable', 'auto', 'manual', 'watch', 'pause', 'resume')][string]$Action,
    [ValidateSet('standby1', 'standby2')][string]$Node,
    [ValidateSet('sync', 'async')][string]$Mode,
    [switch]$AllowDataLoss,
    [switch]$Yes,
    [switch]$Auto,
    [string]$TaskName = 'DlpPostgresWatchdog',
    [string]$StackDir = 'C:\DataEngineering\postgres-cluster',
    [string]$Container = 'dlp-postgres-primary',
    [string]$Image = 'dlp-postgres:17',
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
$stateFile = Join-Path $StackDir 'cluster-state.json'
$pauseFile = Join-Path $StackDir 'cluster-watchdog.paused'
$beatFile = Join-Path $StackDir 'cluster-watchdog.beat'
$logFile = Join-Path $StackDir 'cluster-watchdog.log'
$sqlUser = 'postgres'
$sqlTimeout = 60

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
function Get-NodeName([string]$Name) { Get-Setting ($Name.ToUpper() + '_NAME') "dlp-postgres-$Name" }

# ---------- docker and SQL ----------
function Invoke-Compose { Push-Location -LiteralPath $StackDir; try { docker compose @args | Out-Host; $script:composeOk = ($LASTEXITCODE -eq 0) } finally { Pop-Location } }
function Test-Running([string]$Name) { (docker ps -q --filter "name=^$Name`$") -ne $null }
function Invoke-Sql([string]$Sql, [string]$On = $Container, [string]$Database = 'postgres', [int]$Timeout = 0) {
    $connection = "dbname=$Database"
    if ($Timeout) { $Sql = "SET statement_timeout = '${Timeout}s';`n$Sql" }
    $output = $Sql | docker exec -i -e PGPASSWORD -e PGCONNECT_TIMEOUT=5 $On timeout $sqlTimeout psql -U $sqlUser -w -d $connection -At -q -v ON_ERROR_STOP=1 2>&1 | ForEach-Object { "$_" }
    [pscustomobject]@{ Ok = ($LASTEXITCODE -eq 0); Text = (($output -join "`n").Trim()) }
}
function Get-Value([string]$Sql, [string]$On = $Container, [string]$Database = 'postgres') {
    $result = Invoke-Sql $Sql $On $Database
    if (-not $result.Ok) { throw "SQL failed on ${On}: $($result.Text -replace "'[^']*'", "'***'")" }
    $result.Text
}
function Initialize-AdminPassword([string]$On = $Container) {
    if ($Auto) {
        # The watchdog uses the replication account, which is not an administrator.
        $script:sqlUser = 'replicator'
        $env:PGPASSWORD = Get-Setting 'REPLICATION_PASSWORD'
        if (-not (Invoke-Sql 'SELECT 1;' $On).Ok) { Stop-WithError "Cannot sign in to $On as replicator." }
        return
    }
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
    $volume = '{0}_{1}_{2}' -f (Get-Setting 'CLUSTER_PREFIX' 'dlp-postgres'), $Name, (Get-Date -Format 'yyyyMMddHHmmss')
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
function Set-CdcLimit([string[]]$List) {
    Get-Value "ALTER SYSTEM SET synchronized_standby_slots = '$($List -join ', ')';" | Out-Null
    Get-Value 'SELECT pg_reload_conf();' | Out-Null
}
function Set-Sync([string]$Names) {
    Set-Settings @{ SYNC_MODE = $(if ($Names) { 'sync' } else { 'async' }) }
    Set-NodeSync $Container $Names
    Set-CdcLimit $(if ($Names) { $nodes } else { @() })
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
    # With TLS on (security/postgres.ps1) only encrypted connections are accepted.
    $tls = if ((Get-Value 'SHOW ssl;') -eq 'on') { ' sslmode=require' } else { '' }
    $saved = $env:PGPASSWORD
    try {
        $env:PGPASSWORD = Get-Setting 'REPLICATION_PASSWORD'
        docker run --rm --network (Get-Network) -e PGPASSWORD -v "${Volume}:/var/lib/postgresql/data" --user postgres --entrypoint pg_basebackup $Image -d "host=postgres user=replicator dbname=postgres application_name=$Name$tls" -w -D /var/lib/postgresql/data -R -X stream -S $Name -c fast 2>&1 | ForEach-Object { "$_" } | Out-Host
        $copied = $LASTEXITCODE -eq 0
        # The copy itself is encrypted; afterwards the standby also checks the primary's
        # certificate against the CA file that came with the copy.
        if ($copied -and $tls) {
            docker run --rm -v "${Volume}:/var/lib/postgresql/data" --user postgres --entrypoint sed $Image -i 's#sslmode=require#sslmode=verify-full sslrootcert=/var/lib/postgresql/data/root.crt#' /var/lib/postgresql/data/postgresql.auto.conf | Out-Null
            $copied = $LASTEXITCODE -eq 0
        }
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
# ---------- automatic mode ----------
# In automatic mode every healthy standby must confirm each commit. The state file
# lists the standbys known to hold every confirmed commit; only those may be promoted.
# The list in the file is always equal to or smaller than what the server enforces:
# a standby leaves the file before the server stops waiting for it, and enters the
# file only after the server waits for it and it has caught up.
function Test-Auto { (Get-Setting 'SYNC_MODE') -eq 'auto' }
function Get-InSync {
    try { @((Get-Content -LiteralPath $stateFile -Raw -ErrorAction Stop | ConvertFrom-Json).in_sync | Where-Object { $_ -in $nodes }) } catch { @() }
}
function Set-InSync([string[]]$List) {
    $json = @{ in_sync = @($List | Where-Object { $_ }); updated = (Get-Date -Format 's') } | ConvertTo-Json
    $bytes = $utf8.GetBytes($json)
    $stream = New-Object IO.FileStream("$stateFile.new", [IO.FileMode]::Create)
    try { $stream.Write($bytes, 0, $bytes.Length); $stream.Flush($true) } finally { $stream.Dispose() }
    Move-Item -LiteralPath "$stateFile.new" -Destination $stateFile -Force
}
function Get-SyncText([string[]]$List) { $l = @($List | Where-Object { $_ }); if ($l.Count) { "ANY $($l.Count) ($(($l | Sort-Object) -join ', '))" } else { '' } }
function Get-Enforced { @([regex]::Matches((Get-Value 'SHOW synchronous_standby_names;'), 'standby[12]') | ForEach-Object { $_.Value }) }
function Set-Enforced([string[]]$List) {
    $l = @($List | Where-Object { $_ } | Sort-Object)
    Get-Value "ALTER SYSTEM SET synchronous_standby_names = '$(Get-SyncText $l)';" | Out-Null
    Get-Value "ALTER SYSTEM SET synchronized_standby_slots = '$($l -join ', ')';" | Out-Null
    Get-Value 'SELECT pg_reload_conf();' | Out-Null
}
function Get-Flush([string]$Name) { [decimal](Get-Value "SELECT COALESCE(max(pg_wal_lsn_diff(flush_lsn, '0/0')), -1) FROM pg_stat_replication WHERE application_name = '$Name' AND state = 'streaming';") }
function Get-Current { [decimal](Get-Value "SELECT pg_wal_lsn_diff(pg_current_wal_flush_lsn(), '0/0');") }
# True once every named standby holds all commits confirmed before the server waited for it.
function Confirm-InSync([string[]]$List) {
    Start-Sleep -Seconds 2
    $target = Get-Current
    Wait-Until { @($List | Where-Object { (Get-Flush $_) -lt $target }).Count -eq 0 } 12
}
function Write-Log([string]$Message) {
    try {
        if ((Test-Path -LiteralPath $logFile) -and (Get-Item -LiteralPath $logFile).Length -gt 2MB) { Move-Item -LiteralPath $logFile -Destination "$logFile.old" -Force }
        [IO.File]::AppendAllText($logFile, "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $Message`r`n", $utf8)
    }
    catch { }
    Write-Host $Message
}
# Only one action changes the cluster at a time.
function Enter-Lock([int]$Seconds) {
    $id = [BitConverter]::ToString([Security.Cryptography.MD5]::Create().ComputeHash($utf8.GetBytes($StackDir.ToLower()))) -replace '-', ''
    $script:mutex = New-Object Threading.Mutex($false, "Local\PostgresCluster-$id")
    try { return $script:mutex.WaitOne([TimeSpan]::FromSeconds($Seconds)) } catch [Threading.AbandonedMutexException] { return $true }
}
function Exit-Lock { try { $script:mutex.ReleaseMutex() } catch { } }
function Invoke-Child([string[]]$Arguments) {
    Exit-Lock
    try {
        $base = '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-Auto', '-Yes', '-StackDir', $StackDir, '-Container', $Container, '-Image', $Image, '-ConnectUrl', $ConnectUrl
        & powershell.exe @base @Arguments 2>&1 | ForEach-Object { if ("$_".Trim()) { Write-Log "    $_" } }
        return ($LASTEXITCODE -eq 0)
    }
    finally { $script:locked = Enter-Lock 120 }
}

function Get-PrimaryState {
    $status = docker inspect $Container --format '{{.State.Status}}' 2>$null
    if (-not $status) { return 'absent' }
    if ($status -eq 'paused') { return 'paused' }
    if ($status -ne 'running') { return 'stopped' }
    $answer = docker exec $Container sh -c 'timeout 5 pg_isready -q -t 4; echo code=$?' 2>$null
    if ($answer -contains 'code=0') { return 'ready' }
    if ($answer -contains 'code=1') { return 'starting' }
    # Compare only this start: an old message must not count.
    $since = docker inspect $Container --format '{{.State.StartedAt}}' 2>$null
    if ((docker logs --since $since --tail 3 $Container 2>&1 | ForEach-Object { "$_" }) -match 'holds no primary data') { return 'damaged' }
    return 'silent'
}
function Update-InSync {
    $enforced = @(Get-Enforced)
    $inSync = @(Get-InSync)
    $now = Get-Current
    $script:history += $now
    if ($script:history.Count -gt 4) { $script:history = @($script:history[-4..-1]) }
    $old = $script:history[0]
    $healthy = @(); $caughtUp = @()
    foreach ($name in $nodes) {
        $flush = Get-Flush $name
        # A standby must have written what the primary had written about ten seconds ago.
        $good = $flush -ge 0 -and ($script:history.Count -lt 4 -or $flush -ge $old)
        if ($good) { $script:bad[$name] = 0; $healthy += $name } else { $script:bad[$name]++ }
        if ($flush -ge 0 -and $flush -ge $script:history[[Math]::Max(0, $script:history.Count - 2)]) { $script:good[$name]++ } else { $script:good[$name] = 0 }
        if ($script:good[$name] -ge 2) { $caughtUp += $name }
    }
    $keep = @($enforced | Where-Object { $script:bad[$_] -lt 2 })
    if ($keep.Count -lt $enforced.Count -or @($inSync | Where-Object { $_ -notin $enforced }).Count) {
        Set-InSync @($inSync | Where-Object { $_ -in $keep })
        Set-Enforced $keep
        Write-Log "Commits now wait for: $(if ($keep) { $keep -join ', ' } else { 'no standby (one node left)' })"
        return
    }
    $add = @($caughtUp | Where-Object { $_ -in $healthy -and $_ -notin $inSync })
    if ($add) {
        $target = @($enforced + $add | Select-Object -Unique)
        Set-Enforced $target
        if (Confirm-InSync $target) { Set-InSync $target; Write-Log "Commits now wait for: $($target -join ', ')" }
        else { Set-InSync @($inSync | Where-Object { $_ -in $enforced }); Set-Enforced $enforced; foreach ($name in $add) { $script:good[$name] = 0 } }
    }
}
function Repair-Standbys {
    foreach ($name in $nodes) {
        $node = Get-NodeName $name
        if ((Get-Flush $name) -ge 0) { $script:missing[$name] = 0; continue }
        $script:missing[$name]++
        $status = docker inspect $node --format '{{.State.Status}}' 2>$null
        if ($status -eq 'paused') { docker unpause $node | Out-Null; Write-Log "$name was paused and is resumed" }
        elseif ($status -eq 'exited' -and $script:missing[$name] % 5 -eq 1) { Write-Log "$name is stopped: starting it"; docker start $node 2>&1 | Out-Null }
        # Gone, or not following for two minutes: copy it again.
        if ((-not $status -or $script:missing[$name] -ge 40) -and (Get-Date) -ge $script:nextRebuild[$name]) {
            $script:nextRebuild[$name] = (Get-Date).AddMinutes(10)
            Write-Log "$name is copied again from the primary"
            Invoke-Child @('-Action', 'rebuild', '-Node', $name) | Out-Null
            $script:missing[$name] = 0
            return
        }
    }
}
function Repair-Cdc {
    try {
        foreach ($c in @(Get-SlotConnectors)) {
            $status = Invoke-RestMethod "$ConnectUrl/connectors/$($c.Name)/status" -TimeoutSec 5
            if ((@($status.connector.state) + @($status.tasks | ForEach-Object { $_.state })) -contains 'FAILED') {
                Write-Log "CDC ($($c.Name)) had failed: restarting it"
                Invoke-RestMethod "$ConnectUrl/connectors/$($c.Name)/restart?includeTasks=true&onlyFailed=true" -Method Post -ContentType 'application/json' -TimeoutSec 10 | Out-Null
            }
        }
    }
    catch { }
}
function Restore-Primary([string]$State) {
    $script:fails++
    if ($script:fails -eq 1) { Write-Log "The primary is $State" }
    $restart = $false; $promote = $false
    switch ($State) {
        { $_ -in 'stopped', 'absent' } { $restart = $script:fails -in 1, 5; $promote = $script:fails -ge 9 }
        'damaged' { $promote = $script:fails -ge 2 }
        'paused' { $restart = $script:fails -eq 2; $promote = $script:fails -ge 9 }
        'silent' { $restart = $script:fails -eq 5; $promote = $script:fails -ge 20 }
        'starting' { $promote = $script:fails -ge 40 }
    }
    # A primary that keeps failing is replaced instead of restarted again.
    $script:restarts = @($script:restarts | Where-Object { $_ -gt (Get-Date).AddMinutes(-10) })
    if ($restart -and $script:restarts.Count -ge 4) { $promote = $true }
    if ($promote -and (Get-Date) -ge $script:nextFailover) {
        foreach ($name in @(Get-InSync)) { if (-not (Test-Running (Get-NodeName $name))) { docker start (Get-NodeName $name) 2>&1 | Out-Null; Start-Sleep -Seconds 4 } }
        if (@(Get-InSync | Where-Object { Test-Running (Get-NodeName $_) }).Count) {
            Write-Log 'The primary cannot be restarted: promoting a standby'
            $done = Invoke-Child @('-Action', 'failover')
            Write-Log $(if ($done) { 'A standby is the primary now' } else { 'The switch failed and is tried again' })
            $script:nextFailover = (Get-Date).AddSeconds(30)
            if ($done) { $script:fails = 0; $script:history = @(); $script:restarts = @(); foreach ($n in $nodes) { $script:bad[$n] = 0; $script:good[$n] = 0; $script:missing[$n] = 0; $script:nextRebuild[$n] = Get-Date } }
            return
        }
        Write-Log 'No standby is known to hold all data, so none is promoted. Trying to start the primary.'
        $script:nextFailover = (Get-Date).AddSeconds(30)
        $restart = $true
    }
    if ($restart) {
        $script:restarts += Get-Date
        Write-Log 'Starting the primary'
        switch ($State) {
            'absent' { Invoke-Compose up -d --no-deps postgres }
            'damaged' { }
            'paused' { docker unpause $Container 2>&1 | Out-Null }
            'silent' { docker restart -t 10 $Container 2>&1 | Out-Null }
            default { docker start $Container 2>&1 | Out-Null }
        }
    }
}
function Start-Watch {
    if (-not (Test-Auto)) { Stop-WithError 'Automatic mode is off.' }
    $script:fails = 0; $script:history = @(); $script:restarts = @(); $script:nextFailover = Get-Date
    $script:bad = @{}; $script:good = @{}; $script:missing = @{}; $script:nextRebuild = @{}
    foreach ($n in $nodes) { $script:bad[$n] = 0; $script:good[$n] = 0; $script:missing[$n] = 0; $script:nextRebuild[$n] = Get-Date }
    $script:sqlUser = 'replicator'; $script:sqlTimeout = 8
    $env:PGPASSWORD = Get-Setting 'REPLICATION_PASSWORD'
    Write-Log 'Watchdog started'
    $tick = 0
    while ($true) {
        Start-Sleep -Seconds 3
        $tick++
        $script:locked = $false
        try {
            [IO.File]::WriteAllText($beatFile, (Get-Date -Format 'o'))
            if (-not (Test-Auto)) { Write-Log 'Automatic mode was turned off: watchdog ends'; return }
            if (Test-Path -LiteralPath $pauseFile) { $script:fails = 0; continue }
            docker version --format '{{.Server.Version}}' 2>$null | Out-Null
            if ($LASTEXITCODE -ne 0) { $script:fails = 0; $script:history = @(); continue }  # Docker itself is down.
            $script:locked = Enter-Lock 0
            if (-not $script:locked) { $script:fails = 0; continue }  # Another action is running.
            $state = Get-PrimaryState
            if ($state -eq 'ready') {
                if ($script:fails) { Write-Log 'The primary answers'; $script:fails = 0; $script:history = @() }
                Update-InSync
                Repair-Standbys
                if ($tick % 10 -eq 0) { Repair-Cdc }
            }
            else { Restore-Primary $state }
        }
        catch { Write-Log "Check failed: $($_.Exception.Message)" }
        finally { if ($script:locked) { Exit-Lock } }
    }
}
function Enable-Auto {
    if ((Get-Value "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming' AND application_name IN ('standby1','standby2');") -ne '2') { Stop-WithError 'Both standbys must be connected. See -Action status.' }
    Confirm-Word 'AUTO' 'A watchdog starts with Windows sign-in. It restarts nodes, promotes a standby and copies a lost node again by itself.'
    foreach ($sql in 'GRANT pg_monitor TO replicator;', 'GRANT SET, ALTER SYSTEM ON PARAMETER synchronous_standby_names, synchronized_standby_slots TO replicator;', 'GRANT EXECUTE ON FUNCTION pg_reload_conf() TO replicator;') { Get-Value $sql | Out-Null }
    Remove-Item -LiteralPath $pauseFile -Force -ErrorAction SilentlyContinue
    Set-InSync @()
    Set-Enforced $nodes
    if (-not (Confirm-InSync $nodes)) { Set-Sync $syncNames; Stop-WithError 'The standbys did not catch up. Automatic mode is off.' }
    Set-InSync $nodes
    Set-Settings @{ SYNC_MODE = 'auto' }
    $arguments = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Action watch -StackDir `"$StackDir`" -Container $Container -Image $Image -ConnectUrl $ConnectUrl"
    try {
        $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
        # The repeating trigger starts the watchdog again if it was ever closed.
        $triggers = @((New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 1)))
        Register-ScheduledTask -TaskName $TaskName -Action (New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments) -Trigger $triggers -Settings $settings -Principal (New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited) -Force -ErrorAction Stop | Out-Null
        Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop
    }
    catch { Set-Sync $syncNames; Stop-WithError "The watchdog could not be registered: $($_.Exception.Message) Automatic mode is off." }
    if (-not (Wait-Until { (Get-BeatAge) -lt 15 } 40)) { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false; Set-Sync $syncNames; Stop-WithError 'The watchdog did not start. Automatic mode is off.' }
    Write-Host 'Automatic mode is on. The watchdog is running.' -ForegroundColor Green
}
function Disable-Auto {
    Confirm-Word 'MANUAL' 'The watchdog stops. A failed primary stays down until you run -Action failover.'
    Set-Sync $syncNames
    try { Stop-ScheduledTask -TaskName $TaskName -ErrorAction Stop; Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop } catch { Write-Host "Task not removed: $($_.Exception.Message)" -ForegroundColor Yellow }
    Remove-Item -LiteralPath $stateFile, $beatFile, $pauseFile -Force -ErrorAction SilentlyContinue
    Write-Host 'Manual mode.' -ForegroundColor Green
}
function Get-BeatAge { try { ((Get-Date) - [datetime]([IO.File]::ReadAllText($beatFile))).TotalSeconds } catch { 99999 } }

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
    $expected = Get-Setting 'PRIMARY_VOLUME' "$(Get-Setting 'CLUSTER_PREFIX' 'dlp-postgres')_postgres_data"
    if ($volume -ne $expected) { Stop-WithError "$Container uses volume '$volume', expected '$expected'." }
    Initialize-AdminPassword
    if ((Get-Value 'SHOW wal_level;') -ne 'logical') { Stop-WithError 'wal_level must be logical.' }
    if (Test-Auto) { Stop-WithError 'Automatic mode is on. Run -Action manual first.' }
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
    # Encrypted with security/backup.ps1 once its certificate exists.
    $protect = Join-Path $PSScriptRoot '..\..\security\backup.ps1'
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot '..\..\security\certs\backup.crt')) { & powershell -NoProfile -ExecutionPolicy Bypass -File $protect -Protect $dump | Out-Host }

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
    foreach ($name in $nodes) { if (-not (Test-Auto) -and (Test-Running (Get-NodeName $name))) { $value = Invoke-Sql 'SHOW synchronous_standby_names;' (Get-NodeName $name); if ($value.Text -ne $sync) { $problems += "$name has a different commit mode. Run: cluster.ps1 -Action mode -Mode $(if ($sync) { 'sync' } else { 'async' })" } } }
    if (Test-Auto) {
        $list = @(Get-InSync)
        Write-Host ("Commits   confirmed by: {0}" -f $(if ($list) { $list -join ', ' } else { 'the primary only (one node left)' }))
        Write-Host ("Watchdog  {0}" -f $(if (Test-Path -LiteralPath $pauseFile) { 'PAUSED' } elseif ((Get-BeatAge) -lt 60) { 'running' } else { 'NOT RUNNING' }))
        if ($list.Count -eq 0) { $problems += 'One node is left: its data has no second copy until a standby is back.' }
        if (Test-Path -LiteralPath $pauseFile) { $problems += 'The watchdog is paused. Run: cluster.ps1 -Action resume' }
        elseif ((Get-BeatAge) -ge 60) { $problems += 'The watchdog is not running. Run: cluster.ps1 -Action auto' }
    }
    else { Write-Host ("Commits   {0}" -f $(if ($sync) { 'confirmed by at least one standby' } else { 'NOT confirmed by a standby' })) }
    if (Test-Auto) { }
    elseif (-not $sync) { $problems += 'Commits do not wait for a standby: data can be lost. Run: cluster.ps1 -Action mode -Mode sync' }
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
    Check 'Commits wait for a standby' ((Get-Value 'SHOW synchronous_standby_names;') -eq $(if (Test-Auto) { Get-SyncText $nodes } else { $syncNames }) -and (Get-Value 'SHOW synchronous_commit;') -in 'on', 'remote_apply')
    Check 'CDC does not read ahead of the standbys' ((Get-Value 'SHOW synchronized_standby_slots;') -eq ($nodes -join ', '))
    Check 'Two standbys confirm commits' ((Get-Value "SELECT count(*) FROM pg_stat_replication WHERE sync_state = 'quorum' AND state = 'streaming';") -eq '2')
    try {
        Check 'A test row is written' ((Invoke-Sql "CREATE TABLE $table AS SELECT 'ok' AS v;" -Timeout 15).Ok)
        foreach ($name in $nodes) {
            $on = Get-NodeName $name
            Check "$name receives it" (Wait-Until { (Get-Value "SELECT v FROM $table;" $on) -eq 'ok' } 15)
            if (Test-Auto) { Check "$name holds every confirmed commit" ($name -in @(Get-InSync)) }
            else { Check "$name would confirm commits after a failover" ((Get-Value 'SHOW synchronous_standby_names;' $on) -eq $syncNames) }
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
    if (Test-Auto) { Check 'The watchdog is running' ((Get-BeatAge) -lt 60 -and -not (Test-Path -LiteralPath $pauseFile)) }
    Check 'Replication needs a password' ((Get-Value "SELECT count(*) FROM pg_hba_file_rules WHERE auth_method = 'trust';") -eq '0')
    if ($script:failed) { $script:exitCode = 1; Write-Host "$($script:failed) failed" -ForegroundColor Red } else { Write-Host 'All checks passed' -ForegroundColor Green }
}

function Invoke-Failover {
    $running = @($nodes | Where-Object { Test-Running (Get-NodeName $_) })
    if (-not $running) { Stop-WithError 'No standby is running.' }
    $isAuto = Test-Auto
    if ($isAuto -and -not $AllowDataLoss) {
        $running = @($running | Where-Object { $_ -in @(Get-InSync) })
        if (-not $running) { Stop-WithError 'No running standby is known to hold every confirmed commit. Start the primary. Nothing changed.' }
    }
    Initialize-AdminPassword (Get-NodeName $running[0])
    $primaryUp = (Test-Running $Container) -and (Invoke-Sql 'SELECT 1;').Ok
    if ($Auto -and $primaryUp) { Stop-WithError 'The primary answers. Nothing changed.' }
    $state = if ($primaryUp) { 'The primary is running: this is a planned switch.' } else { 'The primary is not answering.' }
    Confirm-Word 'FAILOVER' "$state Applications are disconnected for about a minute."

    $cdcStopped = Stop-Connectors
    if (-not $cdcStopped) {
        if (-not $AllowDataLoss -and -not $Auto) { Resume-Connectors; Stop-WithError "CDC could not be stopped at $ConnectUrl. Start Kafka Connect, or stop it completely and use -AllowDataLoss (CDC only: check it afterwards). Nothing changed." }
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
    if ($positions.Count -lt 2 -and -not $AllowDataLoss -and -not $primaryUp -and -not $isAuto) {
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
    $others = @($positions | Where-Object { $_.Name -ne $chosen } | ForEach-Object { $_.Name })
    if ($isAuto) { Set-InSync @() }
    try { Set-NodeSync $chosenContainer $(if ($isAuto) { Get-SyncText $others } elseif ((Get-Setting 'SYNC_MODE') -eq 'async') { '' } else { $syncNames }) } catch { & $undo; Stop-WithError $_.Exception.Message }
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
    if ($isAuto) { Set-CdcLimit $others } elseif ((Get-Setting 'SYNC_MODE') -ne 'async') { Set-CdcLimit $nodes }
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
    if (-not $isAuto) { Write-Host 'CDC waits until both standbys run again.' }
    if (-not $isAuto -and (Get-Streaming) -eq '0') { Write-Host 'No standby is connected, so writes wait. Rebuild now, or run: cluster.ps1 -Action mode -Mode async' -ForegroundColor Yellow }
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
    if (Test-Auto) { Stop-WithError 'Run -Action manual first.' }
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
if ($Action -in 'enable', 'failover', 'rebuild', 'mode', 'slots', 'disable', 'auto', 'manual') { if (-not (Enter-Lock 180)) { Stop-WithError 'Another cluster action is running. Try again in a few minutes.' } }
if ($Action -notin 'enable', 'failover', 'watch', 'pause', 'resume') { Initialize-AdminPassword }
try {
    switch ($Action) {
        'enable' { Enable-Cluster }
        'status' { Show-Status }
        'test' { Test-Cluster }
        'failover' { Invoke-Failover }
        'rebuild' { Invoke-Rebuild }
        'mode' {
            if (Test-Auto) { Stop-WithError 'Automatic mode decides this. Use -Action manual first.' }
            if (-not $Mode) { Stop-WithError 'Give -Mode sync or -Mode async.' }
            if ($Mode -eq 'async') { Confirm-Word 'ASYNC' 'Commits stop waiting for a standby. If the primary is lost, the latest data can be lost.'; Set-Sync '' }
            elseif ((Get-Streaming) -eq '0') { Stop-WithError 'No standby is connected: writes would wait.' }
            else { Set-Sync $syncNames }
            Write-Host "Mode: $Mode" -ForegroundColor Green
        }
        'slots' { Set-FailoverSlots; Restore-Connectors; Write-Host 'Done.' -ForegroundColor Green }
        'disable' { Disable-Cluster }
        'auto' { Enable-Auto }
        'manual' { if (-not (Test-Auto)) { Stop-WithError 'Automatic mode is off.' }; Disable-Auto }
        'watch' {
            # A second watchdog ends at once, so the repeating task is harmless.
            $id = [BitConverter]::ToString([Security.Cryptography.MD5]::Create().ComputeHash($utf8.GetBytes($StackDir.ToLower()))) -replace '-', ''
            $single = New-Object Threading.Mutex($false, "Local\PostgresClusterWatch-$id")
            $first = $true
            try { $first = $single.WaitOne(0) } catch [Threading.AbandonedMutexException] { }
            if ($first) { Start-Watch }
        }
        'pause' { [IO.File]::WriteAllText($pauseFile, (Get-Date -Format 's')); Enter-Lock 120 | Out-Null; Write-Host 'The watchdog is paused: a failed node stays down.' -ForegroundColor Yellow }
        'resume' { Remove-Item -LiteralPath $pauseFile -Force -ErrorAction SilentlyContinue; Write-Host 'The watchdog is active.' -ForegroundColor Green }
    }
}
catch { Stop-WithError $_.Exception.Message }
$env:PGPASSWORD = $originalPassword
exit $exitCode
