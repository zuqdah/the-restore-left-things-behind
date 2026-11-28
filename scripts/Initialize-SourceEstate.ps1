<#
.SYNOPSIS
    Builds the source estate on a SQL Server container and proves it works.
.DESCRIPTION
    Two databases, then the instance-level objects, then the database-level
    objects that depend on them. Every check must work here: a "broken" result
    on the target only means something if the same check worked on the source.
.PARAMETER Server
    The source SQL Server, e.g. localhost,14331.
.PARAMETER Credential
    The sa credential for the container.
.PARAMETER EvidenceDirectory
    Where phase-source.json is written.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Server,
    [Parameter(Mandatory)] [pscredential] $Credential,
    [string] $EvidenceDirectory = 'out'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'SqlLab.ps1')

$sqlDir = Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath 'sql'
$assembly = Get-ClrAssembly
$reportingPassword = Get-RandomSecret
Write-Status "Source: RegexTools.dll is $($assembly.Size) bytes."

$connArgs = @{ Server = $Server; Credential = $Credential; TrustServerCertificate = $true }

$conn = Open-LabConnection @connArgs
try {
    Write-Status 'Creating AppDb and RefDb.'
    [void](Invoke-LabSql -Connection $conn -Script (Get-Content (Join-Path $sqlDir '10-databases.sql') -Raw))
}
finally { $conn.Dispose() }

$conn = Open-LabConnection @connArgs
try {
    Write-Status 'Creating the instance-level objects: login, CLR trust, linked server, Agent job.'
    $instanceSql = Expand-SqlTemplate -Template (Get-Content (Join-Path $sqlDir '20-instance-objects.sql') -Raw) -Values @{
        ReportingPassword    = $reportingPassword
        ReportingSid         = '0x7A3F1C2B9D4E5F60718293A4B5C6D7E8'
        AssemblyHash         = $assembly.HashLiteral
        LinkedProvider       = 'MSOLEDBSQL'
        LinkedDataSource     = 'localhost'
        LinkedProviderString = 'Encrypt=yes;TrustServerCertificate=yes'
    }
    [void](Invoke-LabSql -Connection $conn -Script $instanceSql)
}
finally { $conn.Dispose() }

$conn = Open-LabConnection @connArgs
try {
    Write-Status 'Creating the database-level objects: user, assembly, function.'
    $dbSql = Expand-SqlTemplate -Template (Get-Content (Join-Path $sqlDir '30-database-objects.sql') -Raw) -Values @{
        AssemblyBits = $assembly.BitsLiteral
    }
    [void](Invoke-LabSql -Connection $conn -Script $dbSql)
}
finally { $conn.Dispose() }

$conn = Open-LabConnection @connArgs
try {
    $results = @(Invoke-LabCheck -Connection $conn)
    $contents = Get-DatabaseContent -Connection $conn
}
finally { $conn.Dispose() }

$results | Format-Table Name, Works, Value, Reason -AutoSize | Out-String -Width 200 | Write-Status
$path = Write-Evidence -Directory $EvidenceDirectory -Name 'phase-source' -InputObject ([pscustomobject]@{
        Phase    = 'source'
        Results  = $results
        Contents = $contents
    })
Write-Status "Wrote $path"

$broken = @($results | Where-Object { -not $_.Works })
if ($broken.Count) {
    throw "The source estate is not working ($(($broken.Name) -join ', ')). Nothing after this would mean anything."
}
