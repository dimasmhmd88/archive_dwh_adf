/* =====================================================================================
   DWH Data Retention and Archiving - TEST DATA for multi-level parent / child chains (D-10, Model X)
   -------------------------------------------------------------------------------------
   Script   : SQL_Script/test/94_create_test_multilevel.sql   Version 0.2 (DRAFT, not executed)   2 December 2026
   0.2: fix Msg 8711 (two STRING_AGG with different orders in one SELECT) in section 4
   Use      : DEV / TEST database only. Requires SQL v0.7.2-opsiB (deploy/20) for the multi-level chain.
   Creates  : 6 test tables in schema bos (prefix RETTEST_), a chain of 3 levels below the root:

     Level 0 (root)  bos.RETTEST_L0_Header          date column dtmDelivery (datetime), key szDoId
     Level 1         bos.RETTEST_L1_Item            szDoId   -> L0   (own column dtmItem: NOT used, Model X)
     Level 1         bos.RETTEST_L1_Delivery        szDoId   -> L0
     Level 2         bos.RETTEST_L2_ItemDetail      szItemId -> L1_Item
     Level 2         bos.RETTEST_L2_DeliveryDetail  szDlvId  -> L1_Delivery
     Level 3         bos.RETTEST_L3_ItemSerial      szSubId  -> L2_ItemDetail

   Data     : 5 business dates relative to @RunDate (cut-off dates from ret.fn_GetCutoffDates, 3 + 5 years):
     D1 = ArchiveCutoff - 10 days      EXPIRED   (deleted, not archived)
     D2 = DwhCutoff - 400 days         ARCHIVE
     D3 = DwhCutoff - 30 days          ARCHIVE
     D4 = DwhCutoff - 1 day            ARCHIVE   (last day before the cut-off)
     D5 = DwhCutoff                    RETAINED  (first day kept)
   3 headers per date, 2 items per header, 1 delivery per header, 2 item details per item, 1 delivery detail per
   delivery, 1 serial per item detail - plus orphan rows on every level (DBR-21):
     L1_Item         1 row whose header does not exist
     L1_Delivery     1 row whose header does not exist
     L2_ItemDetail   2 rows below the orphan item (chain broken one level up) + 1 row whose item does not exist
     L2_DeliveryDet. 1 row below the orphan delivery
     L3_ItemSerial   1 row whose item detail does not exist (the details below orphans have no serial)

   SECTIONS (run the whole file; each section is its own batch)
     1  Create the tables (drops them first) - indexes as recommended by verify/21 result 6
     2  Insert the test data (@RunDate below = the RunDate you will give the pipeline; NULL = today UTC+7)
     3  Register the chain in ret.RetentionConfig / ret.RetentionParentKey (skipped for tables already registered)
     4  Expected results and the TableConfigIdList for PL_RETB_01

   RE-TEST after a run: reset every table with test/91_reset_table_for_retest.sql (status PENDING, archive inventory
   REMOVED; delete the Parquet files in the container), then run sections 1 and 2 again (section 3 skips them).
   ===================================================================================== */
SET NOCOUNT ON;
GO

/* =====================================================================================
   1. Tables
   ===================================================================================== */
IF EXISTS (SELECT 1 FROM ret.RetentionTableLock AS k JOIN ret.RetentionConfig AS c ON c.TableConfigId = k.TableConfigId
           WHERE c.SchemaName = N'bos' AND c.TableName LIKE N'RETTEST[_]%')
BEGIN
    ;THROW 50941, N'A RETTEST_ table is locked by a running retention run. Wait until it ends.', 1;
END;
GO

DROP TABLE IF EXISTS bos.RETTEST_L3_ItemSerial;
DROP TABLE IF EXISTS bos.RETTEST_L2_DeliveryDetail;
DROP TABLE IF EXISTS bos.RETTEST_L2_ItemDetail;
DROP TABLE IF EXISTS bos.RETTEST_L1_Delivery;
DROP TABLE IF EXISTS bos.RETTEST_L1_Item;
DROP TABLE IF EXISTS bos.RETTEST_L0_Header;
GO

