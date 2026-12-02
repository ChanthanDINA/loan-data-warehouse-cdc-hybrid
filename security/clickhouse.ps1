# Moves warehouse data written before encryption onto ClickHouse's encrypted disk
# and checks that nothing is left on the unencrypted disk. Safe to run again.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\security\clickhouse.ps1
param([string]$Container = 'week7-clickhouse', [string]$Database = 'loan_dw')

function Get-Ch([string]$Sql) {
    $out = $Sql | docker exec -i $Container sh -c 'clickhouse-client --user "$CLICKHOUSE_USER" --password "$CLICKHOUSE_PASSWORD" --format TSV' 2>&1 | ForEach-Object { "$_" }
    if ($LASTEXITCODE -ne 0) { throw "ClickHouse: $($out -join ' ')" }
    $out
}
try {
    if ((Get-Ch "SELECT count() FROM system.disks WHERE name = 'encrypted_disk'") -ne '1') { throw 'The encrypted disk is not configured. Start ClickHouse with docker compose up -d clickhouse.' }
    $parts = @(Get-Ch "SELECT table, name FROM system.parts WHERE database = '$Database' AND active AND disk_name = 'default' ORDER BY table, name")
    foreach ($line in $parts) {
        if (-not $line.Trim()) { continue }
        $table, $part = $line -split "`t"
        Get-Ch "ALTER TABLE ``$Database``.``$table`` MOVE PART '$part' TO DISK 'encrypted_disk'" | Out-Null
    }
    $left = Get-Ch "SELECT count() FROM system.parts WHERE database = '$Database' AND active AND disk_name != 'encrypted_disk'"
    $policies = Get-Ch "SELECT countIf(storage_policy != 'encrypted') FROM system.tables WHERE database = '$Database' AND engine LIKE '%MergeTree'"
    if ($left -ne '0' -or $policies -ne '0') { throw "$left parts are not encrypted; $policies tables do not use the encrypted policy." }
    Write-Host "Moved $(@($parts | Where-Object { $_.Trim() }).Count) parts. All warehouse data is on the encrypted disk." -ForegroundColor Green
    Write-Host 'Old copies are deleted by ClickHouse within about 10 minutes.'
}
catch { Write-Host "STOPPED: $($_.Exception.Message)" -ForegroundColor Red; exit 1 }
