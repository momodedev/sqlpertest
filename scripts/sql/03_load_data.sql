-- Deterministic data generation (every column is a pure function of the row number), so
-- Test B and Test C always process byte-identical data. Executed inside [{{DbName}}].
SET NOCOUNT ON;
GO
INSERT dbo.Customer WITH (TABLOCK) (CustomerId, Region, Segment, CreditLimit)
SELECT TOP ({{CustomerRows}})
       n,
       CAST(n % 8 AS tinyint),
       CAST(n % 5 AS tinyint),
       CAST((n % 1000) * 10.0 AS decimal(18,2))
FROM (SELECT ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS n
      FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b) AS g
ORDER BY n;
GO
INSERT dbo.Product WITH (TABLOCK) (ProductId, Category, UnitCost)
SELECT TOP ({{ProductRows}})
       n,
       CAST(n % 50 AS smallint),
       CAST((n % 977) / 10.0 + 1 AS decimal(18,4))
FROM (SELECT ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS n
      FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b) AS g
ORDER BY n;
GO
DECLARE @total bigint = {{FactRows}},
        @batch bigint = {{BatchRows}},
        @c     bigint = {{CustomerRows}},
        @p     bigint = {{ProductRows}},
        @from  bigint = 1,
        @to    bigint;
WHILE @from <= @total
BEGIN
    SET @to = CASE WHEN @from + @batch - 1 > @total THEN @total ELSE @from + @batch - 1 END;

    INSERT dbo.Txn WITH (TABLOCK) (TxnId, CustomerId, ProductId, TxnDate, Qty, Amount, Discount, Memo)
    SELECT n,
           CAST((n * 7919) % @c + 1 AS int),
           CAST((n * 104729) % @p + 1 AS int),
           DATEADD(DAY, CAST(n % 1095 AS int), CAST('20220101' AS date)),
           CAST(n % 9 + 1 AS int),
           CAST(((n * 31) % 100000) / 100.0 AS decimal(18,4)),
           CAST((n % 25) / 100.0 AS decimal(9,4)),
           CAST(n AS char(60))
    FROM (SELECT TOP (@to - @from + 1) @from - 1 + ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS n
          FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b) AS g
    ORDER BY n;

    CHECKPOINT;
    SET @from = @to + 1;
END
GO
UPDATE STATISTICS dbo.Customer WITH FULLSCAN;
UPDATE STATISTICS dbo.Product  WITH FULLSCAN;
UPDATE STATISTICS dbo.Txn      WITH FULLSCAN;
CHECKPOINT;
GO
