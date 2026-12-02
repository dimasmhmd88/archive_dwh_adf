/* =====================================================================================
   DWH Data Retention and Archiving - UAT / implementation
   02  Row counts per retention bucket - tables WITHOUT header / child (own date column)
   -------------------------------------------------------------------------------------
   Script  : SQL_Script/uat/02_check_rowcount_own_dated.sql   Version 0.1 (DRAFT, not executed)   2 December 2026
   Read-only (SELECT only). Run connected to the DWH database. Several tables per execution.
   Use     : before the pipeline (expected numbers) and after it (EXPIRED + ARCHIVE must be 0 after a
             successful Initial Cut-off / Daily Routine of the same run date).

   Buckets - same rule and same SQL fragments as the pipeline (ret.usp_GetTableSqlParts, ret.fn_GetCutoffDates),
   dates in UTC+7:
     EXPIRED   date <  ArchiveCutoff (RunDate - DWH years - archive years)  -> deleted, NOT archived
     ARCHIVE   ArchiveCutoff <= date < DwhCutoff (RunDate - DWH years)     -> Parquet, then deleted
     RETAINED  date >= DwhCutoff                                          -> stays in the DWH
     NULL date -> the run fails with V-04 (Initial Cut-off) until the NULL values are fixed

   Tables : registered tables through @TableConfigIdList; tables NOT registered yet through @Manual.
   ===================================================================================== */
SET NOCOUNT ON;

/* ---- Parameters ---- */
DECLARE @TableConfigIdList NVARCHAR(MAX) = N'';        -- registered tables, e.g. N'36,41'
DECLARE @RunDate           DATE          = NULL;       -- NULL = today (UTC+7), as the pipeline
DECLARE @ShowPerYear       BIT           = 1;          -- 1 = also rows per year of the business date

-- tables not registered yet (optional): schema, table, date column, DWH years, archive years
DECLARE @Manual TABLE (SchemaName SYSNAME, TableName SYSNAME, DateColumn SYSNAME, DwhYears SMALLINT DEFAULT (3), BlobYears SMALLINT DEFAULT (5));
-- INSERT INTO @Manual (SchemaName, TableName, DateColumn) VALUES (N'bos', N'NamaTabel', N'dtmDate');

/* ---- Work tables ---- */
SET @RunDate = ISNULL(@RunDate, CAST(DATEADD(HOUR, 7, SYSUTCDATETIME()) AS DATE));

IF OBJECT_ID(N'tempdb..#T') IS NOT NULL DROP TABLE #T;
IF OBJECT_ID(N'tempdb..#R') IS NOT NULL DROP TABLE #R;
IF OBJECT_ID(N'tempdb..#Y') IS NOT NULL DROP TABLE #Y;

CREATE TABLE #T (Seq INT IDENTITY(1, 1) PRIMARY KEY, TableConfigId INT NULL, SchemaName SYSNAME NULL, TableName SYSNAME NULL,
                 DateColumn SYSNAME NULL, DwhYears SMALLINT NULL, BlobYears SMALLINT NULL, Source VARCHAR(10));
CREATE TABLE #R (Seq INT PRIMARY KEY, TableConfigId INT NULL, TableName NVARCHAR(300), DateColumn SYSNAME NULL, IsChild BIT NULL,
                 ArchiveCutoff DATE NULL, DwhCutoff DATE NULL, TotalRows BIGINT NULL, ExpiredRows BIGINT NULL, ArchiveRows BIGINT NULL,
                 RetainedRows BIGINT NULL, NullDateRows BIGINT NULL, OrphanRows BIGINT NULL, ArchiveDates INT NULL, ExpiredDates INT NULL,
                 MinDate DATE NULL, MaxDate DATE NULL, ArchivedFilesInLog INT NULL, Problem NVARCHAR(1000) NULL);
CREATE TABLE #Y (Seq INT, BusinessYear INT NULL, Rows BIGINT);

INSERT INTO #T (TableConfigId, Source)
SELECT TRY_CONVERT(INT, LTRIM(RTRIM(x.value))), 'CONFIG'
FROM STRING_SPLIT(ISNULL(@TableConfigIdList, N''), N',', 1) AS x
WHERE LTRIM(RTRIM(x.value)) <> N''
ORDER BY x.ordinal;

INSERT INTO #T (SchemaName, TableName, DateColumn, DwhYears, BlobYears, Source)
SELECT SchemaName, TableName, DateColumn, DwhYears, BlobYears, 'MANUAL' FROM @Manual;

