-- Everything in this file lives OUTSIDE the user databases: in master, in
-- msdb, or in the instance's configuration. A database backup contains none
-- of it, so a restore -- reported as a success -- leaves all of it behind.
--
-- The same script builds the source and repairs the target. It is a template:
-- the double-brace placeholders are filled by Expand-SqlTemplate, which
-- refuses missing values, unused values, and anything that could end a string.

-- 1. A SQL login with a fixed SID. AppDb's user app_reporting was created FOR
--    this login, and a user is tied to its login by SID, not by name. Restored
--    somewhere this login does not exist, the user is orphaned.
CREATE LOGIN app_reporting
    WITH PASSWORD = N'{{ReportingPassword}}',
         SID = {{ReportingSid}},
         CHECK_POLICY = ON;
GO
GRANT VIEW SERVER STATE TO app_reporting;
GO

-- 2. CLR. The assembly itself is stored inside AppDb and travels with it.
--    Permission to run it does not: 'clr enabled' is an instance setting, and
--    under 'clr strict security' the assembly must also be on the instance's
--    trusted list, by SHA-512.
EXEC sp_configure 'show advanced options', 1;
RECONFIGURE;
EXEC sp_configure 'clr enabled', 1;
RECONFIGURE;
GO
EXEC sys.sp_add_trusted_assembly
    @hash = {{AssemblyHash}},
    @description = N'RegexTools, version=1.0.0.0, culture=neutral, publickeytoken=null, processorarchitecture=msil';
GO

-- 3. A linked server, defined in master. It loops back to this instance and
--    signs in as app_reporting, so the linked query also proves the login.
EXEC sp_addlinkedserver
    @server     = N'REPORTING',
    @srvproduct = N'',
    @provider   = N'{{LinkedProvider}}',
    @datasrc    = N'{{LinkedDataSource}}',
    @provstr    = N'{{LinkedProviderString}}';
EXEC sp_addlinkedsrvlogin
    @rmtsrvname  = N'REPORTING',
    @useself     = N'FALSE',
    @locallogin  = NULL,
    @rmtuser     = N'app_reporting',
    @rmtpassword = N'{{ReportingPassword}}';
GO

-- 4. A SQL Agent job, defined in msdb.
EXEC msdb.dbo.sp_add_job
    @job_name    = N'nightly-rollup',
    @description = N'Counts orders into AppDb.dbo.RollupLog.';
EXEC msdb.dbo.sp_add_jobstep
    @job_name      = N'nightly-rollup',
    @step_name     = N'rollup',
    @subsystem     = N'TSQL',
    @database_name = N'AppDb',
    @command       = N'INSERT dbo.RollupLog (OrderCount) SELECT COUNT(*) FROM dbo.Orders;';
EXEC msdb.dbo.sp_add_jobserver
    @job_name    = N'nightly-rollup',
    @server_name = N'(local)';
GO
