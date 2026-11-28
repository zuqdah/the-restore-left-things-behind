# Connection and execution helpers shared by the drill scripts. Dot-source it.
#
# This is the only code that talks to a server. Everything it observes is
# handed to the RestoreAudit module as plain values to be graded, so the
# grading is tested without a server and this file stays small.

Set-StrictMode -Version Latest
Import-Module (Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath 'module', 'RestoreAudit', 'RestoreAudit.psm1') -Force

function Get-SqlConnectionType {
    <#
    .SYNOPSIS
        The SqlConnection type the SqlServer module loaded.
    #>
    foreach ($name in 'Microsoft.Data.SqlClient.SqlConnection', 'System.Data.SqlClient.SqlConnection') {
        $type = $name -as [type]
        if ($type) { return $type }
    }
    throw 'No SqlClient is loaded. Import-Module SqlServer before dot-sourcing SqlLab.ps1.'
}

function Get-SqlAccessToken {
    <#
    .SYNOPSIS
        A fresh Entra token for Azure SQL, minted by the signed-in Azure CLI.
    .DESCRIPTION
        Fetched per connection rather than once per run: a managed instance
        takes about twenty minutes to start, and a token from the start of the
        job may not outlive the drill.
    #>
    $token = az account get-access-token --resource https://database.windows.net/ --query accessToken -o tsv
    if ($LASTEXITCODE -or -not $token) { throw 'The Azure CLI issued no token for Azure SQL.' }
    $token
}

function Open-LabConnection {
    <#
    .SYNOPSIS
        Opens a connection with an Entra token, or with SQL credentials for the
        containers in CI and the source on the runner.
    #>
    param(
        [Parameter(Mandatory)] [string] $Server,
        [string] $Database = 'master',
        [switch] $UseEntra,
        [pscredential] $Credential,
        [switch] $TrustServerCertificate
    )
    $type = Get-SqlConnectionType
    $builder = "Server=$Server;Database=$Database;Encrypt=True;Connect Timeout=60;Application Name=restore-drill;"
    if ($TrustServerCertificate) { $builder += 'TrustServerCertificate=True;' }
    if ($Credential) {
        $builder += "User ID=$($Credential.UserName);Password=$($Credential.GetNetworkCredential().Password);"
    }
    $connection = $type::new($builder)
    if ($UseEntra) { $connection.AccessToken = Get-SqlAccessToken }
    $connection.Open()
    $connection
}

function Get-SqlErrorInfo {
    <#
    .SYNOPSIS
        The SQL error number and message inside an error record, if any.
    #>
    param([Parameter(Mandatory)] $ErrorRecord)
    $e = $ErrorRecord.Exception
    while ($e) {
        if ($e.GetType().Name -eq 'SqlException') {
            return [pscustomobject]@{ Number = [int]$e.Number; Message = $e.Message }
        }
        $e = $e.InnerException
    }
    [pscustomobject]@{ Number = -1; Message = $ErrorRecord.Exception.Message }
}

function Invoke-LabSql {
    <#
    .SYNOPSIS
        Runs a script batch by batch; returns the last batch's scalar value and
        every informational message the server sent.
    #>
    param(
        [Parameter(Mandatory)] $Connection,
        [Parameter(Mandatory)] [string] $Script,
        [int] $TimeoutSeconds = 600
    )
    $messages = [System.Collections.Generic.List[string]]::new()
    # $args[1] is the event's SqlInfoMessageEventArgs.
    $handler = { foreach ($err in $args[1].Errors) { $messages.Add($err.Message) } }.GetNewClosure()
    $Connection.add_InfoMessage($handler)
    try {
        $batches = @(Split-SqlBatch -Script $Script)
        $value = $null
        for ($i = 0; $i -lt $batches.Count; $i++) {
            $command = $Connection.CreateCommand()
            $command.CommandText = $batches[$i]
            $command.CommandTimeout = $TimeoutSeconds
            if ($i -eq $batches.Count - 1) { $value = $command.ExecuteScalar() }
            else { [void]$command.ExecuteNonQuery() }
        }
        if ($value -is [System.DBNull]) { $value = $null }
        [pscustomobject]@{ Value = $value; Messages = @($messages) }
    }
    finally {
        $Connection.remove_InfoMessage($handler)
    }
}

function Get-LabColumn {
    <#
    .SYNOPSIS
        Returns the first column of every row a query returns.
    #>
    param(
        [Parameter(Mandatory)] $Connection,
        [Parameter(Mandatory)] [string] $Query
    )
    $command = $Connection.CreateCommand()
    $command.CommandText = $Query
    $reader = $command.ExecuteReader()
    try {
        $values = [System.Collections.Generic.List[object]]::new()
        while ($reader.Read()) { $values.Add($reader.GetValue(0)) }
        # Rows are emitted one by one; callers wrap with @() when they need a list.
        $values
    }
    finally { $reader.Dispose() }
}