CREATE TABLE bos.RETTEST_L0_Header
(
    szDoId          VARCHAR(30)     NOT NULL CONSTRAINT PK_RETTEST_L0_Header PRIMARY KEY,
    dtmDelivery     DATETIME        NOT NULL,
    szCustomer      NVARCHAR(50)    NOT NULL,
    decTotal        DECIMAL(18, 2)  NOT NULL
);
CREATE NONCLUSTERED INDEX IX_RETTEST_L0_Header_dtmDelivery ON bos.RETTEST_L0_Header (dtmDelivery) INCLUDE (szDoId);

CREATE TABLE bos.RETTEST_L1_Item
(
    szItemId        VARCHAR(40)     NOT NULL CONSTRAINT PK_RETTEST_L1_Item PRIMARY KEY,
    szDoId          VARCHAR(30)     NOT NULL,
    nLine           INT             NOT NULL,
    dtmItem         DATETIME        NULL,           -- own date column: NOT used (Model X, date from the root)
    szProduct       NVARCHAR(50)    NOT NULL,
    decQty          DECIMAL(18, 2)  NOT NULL
);
CREATE NONCLUSTERED INDEX IX_RETTEST_L1_Item_szDoId ON bos.RETTEST_L1_Item (szDoId);

CREATE TABLE bos.RETTEST_L1_Delivery
(
    szDlvId         VARCHAR(40)     NOT NULL CONSTRAINT PK_RETTEST_L1_Delivery PRIMARY KEY,
    szDoId          VARCHAR(30)     NOT NULL,
    szVehicle       NVARCHAR(20)    NOT NULL
);
CREATE NONCLUSTERED INDEX IX_RETTEST_L1_Delivery_szDoId ON bos.RETTEST_L1_Delivery (szDoId);

CREATE TABLE bos.RETTEST_L2_ItemDetail
(
    szSubId         VARCHAR(50)     NOT NULL CONSTRAINT PK_RETTEST_L2_ItemDetail PRIMARY KEY,
    szItemId        VARCHAR(40)     NOT NULL,
    szBatch         NVARCHAR(20)    NOT NULL,
    decQty          DECIMAL(18, 2)  NOT NULL
);
CREATE NONCLUSTERED INDEX IX_RETTEST_L2_ItemDetail_szItemId ON bos.RETTEST_L2_ItemDetail (szItemId);

CREATE TABLE bos.RETTEST_L2_DeliveryDetail
(
    szDlvDetId      VARCHAR(50)     NOT NULL CONSTRAINT PK_RETTEST_L2_DeliveryDetail PRIMARY KEY,
    szDlvId         VARCHAR(40)     NOT NULL,
    szStatus        NVARCHAR(20)    NOT NULL
);
CREATE NONCLUSTERED INDEX IX_RETTEST_L2_DeliveryDetail_szDlvId ON bos.RETTEST_L2_DeliveryDetail (szDlvId);

CREATE TABLE bos.RETTEST_L3_ItemSerial
(
    szSerialId      VARCHAR(60)     NOT NULL CONSTRAINT PK_RETTEST_L3_ItemSerial PRIMARY KEY,
    szSubId         VARCHAR(50)     NOT NULL,
    szSerialNo      NVARCHAR(30)    NOT NULL
);
CREATE NONCLUSTERED INDEX IX_RETTEST_L3_ItemSerial_szSubId ON bos.RETTEST_L3_ItemSerial (szSubId);
GO

/* =====================================================================================
   2. Test data
   ===================================================================================== */
DECLARE @RunDate DATE = NULL;              -- <== the RunDate of the pipeline run; NULL = today (UTC+7)
SET @RunDate = ISNULL(@RunDate, CAST(DATEADD(HOUR, 7, SYSUTCDATETIME()) AS DATE));

DECLARE @Dwh DATE, @Arc DATE;
SELECT @Dwh = DwhCutoffDate, @Arc = ArchiveCutoffDate FROM ret.fn_GetCutoffDates(@RunDate, 3, 5);

