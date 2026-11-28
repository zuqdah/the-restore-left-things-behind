<#
.SYNOPSIS
    Restores the source's backups onto a target and records what still works
    after each step.
.DESCRIPTION
    1. Clean the target and prove it is clean (the managed instance is kept
       between drills, so this is not optional).
    2. Restore AppDb. Run every check.
    3. Restore RefDb. Run every check.
    4. Run the instance-objects script -- the part a restore leaves behind.
       Run every check.
    Each step writes phase-<name>.json. Grading happens later, in
    Measure-Drill.ps1, against expectations.json.
.PARAMETER Target
    container (CI: a second SQL Server container) or managed-instance.
.PARAMETER Mode
    Disk restores from /var/opt/mssql/backup; Url restores from Blob Storage
    with the user delegation SAS in BACKUP_SAS.
.PARAMETER LinkedDataSource
    The address the target's linked server loops back to: localhost in a
    container, the instance's private host name on a managed instance.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateSet('container', 'managed-instance')] [string] $Target,
    [Parameter(Mandatory)] [string] $Server,
    [pscredential] $Credential,
    [Parameter(Mandatory)] [ValidateSet('Disk', 'Url')] [string] $Mode,
    [string] $ContainerUrl,
    [string] $Prefix,
    [Parameter(Mandatory)] [string] $LinkedDataSource,
    [Parameter(Mandatory)] [string] $LinkedProviderString,
    [string] $EvidenceDirectory = 'out'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'SqlLab.ps1')

$sqlDir = Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath 'sql'

# Connection arguments are fixed here, at script scope, from the parameters.
$connArgs = if ($Target -eq 'managed-instance') { @{ Server = $Server; UseEntra = $true } }
else { @{ Server = $Server; Credential = $Credential; TrustServerCertificate = $true } }

function Invoke-Phase {
    param([string]$Name, $Restore, [string]$Precondition)
    $conn = Open-LabConnection @connArgs
    try {
        $results = @(Invoke-LabCheck -Connection $conn)
        $contents = Get-DatabaseContent -Connection $conn
    }
    finally { $conn.Dispose() }
    $results | Format-Table Name, Works, Value, Reason -AutoSize | Out-String -Width 220 | Write-Status
    [void](Write-Evidence -Directory $EvidenceDirectory -Name "phase-$Name" -InputObject ([pscustomobject]@{
                Phase        = $Name
                Target       = $Target
                Precondition = $Precondition
                Restore      = $Restore
                Results      = $results
                Contents     = $contents
            }))
}

function Invoke-Restore {
    param([string]$Database)
    $from = if ($Mode -eq 'Disk') { "DISK = N'/var/opt/mssql/backup/$Database.bak'" } else { "URL = N'$ContainerUrl/$Prefix/$Database.bak'" }
    $started = Get-Date
    $conn = Open-LabConnection @connArgs
    try {
        $run = Invoke-LabSql -Connection $conn -TimeoutSeconds 3600 -Script "RESTORE DATABASE [$Database] FROM $from;"
        # A managed instance can finish a restore after the statement returns.
        # Success here means the database is ONLINE, not that RESTORE said so.
        $state = $null
        for ($i = 0; $i -lt 90; $i++) {
            $state = Get-LabColumn $conn "SELECT state_desc FROM sys.databases WHERE name = N'$Database';" | Select-Object -First 1
            if ($state -eq 'ONLINE') { break }
            Start-Sleep -Seconds 20
        }
        $reported = @($run.Messages | Where-Object { $_ -match 'RESTORE DATABASE successfully processed' })
        [pscustomobject]@{
            Database  = $Database
            Succeeded = ($state -eq 'ONLINE')
            State     = $state
            Message   = if ($reported.Count) { $reported[-1] } else { "no completion message; database state $state" }
            Seconds   = [math]::Round(((Get-Date) - $started).TotalSeconds, 1)
            Messages  = $run.Messages
        }
    }
    catch {
        $info = Get-SqlErrorInfo -ErrorRecord $_
        [pscustomobject]@{
            Database  = $Database
            Succeeded = $false
            State     = $null
            Message   = "error $($info.Number): $($info.Message)"
            Seconds   = [math]::Round(((Get-Date) - $started).TotalSeconds, 1)
            Messages  = @()
        }
    }
    finally { $conn.Dispose() }
}

