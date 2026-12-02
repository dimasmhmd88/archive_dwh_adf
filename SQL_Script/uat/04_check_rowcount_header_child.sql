/* =====================================================================================
   DWH Data Retention and Archiving - UAT / implementation
   04  Row counts per retention bucket - HEADER + CHILD table
   -------------------------------------------------------------------------------------
   Script  : SQL_Script/uat/04_check_rowcount_header_child.sql   Version 0.1 (DRAFT, not executed)   2 December 2026
             (same as monitoring/33_check_header_child_counts.sql v0.1)
   Use     : before the pipeline (expected numbers) and after it (EXPIRED + ARCHIVE of header and child
             must be 0 after a successful run of the same run date; ORPHAN child rows stay).
   Read-only (SELECT only, no transaction needed). Run connected to the DWH database.

   Buckets (same rule as the pipeline; dates in UTC+7 like ret.fn_NowUtc7 / ret.fn_GetCutoffDates):
     EXPIRED   business date <  ArchiveCutoff (RunDate - DWH years - archive years): deleted, NOT archived
     ARCHIVE   ArchiveCutoff <= date < DwhCutoff (RunDate - DWH years): exported to Parquet, then deleted
     RETAINED  date >= DwhCutoff: stays in the DWH
   Header: its own date column. Child: the date of its header row through the join keys (FR-023);
   child rows without header row are ORPHANS (never archived or deleted, DBR-21).

   Configuration: header date column, join keys and retention years are read from ret.RetentionConfig /
   ret.RetentionParentKey. Tables not registered yet: fill the @Manual... values below.
   ===================================================================================== */
SET NOCOUNT ON;

/* ---- Parameters ---- */
DECLARE @HdrSchema  SYSNAME = N'bos';
DECLARE @HdrTable   SYSNAME = N'BOS_SD_FDo';
DECLARE @ChdSchema  SYSNAME = N'bos';
DECLARE @ChdTable   SYSNAME = N'BOS_SD_FDoItem';
DECLARE @RunDate    DATE    = NULL;                 -- NULL = today (UTC+7), as the pipeline

-- only used when the tables are NOT registered in ret.RetentionConfig / ret.RetentionParentKey
DECLARE @ManualHdrDateColumn    SYSNAME       = N'dtmDelivery';
DECLARE @ManualChildKeyColumns  NVARCHAR(MAX) = N'szDoId';     -- comma list, same order as the header list
DECLARE @ManualParentKeyColumns NVARCHAR(MAX) = N'szDoId';
DECLARE @ManualDwhYears         SMALLINT      = 3;
DECLARE @ManualBlobYears        SMALLINT      = 5;

/* ---- Configuration ---- */
DECLARE @HdrId INT, @ChdId INT, @ChdParentId INT, @DateCol SYSNAME, @DwhYears SMALLINT, @BlobYears SMALLINT,
        @Source NVARCHAR(40), @DwhCutoff DATE, @ArcCutoff DATE,
        @Hdr NVARCHAR(300), @Chd NVARCHAR(300), @On NVARCHAR(MAX), @FirstKey SYSNAME, @KeyList NVARCHAR(MAX),
        @sql NVARCHAR(MAX), @Dup BIGINT;

SET @RunDate = ISNULL(@RunDate, CAST(DATEADD(HOUR, 7, SYSUTCDATETIME()) AS DATE));
SET @Hdr = QUOTENAME(@HdrSchema) + N'.' + QUOTENAME(@HdrTable);
SET @Chd = QUOTENAME(@ChdSchema) + N'.' + QUOTENAME(@ChdTable);

IF OBJECT_ID(@Hdr, N'U') IS NULL BEGIN; THROW 50331, N'Header table not found (check schema / name).', 1; END;
IF OBJECT_ID(@Chd, N'U') IS NULL BEGIN; THROW 50332, N'Child table not found (check schema / name).', 1; END;

SELECT @HdrId = TableConfigId, @DateCol = RetentionColumn, @DwhYears = DwhRetentionYears, @BlobYears = BlobRetentionYears
FROM ret.RetentionConfig WHERE SchemaName = @HdrSchema AND TableName = @HdrTable;
SELECT @ChdId = TableConfigId, @ChdParentId = ParentTableConfigId
FROM ret.RetentionConfig WHERE SchemaName = @ChdSchema AND TableName = @ChdTable;

DECLARE @Keys TABLE (KeyOrdinal INT PRIMARY KEY, ChildColumn SYSNAME, ParentColumn SYSNAME);