DECLARE @D TABLE (DNo INT PRIMARY KEY, BizDate DATE, Bucket VARCHAR(10));
INSERT INTO @D VALUES
    (1, DATEADD(DAY, -10, @Arc),  'EXPIRED'),
    (2, DATEADD(DAY, -400, @Dwh), 'ARCHIVE'),
    (3, DATEADD(DAY, -30, @Dwh),  'ARCHIVE'),
    (4, DATEADD(DAY, -1, @Dwh),   'ARCHIVE'),
    (5, @Dwh,                     'RETAINED');

DECLARE @N3 TABLE (n INT PRIMARY KEY);  INSERT INTO @N3 VALUES (1), (2), (3);
DECLARE @N2 TABLE (n INT PRIMARY KEY);  INSERT INTO @N2 VALUES (1), (2);

-- Level 0: 3 headers per date (time 10:00 to test datetime against the DATE cut-off)
INSERT INTO bos.RETTEST_L0_Header (szDoId, dtmDelivery, szCustomer, decTotal)
SELECT CONCAT('DO-', d.DNo, '-', h.n), DATEADD(HOUR, 10, CAST(d.BizDate AS DATETIME)), CONCAT(N'Customer ', h.n), 100 * h.n
FROM @D AS d CROSS JOIN @N3 AS h;

-- Level 1: 2 items per header (dtmItem deliberately different: 40 days later - must be ignored)
INSERT INTO bos.RETTEST_L1_Item (szItemId, szDoId, nLine, dtmItem, szProduct, decQty)
SELECT CONCAT(h.szDoId, '-I', i.n), h.szDoId, i.n, DATEADD(DAY, 40, h.dtmDelivery), CONCAT(N'Product ', i.n), 10 * i.n
FROM bos.RETTEST_L0_Header AS h CROSS JOIN @N2 AS i;
INSERT INTO bos.RETTEST_L1_Item (szItemId, szDoId, nLine, dtmItem, szProduct, decQty)
VALUES ('ORPHAN-DO-I1', 'ORPHAN-DO', 1, NULL, N'Orphan item', 1);              -- header missing

-- Level 1: 1 delivery per header
INSERT INTO bos.RETTEST_L1_Delivery (szDlvId, szDoId, szVehicle)
SELECT CONCAT(h.szDoId, '-D1'), h.szDoId, N'TRK-01' FROM bos.RETTEST_L0_Header AS h;
INSERT INTO bos.RETTEST_L1_Delivery (szDlvId, szDoId, szVehicle)
VALUES ('ORPHAN-DO-D1', 'ORPHAN-DO', N'TRK-99');                                -- header missing

-- Level 2: 2 details per item (also below the orphan item: chain broken one level up)
INSERT INTO bos.RETTEST_L2_ItemDetail (szSubId, szItemId, szBatch, decQty)
SELECT CONCAT(i.szItemId, '-S', s.n), i.szItemId, CONCAT(N'B', s.n), 5 * s.n
FROM bos.RETTEST_L1_Item AS i CROSS JOIN @N2 AS s;
INSERT INTO bos.RETTEST_L2_ItemDetail (szSubId, szItemId, szBatch, decQty)
VALUES ('ORPHAN-ITEM-S1', 'ORPHAN-ITEM', N'B9', 1);                              -- item missing

-- Level 2: 1 detail per delivery (also below the orphan delivery)
INSERT INTO bos.RETTEST_L2_DeliveryDetail (szDlvDetId, szDlvId, szStatus)
SELECT CONCAT(d.szDlvId, '-X1'), d.szDlvId, N'DELIVERED' FROM bos.RETTEST_L1_Delivery AS d;

