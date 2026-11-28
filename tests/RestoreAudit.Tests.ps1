BeforeAll {
    Import-Module (Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath 'module', 'RestoreAudit', 'RestoreAudit.psm1') -Force

    function Get-TestResult {
        param([string]$Name, [bool]$Works, [string]$Reason = '')
        [pscustomobject]@{ Name = $Name; Works = $Works; Reason = $Reason }
    }

    function Get-TestPhase {
        param([hashtable]$Works)
        foreach ($name in 'login', 'job', 'linked', 'clr', 'crossdb') {
            Get-TestResult -Name $name -Works ([bool]$Works[$name])
        }
    }

    $script:expectations = Get-Content (Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath 'expectations.json') -Raw | ConvertFrom-Json
}

Describe 'Get-FeatureCheck' {
    It 'defines the five checks in a fixed order' {
        (Get-FeatureCheck).Name | Should -Be @('login', 'job', 'linked', 'clr', 'crossdb')
    }

    It 'gives every check a query and an expected value' {
        foreach ($c in Get-FeatureCheck) {
            $c.Query | Should -Not -BeNullOrEmpty
            $c.Expect | Should -Not -BeNullOrEmpty
        }
    }

    It 'checks the login by SID mapping and permission, not by name alone' {
        $login = Get-FeatureCheck | Where-Object Name -EQ 'login'
        $login.Query | Should -Match 'sp\.sid = dp\.sid'
        $login.Query | Should -Match 'VIEW SERVER STATE'
    }

    It 'requires the job to write a row, not merely to start' {
        $job = Get-FeatureCheck | Where-Object Name -EQ 'job'
        $job.Query | Should -Match 'RollupLog'
        $job.Expect | Should -Be '1'
    }
}

Describe 'Get-RefusalProbe' {
    It 'has one probe per feature plus the restore itself' {
        (Get-RefusalProbe -AssemblyBits '0x4D5A').Name | Should -Be @('restore', 'job', 'linked', 'clr', 'crossdb')
    }

    It 'embeds the real assembly bits in the CLR probe' {
        $clr = Get-RefusalProbe -AssemblyBits '0x4D5A00' | Where-Object Name -EQ 'clr'
        $clr.Statement | Should -Match 'FROM 0x4D5A00 '
    }

    It 'refuses something that is not a binary literal' {
        { Get-RefusalProbe -AssemblyBits "0x4D5A; DROP TABLE x" } | Should -Throw
    }
}

Describe 'Expand-SqlTemplate' {
    It 'fills every placeholder' {
        Expand-SqlTemplate -Template "A = N'{{One}}', B = {{Two}}" -Values @{ One = 'x'; Two = '0x01' } |
            Should -Be "A = N'x', B = 0x01"
    }

    It 'fills a placeholder used more than once' {
        Expand-SqlTemplate -Template '{{A}} and {{A}}' -Values @{ A = 'z' } | Should -Be 'z and z'
    }

    It 'refuses a placeholder with no value' {
        { Expand-SqlTemplate -Template '{{One}} {{Two}}' -Values @{ One = 'x' } } | Should -Throw '*Two*'
    }

    It 'refuses a value with no placeholder, which would mean the template changed' {
        { Expand-SqlTemplate -Template '{{One}}' -Values @{ One = 'x'; Extra = 'y' } } | Should -Throw '*Extra*'
    }

    It 'refuses a value that could close a string literal' {
        { Expand-SqlTemplate -Template "N'{{P}}'" -Values @{ P = "abc'; DROP LOGIN sa; --" } } | Should -Throw
    }

    It 'refuses a value that starts a comment' {
        { Expand-SqlTemplate -Template '{{P}}' -Values @{ P = 'a--b' } } | Should -Throw
        { Expand-SqlTemplate -Template '{{P}}' -Values @{ P = 'a/*b' } } | Should -Throw
    }

    It 'accepts a provider string with semicolons and equals signs' {
        Expand-SqlTemplate -Template "N'{{S}}'" -Values @{ S = 'Encrypt=yes;TrustServerCertificate=yes' } |
            Should -Be "N'Encrypt=yes;TrustServerCertificate=yes'"
    }

    It 'fills the real instance-objects template with the values the drill supplies' {
        $template = Get-Content (Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath 'sql', '20-instance-objects.sql') -Raw
        $values = @{
            ReportingPassword    = 'Abcdefgh1234aA1!'
            ReportingSid         = '0x01'
            AssemblyHash         = '0x02'
            LinkedProvider       = 'MSOLEDBSQL'
            LinkedDataSource     = 'localhost'
            LinkedProviderString = 'Encrypt=yes'
        }
        $sql = Expand-SqlTemplate -Template $template -Values $values
        $sql | Should -Not -Match '\{\{'
    }
}