IF @HdrId IS NOT NULL AND @ChdId IS NOT NULL AND @ChdParentId = @HdrId
   AND EXISTS (SELECT 1 FROM ret.RetentionParentKey WHERE TableConfigId = @ChdId)
BEGIN
    SET @Source = N'ret.RetentionConfig / RetentionParentKey';
    INSERT INTO @Keys SELECT KeyOrdinal, ChildColumn, ParentColumn FROM ret.RetentionParentKey WHERE TableConfigId = @ChdId;
END
ELSE
BEGIN
    SET @Source = N'manual parameters (not registered as header / child)';
    SELECT @DateCol = @ManualHdrDateColumn, @DwhYears = @ManualDwhYears, @BlobYears = @ManualBlobYears;
    INSERT INTO @Keys (KeyOrdinal, ChildColumn, ParentColumn)
    SELECT CONVERT(INT, c.[key]) + 1, LTRIM(RTRIM(c.[value])), LTRIM(RTRIM(p.[value]))
    FROM OPENJSON(N'["' + REPLACE(STRING_ESCAPE(@ManualChildKeyColumns, 'json'), N',', N'","') + N'"]') AS c
    JOIN OPENJSON(N'["' + REPLACE(STRING_ESCAPE(@ManualParentKeyColumns, 'json'), N',', N'","') + N'"]') AS p ON p.[key] = c.[key];
END;

IF COL_LENGTH(@Hdr, @DateCol) IS NULL BEGIN; THROW 50333, N'Header date column not found.', 1; END;
IF EXISTS (SELECT 1 FROM @Keys WHERE COL_LENGTH(@Chd, ChildColumn) IS NULL OR COL_LENGTH(@Hdr, ParentColumn) IS NULL)
   OR NOT EXISTS (SELECT 1 FROM @Keys)
BEGIN; THROW 50334, N'Join key column not found in the child or the header table.', 1; END;

SELECT @DwhCutoff = DwhCutoffDate, @ArcCutoff = ArchiveCutoffDate
FROM ret.fn_GetCutoffDates(@RunDate, @DwhYears, @BlobYears);

SELECT @On = STRING_AGG(CONVERT(NVARCHAR(MAX), N'p.' + QUOTENAME(ParentColumn) + N' = t.' + QUOTENAME(ChildColumn)), N' AND ')
             WITHIN GROUP (ORDER BY KeyOrdinal),
       @KeyList = STRING_AGG(CONVERT(NVARCHAR(MAX), QUOTENAME(ParentColumn)), N', ') WITHIN GROUP (ORDER BY KeyOrdinal)
FROM @Keys;
SELECT @FirstKey = ParentColumn FROM @Keys WHERE KeyOrdinal = 1;

/* ---- 1. Configuration and cut-off dates ---- */
SELECT @Source AS ConfigSource, @HdrId AS HeaderConfigId, @ChdId AS ChildConfigId,
       @HdrSchema + N'.' + @HdrTable AS HeaderTable, @ChdSchema + N'.' + @ChdTable AS ChildTable,
       @DateCol AS HeaderDateColumn, @KeyList AS JoinKey, @DwhYears AS DwhYears, @BlobYears AS BlobYears,
       CONVERT(CHAR(10), @RunDate, 23) AS RunDate,
       CONVERT(CHAR(10), @ArcCutoff, 23) AS ArchiveCutoff_ExpiredBefore,
       CONVERT(CHAR(10), @DwhCutoff, 23) AS DwhCutoff_RetainedFrom;

/* ---- 2. Duplicate join keys in the header (V-11): child rows would be counted twice ---- */
SET @sql = N'SELECT @d = COUNT_BIG(*) FROM (SELECT ' + @KeyList + N' FROM ' + @Hdr + N' GROUP BY ' + @KeyList
         + N' HAVING COUNT_BIG(*) > 1) AS q;';
EXEC sp_executesql @sql, N'@d BIGINT OUTPUT', @d = @Dup OUTPUT;
SELECT N'Duplicate header keys (V-11)' AS CheckName, @Dup AS DuplicateKeys,
       CASE WHEN @Dup = 0 THEN 'OK' ELSE 'ERROR - fix before archiving; child counts below are not reliable' END AS Result;