# ----------------------------------------------------------------- 1. clean
$conn = Open-LabConnection @connArgs
try {
    Write-Status 'Returning the target to a clean slate.'
    [void](Invoke-LabSql -Connection $conn -TimeoutSeconds 1800 -Script (Get-Content (Join-Path $sqlDir '90-remove-lab-objects.sql') -Raw))
    $inventory = Get-LabInventory -Connection $conn
    $slate = Test-CleanSlate -Inventory $inventory
    if ($Mode -eq 'Url') {
        if (-not $ContainerUrl -or -not $Prefix) { throw 'Url mode needs -ContainerUrl and -Prefix.' }
        if (-not $env:BACKUP_SAS) { throw 'BACKUP_SAS is not set.' }
        $credSql = Expand-SqlTemplate -Template @'
IF EXISTS (SELECT 1 FROM sys.credentials WHERE name = N'{{Url}}') DROP CREDENTIAL [{{Url}}];
CREATE CREDENTIAL [{{Url}}] WITH IDENTITY = 'SHARED ACCESS SIGNATURE', SECRET = '{{Sas}}';
'@ -Values @{ Url = $ContainerUrl; Sas = $env:BACKUP_SAS }
        [void](Invoke-LabSql -Connection $conn -Script $credSql)
    }
}
finally { $conn.Dispose() }

[void](Write-Evidence -Directory $EvidenceDirectory -Name 'clean-slate' -InputObject ([pscustomobject]@{ Inventory = $inventory; Result = $slate }))
$precondition = if ($slate.Clean) { '' } else { "the target was not clean: $($slate.Leftovers -join ', ')" }
if ($precondition) { Write-Warning $precondition } else { Write-Status 'The target is clean.' }

# --------------------------------------------------------- 2. restore AppDb
Write-Status 'Restoring AppDb.'
$appRestore = Invoke-Restore -Database 'AppDb'
Write-Status "  $($appRestore.Message) ($($appRestore.Seconds) s)"
Invoke-Phase -Name 'restoredAppDb' -Restore $appRestore -Precondition $precondition

# --------------------------------------------------------- 3. restore RefDb
Write-Status 'Restoring RefDb.'
$refRestore = Invoke-Restore -Database 'RefDb'
Write-Status "  $($refRestore.Message) ($($refRestore.Seconds) s)"
Invoke-Phase -Name 'restoredRefDb' -Restore $refRestore -Precondition $precondition

# ------------------------------------------ 4. what the restore left behind
$scriptError = ''
$conn = Open-LabConnection @connArgs
try {
    Write-Status 'Running the instance-objects script on the target.'
    $assembly = Get-ClrAssembly
    $instanceSql = Expand-SqlTemplate -Template (Get-Content (Join-Path $sqlDir '20-instance-objects.sql') -Raw) -Values @{
        ReportingPassword    = Get-RandomSecret
        ReportingSid         = '0x7A3F1C2B9D4E5F60718293A4B5C6D7E8'
        AssemblyHash         = $assembly.HashLiteral
        LinkedProvider       = 'MSOLEDBSQL'
        LinkedDataSource     = $LinkedDataSource
        LinkedProviderString = $LinkedProviderString
    }
    [void](Invoke-LabSql -Connection $conn -Script $instanceSql)
}
catch {
    $info = Get-SqlErrorInfo -ErrorRecord $_
    $scriptError = "the instance-objects script failed: error $($info.Number): $($info.Message)"
    Write-Warning $scriptError
}
finally { $conn.Dispose() }

# A failed repair script is evidence too: the checks still run and are graded,
# and the failure is reported beside them rather than hidden by an exception.
$phasePrecondition = $precondition
Invoke-Phase -Name 'instanceScripted' -Restore $null -Precondition $phasePrecondition
if ($scriptError) {
    [void](Write-Evidence -Directory $EvidenceDirectory -Name 'instance-script-error' -InputObject ([pscustomobject]@{ Error = $scriptError }))
}