Describe 'Split-SqlBatch' {
    It 'splits on GO lines and drops empty batches' {
        Split-SqlBatch -Script "SELECT 1;`nGO`nSELECT 2;`ngo  `n`nGO`n" | Should -Be @('SELECT 1;', 'SELECT 2;')
    }

    It 'does not split on GO inside a line' {
        @(Split-SqlBatch -Script "SELECT 'GO' AS x;`nSELECT 1 AS GOAL;").Count | Should -Be 1
    }

    It 'handles CRLF line endings' {
        Split-SqlBatch -Script "SELECT 1;`r`nGO`r`nSELECT 2;`r`n" | Should -Be @('SELECT 1;', 'SELECT 2;')
    }
}

Describe 'Binary literals and the assembly hash' {
    It 'renders bytes as uppercase hex' {
        ConvertTo-SqlBinaryLiteral -Bytes ([byte[]](0x4D, 0x5A, 0x0F)) | Should -Be '0x4D5A0F'
    }

    It 'refuses an empty array' {
        { ConvertTo-SqlBinaryLiteral -Bytes ([byte[]]@()) } | Should -Throw
    }

    It 'produces a 64-byte SHA-512 literal' {
        $hash = Get-AssemblyHashLiteral -Bytes ([byte[]](1, 2, 3))
        $hash | Should -Match '^0x[0-9A-F]{128}$'
    }

    It 'is stable for the same bytes and different for different bytes' {
        (Get-AssemblyHashLiteral -Bytes ([byte[]](1, 2, 3))) | Should -Be (Get-AssemblyHashLiteral -Bytes ([byte[]](1, 2, 3)))
        (Get-AssemblyHashLiteral -Bytes ([byte[]](1, 2, 3))) | Should -Not -Be (Get-AssemblyHashLiteral -Bytes ([byte[]](1, 2, 4)))
    }
}

Describe 'ConvertTo-CheckResult' {
    BeforeAll { $check = [pscustomobject]@{ Name = 'linked'; Expect = '200' } }

    It 'works when the value matches and nothing was raised' {
        (ConvertTo-CheckResult -Check $check -Value 200).Works | Should -BeTrue
    }

    It 'is broken when the query raised an error, keeping the number' {
        $r = ConvertTo-CheckResult -Check $check -ErrorNumber 7202 -ErrorMessage "Could not find server 'REPORTING'"
        $r.Works | Should -BeFalse
        $r.ErrorNumber | Should -Be 7202
        $r.Reason | Should -Match '7202'
    }

    It 'is broken when the query ran but returned the wrong value -- an orphaned user is not an error' {
        $login = [pscustomobject]@{ Name = 'login'; Expect = '1/1' }
        $r = ConvertTo-CheckResult -Check $login -Value '0/0'
        $r.Works | Should -BeFalse
        $r.Reason | Should -Match "returned '0/0'"
    }

    It 'is broken when nothing came back at all' {
        (ConvertTo-CheckResult -Check $check -Value $null).Works | Should -BeFalse
    }
}

Describe 'Test-CleanSlate' {
    It 'is clean when none of the lab objects exist' {
        $inv = @{ Databases = @('master', 'msdb'); Jobs = @('syspolicy_purge_history'); LinkedServers = @(); Logins = @('sa'); TrustedAssemblies = @(); ClrEnabled = 0 }
        (Test-CleanSlate -Inventory $inv).Clean | Should -BeTrue
    }

    It 'names every leftover from an earlier run' {
        $inv = @{ Databases = @('AppDb'); Jobs = @('nightly-rollup'); LinkedServers = @('REPORTING'); Logins = @('app_reporting'); TrustedAssemblies = @('RegexTools, version=1.0.0.0'); ClrEnabled = 1 }
        $r = Test-CleanSlate -Inventory $inv
        $r.Clean | Should -BeFalse
        $r.Leftovers.Count | Should -Be 6
    }

    It 'treats clr enabled alone as a leftover, because it would change the CLR result' {
        $inv = @{ Databases = @(); Jobs = @(); LinkedServers = @(); Logins = @(); TrustedAssemblies = @(); ClrEnabled = 1 }
        (Test-CleanSlate -Inventory $inv).Leftovers | Should -Be @("'clr enabled' is 1")
    }
}

