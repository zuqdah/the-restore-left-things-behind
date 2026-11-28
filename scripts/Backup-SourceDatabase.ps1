<#
.SYNOPSIS
    Backs up AppDb and RefDb from the source, to disk (CI) or to Blob Storage
    (the drill, so the managed instance can restore from URL).
.PARAMETER Mode
    Disk writes to /var/opt/mssql/backup inside the container. Url writes to
    the container URL with a user delegation SAS read from BACKUP_SAS.
.PARAMETER ContainerUrl
    For Url: https://<account>.blob.core.windows.net/backups
.PARAMETER Prefix
    For Url: a folder per run, so two runs never share a blob.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Server,
    [Parameter(Mandatory)] [pscredential] $Credential,
    [Parameter(Mandatory)] [ValidateSet('Disk', 'Url')] [string] $Mode,
    [string] $ContainerUrl,
    [string] $Prefix,
    [string] $EvidenceDirectory = 'out'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'SqlLab.ps1')

$conn = Open-LabConnection -Server $Server -Credential $Credential -TrustServerCertificate
$written = @()
try {
    if ($Mode -eq 'Url') {
        if (-not $ContainerUrl -or -not $Prefix) { throw 'Url mode needs -ContainerUrl and -Prefix.' }
        if (-not $env:BACKUP_SAS) { throw 'BACKUP_SAS is not set.' }
        $credSql = Expand-SqlTemplate -Template @'
IF EXISTS (SELECT 1 FROM sys.credentials WHERE name = N'{{Url}}') DROP CREDENTIAL [{{Url}}];
CREATE CREDENTIAL [{{Url}}] WITH IDENTITY = 'SHARED ACCESS SIGNATURE', SECRET = '{{Sas}}';
'@ -Values @{ Url = $ContainerUrl; Sas = $env:BACKUP_SAS }
        [void](Invoke-LabSql -Connection $conn -Script $credSql)
    }

    foreach ($db in 'RefDb', 'AppDb') {
        $target = if ($Mode -eq 'Disk') { "/var/opt/mssql/backup/$db.bak" } else { "$ContainerUrl/$Prefix/$db.bak" }
        $verb = if ($Mode -eq 'Disk') { 'DISK' } else { 'URL' }
        $options = if ($Mode -eq 'Disk') { 'COPY_ONLY, INIT, FORMAT, CHECKSUM' } else { 'COPY_ONLY, CHECKSUM, COMPRESSION' }
        $started = Get-Date
        $run = Invoke-LabSql -Connection $conn -TimeoutSeconds 1800 -Script "BACKUP DATABASE [$db] TO $verb = N'$target' WITH $options;"
        $written += [pscustomobject]@{
            Database = $db
            Target   = $target
            Seconds  = [math]::Round(((Get-Date) - $started).TotalSeconds, 1)
            Messages = $run.Messages
        }
        Write-Status "Backed up $db to $target"
    }
}
finally {
    if ($Mode -eq 'Url' -and $ContainerUrl) {
        try { [void](Invoke-LabSql -Connection $conn -Script "IF EXISTS (SELECT 1 FROM sys.credentials WHERE name = N'$ContainerUrl') DROP CREDENTIAL [$ContainerUrl];") } catch { Write-Warning "Could not drop the backup credential: $_" }
    }
    $conn.Dispose()
}

[void](Write-Evidence -Directory $EvidenceDirectory -Name 'backup' -InputObject ([pscustomobject]@{ Mode = $Mode; Backups = $written }))
