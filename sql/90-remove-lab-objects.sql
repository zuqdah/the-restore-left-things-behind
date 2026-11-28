-- Returns the target to a clean slate: run before a drill, so nothing from an
-- earlier run can make a check pass, and after it, so the kept instance holds
-- nothing between drills. Every statement is safe to run when its object is
-- already gone. The drill then inventories the instance and refuses to grade
-- a run that did not start clean.

IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = N'nightly-rollup')
    EXEC msdb.dbo.sp_delete_job @job_name = N'nightly-rollup';
GO

IF EXISTS (SELECT 1 FROM sys.servers WHERE name = N'REPORTING')
    EXEC sp_dropserver @server = N'REPORTING', @droplogins = 'droplogins';
GO

DECLARE @hash varbinary(64);
SELECT TOP (1) @hash = hash FROM sys.trusted_assemblies WHERE description LIKE N'RegexTools,%';
WHILE @hash IS NOT NULL
BEGIN
    EXEC sys.sp_drop_trusted_assembly @hash = @hash;
    SET @hash = NULL;
    SELECT TOP (1) @hash = hash FROM sys.trusted_assemblies WHERE description LIKE N'RegexTools,%';
END;
GO

EXEC sp_configure 'show advanced options', 1;
RECONFIGURE;
EXEC sp_configure 'clr enabled', 0;
RECONFIGURE;
GO

IF DB_ID(N'AppDb') IS NOT NULL DROP DATABASE AppDb;
GO
IF DB_ID(N'RefDb') IS NOT NULL DROP DATABASE RefDb;
GO

IF EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'app_reporting')
    DROP LOGIN app_reporting;
GO
