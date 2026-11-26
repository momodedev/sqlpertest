-- Synthetic EPR-like job: wide temp-table staging, in-place updates, windowed sort, hash join and hash
-- aggregate, repeated {{Passes}} times (one pass per business-unit batch). MAX_GRANT_PERCENT caps every
-- memory grant so sorts/hashes spill into tempdb (the I/O pattern described for the real EPR job). Staged
-- rows are padded to {{RowPadBytes}} bytes so the tempdb footprint exceeds what the buffer pool can absorb,
-- which makes the job sensitive to tempdb write/read latency and throughput.
-- Every operator is forced to ROW mode: with a tiny grant the batch-mode sort (BPSORT) spills thousands of
-- tiny runs and spends its time in SLEEP_TASK/CXPACKET waits with an idle CPU and idle disks, so its run
-- time is erratic and says nothing about the tempdb volume. Row-mode spills are I/O bound and reproducible.
-- Output is fully deterministic (decimal / integer math with a total order), so the result can be compared
-- byte-for-byte between Test B and Test C.
CREATE OR ALTER PROCEDURE dbo.usp_EPR_Synthetic
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @pass int = 1;

    WHILE @pass <= {{Passes}}
    BEGIN
    DROP TABLE IF EXISTS #Agg, #CustProd, #Ranked, #Stage;

    -- Step 1: stage the joined fact rows in a tempdb heap (large tempdb write).
    SELECT t.TxnId, t.CustomerId, t.ProductId, t.TxnDate, t.Qty, t.Amount, t.Discount,
           c.Region, c.Segment, p.Category, p.UnitCost, t.Memo,
           CAST(REPLICATE('x', {{RowPadBytes}}) AS char({{RowPadBytes}})) AS Pad
    INTO   #Stage
    FROM   dbo.Txn AS t
    JOIN   dbo.Customer AS c ON c.CustomerId = t.CustomerId
    JOIN   dbo.Product  AS p ON p.ProductId  = t.ProductId
    OPTION (USE HINT('DISALLOW_BATCH_MODE'));

    -- Step 2: touch every staged row (tempdb data + tempdb log write activity).
    UPDATE #Stage
    SET    Amount = Amount * (1 - Discount),
           Memo   = CAST(TxnId AS char(60))
    OPTION (USE HINT('DISALLOW_BATCH_MODE'));

    -- Step 3: windowed sort per customer (sort spill).
    SELECT s.TxnId, s.CustomerId, s.TxnDate, s.Amount, s.Region, s.Category, s.Memo, s.Pad,
           ROW_NUMBER() OVER (PARTITION BY s.CustomerId ORDER BY s.TxnDate, s.TxnId) AS rn,
           SUM(s.Amount) OVER (PARTITION BY s.CustomerId ORDER BY s.TxnDate, s.TxnId ROWS UNBOUNDED PRECEDING) AS RunningAmt
    INTO   #Ranked
    FROM   #Stage AS s
    OPTION (MAX_GRANT_PERCENT = {{GrantPercent}}, USE HINT('DISALLOW_BATCH_MODE'));

    -- Step 4: self hash join on (customer, previous rank) and aggregation (hash join spill).
    SELECT a.Region, a.Category,
           YEAR(a.TxnDate) * 100 + MONTH(a.TxnDate) AS YearMonth,
           COUNT_BIG(*)                              AS TxnCount,
           SUM(a.Amount)                             AS TotalAmount,
           SUM(CAST(a.rn AS bigint))                 AS RankSum,
           MAX(a.RunningAmt)                         AS MaxRunning,
           SUM(a.Amount - b.Amount)                  AS GapSum
    INTO   #Agg
    FROM   #Ranked AS a
    JOIN   #Ranked AS b ON b.CustomerId = a.CustomerId AND b.rn = a.rn - 1
    GROUP BY a.Region, a.Category, YEAR(a.TxnDate) * 100 + MONTH(a.TxnDate)
    OPTION (HASH JOIN, MAX_GRANT_PERCENT = {{GrantPercent}}, USE HINT('DISALLOW_BATCH_MODE'));

    -- Step 5: high-cardinality hash aggregate (hash aggregate spill).
    SELECT s.CustomerId, s.ProductId,
           COUNT_BIG(*)  AS Cnt,
           SUM(s.Amount) AS Amt,
           MIN(s.TxnDate) AS FirstDate
    INTO   #CustProd
    FROM   #Stage AS s
    GROUP BY s.CustomerId, s.ProductId
    OPTION (HASH GROUP, MAX_GRANT_PERCENT = {{GrantPercent}}, USE HINT('DISALLOW_BATCH_MODE'));

    SET @pass += 1;
    END;

    -- Step 6: publish the result of the last pass (permanent table on the data disk).
    BEGIN TRANSACTION;
        TRUNCATE TABLE dbo.EprResult;

        INSERT dbo.EprResult (ResultKey, Cnt, Amt, RankSum, MaxRunning, GapSum)
        SELECT CONCAT('RMY:', Region, ':', Category, ':', YearMonth), TxnCount, TotalAmount, RankSum, MaxRunning, GapSum
        FROM   #Agg;

        INSERT dbo.EprResult (ResultKey, Cnt, Amt, RankSum, MaxRunning, GapSum)
        SELECT 'CUSTPROD:TOTAL', COUNT_BIG(*), SUM(Amt), SUM(Cnt), MAX(Amt), NULL
        FROM   #CustProd;
    COMMIT TRANSACTION;

    SELECT COUNT_BIG(*)                                      AS ResultRows,
           CHECKSUM_AGG(CHECKSUM(ResultKey, Cnt, Amt, RankSum, MaxRunning, GapSum)) AS ResultChecksum,
           SUM(Amt)                                          AS TotalAmount
    FROM   dbo.EprResult;
END
GO