/* ---- 3. Rows per bucket: header and child ---- */
DECLARE @d NVARCHAR(400) = N'p.' + QUOTENAME(@DateCol);
SET @sql = N'
SELECT ''HEADER'' AS Role, @HdrName AS TableName,
       COUNT_BIG(*)                                                                     AS TotalRows,
       COUNT_BIG(CASE WHEN ' + @d + N' <  @Arc THEN 1 END)                              AS ExpiredRows,
       COUNT_BIG(CASE WHEN ' + @d + N' >= @Arc AND ' + @d + N' < @Dwh THEN 1 END)       AS ArchiveRows,
       COUNT_BIG(CASE WHEN ' + @d + N' >= @Dwh THEN 1 END)                              AS RetainedRows,
       COUNT_BIG(CASE WHEN ' + @d + N' IS NULL THEN 1 END)                              AS NullDateRows,
       CAST(NULL AS BIGINT)                                                             AS OrphanRows,
       COUNT(DISTINCT CASE WHEN ' + @d + N' >= @Arc AND ' + @d + N' < @Dwh THEN CAST(' + @d + N' AS DATE) END) AS ArchiveFiles,
       MIN(CAST(' + @d + N' AS DATE)) AS MinDate, MAX(CAST(' + @d + N' AS DATE)) AS MaxDate
FROM ' + @Hdr + N' AS p
UNION ALL
SELECT ''CHILD'', @ChdName,
       COUNT_BIG(*),
       COUNT_BIG(CASE WHEN ' + @d + N' <  @Arc THEN 1 END),
       COUNT_BIG(CASE WHEN ' + @d + N' >= @Arc AND ' + @d + N' < @Dwh THEN 1 END),
       COUNT_BIG(CASE WHEN ' + @d + N' >= @Dwh THEN 1 END),
       COUNT_BIG(CASE WHEN p.' + QUOTENAME(@FirstKey) + N' IS NOT NULL AND ' + @d + N' IS NULL THEN 1 END),
       COUNT_BIG(CASE WHEN p.' + QUOTENAME(@FirstKey) + N' IS NULL THEN 1 END),
       COUNT(DISTINCT CASE WHEN ' + @d + N' >= @Arc AND ' + @d + N' < @Dwh THEN CAST(' + @d + N' AS DATE) END),
       MIN(CAST(' + @d + N' AS DATE)), MAX(CAST(' + @d + N' AS DATE))
FROM ' + @Chd + N' AS t
LEFT JOIN ' + @Hdr + N' AS p ON ' + @On + N';';
EXEC sp_executesql @sql, N'@HdrName NVARCHAR(300), @ChdName NVARCHAR(300), @Arc DATE, @Dwh DATE',
     @HdrName = @Hdr, @ChdName = @Chd, @Arc = @ArcCutoff, @Dwh = @DwhCutoff;
-- Check: Expired + Archive + Retained + NullDate (+ Orphan for the child) = TotalRows.
-- ArchiveFiles = number of Parquet files per table (one file per business date, MD-07).

/* ---- 4. Rows per year of the business date ---- */
SET @sql = N'
SELECT ISNULL(h.Yr, c.Yr) AS BusinessYear,
       CASE WHEN ISNULL(h.Yr, c.Yr) IS NULL THEN ''NULL DATE / ORPHAN''
            WHEN ISNULL(h.Yr, c.Yr) < YEAR(@Arc) THEN ''EXPIRED''
            WHEN ISNULL(h.Yr, c.Yr) > YEAR(@Dwh) THEN ''RETAINED''
            WHEN ISNULL(h.Yr, c.Yr) IN (YEAR(@Arc), YEAR(@Dwh)) THEN ''SPLIT AT CUT-OFF''
            ELSE ''ARCHIVE'' END AS Bucket,
       ISNULL(h.Cnt, 0) AS HeaderRows, ISNULL(c.Cnt, 0) AS ChildRows
FROM (SELECT YEAR(' + @d + N') AS Yr, COUNT_BIG(*) AS Cnt FROM ' + @Hdr + N' AS p GROUP BY YEAR(' + @d + N')) AS h
FULL JOIN (SELECT YEAR(' + @d + N') AS Yr, COUNT_BIG(*) AS Cnt
           FROM ' + @Chd + N' AS t LEFT JOIN ' + @Hdr + N' AS p ON ' + @On + N'
           GROUP BY YEAR(' + @d + N')) AS c
       ON c.Yr = h.Yr OR (c.Yr IS NULL AND h.Yr IS NULL)
ORDER BY BusinessYear;';
EXEC sp_executesql @sql, N'@Arc DATE, @Dwh DATE', @Arc = @ArcCutoff, @Dwh = @DwhCutoff;
GO