-- Level 3: 1 serial per item detail with a complete chain
INSERT INTO bos.RETTEST_L3_ItemSerial (szSerialId, szSubId, szSerialNo)
SELECT CONCAT(s.szSubId, '-N1'), s.szSubId, CONCAT(N'SN', ROW_NUMBER() OVER (ORDER BY s.szSubId))
FROM bos.RETTEST_L2_ItemDetail AS s
WHERE s.szItemId NOT LIKE 'ORPHAN%';
INSERT INTO bos.RETTEST_L3_ItemSerial (szSerialId, szSubId, szSerialNo)
VALUES ('ORPHAN-SUB-N1', 'ORPHAN-SUB', N'SN-ORPHAN');                           -- item detail missing

SELECT CONVERT(CHAR(10), @RunDate, 23) AS RunDate, CONVERT(CHAR(10), @Arc, 23) AS ArchiveCutoff, CONVERT(CHAR(10), @Dwh, 23) AS DwhCutoff;
SELECT d.DNo, CONVERT(CHAR(10), d.BizDate, 23) AS BusinessDate, d.Bucket FROM @D AS d ORDER BY d.DNo;
GO

/* =====================================================================================
   3. Register the chain (tables already registered are not changed)
   ===================================================================================== */
DECLARE @IsActive BIT = 1;                 -- <== 0 = registered but not processed

IF COL_LENGTH(N'ret.RetentionParameter', N'MaxHierarchyDepth') IS NULL
BEGIN
    ;THROW 50942, N'SQL v0.7.2-opsiB not deployed (MaxHierarchyDepth missing): deploy SQL_Script/deploy/20_OpsiB_DB_Objects.sql first.', 1;
END;

DECLARE @Chain TABLE (Ord INT PRIMARY KEY, TableName SYSNAME, ParentTable SYSNAME NULL, DateColumn SYSNAME NULL, ChildKey SYSNAME NULL, ParentKey SYSNAME NULL);
INSERT INTO @Chain VALUES
    (1, N'RETTEST_L0_Header',         NULL,                     N'dtmDelivery', NULL,        NULL),
    (2, N'RETTEST_L1_Item',           N'RETTEST_L0_Header',     NULL,           N'szDoId',   N'szDoId'),
    (3, N'RETTEST_L1_Delivery',       N'RETTEST_L0_Header',     NULL,           N'szDoId',   N'szDoId'),
    (4, N'RETTEST_L2_ItemDetail',     N'RETTEST_L1_Item',       NULL,           N'szItemId', N'szItemId'),
    (5, N'RETTEST_L2_DeliveryDetail', N'RETTEST_L1_Delivery',   NULL,           N'szDlvId',  N'szDlvId'),
    (6, N'RETTEST_L3_ItemSerial',     N'RETTEST_L2_ItemDetail', NULL,           N'szSubId',  N'szSubId');

BEGIN TRANSACTION;

DECLARE @Ord INT = 1, @Tb SYSNAME, @Pt SYSNAME, @Col SYSNAME, @Ck SYSNAME, @Pk SYSNAME, @ParentId INT, @NewId INT;
WHILE @Ord <= 6
BEGIN
    SELECT @Tb = TableName, @Pt = ParentTable, @Col = DateColumn, @Ck = ChildKey, @Pk = ParentKey FROM @Chain WHERE Ord = @Ord;
    SET @ParentId = (SELECT TableConfigId FROM ret.RetentionConfig WHERE SchemaName = N'bos' AND TableName = @Pt);

    IF NOT EXISTS (SELECT 1 FROM ret.RetentionConfig WHERE SchemaName = N'bos' AND TableName = @Tb)
    BEGIN
        INSERT INTO ret.RetentionConfig
            (SchemaName, TableName, RetentionColumn, ParentTableConfigId, DwhRetentionYears, BlobRetentionYears, LogRetentionYears,
             BlobPath, InitialCutoffMethod, IsActive, SizeCategory)
        VALUES (N'bos', @Tb, @Col, @ParentId, 3, 5, 3, LOWER(N'bos.' + @Tb), 'BATCH_DELETE', @IsActive, 'SMALL');
        SET @NewId = (SELECT TableConfigId FROM ret.RetentionConfig WHERE SchemaName = N'bos' AND TableName = @Tb);

        IF @Ck IS NOT NULL
            INSERT INTO ret.RetentionParentKey (TableConfigId, KeyOrdinal, ChildColumn, ParentColumn) VALUES (@NewId, 1, @Ck, @Pk);
    END;
    SET @Ord += 1;
