Set-StrictMode -Version Latest

# Every judgement the drill makes is a function of plain data in this module:
# what each check runs and expects, how a template is filled, whether a target
# started clean, and how observations are graded against the predictions in
# expectations.json. None of it talks to a server, so all of it is tested in CI.

$script:CheckOrder = @('login', 'job', 'linked', 'clr', 'crossdb')

function Get-Field {
    <#
    .SYNOPSIS
        Reads a named member from a hashtable or object, or returns $null.
    .DESCRIPTION
        Strict mode throws on a missing property. Expectations and evidence
        arrive as PSCustomObject from JSON or as hashtables from tests; this
        reads either without caring which.
    #>
    param(
        [Parameter(Mandatory)] [AllowNull()] $InputObject,
        [Parameter(Mandatory)] [string] $Name
    )
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return $null
    }
    $prop = $InputObject.PSObject.Properties[$Name]
    if ($prop) { return $prop.Value }
    return $null
}

function Get-FeatureCheck {
    <#
    .SYNOPSIS
        The five checks run against a server after each phase.
    .DESCRIPTION
        Each check runs one query and compares its single value with Expect.
        A check "works" only if the query ran AND returned the expected value:
        an orphaned user is not an error, it is a zero where a one should be.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $checks = @(
        [pscustomobject]@{
            Name    = 'login'
            Meaning = 'AppDb user app_reporting is mapped to a server login that holds VIEW SERVER STATE'
            Expect  = '1/1'
            Query   = @'
SELECT CONCAT(
    (SELECT COUNT(*) FROM AppDb.sys.database_principals AS dp
       JOIN sys.server_principals AS sp ON sp.sid = dp.sid
      WHERE dp.name = N'app_reporting'),
    N'/',
    (SELECT COUNT(*) FROM sys.server_permissions AS p
       JOIN sys.server_principals AS sp ON sp.principal_id = p.grantee_principal_id
      WHERE sp.name = N'app_reporting' AND p.permission_name = N'VIEW SERVER STATE' AND p.state = 'G')
) AS v;
'@
        }
        [pscustomobject]@{
            Name    = 'job'
            Meaning = 'SQL Agent job nightly-rollup runs and writes one row to AppDb.dbo.RollupLog'
            Expect  = '1'
            Query   = @'
DECLARE @before int = (SELECT COUNT(*) FROM AppDb.dbo.RollupLog);
EXEC msdb.dbo.sp_start_job @job_name = N'nightly-rollup';
DECLARE @i int = 0;
WHILE @i < 60 AND (SELECT COUNT(*) FROM AppDb.dbo.RollupLog) = @before
BEGIN
    WAITFOR DELAY '00:00:02';
    SET @i += 1;
END;
SELECT CAST((SELECT COUNT(*) FROM AppDb.dbo.RollupLog) - @before AS nvarchar(10)) AS v;
'@
        }
        [pscustomobject]@{
            Name    = 'linked'
            Meaning = 'linked server REPORTING answers a query as app_reporting'
            Expect  = '200'
            Query   = 'SELECT CAST(COUNT(*) AS nvarchar(10)) AS v FROM REPORTING.AppDb.dbo.Orders;'
        }
        [pscustomobject]@{
            Name    = 'clr'
            Meaning = 'CLR function AppDb.dbo.RegexIsMatch executes'
            Expect  = '1'
            Query   = "SELECT CAST(CAST(AppDb.dbo.RegexIsMatch(N'ORD-0042', N'^ORD-\d{4}$') AS int) AS nvarchar(10)) AS v;"
        }
        [pscustomobject]@{
            Name    = 'crossdb'
            Meaning = 'view AppDb.dbo.OrdersWithRegion reads RefDb by three-part name'
            Expect  = '200'
            Query   = 'SELECT CAST(COUNT(*) AS nvarchar(10)) AS v FROM AppDb.dbo.OrdersWithRegion;'
        }
    )
    # Emitted one by one so the declared output type is the element, not an array.
    $checks | ForEach-Object { $_ }
}