Describe 'Get-PhaseVerdict' {
    It 'confirms a phase where every prediction held' {
        $results = Get-TestPhase -Works @{ crossdb = $true }
        $v = Get-PhaseVerdict -Phase 'restoredRefDb' -Expected $expectations.phases.restoredRefDb -Results $results -Restore @{ Succeeded = $true }
        $v.Verdict | Should -Be 'Confirmed'
    }

    It 'contradicts a phase where a check predicted broken turned out to work' {
        $results = Get-TestPhase -Works @{ login = $true }
        $v = Get-PhaseVerdict -Phase 'restoredAppDb' -Expected $expectations.phases.restoredAppDb -Results $results -Restore @{ Succeeded = $true }
        $v.Verdict | Should -Be 'Contradicted'
        $v.Mismatches | Should -HaveCount 1
        $v.Mismatches[0] | Should -Match '^login predicted broken'
    }

    It 'contradicts a repaired phase where a check is still broken' {
        $results = Get-TestPhase -Works @{ login = $true; job = $true; linked = $false; clr = $true; crossdb = $true }
        $v = Get-PhaseVerdict -Phase 'instanceScripted' -Expected $expectations.phases.instanceScripted -Results $results
        $v.Verdict | Should -Be 'Contradicted'
    }

    It 'is Unknown, not Confirmed, when the restore it depends on failed' {
        $results = Get-TestPhase -Works @{}
        $v = Get-PhaseVerdict -Phase 'restoredAppDb' -Expected $expectations.phases.restoredAppDb -Results $results -Restore @{ Succeeded = $false; Message = 'access denied' }
        $v.Verdict | Should -Be 'Unknown'
        $v.Reason | Should -Match 'access denied'
    }

    It 'is Unknown when no restore result was recorded for a restore phase' {
        $v = Get-PhaseVerdict -Phase 'restoredAppDb' -Expected $expectations.phases.restoredAppDb -Results (Get-TestPhase -Works @{}) -Restore $null
        $v.Verdict | Should -Be 'Unknown'
    }

    It 'is Unknown when a precondition failed, whatever the results say' {
        $results = Get-TestPhase -Works @{ crossdb = $true }
        $v = Get-PhaseVerdict -Phase 'restoredRefDb' -Expected $expectations.phases.restoredRefDb -Results $results -Restore @{ Succeeded = $true } -Precondition 'target was not clean: login app_reporting'
        $v.Verdict | Should -Be 'Unknown'
    }

    It 'is Unknown when a predicted check has no result' {
        $results = @(Get-TestPhase -Works @{}) | Where-Object Name -NE 'clr'
        $v = Get-PhaseVerdict -Phase 'restoredAppDb' -Expected $expectations.phases.restoredAppDb -Results $results -Restore @{ Succeeded = $true }
        $v.Verdict | Should -Be 'Unknown'
        $v.Reason | Should -Match 'clr'
    }

    It 'treats a broken source check as Unknown -- the lab failed to build what it tests' {
        $results = Get-TestPhase -Works @{ login = $true; job = $true; linked = $false; clr = $true; crossdb = $true }
        $v = Get-PhaseVerdict -Phase 'source' -Expected $expectations.phases.source -Results $results -Baseline
        $v.Verdict | Should -Be 'Unknown'
        $v.Reason | Should -Match 'source estate'
    }

    It 'rejects a prediction that is neither works nor broken' {
        { Get-PhaseVerdict -Phase 'x' -Expected @{ login = 'maybe' } -Results (Get-TestPhase -Works @{}) } | Should -Throw
    }
}

