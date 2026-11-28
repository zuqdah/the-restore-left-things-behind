<#
.SYNOPSIS
    Tries the first statement of each feature on Azure SQL Database and
    records whether it was refused, and how.
.DESCRIPTION
    A control query runs first on the same connection. If it fails, every
    probe would "fail" too, and the result is graded Unknown -- a broken
    connection is not a refusal.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Server,
    [Parameter(Mandatory)] [string] $Database,
    [string] $EvidenceDirectory = 'out'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'SqlLab.ps1')

$assembly = Get-ClrAssembly
$results = @()
$controlOk = $false
$controlError = ''

$conn = Open-LabConnection -Server $Server -Database $Database -UseEntra
try {
    try {
        $control = Invoke-LabSql -Connection $conn -Script "SELECT CAST(SERVERPROPERTY('EngineEdition') AS int);"
        # Engine edition 5 is Azure SQL Database. Anything else means the probes
        # are running against the wrong kind of server.
        $controlOk = ([int]$control.Value -eq 5)
        if (-not $controlOk) { $controlError = "engine edition $($control.Value), expected 5 (Azure SQL Database)" }
    }
    catch { $controlError = (Get-SqlErrorInfo -ErrorRecord $_).Message }

    foreach ($probe in Get-RefusalProbe -AssemblyBits $assembly.BitsLiteral) {
        try {
            [void](Invoke-LabSql -Connection $conn -Script $probe.Statement -TimeoutSeconds 120)
            $results += [pscustomobject]@{ Name = $probe.Name; Refused = $false; ErrorNumber = 0; Message = '' }
        }
        catch {
            $info = Get-SqlErrorInfo -ErrorRecord $_
            $results += [pscustomobject]@{ Name = $probe.Name; Refused = $true; ErrorNumber = $info.Number; Message = $info.Message }
        }
    }
}
finally { $conn.Dispose() }

$results | Format-Table Name, Refused, ErrorNumber, Message -AutoSize -Wrap | Out-String -Width 220 | Write-Status
[void](Write-Evidence -Directory $EvidenceDirectory -Name 'sqldb' -InputObject ([pscustomobject]@{
            ControlOk    = $controlOk
            ControlError = $controlError
            Results      = $results
        }))
