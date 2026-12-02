# Creates the local certificate authority, server certificates, the backup key pair
# and the encryption keys. Existing keys are never replaced; certificates are
# renewed with -Renew. Nothing secret is printed.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\security\init.ps1
param(
    [switch]$Renew,
    [string]$EnvFile = (Join-Path $PSScriptRoot '..\.env'),
    [string]$Image = 'dlp-postgres:17',
    # Extra names for the portal certificate, for example the computer's address on the network.
    [string[]]$PortalNames = @(),
    # Extra names for the PostgreSQL certificate (test servers).
    [string[]]$PostgresNames = @()
)
$certs = Join-Path $PSScriptRoot 'certs'
$utf8 = New-Object Text.UTF8Encoding $false
function Stop-WithError([string]$Message) { Write-Host "STOPPED: $Message" -ForegroundColor Red; exit 1 }

New-Item -ItemType Directory -Force $certs | Out-Null
# Only the signed-in user may read the keys.
$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
icacls $certs /inheritance:r /grant:r "${user}:(OI)(CI)F" /grant:r 'SYSTEM:(OI)(CI)F' /grant:r 'Administrators:(OI)(CI)F' | Out-Null
docker image inspect $Image --format x 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) { docker build -q -t $Image (Join-Path $PSScriptRoot '..\database\password_policy') | Out-Null }
if ($LASTEXITCODE -ne 0) { Stop-WithError "Image $Image is missing and could not be built." }

# ---------- certificates ----------
$lan = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -notmatch '^(127|169\.254)\.' -and $_.PrefixOrigin -ne 'WellKnown' } | ForEach-Object { $_.IPAddress })
$services = [ordered]@{
    postgres   = @('postgres', 'postgres-lab', 'dlp-postgres-primary', 'dlp-postgres-standby1', 'dlp-postgres-standby2', 'localhost', '127.0.0.1') + $PostgresNames
    clickhouse = @('clickhouse', 'dlp-clickhouse', 'localhost', '127.0.0.1')
    kafka      = @('kafka', 'dlp-kafka', 'localhost', '127.0.0.1')
    mailpit    = @('mailpit', 'dlp-mail', 'localhost', '127.0.0.1')
    portal     = @('localhost', '127.0.0.1', 'portal', 'dlp-portal', $env:COMPUTERNAME.ToLower()) + $lan + $PortalNames
}
$script = @'
set -eu
umask 077
cd /work
if [ ! -f ca.key ]; then
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out ca.key 2>/dev/null
  openssl req -x509 -new -key ca.key -sha256 -days 3650 -subj "/CN=Digital Loan Portal Local CA" \
    -addext "basicConstraints=critical,CA:true,pathlen:0" -addext "keyUsage=critical,keyCertSign,cRLSign" -out ca.crt
  echo "created ca"
