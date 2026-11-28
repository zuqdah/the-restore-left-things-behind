-- Objects stored INSIDE AppDb. These travel with a backup. Runs on the source
-- only, after 20-instance-objects.sql: the user needs its login to exist, and
-- the assembly must already be trusted before CREATE ASSEMBLY will accept it.

USE AppDb;
GO
CREATE USER app_reporting FOR LOGIN app_reporting;
ALTER ROLE db_datareader ADD MEMBER app_reporting;
GO
CREATE ASSEMBLY RegexTools
    FROM {{AssemblyBits}}
    WITH PERMISSION_SET = SAFE;
GO
CREATE FUNCTION dbo.RegexIsMatch (@input nvarchar(4000), @pattern nvarchar(4000))
RETURNS bit
AS EXTERNAL NAME RegexTools.RegexTools.IsMatch;
GO
