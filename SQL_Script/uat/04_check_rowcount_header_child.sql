/* =====================================================================================
   DWH Data Retention and Archiving - UAT / implementation
   04  Row counts per retention bucket - HEADER / CHILD chain (one or more levels, D-10)
   -------------------------------------------------------------------------------------
   Script  : SQL_Script/uat/04_check_rowcount_header_child.sql   Version 0.2 (DRAFT, not executed)   2 December 2026
   History : 0.1  one header + one child, manual parameters (now monitoring/33_check_header_child_counts.sql)
             0.2  whole registered chain (root + every level below it), same SQL as the pipeline
   Read-only (SELECT only). Run connected to the DWH database. Requires SQL v0.7.2-opsiB (deploy/20).
   Use     : before the pipeline (expected numbers) and after it (EXPIRED + ARCHIVE of every table of the chain
             must be 0 after a successful run of the same run date; ORPHAN rows stay).
             Tables not registered yet (one level only): monitoring/33_check_header_child_counts.sql.

   Every table of the chain takes the business date of the ROOT table through the join keys of every level
   (Model X, D-10). SQL fragments from ret.usp_GetTableSqlParts, cut-off dates from ret.fn_GetCutoffDates (UTC+7):
     EXPIRED   date <  ArchiveCutoff  -> deleted, NOT archived
     ARCHIVE   ArchiveCutoff <= date < DwhCutoff -> Parquet, then deleted
     RETAINED  date >= DwhCutoff -> stays in the DWH
     ORPHAN    a link of the chain is missing (no parent row) -> never archived or deleted (DBR-21)
   ===================================================================================== */
SET NOCOUNT ON;

/* ---- Parameters ---- */
DECLARE @TableConfigId INT  = NULL;   -- any table of the chain (root, parent or child); NULL = list of chains
DECLARE @RunDate       DATE = NULL;   -- NULL = today (UTC+7), as the pipeline
DECLARE @CheckKeys     BIT  = 1;      -- 1 = duplicate join keys in every parent (V-11, full scans)

SET @RunDate = ISNULL(@RunDate, CAST(DATEADD(HOUR, 7, SYSUTCDATETIME()) AS DATE));

IF OBJECT_ID(N'tempdb..#F') IS NOT NULL DROP TABLE #F;
CREATE TABLE #F (TableConfigId INT PRIMARY KEY, ParentTableConfigId INT NULL, Lvl INT, Path NVARCHAR(4000), TableName NVARCHAR(300),
                 TotalRows BIGINT NULL, ExpiredRows BIGINT NULL, ArchiveRows BIGINT NULL, RetainedRows BIGINT NULL,
                 NullDateRows BIGINT NULL, OrphanRows BIGINT NULL, ArchiveFiles INT NULL, MinDate DATE NULL, MaxDate DATE NULL,
                 Problem NVARCHAR(4000) NULL);

/* ---- Root of the chain ---- */
DECLARE @Root INT = @TableConfigId, @Guard INT = 0;
WHILE @Root IS NOT NULL AND @Guard < 20 AND (SELECT ParentTableConfigId FROM ret.RetentionConfig WHERE TableConfigId = @Root) IS NOT NULL
    SELECT @Root = (SELECT ParentTableConfigId FROM ret.RetentionConfig WHERE TableConfigId = @Root), @Guard += 1;

IF @TableConfigId IS NULL OR NOT EXISTS (SELECT 1 FROM ret.RetentionConfig WHERE TableConfigId = @TableConfigId)
BEGIN
    -- every chain: root, levels, tables
    WITH f AS
    (
        SELECT c.TableConfigId AS RootId, c.TableConfigId, 0 AS Lvl FROM ret.RetentionConfig AS c
        WHERE c.ParentTableConfigId IS NULL
          AND EXISTS (SELECT 1 FROM ret.RetentionConfig AS x WHERE x.ParentTableConfigId = c.TableConfigId)
        UNION ALL
        SELECT f.RootId, c.TableConfigId, f.Lvl + 1 FROM ret.RetentionConfig AS c JOIN f ON c.ParentTableConfigId = f.TableConfigId WHERE f.Lvl < 10
    )
    SELECT f.RootId, r.SchemaName + N'.' + r.TableName AS RootTable, COUNT(*) AS Tables, MAX(f.Lvl) AS Levels,
           STRING_AGG(CONVERT(NVARCHAR(MAX), f.TableConfigId), N',') WITHIN GROUP (ORDER BY f.Lvl DESC, f.TableConfigId) AS TableConfigIdList_DeepestFirst
    FROM f JOIN ret.RetentionConfig AS r ON r.TableConfigId = f.RootId
    GROUP BY f.RootId, r.SchemaName, r.TableName
    ORDER BY f.RootId;
    RAISERROR (N'Set @TableConfigId to a table of one of the chains above.', 0, 1) WITH NOWAIT;
    RETURN;