fi
issue() {
  name=$1; san=$2
  if [ -f "$name.crt" ] && [ "$RENEW" != 1 ] && openssl x509 -in "$name.crt" -noout -checkend 2592000 >/dev/null; then return; fi
  [ -f "$name.key" ] || openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$name.key" 2>/dev/null
  openssl req -new -key "$name.key" -subj "/CN=$name" -out "$name.csr"
  printf 'basicConstraints=critical,CA:false\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth,clientAuth\nsubjectAltName=%s\n' "$san" > "$name.ext"
  openssl x509 -req -in "$name.csr" -CA ca.crt -CAkey ca.key -CAcreateserial -days 825 -sha256 -extfile "$name.ext" -out "$name.crt" 2>/dev/null
  rm -f "$name.csr" "$name.ext"
  echo "issued $name"
}
'@
foreach ($name in $services.Keys) {
    # powershell -File passes a list as one comma-separated string. Names a certificate cannot hold are skipped.
    $list = @($services[$name] | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^(\d+\.\d+\.\d+\.\d+|[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?)$' })
    $san = ($list | Select-Object -Unique | ForEach-Object { if ($_ -match '^\d+\.\d+\.\d+\.\d+$') { "IP:$_" } else { "DNS:$_" } }) -join ','
    $script += "`nissue $name '$san'"
}
$script += @'

# Kafka reads a PKCS12 key store; its password is KAFKA_SSL_PASSWORD.
if [ ! -f kafka.p12 ] || [ kafka.crt -nt kafka.p12 ]; then
  openssl pkcs12 -export -inkey kafka.key -in kafka.crt -certfile ca.crt -name kafka -passout env:KAFKA_SSL_PASSWORD -out kafka.p12
fi
printf '%s' "$KAFKA_SSL_PASSWORD" > kafka.pass
# Backups are encrypted to this certificate. Keep backup.key away from this computer.
if [ ! -f backup.crt ]; then
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out backup.key 2>/dev/null
  openssl req -x509 -new -key backup.key -sha256 -days 3650 -subj "/CN=Digital Loan Portal backups" \
    -addext "keyUsage=critical,keyEncipherment" -out backup.crt
  echo "created backup key pair"
fi
chmod 644 *.crt
#
'@

# ---------- keys in .env ----------
if (-not (Test-Path -LiteralPath $EnvFile)) { Stop-WithError ".env not found: $EnvFile" }
$lines = New-Object Collections.Generic.List[string]
$lines.AddRange([string[]][IO.File]::ReadAllLines($EnvFile))
function New-Bytes([int]$Count) { $b = New-Object byte[] $Count; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b); $b }
$wanted = [ordered]@{
    PII_ENCRYPTION_KEY = { [Convert]::ToBase64String((New-Bytes 32)).TrimEnd('=').Replace('+', '-').Replace('/', '_') }
    PII_HMAC_KEY       = { [Convert]::ToBase64String((New-Bytes 32)).TrimEnd('=').Replace('+', '-').Replace('/', '_') }
    CLICKHOUSE_DISK_KEY = { -join ((New-Bytes 32) | ForEach-Object { $_.ToString('x2') }) }
    KAFKA_SSL_PASSWORD = { [Convert]::ToBase64String((New-Bytes 24)).TrimEnd('=').Replace('+', 'A').Replace('/', 'B') }
}
$added = @()
foreach ($name in $wanted.Keys) {
    if ($lines | Where-Object { $_ -match "^$name=.+" }) { continue }
    $blank = $lines.FindIndex([Predicate[string]] { param($l) $l -match "^$name=\s*$" })
    if ($blank -ge 0) { $lines[$blank] = "$name=$(& $wanted[$name])"; $added += $name; continue }
    if (-not $added) { $lines.Add(''); $lines.Add('# Encryption keys (security/init.ps1). Losing them makes encrypted data unreadable: keep a copy offline.') }
    $lines.Add("$name=$(& $wanted[$name])")
    $added += $name
}
if ($added) {
    [IO.File]::WriteAllText("$EnvFile.new", (($lines -join "`r`n") + "`r`n"), $utf8)
    Move-Item -LiteralPath "$EnvFile.new" -Destination $EnvFile -Force
    Write-Host "Added to .env: $($added -join ', ')"
}
$kafkaPassword = (($lines | Where-Object { $_ -match '^KAFKA_SSL_PASSWORD=' }) -replace '^KAFKA_SSL_PASSWORD=', '' | Select-Object -First 1).Trim()

# Files are copied in and out: a newly shared Windows folder can look empty to a container.
$runner = "loan-certs-$PID"
$runScript = Join-Path $certs 'run.sh'
[IO.File]::WriteAllText($runScript, ($script -replace "`r", ''), $utf8)
$saved = $env:KAFKA_SSL_PASSWORD
try {
    $env:KAFKA_SSL_PASSWORD = $kafkaPassword
    $env:RENEW = $(if ($Renew) { '1' } else { '0' })
    docker create --name $runner -e KAFKA_SSL_PASSWORD -e RENEW --entrypoint sh $Image /work/run.sh | Out-Null
    docker cp "$certs\." "${runner}:/work" | Out-Null
    docker start -a $runner
    $ok = $LASTEXITCODE -eq 0
    if ($ok) { docker cp "${runner}:/work/." $certs | Out-Null; $ok = $LASTEXITCODE -eq 0 }
}
finally {
    docker rm -f $runner 2>&1 | Out-Null
    Remove-Item -LiteralPath $runScript -Force -ErrorAction SilentlyContinue
    $env:KAFKA_SSL_PASSWORD = $saved; Remove-Item Env:RENEW -ErrorAction SilentlyContinue
}
if (-not $ok) { Stop-WithError 'Certificates could not be created.' }
Write-Host "Certificates are in $certs" -ForegroundColor Green
Write-Host 'Back up ca.key, backup.key and the keys in .env to a safe place outside this computer.'