function Get-RefusalProbe {
    <#
    .SYNOPSIS
        The statements tried on Azure SQL Database, one per feature.
    .DESCRIPTION
        Each is the first statement a migration of that feature would need.
        "Refused" means the server raised an error; the error number and text
        are kept as evidence, so a refusal for the wrong reason is visible.
    #>
    param(
        [Parameter(Mandatory)] [string] $AssemblyBits
    )
    if ($AssemblyBits -notmatch '^0x[0-9A-F]+$') {
        throw 'AssemblyBits must be a binary literal such as 0x4D5A...'
    }

    @(
        [pscustomobject]@{ Name = 'restore'; Statement = "RESTORE DATABASE AppDb FROM URL = N'https://example.invalid/backups/AppDb.bak';" }
        [pscustomobject]@{ Name = 'job'; Statement = "EXEC msdb.dbo.sp_add_job @job_name = N'nightly-rollup';" }
        [pscustomobject]@{ Name = 'linked'; Statement = "EXEC sp_addlinkedserver @server = N'REPORTING', @srvproduct = N'', @provider = N'MSOLEDBSQL', @datasrc = N'localhost';" }
        [pscustomobject]@{ Name = 'clr'; Statement = "CREATE ASSEMBLY RegexTools FROM $AssemblyBits WITH PERMISSION_SET = SAFE;" }
        [pscustomobject]@{ Name = 'crossdb'; Statement = 'SELECT COUNT(*) FROM RefDb.dbo.Regions;' }
    )
}

function Expand-SqlTemplate {
    <#
    .SYNOPSIS
        Fills double-brace placeholders in a SQL template.
    .DESCRIPTION
        Refuses a placeholder with no value, a value with no placeholder, and
        any value that could close a string literal or start a comment. The
        values here are generated or fixed by this lab, so a refusal means a
        bug, and it should fail loudly rather than produce different SQL.
    #>
    param(
        [Parameter(Mandatory)] [string] $Template,
        [Parameter(Mandatory)] [hashtable] $Values
    )

    $found = @([regex]::Matches($Template, '\{\{([A-Za-z][A-Za-z0-9]*)\}\}') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
    $missing = @($found | Where-Object { -not $Values.ContainsKey($_) })
    if ($missing.Count) { throw "No value supplied for placeholder(s): $($missing -join ', ')" }
    $unused = @($Values.Keys | Where-Object { $found -notcontains $_ })
    if ($unused.Count) { throw "Value(s) supplied for no placeholder: $($unused -join ', ')" }

    $result = $Template
    foreach ($name in $found) {
        $value = [string]$Values[$name]
        if ($value -match "['`"\[\]\r\n]" -or $value.Contains('--') -or $value.Contains('/*')) {
            throw "The value for $name contains a character that could end a literal or start a comment."
        }
        $result = $result.Replace("{{$name}}", $value)
    }
    $result
}

function Split-SqlBatch {
    <#
    .SYNOPSIS
        Splits a script into batches on lines that hold only GO.
    #>
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Script
    )
    $batches = [regex]::Split($Script, '(?im)^[ \t]*GO[ \t]*\r?$')
    @($batches | Where-Object { $_.Trim() -ne '' } | ForEach-Object { $_.Trim() })
}

function ConvertTo-SqlBinaryLiteral {
    <#
    .SYNOPSIS
        Renders bytes as a T-SQL binary literal: 0x followed by hex digits.
    #>
    param(
        [Parameter(Mandatory)] [byte[]] $Bytes
    )
    if ($Bytes.Length -eq 0) { throw 'Cannot render an empty byte array as a literal.' }
    '0x' + [System.BitConverter]::ToString($Bytes).Replace('-', '')
}

function Get-AssemblyHashLiteral {
    <#
    .SYNOPSIS
        The SHA-512 of an assembly's bytes, as sys.sp_add_trusted_assembly wants it.
    #>
    param(
        [Parameter(Mandatory)] [byte[]] $Bytes
    )
    $sha = [System.Security.Cryptography.SHA512]::Create()
    try { ConvertTo-SqlBinaryLiteral -Bytes $sha.ComputeHash($Bytes) }
    finally { $sha.Dispose() }
}

function ConvertTo-CheckResult {
    <#
    .SYNOPSIS
        Turns one check's raw outcome into a graded result.
    .DESCRIPTION
        Works is true only when the query raised no error and returned exactly
        the expected value. Anything else is broken, with the reason kept.
    #>
    param(
        [Parameter(Mandatory)] $Check,
        [AllowNull()] $Value,
        [int] $ErrorNumber = 0,
        [string] $ErrorMessage = ''
    )
    $expect = [string](Get-Field $Check 'Expect')
    $raised = $ErrorNumber -ne 0 -or $ErrorMessage -ne ''
    $text = if ($null -eq $Value) { $null } else { [string]$Value }
    $works = (-not $raised) -and ($text -eq $expect)

    $reason = if ($works) { '' }
    elseif ($raised) { "error $ErrorNumber`: $ErrorMessage" }
    else { "returned '$text', expected '$expect'" }

    [pscustomobject]@{
        Name        = [string](Get-Field $Check 'Name')
        Works       = $works
        Value       = $text
        Expect      = $expect
        ErrorNumber = $ErrorNumber
        Reason      = $reason
    }
}

