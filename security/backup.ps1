# Encrypted PostgreSQL backups. Data is encrypted inside the server container as it
# is dumped (AES-256-GCM in CMS, to security/certs/backup.crt), so no plain copy is
# ever written. Only the holder of backup.key can read a backup.
#
#   backup.ps1                       loan_oltp, signs in as etl_user from .env
#   backup.ps1 -All                  every database (asks for the postgres password)
#   backup.ps1 -Protect <file>       encrypt an existing file and delete the plain one
#   backup.ps1 -ListPlain            list unencrypted backups in backups\
param(
    [switch]$All,
    [string]$Protect,
    [switch]$ListPlain,
    [string]$Database = 'loan_oltp',
    [string]$Container = 'dlp-postgres-primary',
    [string]$OutDir = (Join-Path $PSScriptRoot '..\backups'),
    [string]$EnvFile = (Join-Path $PSScriptRoot '..\.env'),
    [string]$Image = 'dlp-postgres:17'
)
$cert = Join-Path $PSScriptRoot 'certs\backup.crt'
$originalPassword = $env:PGPASSWORD
function Stop-WithError([string]$Message) { $env:PGPASSWORD = $originalPassword; Write-Host "STOPPED: $Message" -ForegroundColor Red; exit 1 }
$encrypt = 'openssl cms -encrypt -binary -aes-256-gcm -stream -outform DER'

if ($ListPlain) {
    $plain = @(Get-ChildItem -LiteralPath $OutDir -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in '.dump', '.sql', '.tgz', '.native', '.csv', '.gz' })
    if (-not $plain) { Write-Host 'No unencrypted backups.' -ForegroundColor Green; exit 0 }
    $plain | Sort-Object FullName | ForEach-Object { '{0,10:N0} KB  {1}' -f ($_.Length / 1KB), $_.FullName }
    Write-Host "$($plain.Count) unencrypted files. Encrypt each with -Protect, or delete those you do not need." -ForegroundColor Yellow
    exit 0
}
if (-not (Test-Path -LiteralPath $cert)) { Stop-WithError 'security\certs\backup.crt is missing. Run security\init.ps1.' }
New-Item -ItemType Directory -Force $OutDir | Out-Null

# A temporary container encrypts a local file; the plain file is deleted afterwards.
if ($Protect) {
    if (-not (Test-Path -LiteralPath $Protect)) { Stop-WithError "File not found: $Protect" }
    $source = (Resolve-Path -LiteralPath $Protect).ProviderPath
    $target = "$source.p7m"
    $name = "loan-protect-$PID"
    try {
        docker create --name $name --entrypoint sh $Image -c "$encrypt -in /tmp/in -out /tmp/out.p7m /tmp/backup.crt && openssl cms -cmsout -inform DER -in /tmp/out.p7m -noout" | Out-Null
        docker cp $source "${name}:/tmp/in" | Out-Null
        docker cp $cert "${name}:/tmp/backup.crt" | Out-Null
        docker start -a $name | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Encryption failed.' }
        docker cp "${name}:/tmp/out.p7m" $target | Out-Null
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $target) -or (Get-Item -LiteralPath $target).Length -lt (Get-Item -LiteralPath $source).Length) { throw 'The encrypted copy is incomplete.' }
    }
    catch { Remove-Item -LiteralPath $target -ErrorAction SilentlyContinue; docker rm -f $name 2>&1 | Out-Null; Stop-WithError "$($_.Exception.Message) The plain file was kept." }
    docker rm -f $name 2>&1 | Out-Null
    Remove-Item -LiteralPath $source -Force
    Write-Host "Encrypted: $target" -ForegroundColor Green
    exit 0
}

$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
if ($All) {
    if (-not (docker exec -e PGPASSWORD $Container psql -U postgres -w -Atc 'SELECT 1' 2>$null)) {
        $secure = Read-Host 'Password for the postgres administrator' -AsSecureString
        $p = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        try { $env:PGPASSWORD = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($p) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($p) }
    }
    $dump = 'pg_dumpall -U postgres -w'
    $file = "${Container}_all_$stamp.sql.p7m"
}
else {
    # The portal's own account is enough for its database: no administrator password.
    $dsn = ([IO.File]::ReadAllLines($EnvFile) | Where-Object { $_ -match '^PG_DSN=' } | Select-Object -First 1) -replace '^PG_DSN=', ''
    if ($dsn -notmatch '^postgres(ql)?://([^:]+):([^@]+)@') { Stop-WithError 'PG_DSN in .env is not in the expected form.' }
    $env:PGPASSWORD = [Uri]::UnescapeDataString($Matches[3])
    $dump = "pg_dump -U $([Uri]::UnescapeDataString($Matches[2])) -w -Fc -d $Database"
    $file = "${Database}_$stamp.dump.p7m"
}
$tmp = "/tmp/backup_$PID.p7m"
docker cp $cert "${Container}:/tmp/backup_$PID.crt" | Out-Null
# pipefail: a failed dump must not leave a valid-looking encrypted file.
docker exec -e PGPASSWORD $Container bash -c "set -o pipefail; umask 077; $dump | $encrypt -out $tmp /tmp/backup_$PID.crt && openssl cms -cmsout -inform DER -in $tmp -noout"
$ok = $LASTEXITCODE -eq 0
$env:PGPASSWORD = $originalPassword
$target = Join-Path $OutDir $file
if ($ok) { docker cp "${Container}:$tmp" $target | Out-Null; $ok = $LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $target) }
docker exec $Container rm -f $tmp "/tmp/backup_$PID.crt" | Out-Null
if (-not $ok) { Remove-Item -LiteralPath $target -ErrorAction SilentlyContinue; Stop-WithError 'Backup failed. No file was kept. A "permission denied" error above means security\postgres.ps1 has not been run yet.' }
Write-Host ("Encrypted backup: {0} ({1:N0} KB)" -f (Resolve-Path -LiteralPath $target).ProviderPath, ((Get-Item -LiteralPath $target).Length / 1KB)) -ForegroundColor Green
Write-Host 'Restore or check it with security\restore.ps1. Keep backup.key away from this computer.'
