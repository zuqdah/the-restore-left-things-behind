-- The source estate's two databases. Runs on the source SQL Server only; the
-- target gets these by restore, never by script.
--
-- AppDb.dbo.OrdersWithRegion reads RefDb by three-part name. That is the
-- cross-database dependency: legal on SQL Server and on a managed instance,
-- refused by Azure SQL Database.

CREATE DATABASE RefDb;
GO
CREATE DATABASE AppDb;
GO

USE RefDb;
GO
CREATE TABLE dbo.Regions (
    RegionId int          NOT NULL PRIMARY KEY,
    Name     nvarchar(50) NOT NULL
);
INSERT dbo.Regions (RegionId, Name)
VALUES (1, N'North'), (2, N'South'), (3, N'East'), (4, N'West');
GO

USE AppDb;
GO
CREATE TABLE dbo.Orders (
    OrderId  int           NOT NULL PRIMARY KEY,
    OrderRef nvarchar(20)  NOT NULL,
    RegionId int           NOT NULL,
    Amount   decimal(10,2) NOT NULL
);

WITH n AS (
    SELECT TOP (200) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS i
    FROM sys.all_objects
)
INSERT dbo.Orders (OrderId, OrderRef, RegionId, Amount)
SELECT i,
       CONCAT(N'ORD-', RIGHT(CONCAT(N'0000', i), 4)),
       (i % 4) + 1,
       CAST(i * 1.25 AS decimal(10,2))
FROM n;

-- The Agent job's only effect. A job that "succeeds" without writing a row
-- has not been shown to work.
CREATE TABLE dbo.RollupLog (
    RunId      int       IDENTITY NOT NULL PRIMARY KEY,
    RanAt      datetime2 NOT NULL DEFAULT SYSUTCDATETIME(),
    OrderCount int       NOT NULL
);
GO

CREATE VIEW dbo.OrdersWithRegion
AS
SELECT o.OrderId, o.OrderRef, r.Name AS Region, o.Amount
FROM dbo.Orders AS o
JOIN RefDb.dbo.Regions AS r ON r.RegionId = o.RegionId;
GO