IF NOT EXISTS (SELECT 1 FROM #T)
BEGIN
    SELECT TableConfigId, SchemaName, TableName, RetentionColumn, SizeCategory, IsActive
    FROM ret.RetentionConfig WHERE ParentTableConfigId IS NULL ORDER BY TableConfigId;
    RAISERROR (N'Fill @TableConfigIdList (see the list above) or @Manual.', 0, 1) WITH NOWAIT;
    RETURN;
END;

/* ---- Counting ---- */
DECLARE @Seq INT, @Id INT, @Src VARCHAR(10), @S SYSNAME, @Tb SYSNAME, @Col SYSNAME, @Dy SMALLINT, @By SMALLINT,
        @IsChild BIT, @Full NVARCHAR(300), @DateExpr NVARCHAR(400), @From NVARCHAR(MAX), @Orphan NVARCHAR(400),
        @Err VARCHAR(12), @Chk VARCHAR(4), @Msg NVARCHAR(4000), @Dwh DATE, @Arc DATE, @sql NVARCHAR(MAX),
        @tot BIGINT, @exp BIGINT, @arch BIGINT, @ret BIGINT, @nul BIGINT, @orp BIGINT, @ad INT, @ed INT, @mn DATE, @mx DATE;

DECLARE cur CURSOR LOCAL FAST_FORWARD FOR SELECT Seq, TableConfigId, Source, SchemaName, TableName, DateColumn, DwhYears, BlobYears FROM #T ORDER BY Seq;
OPEN cur;
FETCH NEXT FROM cur INTO @Seq, @Id, @Src, @S, @Tb, @Col, @Dy, @By;
WHILE @@FETCH_STATUS = 0
BEGIN
    SELECT @IsChild = 0, @Full = NULL, @DateExpr = NULL, @From = NULL, @Orphan = N'1 = 0', @Err = NULL, @Msg = NULL;

    IF @Src = 'CONFIG'
    BEGIN
        SELECT @Dy = DwhRetentionYears, @By = BlobRetentionYears, @Col = RetentionColumn
        FROM ret.RetentionConfig WHERE TableConfigId = @Id;
        IF @Dy IS NULL
            SELECT @Err = 'NOT FOUND', @Msg = N'TableConfigId not found in ret.RetentionConfig';
        ELSE
            EXEC ret.usp_GetTableSqlParts @TableConfigId = @Id, @CheckUniqueness = 0,
                 @IsChild = @IsChild OUTPUT, @FullName = @Full OUTPUT, @DateColumn = @Col OUTPUT,
                 @DateExpr = @DateExpr OUTPUT, @FromSql = @From OUTPUT, @OrphanExpr = @Orphan OUTPUT,
                 @ErrorCode = @Err OUTPUT, @CheckCode = @Chk OUTPUT, @ErrorMessage = @Msg OUTPUT;
    END
    ELSE
    BEGIN
        SET @Full = QUOTENAME(@S) + N'.' + QUOTENAME(@Tb);
        IF OBJECT_ID(@Full, N'U') IS NULL
            SELECT @Err = 'V-01', @Msg = N'Table not found';
        ELSE IF COL_LENGTH(@Full, @Col) IS NULL
            SELECT @Err = 'V-02', @Msg = N'Date column not found';
        ELSE
            SELECT @DateExpr = N't.' + QUOTENAME(@Col), @From = N' FROM ' + @Full + N' AS t';
    END;

    SELECT @Dwh = DwhCutoffDate, @Arc = ArchiveCutoffDate FROM ret.fn_GetCutoffDates(@RunDate, @Dy, @By);

    INSERT INTO #R (Seq, TableConfigId, TableName, DateColumn, IsChild, ArchiveCutoff, DwhCutoff, Problem)
    VALUES (@Seq, @Id, ISNULL(@Full, CONCAT(N'TableConfigId ', @Id)), @Col, @IsChild, @Arc, @Dwh,
            CASE WHEN @Err IS NOT NULL THEN CONCAT(@Err, N' ', ISNULL(@Chk + N' ', N''), @Msg) END);

    IF @Err IS NULL
    BEGIN
        SET @sql = N'SELECT @tot = COUNT_BIG(*),
       @exp = COUNT_BIG(CASE WHEN ' + @DateExpr + N' <  @Arc THEN 1 END),
       @arch = COUNT_BIG(CASE WHEN ' + @DateExpr + N' >= @Arc AND ' + @DateExpr + N' < @Dwh THEN 1 END),
       @ret = COUNT_BIG(CASE WHEN ' + @DateExpr + N' >= @Dwh THEN 1 END),
       @nul = COUNT_BIG(CASE WHEN ' + @DateExpr + N' IS NULL AND NOT (' + @Orphan + N') THEN 1 END),
       @orp = COUNT_BIG(CASE WHEN ' + @Orphan + N' THEN 1 END),
       @ad = COUNT(DISTINCT CASE WHEN ' + @DateExpr + N' >= @Arc AND ' + @DateExpr + N' < @Dwh THEN CAST(' + @DateExpr + N' AS DATE) END),
       @ed = COUNT(DISTINCT CASE WHEN ' + @DateExpr + N' < @Arc THEN CAST(' + @DateExpr + N' AS DATE) END),
       @mn = MIN(CAST(' + @DateExpr + N' AS DATE)), @mx = MAX(CAST(' + @DateExpr + N' AS DATE))' + @From + N';';
        EXEC sp_executesql @sql,
             N'@Arc DATE, @Dwh DATE, @tot BIGINT OUTPUT, @exp BIGINT OUTPUT, @arch BIGINT OUTPUT, @ret BIGINT OUTPUT, @nul BIGINT OUTPUT,
               @orp BIGINT OUTPUT, @ad INT OUTPUT, @ed INT OUTPUT, @mn DATE OUTPUT, @mx DATE OUTPUT',
             @Arc = @Arc, @Dwh = @Dwh, @tot = @tot OUTPUT, @exp = @exp OUTPUT, @arch = @arch OUTPUT, @ret = @ret OUTPUT,
             @nul = @nul OUTPUT, @orp = @orp OUTPUT, @ad = @ad OUTPUT, @ed = @ed OUTPUT, @mn = @mn OUTPUT, @mx = @mx OUTPUT;

        UPDATE #R SET TotalRows = @tot, ExpiredRows = @exp, ArchiveRows = @arch, RetainedRows = @ret, NullDateRows = @nul,
                      OrphanRows = CASE WHEN @IsChild = 1 THEN @orp END, ArchiveDates = @ad, ExpiredDates = @ed, MinDate = @mn, MaxDate = @mx,
                      ArchivedFilesInLog = CASE WHEN @Id IS NULL THEN NULL ELSE
                          (SELECT COUNT(*) FROM ret.RetentionArchiveDate AS a
                           WHERE a.TableConfigId = @Id AND a.ExportStatus = 'SUCCEEDED') END
         WHERE Seq = @Seq;

        IF @ShowPerYear = 1
        BEGIN
            SET @sql = N'SELECT @Seq, YEAR(' + @DateExpr + N'), COUNT_BIG(*)' + @From + N' GROUP BY YEAR(' + @DateExpr + N');';
            INSERT INTO #Y (Seq, BusinessYear, Rows) EXEC sp_executesql @sql, N'@Seq INT', @Seq = @Seq;
        END;
    END;

    FETCH NEXT FROM cur INTO @Seq, @Id, @Src, @S, @Tb, @Col, @Dy, @By;
END;
CLOSE cur; DEALLOCATE cur;

/* ---- 1. Rows per bucket ---- */
SELECT r.TableConfigId, r.TableName, r.DateColumn, CONVERT(CHAR(10), @RunDate, 23) AS RunDate,
       CONVERT(CHAR(10), r.ArchiveCutoff, 23) AS ArchiveCutoff, CONVERT(CHAR(10), r.DwhCutoff, 23) AS DwhCutoff,
       r.TotalRows, r.ExpiredRows, r.ArchiveRows, r.RetainedRows, r.NullDateRows,
       r.ExpiredRows + r.ArchiveRows AS RowsToDelete,
       r.ArchiveDates AS ParquetFilesToCreate, r.ExpiredDates, r.MinDate, r.MaxDate,
       r.ArchivedFilesInLog AS ParquetFilesAlreadyLogged,
       CASE WHEN r.Problem IS NOT NULL THEN r.Problem
            WHEN r.TotalRows <> r.ExpiredRows + r.ArchiveRows + r.RetainedRows + r.NullDateRows + ISNULL(r.OrphanRows, 0) THEN N'CHECK: buckets do not add up'
            WHEN r.NullDateRows > 0 THEN N'V-04: NULL dates - Initial Cut-off will fail for this table'
            WHEN r.IsChild = 1 THEN N'Child table: date from the header (use 04_check_rowcount_header_child.sql)'
            WHEN r.ExpiredRows + r.ArchiveRows = 0 THEN N'Nothing to archive or delete (NODATA)'
            ELSE N'OK' END AS Result
FROM #R AS r
ORDER BY r.Seq;

/* ---- 2. Rows per year ---- */
IF @ShowPerYear = 1
    SELECT r.TableName, y.BusinessYear,
           CASE WHEN y.BusinessYear IS NULL THEN 'NULL DATE'
                WHEN y.BusinessYear < YEAR(r.ArchiveCutoff) THEN 'EXPIRED'
                WHEN y.BusinessYear > YEAR(r.DwhCutoff) THEN 'RETAINED'
                WHEN y.BusinessYear IN (YEAR(r.ArchiveCutoff), YEAR(r.DwhCutoff)) THEN 'SPLIT AT CUT-OFF'
                ELSE 'ARCHIVE' END AS Bucket,
           y.Rows
    FROM #Y AS y JOIN #R AS r ON r.Seq = y.Seq
    ORDER BY r.Seq, y.BusinessYear;

DROP TABLE #T; DROP TABLE #R; DROP TABLE #Y;
GO
