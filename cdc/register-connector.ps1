$ErrorActionPreference = 'Stop'
$base = 'http://localhost:8083'
$configPath = Join-Path $PSScriptRoot 'connect/register-connectors/postgres-source.json'
$config = Get-Content $configPath -Raw | ConvertFrom-Json
$body = $config | ConvertTo-Json -Depth 20
try {
    Invoke-RestMethod -Method Put -Uri "$base/connectors/$($config.name)/config" `
        -ContentType 'application/json' -Body ($config.config | ConvertTo-Json -Depth 20)
    Write-Host "Updated connector $($config.name)"
} catch {
    if ($_.Exception.Response.StatusCode.value__ -eq 404) {
        Invoke-RestMethod -Method Post -Uri "$base/connectors" `
            -ContentType 'application/json' -Body $body
        Write-Host "Created connector $($config.name)"
    } else { throw }
}