Describe 'Get-RefusalVerdict' {
    BeforeAll {
        $refusedAll = foreach ($n in 'restore', 'job', 'linked', 'clr', 'crossdb') {
            [pscustomobject]@{ Name = $n; Refused = $true; ErrorNumber = 40000 }
        }
    }

    It 'confirms when every probe was refused as predicted' {
        (Get-RefusalVerdict -Expected $expectations.sqlDatabase -Results $refusedAll -ControlOk $true).Verdict | Should -Be 'Confirmed'
    }

    It 'contradicts when a probe predicted refused was accepted' {
        $results = $refusedAll | ForEach-Object { if ($_.Name -eq 'crossdb') { [pscustomobject]@{ Name = 'crossdb'; Refused = $false; ErrorNumber = 0 } } else { $_ } }
        $v = Get-RefusalVerdict -Expected $expectations.sqlDatabase -Results $results -ControlOk $true
        $v.Verdict | Should -Be 'Contradicted'
        $v.Reason | Should -Match 'crossdb'
    }

    It 'is Unknown when the control query failed, because every probe would "fail"' {
        (Get-RefusalVerdict -Expected $expectations.sqlDatabase -Results $refusedAll -ControlOk $false).Verdict | Should -Be 'Unknown'
    }

    It 'is Unknown when a probe has no result' {
        $results = $refusedAll | Where-Object Name -NE 'job'
        (Get-RefusalVerdict -Expected $expectations.sqlDatabase -Results $results -ControlOk $true).Verdict | Should -Be 'Unknown'
    }
}

Describe 'Get-DrillVerdict' {
    It 'is Confirmed only when every phase is' {
        Get-DrillVerdict -Verdicts @([pscustomobject]@{ Verdict = 'Confirmed' }, [pscustomobject]@{ Verdict = 'Confirmed' }) | Should -Be 'Confirmed'
    }

    It 'is Contradicted when any phase is and none is Unknown' {
        Get-DrillVerdict -Verdicts @([pscustomobject]@{ Verdict = 'Confirmed' }, [pscustomobject]@{ Verdict = 'Contradicted' }) | Should -Be 'Contradicted'
    }

    It 'is Unknown when any phase is, even beside a contradiction' {
        Get-DrillVerdict -Verdicts @([pscustomobject]@{ Verdict = 'Contradicted' }, [pscustomobject]@{ Verdict = 'Unknown' }) | Should -Be 'Unknown'
    }

    It 'is Unknown with nothing to grade' {
        Get-DrillVerdict -Verdicts @() | Should -Be 'Unknown'
    }
}

Describe 'expectations.json' {
    It 'predicts every check in every phase' {
        foreach ($phase in $expectations.phases.PSObject.Properties) {
            foreach ($n in 'login', 'job', 'linked', 'clr', 'crossdb') {
                $phase.Value.$n | Should -BeIn @('works', 'broken') -Because "$($phase.Name).$n"
            }
        }
    }

    It 'predicts that both restores report success' {
        $expectations.phases.restoredAppDb.restore | Should -Be 'success'
        $expectations.phases.restoredRefDb.restore | Should -Be 'success'
    }

    It 'predicts that a restore alone repairs nothing but the cross-database view, and only once both databases are back' {
        $expectations.phases.restoredAppDb.crossdb | Should -Be 'broken'
        $expectations.phases.restoredRefDb.crossdb | Should -Be 'works'
        foreach ($n in 'login', 'job', 'linked', 'clr') {
            $expectations.phases.restoredRefDb.$n | Should -Be 'broken'
        }
    }
}

Describe 'Format-DrillSummary' {
    It 'renders a row per phase and the overall verdict' {
        $report = [pscustomobject]@{
            Verdict  = 'Confirmed'
            Target   = 'container'
            Phases   = @([pscustomobject]@{ Phase = 'source'; Results = @(Get-TestPhase -Works @{ login = $true; job = $true; linked = $true; clr = $true; crossdb = $true }); Verdict = [pscustomobject]@{ Verdict = 'Confirmed' } })
            Verdicts = @([pscustomobject]@{ Phase = 'source'; Verdict = 'Confirmed'; Reason = 'every prediction held' })
        }
        $md = Format-DrillSummary -Report $report
        $md | Should -Match 'Restore drill: Confirmed'
        $md | Should -Match '\| source \| works \| works \| works \| works \| works \| Confirmed \|'
    }
}