function Test-CleanSlate {
    <#
    .SYNOPSIS
        Says whether a target holds nothing from an earlier run.
    .DESCRIPTION
        The managed instance is kept between drills. A leftover login or job
        would make a "broken" prediction fail for the wrong reason -- or a
        "works" prediction pass without the repair doing anything -- so a run
        that does not start clean is not graded at all.
    #>
    param(
        [Parameter(Mandatory)] $Inventory
    )
    $leftovers = [System.Collections.Generic.List[string]]::new()
    foreach ($db in @(Get-Field $Inventory 'Databases')) { if ($db -in 'AppDb', 'RefDb') { $leftovers.Add("database $db") } }
    foreach ($job in @(Get-Field $Inventory 'Jobs')) { if ($job -eq 'nightly-rollup') { $leftovers.Add("job $job") } }
    foreach ($srv in @(Get-Field $Inventory 'LinkedServers')) { if ($srv -eq 'REPORTING') { $leftovers.Add("linked server $srv") } }
    foreach ($login in @(Get-Field $Inventory 'Logins')) { if ($login -eq 'app_reporting') { $leftovers.Add("login $login") } }
    foreach ($ta in @(Get-Field $Inventory 'TrustedAssemblies')) { if ([string]$ta -like 'RegexTools,*') { $leftovers.Add('trusted assembly RegexTools') } }
    if ([string](Get-Field $Inventory 'ClrEnabled') -eq '1') { $leftovers.Add("'clr enabled' is 1") }

    [pscustomobject]@{
        Clean     = $leftovers.Count -eq 0
        Leftovers = @($leftovers)
    }
}

function Get-PhaseVerdict {
    <#
    .SYNOPSIS
        Grades one phase's check results against its prediction.
    .DESCRIPTION
        Confirmed: every prediction held. Contradicted: at least one did not.
        Unknown: the phase cannot be graded -- a precondition failed, the
        restore it depends on did not complete, or a predicted check has no
        result. With -Baseline (the source estate) a broken check is Unknown,
        not Contradicted: it means the lab failed to build what it tests.
    #>
    param(
        [Parameter(Mandatory)] [string] $Phase,
        [Parameter(Mandatory)] $Expected,
        [AllowNull()] [object[]] $Results,
        [AllowNull()] $Restore,
        [string] $Precondition = '',
        [switch] $Baseline
    )

    $unknown = {
        param($why)
        [pscustomobject]@{ Phase = $Phase; Verdict = 'Unknown'; Reason = $why; Mismatches = @() }
    }

    if ($Precondition) { return & $unknown $Precondition }

    $expectRestore = Get-Field $Expected 'restore'
    if ($expectRestore) {
        if ($null -eq $Restore) { return & $unknown 'no restore result was recorded' }
        if (-not (Get-Field $Restore 'Succeeded')) {
            return & $unknown "the restore did not complete: $(Get-Field $Restore 'Message')"
        }
    }

    $mismatches = [System.Collections.Generic.List[string]]::new()
    foreach ($name in $script:CheckOrder) {
        $want = Get-Field $Expected $name
        if ($null -eq $want) { continue }
        $got = @($Results | Where-Object { $_ -and (Get-Field $_ 'Name') -eq $name })
        if ($got.Count -ne 1) { return & $unknown "no single result for check '$name'" }
        $works = [bool](Get-Field $got[0] 'Works')
        if ($want -notin 'works', 'broken') { throw "Prediction for '$name' must be 'works' or 'broken', not '$want'." }
        if ($works -ne ($want -eq 'works')) {
            $mismatches.Add("$name predicted $want, observed $(if ($works) { 'works' } else { 'broken' }) ($(Get-Field $got[0] 'Reason'))")
        }
    }

    if ($mismatches.Count -and $Baseline) {
        return & $unknown "the source estate did not work as built: $($mismatches -join '; ')"
    }

    [pscustomobject]@{
        Phase      = $Phase
        Verdict    = if ($mismatches.Count) { 'Contradicted' } else { 'Confirmed' }
        Reason     = if ($mismatches.Count) { $mismatches -join '; ' } else { 'every prediction held' }
        Mismatches = @($mismatches)
    }
}

