# Reads an encrypted backup made by backup.ps1. The key never stays in a container.
#
#   restore.ps1 -File backups\x.dump.p7m -Check              decrypt and list the contents
#   restore.ps1 -File backups\x.dump.p7m -Into loan_restore   restore into a NEW database
#   restore.ps1 -File backups\x.sql.p7m  -Decrypt out.sql     write the plain file (handle with care)
# The key is security\certs\backup.key unless -KeyFile is given.
param(
    [Parameter(Mandatory = $true)][string]$File,
    [switch]$Check,
    [string]$Into,
    [string]$Decrypt,
    [string]$KeyFile,
    [string]$Container = 'dlp-postgres-primary'
)
# Windows PowerShell leaves $PSScriptRoot empty in parameter defaults of this script.
if (-not $KeyFile) { $KeyFile = Join-Path $PSScriptRoot 'certs\backup.key' }
$originalPassword = $env:PGPASSWORD
function Stop-WithError([string]$Message) { $env:PGPASSWORD = $originalPassword; Write-Host "STOPPED: $Message" -ForegroundColor Red; exit 1 }
foreach ($f in $File, $KeyFile) { if (-not (Test-Path -LiteralPath $f)) { Stop-WithError "File not found: $f" } }
if (-not ($Check -or $Into -or $Decrypt)) { Stop-WithError 'Give -Check, -Into <new database> or -Decrypt <file>.' }
if ($Into -and $Into -notmatch '^[a-z_][a-z0-9_]{0,62}$') { Stop-WithError 'The database name may use lower-case letters, digits and _ only.' }
$isAll = $File -like '*.sql.p7m'
$work = "/tmp/restore_$PID"
$opener = "openssl cms -decrypt -binary -inform DER -in $work/in.p7m -inkey $work/key"
try {
    docker exec -u root $Container sh -c "mkdir -m 700 $work && chown postgres $work" | Out-Null
    docker cp $File "${Container}:$work/in.p7m" | Out-Null
    docker cp $KeyFile "${Container}:$work/key" | Out-Null
    docker exec -u root $Container sh -c "chown postgres $work/* && chmod 600 $work/*" | Out-Null
    if ($Check) {
        $cmd = if ($isAll) { "$opener | grep -c '^CREATE DATABASE'; $opener | tail -c 300 | grep -q 'dump complete' && echo complete" } else { "$opener | pg_restore --list | grep -c 'TABLE DATA'" }
        $out = docker exec -u postgres $Container bash -c "set -o pipefail; $cmd" 2>&1
        if ($LASTEXITCODE -ne 0) { throw "The backup could not be read: $($out -join ' ')" }
        Write-Host "Backup is readable. $(if ($isAll) { "Databases: $($out[0]); end marker: $($out[1])" } else { "Tables with data: $out" })" -ForegroundColor Green
    }
    if ($Into) {
        if ($isAll) { throw 'A full backup is restored by a server administrator with -Decrypt and psql.' }
        if (-not (docker exec -e PGPASSWORD $Container psql -U postgres -w -Atc 'SELECT 1' 2>$null)) {
            $secure = Read-Host 'Password for the postgres administrator' -AsSecureString
            $p = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
            try { $env:PGPASSWORD = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($p) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($p) }
        }
        $exists = docker exec -e PGPASSWORD $Container psql -U postgres -w -Atc "SELECT 1 FROM pg_database WHERE datname = '$Into'"
        if ($exists) { throw "Database $Into exists. Choose a new name: a restore never overwrites." }
        docker exec -e PGPASSWORD $Container psql -U postgres -w -qc "CREATE DATABASE $Into" | Out-Null
        docker exec -e PGPASSWORD $Container bash -c "set -o pipefail; $opener | pg_restore -U postgres -w -d $Into --no-owner --exit-on-error" 2>&1 | Out-Host
        if ($LASTEXITCODE -ne 0) { throw "Restore into $Into failed. The partly restored database was left for inspection." }
        Write-Host "Restored into $Into." -ForegroundColor Green
    }
    if ($Decrypt) {
        docker exec -u postgres $Container sh -c "$opener -out $work/plain" | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Decryption failed.' }
        docker cp "${Container}:$work/plain" $Decrypt | Out-Null
        Write-Host "Plain copy: $Decrypt. Delete it when done." -ForegroundColor Yellow
    }
}
catch { docker exec -u root $Container rm -rf $work | Out-Null; Stop-WithError $_.Exception.Message }
docker exec -u root $Container rm -rf $work | Out-Null
$env:PGPASSWORD = $originalPassword