END;

COMMIT TRANSACTION;
GO

/* =====================================================================================
   4. Registered chain, expected results and TableConfigIdList
   ===================================================================================== */
WITH f AS
(
    SELECT c.TableConfigId, c.ParentTableConfigId, 0 AS Lvl, CAST(c.TableName AS NVARCHAR(4000)) AS Path
    FROM ret.RetentionConfig AS c WHERE c.SchemaName = N'bos' AND c.TableName = N'RETTEST_L0_Header'
    UNION ALL
    SELECT c.TableConfigId, c.ParentTableConfigId, f.Lvl + 1, CAST(f.Path + N' > ' + c.TableName AS NVARCHAR(4000))
    FROM ret.RetentionConfig AS c JOIN f ON c.ParentTableConfigId = f.TableConfigId
)
SELECT f.Lvl AS LevelBelowRoot, f.TableConfigId, f.ParentTableConfigId, f.Path, c.IsActive, s.InitialCutoffStatus,
       k.ChildColumn, k.ParentColumn
FROM f
JOIN ret.RetentionConfig AS c ON c.TableConfigId = f.TableConfigId
JOIN ret.RetentionTableStatus AS s ON s.TableConfigId = f.TableConfigId
LEFT JOIN ret.RetentionParentKey AS k ON k.TableConfigId = f.TableConfigId
ORDER BY f.Path;

-- Expected row counts (Initial Cut-off with the same RunDate as section 2)
SELECT v.TableName, v.Lvl AS LevelBelowRoot, v.TotalRows, v.ExpiredRows, v.ArchiveRows, v.RetainedRows, v.OrphanRows,
       v.ExpiredRows + v.ArchiveRows AS RowsDeleted, 3 AS ParquetFiles, v.RetainedRows + v.OrphanRows AS RowsLeftAfterRun
FROM (VALUES (N'RETTEST_L0_Header',         0, 15,  3,  9,  3, 0),
             (N'RETTEST_L1_Item',           1, 31,  6, 18,  6, 1),
             (N'RETTEST_L1_Delivery',       1, 16,  3,  9,  3, 1),
             (N'RETTEST_L2_ItemDetail',     2, 63, 12, 36, 12, 3),
             (N'RETTEST_L2_DeliveryDetail', 2, 16,  3,  9,  3, 1),
             (N'RETTEST_L3_ItemSerial',     3, 61, 12, 36, 12, 1))
     AS v (TableName, Lvl, TotalRows, ExpiredRows, ArchiveRows, RetainedRows, OrphanRows)
ORDER BY v.Lvl DESC, v.TableName;

-- TableConfigIdList for PL_RETB_01 (any order works: the run orders it deepest level first, D-10)
IF OBJECT_ID(N'tempdb..#F') IS NOT NULL DROP TABLE #F;
WITH f AS
(
    SELECT c.TableConfigId, 0 AS Lvl FROM ret.RetentionConfig AS c WHERE c.SchemaName = N'bos' AND c.TableName = N'RETTEST_L0_Header'
    UNION ALL
    SELECT c.TableConfigId, f.Lvl + 1 FROM ret.RetentionConfig AS c JOIN f ON c.ParentTableConfigId = f.TableConfigId
)
SELECT TableConfigId, Lvl INTO #F FROM f;   -- two different orderings below: one STRING_AGG per query (Msg 8711)
SELECT (SELECT STRING_AGG(CONVERT(NVARCHAR(MAX), TableConfigId), N',') WITHIN GROUP (ORDER BY Lvl, TableConfigId) FROM #F)
           AS TableConfigIdList_RootFirst,
       (SELECT STRING_AGG(CONVERT(NVARCHAR(MAX), TableConfigId), N',') WITHIN GROUP (ORDER BY Lvl DESC, TableConfigId) FROM #F)
           AS ExpectedProcessingOrder;
DROP TABLE #F;
GO
