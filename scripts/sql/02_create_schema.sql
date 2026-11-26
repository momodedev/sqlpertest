-- Schema of the synthetic, tempdb-heavy "EPR-like" workload. Executed inside [{{DbName}}].
CREATE TABLE dbo.Customer
(
    CustomerId  int           NOT NULL CONSTRAINT PK_Customer PRIMARY KEY CLUSTERED,
    Region      tinyint       NOT NULL,
    Segment     tinyint       NOT NULL,
    CreditLimit decimal(18,2) NOT NULL
);
GO
CREATE TABLE dbo.Product
(
    ProductId int           NOT NULL CONSTRAINT PK_Product PRIMARY KEY CLUSTERED,
    Category  smallint      NOT NULL,
    UnitCost  decimal(18,4) NOT NULL
);
GO
CREATE TABLE dbo.Txn
(
    TxnId      bigint        NOT NULL,
    CustomerId int           NOT NULL,
    ProductId  int           NOT NULL,
    TxnDate    date          NOT NULL,
    Qty        int           NOT NULL,
    Amount     decimal(18,4) NOT NULL,
    Discount   decimal(9,4)  NOT NULL,
    Memo       char(60)      NOT NULL,
    CONSTRAINT PK_Txn PRIMARY KEY CLUSTERED (TxnId)
);
GO
-- Result of one EPR execution. Compared between runs and between Test B / Test C (data consistency gate).
CREATE TABLE dbo.EprResult
(
    ResultKey  varchar(60)   NOT NULL CONSTRAINT PK_EprResult PRIMARY KEY CLUSTERED,
    Cnt        bigint        NOT NULL,
    Amt        decimal(38,4) NOT NULL,
    RankSum    bigint        NULL,
    MaxRunning decimal(38,4) NULL,
    GapSum     decimal(38,4) NULL
);
GO
