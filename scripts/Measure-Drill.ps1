<#
.SYNOPSIS
    Grades the drill's evidence against expectations.json.
.DESCRIPTION
    Reads phase-*.json (and sqldb.json unless -SkipSqlDatabase), grades each
    phase, writes drill-report.json and a Markdown summary, and exits non-zero
    unless every phase is Confirmed. Unknown fails the run as loudly as
    Contradicted: a drill that could not be graded has shown nothing.
#>
[CmdletBinding()]
param(
    [string] $EvidenceDirectory = 'out',
    [string] $ExpectationsPath = (Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath 'expectations.json'),
    [Parameter(Mandatory)] [string] $Target,
    [switch] $SkipSqlDatabase
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath 'module', 'RestoreAudit', 'RestoreAudit.psm1') -Force

$expectations = Get-Content $ExpectationsPath -Raw | ConvertFrom-Json

function Read-Evidence {
    param([string]$Name)
    $path = Join-Path $EvidenceDirectory "$Name.json"
    if (Test-Path $path) { Get-Content $path -Raw | ConvertFrom-Json } else { $null }
}

$phases = @()
$verdicts = @()
foreach ($name in @($expectations.phases.PSObject.Properties.Name)) {
    $evidence = Read-Evidence "phase-$name"
    $expected = $expectations.phases.$name
    if ($null -eq $evidence) {
        $verdict = [pscustomobject]@{ Phase = $name; Verdict = 'Unknown'; Reason = "no evidence file phase-$name.json"; Mismatches = @() }
        $results = @()
    }
    else {
        $results = @($evidence.Results)
        $precondition = Get-Field $evidence 'Precondition'
        $verdict = Get-PhaseVerdict -Phase $name -Expected $expected -Results $results `
            -Restore (Get-Field $evidence 'Restore') -Precondition ([string]$precondition) -Baseline:($name -eq 'source')
    }
    $phases += [pscustomobject]@{ Phase = $name; Results = $results; Verdict = $verdict }
    $verdicts += $verdict
}

$sqlDb = $null
if (-not $SkipSqlDatabase) {
    $evidence = Read-Evidence 'sqldb'
    if ($null -eq $evidence) {
        $verdicts += [pscustomobject]@{ Phase = 'sqlDatabase'; Verdict = 'Unknown'; Reason = 'no evidence file sqldb.json'; Mismatches = @() }
    }
    else {
        $sqlDb = $evidence
        $verdicts += Get-RefusalVerdict -Expected $expectations.sqlDatabase -Results @($evidence.Results) -ControlOk ([bool]$evidence.ControlOk)
    }
}

$report = [pscustomobject]@{
    Target      = $Target
    Verdict     = Get-DrillVerdict -Verdicts $verdicts
    Verdicts    = $verdicts
    Phases      = $phases
    SqlDatabase = $sqlDb
}

$report | ConvertTo-Json -Depth 10 | Out-File (Join-Path $EvidenceDirectory 'drill-report.json') -Encoding utf8
$summary = Format-DrillSummary -Report $report
Write-Information -MessageData $summary -InformationAction Continue
if ($env:GITHUB_STEP_SUMMARY) { $summary | Out-File $env:GITHUB_STEP_SUMMARY -Append -Encoding utf8 }

if ($report.Verdict -ne 'Confirmed') {
    throw "Drill verdict: $($report.Verdict)."
}
