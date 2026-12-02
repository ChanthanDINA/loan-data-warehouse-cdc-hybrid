# Tests the PostgreSQL password policy on a running server.
#   .\test.ps1                   about 1 minute
#   .\test.ps1 -WaitForRelease   also waits for the 60-minute lock release
# Uses one temporary account, removed at the end. Real accounts are only read.
# Exit code: 0 when every test passes, 1 otherwise.
param(
    [string]$Container = 'dlp-postgres-primary',
    [string]$Network = 'dlp-database',
    [string]$ClientImage = 'postgres:17',
    [switch]$SkipServices,
    [switch]$WaitForRelease
)
$ErrorActionPreference = 'Continue'
$role = 'policy_test_' + (Get-Random -Minimum 100000 -Maximum 999999)
$script:passed = 0
$script:failed = 0
$script:warned = 0

function Write-Section([string]$Name) { Write-Host "`n$Name" -ForegroundColor Cyan }
function Test-That([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { $script:passed++; Write-Host "  PASS  $Name" -ForegroundColor Green }
    else { $script:failed++; Write-Host "  FAIL  $Name  $Detail" -ForegroundColor Red }
}
function Write-Note([string]$Text) { $script:warned++; Write-Host "  NOTE  $Text" -ForegroundColor Yellow }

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

# SQL goes through standard input, so quotes need no escaping.
function Invoke-Sql([string]$Sql) {
    $output = $Sql | docker exec -i -e PGPASSWORD $Container psql -U postgres -w -d postgres -At -q -v ON_ERROR_STOP=1 2>&1 | ForEach-Object { "$_" }
    [pscustomobject]@{ Ok = ($LASTEXITCODE -eq 0); Text = (($output -join "`n").Trim()) }
}
function Get-Value([string]$Sql) { (Invoke-Sql $Sql).Text }

# Signs in over the network: connections inside the container skip the password.
function Test-SignIn([string]$Password) {
    $output = docker run --rm --network $Network -e "PGPASSWORD=$Password" -e PGCONNECT_TIMEOUT=10 $ClientImage psql -h $Container -U $role -d postgres -Atc 'SELECT 1' 2>&1 | ForEach-Object { "$_" }
    [pscustomobject]@{ Ok = ($LASTEXITCODE -eq 0); Text = ($output -join ' ') }
}
function New-Password {
    $bytes = New-Object byte[] 8
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    'Qz7#' + (($bytes | ForEach-Object { $_.ToString('x2') }) -join '') + 'K'
}
function Remove-TestRole {
    Invoke-Sql "SELECT pg_banned_role_reset('$role') WHERE EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '$role');" | Out-Null
    Invoke-Sql "SELECT pg_password_history_reset('$role');" | Out-Null
    Invoke-Sql "DROP ROLE IF EXISTS $role;" | Out-Null
}

if (-not (docker ps -q --filter "name=^$Container$")) { Write-Host "$Container is not running." -ForegroundColor Red; exit 1 }
Initialize-AdminPassword

try {
    Write-Section '1. Configuration'
    $expected = [ordered]@{
        'credcheck.password_min_length'     = '14'
        'credcheck.password_min_upper'      = '1'
        'credcheck.password_min_lower'      = '1'
        'credcheck.password_min_digit'      = '1'
        'credcheck.password_min_special'    = '1'
        'credcheck.password_ignore_case'    = 'off'   # "on" disables the upper and lower case rules
        'credcheck.password_reuse_history'  = '5'
        'credcheck.password_reuse_interval' = '450'
        'credcheck.password_valid_until'    = '60'
        'credcheck.max_auth_failure'        = '3'
        'credcheck.encrypted_password_allowed' = 'off'
        'credcheck.no_password_logging'     = 'on'
        'password_encryption'               = 'scram-sha-256'
        'wal_level'                         = 'logical'
    }
    foreach ($name in $expected.Keys) {
        $value = Get-Value "SELECT current_setting('$name', true);"
        Test-That "$name = $($expected[$name])" ($value -eq $expected[$name]) "is '$value'"
    }
    Test-That 'Lock release job is scheduled' ((Get-Value "SELECT count(*) FROM cron.job WHERE jobname = 'release-expired-locks' AND active;") -eq '1')
    # The job runs every minute; right after a start it may not have run yet.
    $deadline = (Get-Date).AddSeconds(75)
    do { $run = Get-Value 'SELECT status FROM cron.job_run_details WHERE end_time IS NOT NULL ORDER BY runid DESC LIMIT 1;'; if (-not $run) { Start-Sleep -Seconds 5 } } while (-not $run -and (Get-Date) -lt $deadline)
    Test-That 'Last lock release run succeeded' ($run -eq 'succeeded') "is '$run'"

    Write-Section '2. Complexity'
    $first = New-Password
    $weak = Invoke-Sql "CREATE ROLE $role LOGIN PASSWORD 'weak';"
    Test-That 'New account with a weak password is refused' (-not $weak.Ok)
    $created = Invoke-Sql "DROP ROLE IF EXISTS $role; CREATE ROLE $role LOGIN PASSWORD '$first';"
    Test-That 'New account with a strong password is accepted' $created.Ok $created.Text
    $bad = [ordered]@{
        'shorter than 14 characters' = 'Ab1#short'
        'no upper case letter'       = 'nouppercase123#x'
        'no lower case letter'       = 'NOLOWERCASE123#X'
        'no number'                  = 'NoNumbersHere#xyz'
        'no symbol'                  = 'NoSymbolsHere1234'
        'contains the username'      = "Aa1#$role"
    }
    foreach ($reason in $bad.Keys) {
        $result = Invoke-Sql "ALTER ROLE $role PASSWORD '$($bad[$reason])';"
        Test-That "Refused: $reason" ((-not $result.Ok) -and $result.Text -match 'password') $result.Text
    }
    $hash = 'SCRAM-SHA-256$4096:c2FsdHNhbHRzYWx0c2FsdA==$' + ('A' * 43) + '=:' + ('A' * 43) + '='
    Test-That 'Refused: pre-hashed password (cannot be checked)' (-not (Invoke-Sql "ALTER ROLE $role PASSWORD '$hash';").Ok)
    Test-That 'Account can sign in' (Test-SignIn $first).Ok

    Write-Section '3. Reuse and expiry'
    $second = New-Password
    $changed = Invoke-Sql "ALTER ROLE $role PASSWORD '$second';"
    Test-That 'New password is accepted' $changed.Ok $changed.Text
    $reuse = Invoke-Sql "ALTER ROLE $role PASSWORD '$first';"
    Test-That 'Earlier password is refused, even after rejected attempts' ((-not $reuse.Ok) -and $reuse.Text -match 'reuse') $reuse.Text
    Test-That 'Current password is refused as the new one' (-not (Invoke-Sql "ALTER ROLE $role PASSWORD '$second';").Ok)
    # Expiry is rounded up to midnight, so it is 60 days and some hours.
    $days = Get-Value "SELECT floor(extract(epoch FROM rolvaliduntil - now()) / 86400) FROM pg_roles WHERE rolname = '$role';"
    Test-That 'Expiry is set to 60 days' ($days -eq '60') "is '$days' days"
    $third = New-Password
    Invoke-Sql "ALTER ROLE $role PASSWORD '$third' VALID UNTIL 'infinity';" | Out-Null
    Test-That 'A service password can be set to never expire' ((Get-Value "SELECT rolvaliduntil FROM pg_roles WHERE rolname = '$role';") -eq 'infinity')

    Write-Section '4. Lockout'
    1..2 | ForEach-Object { Test-SignIn 'wrong' | Out-Null }
    Test-That 'Two failures do not lock the account' (Test-SignIn $third).Ok
    1..3 | ForEach-Object { Test-SignIn 'wrong' | Out-Null }
    $locked = Test-SignIn $third
    Test-That 'Locked after 3 failures, right password refused' ((-not $locked.Ok) -and $locked.Text -match 'banned') $locked.Text
    Invoke-Sql 'SELECT public.release_expired_locks();' | Out-Null
    Test-That 'A new lock is not released early' (-not (Test-SignIn $third).Ok)
    if ($WaitForRelease) {
        Write-Host '  Waiting up to 63 minutes for the automatic release...'
        $deadline = (Get-Date).AddMinutes(63)
        do { Start-Sleep -Seconds 60; $held = Get-Value "SELECT count(*) FROM pg_banned_role b JOIN pg_roles r ON r.oid = b.roleid WHERE r.rolname = '$role' AND b.banned_date IS NOT NULL;" } while ($held -ne '0' -and (Get-Date) -lt $deadline)
        Test-That 'Lock released automatically after 60 minutes' (Test-SignIn $third).Ok
    }
    else {
        Invoke-Sql "SELECT pg_banned_role_reset('$role');" | Out-Null
        Test-That 'Administrator can unlock at once' (Test-SignIn $third).Ok
    }
    $leaked = docker logs --since 10m $Container 2>&1 | ForEach-Object { "$_" } | Select-String -SimpleMatch -Pattern $first, $second, $third
    Test-That 'Passwords are not written to the server log' (-not $leaked)

    Write-Section '5. Service accounts (read only)'
    $protected = (Get-Value 'SHOW credcheck.whitelist_auth_failure;') -split '\s*,\s*'
    foreach ($name in $protected) {
        $state = Get-Value "SELECT CASE WHEN rolvaliduntil IS NULL OR rolvaliduntil = 'infinity' THEN 'never' ELSE rolvaliduntil::date::text END FROM pg_roles WHERE rolname = '$name';"
        if (-not $state) { Write-Note "$name is protected from lockout but does not exist" }
        else { Test-That "$name does not expire" ($state -eq 'never') "expires $state" }
    }
    $others = Get-Value "SELECT string_agg(rolname, ', ' ORDER BY rolname) FROM pg_roles WHERE rolcanlogin AND rolname <> '$role' AND rolname <> ALL (regexp_split_to_array(current_setting('credcheck.whitelist_auth_failure', true), '\s*,\s*'));"
    if ($others) { Write-Note "Can be locked and can expire (people): $others" }

    if (-not $SkipServices) {
        Write-Section '6. Services using the server'
        Test-That 'CDC replication slot is active' ((Get-Value "SELECT active FROM pg_replication_slots WHERE slot_name = 'loan_dw_debezium';") -eq 't')
        try { $health = (Invoke-RestMethod 'http://localhost:8000/health' -TimeoutSec 10).status } catch { $health = $_.Exception.Message }
        Test-That 'Portal is healthy' ($health -eq 'ok') $health
        try { $status = Invoke-RestMethod 'http://localhost:8083/connectors/loan-oltp-postgres-source/status' -TimeoutSec 10; $states = (@($status.connector.state) + @($status.tasks | ForEach-Object { $_.state })) -join ',' } catch { $states = $_.Exception.Message }
        Test-That 'Debezium connector and task are running' ($states -eq 'RUNNING,RUNNING') $states
    }
}
finally {
    Write-Section 'Clean up'
    Remove-TestRole
    Test-That 'Temporary account removed' ((Get-Value "SELECT count(*) FROM pg_roles WHERE rolname = '$role';") -eq '0')
    $env:PGPASSWORD = $originalPassword
}

Write-Host "`n$($script:passed) passed, $($script:failed) failed, $($script:warned) notes"
if ($script:failed) { exit 1 }
exit 0