END;

WITH f AS
(
    SELECT c.TableConfigId, c.ParentTableConfigId, 0 AS Lvl, CAST(c.SchemaName + N'.' + c.TableName AS NVARCHAR(4000)) AS Path
    FROM ret.RetentionConfig AS c WHERE c.TableConfigId = @Root
    UNION ALL
    SELECT c.TableConfigId, c.ParentTableConfigId, f.Lvl + 1, CAST(f.Path + N' > ' + c.SchemaName + N'.' + c.TableName AS NVARCHAR(4000))
    FROM ret.RetentionConfig AS c JOIN f ON c.ParentTableConfigId = f.TableConfigId WHERE f.Lvl < 10
)
INSERT INTO #F (TableConfigId, ParentTableConfigId, Lvl, Path, TableName)
SELECT f.TableConfigId, f.ParentTableConfigId, f.Lvl, f.Path, c.SchemaName + N'.' + c.TableName
FROM f JOIN ret.RetentionConfig AS c ON c.TableConfigId = f.TableConfigId;

/* ---- 1. Configuration and cut-off dates ---- */
SELECT r.TableConfigId AS RootConfigId, r.SchemaName + N'.' + r.TableName AS RootTable, r.RetentionColumn AS RootDateColumn,
       r.DwhRetentionYears, r.BlobRetentionYears, CONVERT(CHAR(10), @RunDate, 23) AS RunDate,
       CONVERT(CHAR(10), cd.ArchiveCutoffDate, 23) AS ArchiveCutoff_ExpiredBefore, CONVERT(CHAR(10), cd.DwhCutoffDate, 23) AS DwhCutoff_RetainedFrom,
       (SELECT COUNT(*) FROM #F) AS TablesInChain, (SELECT MAX(Lvl) FROM #F) AS LevelsBelowRoot,
       (SELECT STRING_AGG(CONVERT(NVARCHAR(MAX), TableConfigId), N',') WITHIN GROUP (ORDER BY Lvl DESC, TableConfigId) FROM #F) AS TableConfigIdList_DeepestFirst
FROM ret.RetentionConfig AS r
CROSS APPLY ret.fn_GetCutoffDates(@RunDate, r.DwhRetentionYears, r.BlobRetentionYears) AS cd
WHERE r.TableConfigId = @Root;

/* ---- 2. Rows per bucket, every table of the chain ---- */
DECLARE @Id INT, @IsChild BIT, @DateExpr NVARCHAR(400), @From NVARCHAR(MAX), @Orphan NVARCHAR(400), @Err VARCHAR(12), @Chk VARCHAR(4),
        @Msg NVARCHAR(4000), @Dwh DATE, @Arc DATE, @sql NVARCHAR(MAX), @Uniq TINYINT = CASE WHEN @CheckKeys = 1 THEN 2 ELSE 0 END,
        @tot BIGINT, @exp BIGINT, @arch BIGINT, @ret BIGINT, @nul BIGINT, @orp BIGINT, @files INT, @mn DATE, @mx DATE;
DECLARE cur CURSOR LOCAL FAST_FORWARD FOR SELECT TableConfigId FROM #F ORDER BY Lvl DESC, TableConfigId;
OPEN cur;
FETCH NEXT FROM cur INTO @Id;
WHILE @@FETCH_STATUS = 0
BEGIN
    SELECT @Err = NULL, @Chk = NULL, @Msg = NULL, @Orphan = N'1 = 0';
    EXEC ret.usp_GetTableSqlParts @TableConfigId = @Id, @CheckUniqueness = @Uniq, @IsChild = @IsChild OUTPUT,
         @DateExpr = @DateExpr OUTPUT, @FromSql = @From OUTPUT, @OrphanExpr = @Orphan OUTPUT,
         @ErrorCode = @Err OUTPUT, @CheckCode = @Chk OUTPUT, @ErrorMessage = @Msg OUTPUT;
    SELECT @Dwh = cd.DwhCutoffDate, @Arc = cd.ArchiveCutoffDate
    FROM ret.RetentionConfig AS c CROSS APPLY ret.fn_GetCutoffDates(@RunDate, c.DwhRetentionYears, c.BlobRetentionYears) AS cd
    WHERE c.TableConfigId = @Id;

    IF @Err IS NOT NULL AND @DateExpr IS NULL
        UPDATE #F SET Problem = CONCAT(@Err, N' ', @Chk, N' ', @Msg) WHERE TableConfigId = @Id;
    ELSE
    BEGIN
        SET @sql = N'SELECT @tot = COUNT_BIG(*),
       @exp  = COUNT_BIG(CASE WHEN ' + @DateExpr + N' <  @Arc THEN 1 END),
       @arch = COUNT_BIG(CASE WHEN ' + @DateExpr + N' >= @Arc AND ' + @DateExpr + N' < @Dwh THEN 1 END),
       @ret  = COUNT_BIG(CASE WHEN ' + @DateExpr + N' >= @Dwh THEN 1 END),
       @nul  = COUNT_BIG(CASE WHEN ' + @DateExpr + N' IS NULL AND NOT (' + @Orphan + N') THEN 1 END),
       @orp  = COUNT_BIG(CASE WHEN ' + @Orphan + N' THEN 1 END),
       @files = COUNT(DISTINCT CASE WHEN ' + @DateExpr + N' >= @Arc AND ' + @DateExpr + N' < @Dwh THEN CAST(' + @DateExpr + N' AS DATE) END),
       @mn = MIN(CAST(' + @DateExpr + N' AS DATE)), @mx = MAX(CAST(' + @DateExpr + N' AS DATE))' + @From + N';';
        EXEC sp_executesql @sql,
             N'@Arc DATE, @Dwh DATE, @tot BIGINT OUTPUT, @exp BIGINT OUTPUT, @arch BIGINT OUTPUT, @ret BIGINT OUTPUT, @nul BIGINT OUTPUT,
               @orp BIGINT OUTPUT, @files INT OUTPUT, @mn DATE OUTPUT, @mx DATE OUTPUT',
             @Arc = @Arc, @Dwh = @Dwh, @tot = @tot OUTPUT, @exp = @exp OUTPUT, @arch = @arch OUTPUT, @ret = @ret OUTPUT,
             @nul = @nul OUTPUT, @orp = @orp OUTPUT, @files = @files OUTPUT, @mn = @mn OUTPUT, @mx = @mx OUTPUT;
        UPDATE #F SET TotalRows = @tot, ExpiredRows = @exp, ArchiveRows = @arch, RetainedRows = @ret, NullDateRows = @nul,
                      OrphanRows = CASE WHEN @IsChild = 1 THEN @orp END, ArchiveFiles = @files, MinDate = @mn, MaxDate = @mx,
                      Problem = CASE WHEN @Err IS NOT NULL THEN CONCAT(@Err, N' ', @Chk, N' ', @Msg) END
         WHERE TableConfigId = @Id;
    END;
    FETCH NEXT FROM cur INTO @Id;
END;
CLOSE cur; DEALLOCATE cur;

SELECT f.Lvl AS LevelBelowRoot, f.TableConfigId, f.ParentTableConfigId, f.TableName,
       f.TotalRows, f.ExpiredRows, f.ArchiveRows, f.RetainedRows, f.NullDateRows, f.OrphanRows,
       f.ExpiredRows + f.ArchiveRows AS RowsToDelete, f.ArchiveFiles AS ParquetFilesToCreate, f.MinDate, f.MaxDate,
       CASE WHEN f.Problem IS NOT NULL THEN f.Problem
            WHEN f.TotalRows <> f.ExpiredRows + f.ArchiveRows + f.RetainedRows + f.NullDateRows + ISNULL(f.OrphanRows, 0) THEN N'CHECK: buckets do not add up'
            WHEN f.Lvl = 0 AND f.NullDateRows > 0 THEN N'V-04: NULL dates in the root - Initial Cut-off will fail'
            ELSE N'OK' END AS Result
FROM #F AS f
ORDER BY f.Lvl DESC, f.TableConfigId;
-- Check: Expired + Archive + Retained + NullDate (+ Orphan) = TotalRows. ArchiveFiles = Parquet files (one per business date).
-- Processing order of the pipeline: deepest level first (this order).

/* ---- 3. Chain structure (join keys per level) ---- */
SELECT f.Lvl AS LevelBelowRoot, f.Path, k.KeyOrdinal, k.ChildColumn, k.ParentColumn
FROM #F AS f
LEFT JOIN ret.RetentionParentKey AS k ON k.TableConfigId = f.TableConfigId
ORDER BY f.Path, k.KeyOrdinal;

DROP TABLE #F;
GO