function Invoke-LabCheck {
    <#
    .SYNOPSIS
        Runs every feature check and returns graded results.
    #>
    param([Parameter(Mandatory)] $Connection)
    foreach ($check in Get-FeatureCheck) {
        try {
            $run = Invoke-LabSql -Connection $Connection -Script $check.Query -TimeoutSeconds 300
            ConvertTo-CheckResult -Check $check -Value $run.Value
        }
        catch {
            $info = Get-SqlErrorInfo -ErrorRecord $_
            ConvertTo-CheckResult -Check $check -ErrorNumber $info.Number -ErrorMessage $info.Message
        }
    }
}

function Get-LabInventory {
    <#
    .SYNOPSIS
        What the instance holds of the lab's objects, for the clean-slate test.
    #>
    param([Parameter(Mandatory)] $Connection)
    [pscustomobject]@{
        Databases         = @(Get-LabColumn $Connection 'SELECT name FROM sys.databases;')
        Jobs              = @(Get-LabColumn $Connection 'SELECT name FROM msdb.dbo.sysjobs;')
        LinkedServers     = @(Get-LabColumn $Connection 'SELECT name FROM sys.servers WHERE is_linked = 1;')
        Logins            = @(Get-LabColumn $Connection "SELECT name FROM sys.server_principals WHERE type IN ('S', 'U', 'G', 'E', 'X');")
        TrustedAssemblies = @(Get-LabColumn $Connection 'SELECT description FROM sys.trusted_assemblies;')
        ClrEnabled        = Get-LabColumn $Connection "SELECT CAST(value_in_use AS int) FROM sys.configurations WHERE name = 'clr enabled';" | Select-Object -First 1
    }
}

function Get-DatabaseContent {
    <#
    .SYNOPSIS
        What a restore brought with it: the database-level objects of AppDb.
    #>
    param([Parameter(Mandatory)] $Connection)
    $queries = [ordered]@{
        Orders          = 'SELECT COUNT(*) FROM AppDb.dbo.Orders;'
        UserPresent     = "SELECT COUNT(*) FROM AppDb.sys.database_principals WHERE name = N'app_reporting';"
        AssemblyStored  = "SELECT COUNT(*) FROM AppDb.sys.assemblies WHERE name = N'RegexTools';"
        FunctionPresent = "SELECT COUNT(*) FROM AppDb.sys.objects WHERE name = N'RegexIsMatch' AND type = 'FS';"
        ViewPresent     = "SELECT COUNT(*) FROM AppDb.sys.views WHERE name = N'OrdersWithRegion';"
    }
    $contents = [ordered]@{}
    foreach ($key in $queries.Keys) {
        try { $contents[$key] = (Invoke-LabSql -Connection $Connection -Script $queries[$key]).Value }
        catch { $contents[$key] = "error $((Get-SqlErrorInfo -ErrorRecord $_).Number)" }
    }
    [pscustomobject]$contents
}

function Get-ClrAssembly {
    <#
    .SYNOPSIS
        The built RegexTools assembly as a binary literal and its trust hash.
    #>
    $path = Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath 'clr', 'RegexTools', 'bin', 'Release', 'net48', 'RegexTools.dll'
    if (-not (Test-Path $path)) { throw "RegexTools.dll is not built. Run: dotnet build clr/RegexTools -c Release" }
    $bytes = [System.IO.File]::ReadAllBytes((Resolve-Path $path))
    [pscustomobject]@{
        Size        = $bytes.Length
        BitsLiteral = ConvertTo-SqlBinaryLiteral -Bytes $bytes
        HashLiteral = Get-AssemblyHashLiteral -Bytes $bytes
    }
}

function Get-RandomSecret {
    <#
    .SYNOPSIS
        A throwaway password for a SQL login that exists for one run.
    .DESCRIPTION
        Letters and digits only, so it can never end a string literal, plus a
        fixed suffix that satisfies the password policy's character classes.
    #>
    $chars = [char[]]'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'
    $bytes = [byte[]]::new(32)
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
    (-join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] })) + 'aA1!'
}

function Write-Evidence {
    <#
    .SYNOPSIS
        Writes an evidence object as JSON under the evidence directory.
    #>
    param(
        [Parameter(Mandatory)] [string] $Directory,
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] $InputObject
    )
    New-Item -ItemType Directory -Force -Path $Directory | Out-Null
    $path = Join-Path $Directory "$Name.json"
    $InputObject | ConvertTo-Json -Depth 8 | Out-File -FilePath $path -Encoding utf8
    $path
}

function Write-Status {
    <#
    .SYNOPSIS
        Writes a progress line to the job log without polluting the pipeline.
    #>
    param([Parameter(Mandatory, ValueFromPipeline)] [AllowEmptyString()] [string] $Message)
    process { Write-Information -MessageData $Message -InformationAction Continue }
}