function Get-RefusalVerdict {
    <#
    .SYNOPSIS
        Grades the Azure SQL Database probes against their predictions.
    .DESCRIPTION
        Unknown unless a control query on the same connection succeeded: a
        probe that "fails" because the connection is broken proves nothing
        about what the service refuses.
    #>
    param(
        [Parameter(Mandatory)] $Expected,
        [AllowNull()] [object[]] $Results,
        [Parameter(Mandatory)] [bool] $ControlOk
    )
    if (-not $ControlOk) {
        return [pscustomobject]@{ Phase = 'sqlDatabase'; Verdict = 'Unknown'; Reason = 'the control query failed, so a refusal could be the connection'; Mismatches = @() }
    }

    $mismatches = [System.Collections.Generic.List[string]]::new()
    $names = @($Expected.PSObject.Properties.Name)
    if ($Expected -is [System.Collections.IDictionary]) { $names = @($Expected.Keys) }
    foreach ($name in $names) {
        $want = Get-Field $Expected $name
        if ($want -notin 'refused', 'accepted') { throw "Prediction for probe '$name' must be 'refused' or 'accepted', not '$want'." }
        $got = @($Results | Where-Object { $_ -and (Get-Field $_ 'Name') -eq $name })
        if ($got.Count -ne 1) {
            return [pscustomobject]@{ Phase = 'sqlDatabase'; Verdict = 'Unknown'; Reason = "no single result for probe '$name'"; Mismatches = @() }
        }
        $refused = [bool](Get-Field $got[0] 'Refused')
        if ($refused -ne ($want -eq 'refused')) {
            $mismatches.Add("$name predicted $want, observed $(if ($refused) { 'refused' } else { 'accepted' })")
        }
    }

    [pscustomobject]@{
        Phase      = 'sqlDatabase'
        Verdict    = if ($mismatches.Count) { 'Contradicted' } else { 'Confirmed' }
        Reason     = if ($mismatches.Count) { $mismatches -join '; ' } else { 'every prediction held' }
        Mismatches = @($mismatches)
    }
}

function Get-DrillVerdict {
    <#
    .SYNOPSIS
        Combines phase verdicts: any Unknown makes the drill Unknown, then any
        Contradicted makes it Contradicted; otherwise Confirmed.
    #>
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Verdicts
    )
    if ($Verdicts.Count -eq 0) { return 'Unknown' }
    $all = @($Verdicts | ForEach-Object { Get-Field $_ 'Verdict' })
    if ($all -contains 'Unknown') { return 'Unknown' }
    if ($all -contains 'Contradicted') { return 'Contradicted' }
    'Confirmed'
}

function Format-DrillSummary {
    <#
    .SYNOPSIS
        Renders the graded drill as a Markdown summary for the job page.
    #>
    param(
        [Parameter(Mandatory)] $Report
    )
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("## Restore drill: $(Get-Field $Report 'Verdict')")
    $lines.Add('')
    $lines.Add("Target: $(Get-Field $Report 'Target')")
    $lines.Add('')

    $phases = @(Get-Field $Report 'Phases')
    if ($phases.Count) {
        $lines.Add('| Phase | ' + ($script:CheckOrder -join ' | ') + ' | Verdict |')
        $lines.Add('|---|' + (($script:CheckOrder | ForEach-Object { '---' }) -join '|') + '|---|')
        foreach ($p in $phases) {
            $cells = foreach ($name in $script:CheckOrder) {
                $r = @(@(Get-Field $p 'Results') | Where-Object { $_ -and (Get-Field $_ 'Name') -eq $name })
                if ($r.Count -ne 1) { '-' } elseif (Get-Field $r[0] 'Works') { 'works' } else { 'broken' }
            }
            $verdict = Get-Field (Get-Field $p 'Verdict') 'Verdict'
            $lines.Add("| $(Get-Field $p 'Phase') | $($cells -join ' | ') | $verdict |")
        }
        $lines.Add('')
    }

    $refusals = Get-Field $Report 'SqlDatabase'
    if ($refusals) {
        $lines.Add('| Azure SQL Database probe | Outcome | Error |')
        $lines.Add('|---|---|---|')
        foreach ($r in @(Get-Field $refusals 'Results')) {
            $outcome = if (Get-Field $r 'Refused') { 'refused' } else { 'accepted' }
            $lines.Add("| $(Get-Field $r 'Name') | $outcome | $(Get-Field $r 'ErrorNumber') |")
        }
        $lines.Add('')
    }

    foreach ($v in @(Get-Field $Report 'Verdicts')) {
        $lines.Add("- **$(Get-Field $v 'Phase')**: $(Get-Field $v 'Verdict') -- $(Get-Field $v 'Reason')")
    }
    $lines -join "`n"
}

Export-ModuleMember -Function Get-Field, Get-FeatureCheck, Get-RefusalProbe, Expand-SqlTemplate, Split-SqlBatch,
    ConvertTo-SqlBinaryLiteral, Get-AssemblyHashLiteral, ConvertTo-CheckResult, Test-CleanSlate,
    Get-PhaseVerdict, Get-RefusalVerdict, Get-DrillVerdict, Format-DrillSummary
