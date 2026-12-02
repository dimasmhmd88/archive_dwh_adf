/* =====================================================================================
   DWH Data Retention and Archiving - UAT / implementation
   08  Row data of a PARENT table with several child tables (direct children and every level below)
   -------------------------------------------------------------------------------------
   Script  : SQL_Script/uat/08_check_rows_multiple_child.sql   Version 0.2 (DRAFT, not executed)   2 December 2026
   History : 0.1  initial version
             0.2  parameters to choose the tables: @ParentTable (name instead of id), @CheckTables (which tables
                  below the parent are checked), @MaxLevelBelowParent
   Read-only (SELECT only). Run connected to the DWH database. Requires SQL v0.7.2-opsiB (deploy/20).
   Use     : before and after a run, to show per parent row (document) how many rows every child table holds,
             in which retention bucket the document is, and the rows themselves for one document.
             Every table takes the date of the ROOT (Model X, D-10): one document and all its child rows are in the
             same bucket and are archived / deleted in the same run.

   RESULTS
     0  (@TableConfigId NULL) tables with more than one child table
     1  The parent and every table below it (level relative to the parent, path, join keys)
     2  Sample parent rows per bucket (EXPIRED / ARCHIVE / RETAINED / NULL date) with the number of rows in every
        table below the parent - one column per table
     3  Totals per bucket for the sample (parent rows and rows of every table below)
     4  (@KeyValue) the rows of one parent row and of every table below it (one result per table, TOP @MaxRows)

   Parent key = the parent columns used by its first child table (ret.RetentionParentKey); for a composite key the
   values are joined with '|' (e.g. 'DO-1|BR01').
   Counting reads every table below the parent once (full scan for tables without an index on the join key).
   ===================================================================================== */
SET NOCOUNT ON;

/* ---- Parameters ---- */
-- Parent: give the TableConfigId OR the name (schema.table); both empty = list of parent tables (result 0)
DECLARE @TableConfigId          INT           = NULL;   -- parent table (root or intermediate) with child tables
DECLARE @ParentTable            NVARCHAR(300) = NULL;   -- e.g. N'bos.BOS_SD_FDo' (used when @TableConfigId is NULL)

-- Tables below the parent to check: comma list of names (schema.table or table) and / or TableConfigIds;
-- empty = every table below the parent. Example: N'bos.BOS_SD_FDoItem, 57, RETTEST_L3_ItemSerial'
DECLARE @CheckTables            NVARCHAR(MAX) = N'';
DECLARE @MaxLevelBelowParent    INT           = NULL;   -- NULL = all levels; 1 = direct children only
DECLARE @RunDate                DATE          = NULL;   -- NULL = today (UTC+7), as the pipeline
DECLARE @SampleRowsPerBucket    INT           = 3;      -- parent rows shown per bucket in result 2
DECLARE @KeyValue               NVARCHAR(400) = NULL;   -- one parent key (e.g. N'DO-2-1'): result 2 for this row only + result 4
DECLARE @MaxRows                INT           = 100;    -- result 4: rows per table

SET @RunDate = ISNULL(@RunDate, CAST(DATEADD(HOUR, 7, SYSUTCDATETIME()) AS DATE));

-- parent by name
IF @TableConfigId IS NULL AND NULLIF(LTRIM(RTRIM(@ParentTable)), N'') IS NOT NULL
    SELECT @TableConfigId = TableConfigId
    FROM ret.RetentionConfig
    WHERE SchemaName + N'.' + TableName = LTRIM(RTRIM(@ParentTable))
       OR (CHARINDEX(N'.', @ParentTable) = 0 AND TableName = LTRIM(RTRIM(@ParentTable)));

/* ---- 0. Tables with more than one child table ---- */
IF @TableConfigId IS NULL OR NOT EXISTS (SELECT 1 FROM ret.RetentionConfig WHERE ParentTableConfigId = @TableConfigId)
BEGIN
    SELECT p.TableConfigId, p.SchemaName + N'.' + p.TableName AS ParentTable,
           CASE WHEN p.ParentTableConfigId IS NULL THEN 'ROOT' ELSE 'INTERMEDIATE' END AS ParentKind,
           COUNT(*) AS DirectChildTables,
           STRING_AGG(CONVERT(NVARCHAR(MAX), c.SchemaName + N'.' + c.TableName), N', ') WITHIN GROUP (ORDER BY c.TableConfigId) AS ChildTables
    FROM ret.RetentionConfig AS p
    JOIN ret.RetentionConfig AS c ON c.ParentTableConfigId = p.TableConfigId
    GROUP BY p.TableConfigId, p.SchemaName, p.TableName, p.ParentTableConfigId
    ORDER BY CASE WHEN COUNT(*) > 1 THEN 0 ELSE 1 END, p.TableConfigId;
    RAISERROR (N'Set @TableConfigId to a parent table listed above (DirectChildTables > 1 = several children).', 0, 1) WITH NOWAIT;
    RETURN;
END;

/* ---- Parent: SQL parts, key columns ---- */
DECLARE @PLevel INT, @PDateExpr NVARCHAR(400), @PFrom NVARCHAR(MAX), @Err VARCHAR(12), @Chk VARCHAR(4), @Msg NVARCHAR(4000),
        @Dwh DATE, @Arc DATE, @FirstChild INT, @KeyExprT NVARCHAR(MAX), @sql NVARCHAR(MAX), @ParentName NVARCHAR(300);

EXEC ret.usp_GetTableSqlParts @TableConfigId = @TableConfigId, @CheckUniqueness = 0, @Level = @PLevel OUTPUT,
     @DateExpr = @PDateExpr OUTPUT, @FromSql = @PFrom OUTPUT, @ErrorCode = @Err OUTPUT, @CheckCode = @Chk OUTPUT, @ErrorMessage = @Msg OUTPUT;
IF @Err IS NOT NULL
BEGIN
    SELECT @Err AS ErrorCode, @Chk AS CheckCode, @Msg AS Message;
    RETURN;
END;

SELECT @ParentName = SchemaName + N'.' + TableName FROM ret.RetentionConfig WHERE TableConfigId = @TableConfigId;
SELECT @Dwh = cd.DwhCutoffDate, @Arc = cd.ArchiveCutoffDate
FROM ret.RetentionConfig AS c CROSS APPLY ret.fn_GetCutoffDates(@RunDate, c.DwhRetentionYears, c.BlobRetentionYears) AS cd
WHERE c.TableConfigId = @TableConfigId;

SELECT @FirstChild = MIN(TableConfigId) FROM ret.RetentionConfig WHERE ParentTableConfigId = @TableConfigId;

DECLARE @PKey TABLE (KeyOrdinal INT PRIMARY KEY, ParentColumn SYSNAME);
INSERT INTO @PKey SELECT KeyOrdinal, ParentColumn FROM ret.RetentionParentKey WHERE TableConfigId = @FirstChild;

-- key expression of the parent; <A> is replaced by the alias of the parent in each query
DECLARE @KeyTemplate NVARCHAR(MAX) =
    CASE WHEN (SELECT COUNT(*) FROM @PKey) = 1
         THEN (SELECT N'CONVERT(NVARCHAR(400), <A>.' + QUOTENAME(ParentColumn) + N')' FROM @PKey)
         ELSE N'CONCAT_WS(N''|'', ' + (SELECT STRING_AGG(CONVERT(NVARCHAR(MAX), N'<A>.' + QUOTENAME(ParentColumn)), N', ')
                                          WITHIN GROUP (ORDER BY KeyOrdinal) FROM @PKey) + N')' END;
SET @KeyExprT = REPLACE(@KeyTemplate, N'<A>', N't');

/* ---- Tables below the parent ---- */
IF OBJECT_ID(N'tempdb..#D') IS NOT NULL DROP TABLE #D;
CREATE TABLE #D (Seq INT IDENTITY(1, 1) PRIMARY KEY, TableConfigId INT, RelLevel INT, Path NVARCHAR(4000), TableName NVARCHAR(300),
                 FromSql NVARCHAR(MAX) NULL, KeyExpr NVARCHAR(MAX) NULL, Problem NVARCHAR(4000) NULL);
WITH d AS
(
    SELECT c.TableConfigId, 1 AS RelLevel, CAST(@ParentName + N' > ' + c.SchemaName + N'.' + c.TableName AS NVARCHAR(4000)) AS Path
    FROM ret.RetentionConfig AS c WHERE c.ParentTableConfigId = @TableConfigId
    UNION ALL
    SELECT c.TableConfigId, d.RelLevel + 1, CAST(d.Path + N' > ' + c.SchemaName + N'.' + c.TableName AS NVARCHAR(4000))
    FROM ret.RetentionConfig AS c JOIN d ON c.ParentTableConfigId = d.TableConfigId
    WHERE d.RelLevel < 10
)
INSERT INTO #D (TableConfigId, RelLevel, Path, TableName)
SELECT d.TableConfigId, d.RelLevel, d.Path, c.SchemaName + N'.' + c.TableName
FROM d JOIN ret.RetentionConfig AS c ON c.TableConfigId = d.TableConfigId
ORDER BY d.Path;

/* ---- Tables chosen with @CheckTables / @MaxLevelBelowParent ---- */
DECLARE @Wanted TABLE (Item NVARCHAR(300) NOT NULL);
INSERT INTO @Wanted (Item)
SELECT LTRIM(RTRIM(x.value)) FROM STRING_SPLIT(ISNULL(@CheckTables, N''), N',') AS x WHERE LTRIM(RTRIM(x.value)) <> N'';

SELECT w.Item AS NotFoundBelowParent
FROM @Wanted AS w
WHERE NOT EXISTS (SELECT 1 FROM #D AS d JOIN ret.RetentionConfig AS c ON c.TableConfigId = d.TableConfigId
                  WHERE w.Item = CONVERT(NVARCHAR(20), d.TableConfigId)
                     OR w.Item = c.SchemaName + N'.' + c.TableName OR w.Item = c.TableName);

IF EXISTS (SELECT 1 FROM @Wanted)
    DELETE d FROM #D AS d
    WHERE NOT EXISTS (SELECT 1 FROM @Wanted AS w JOIN ret.RetentionConfig AS c ON c.TableConfigId = d.TableConfigId
                      WHERE w.Item = CONVERT(NVARCHAR(20), d.TableConfigId)
                         OR w.Item = c.SchemaName + N'.' + c.TableName OR w.Item = c.TableName);
IF @MaxLevelBelowParent IS NOT NULL
    DELETE FROM #D WHERE RelLevel > @MaxLevelBelowParent;

IF NOT EXISTS (SELECT 1 FROM #D)
BEGIN
    SELECT N'No table below the parent matches @CheckTables / @MaxLevelBelowParent.' AS Message;
    RETURN;
END;

DECLARE @Seq INT = 1, @Id INT, @Rel INT, @DLevel INT, @DFrom NVARCHAR(MAX), @Alias SYSNAME;
WHILE @Seq <= (SELECT MAX(Seq) FROM #D)
BEGIN
    SELECT @Id = NULL, @Rel = NULL;
    SELECT @Id = TableConfigId, @Rel = RelLevel FROM #D WHERE Seq = @Seq;
    IF @Id IS NULL BEGIN SET @Seq += 1; CONTINUE; END;     -- table not chosen (@CheckTables)
    SELECT @Err = NULL, @Chk = NULL, @Msg = NULL, @DLevel = NULL, @DFrom = NULL;
    EXEC ret.usp_GetTableSqlParts @TableConfigId = @Id, @CheckUniqueness = 0, @Level = @DLevel OUTPUT, @FromSql = @DFrom OUTPUT,
         @ErrorCode = @Err OUTPUT, @CheckCode = @Chk OUTPUT, @ErrorMessage = @Msg OUTPUT;
    -- alias of the parent in the chain of this table: p = root, p<n> = n levels above the table
    SET @Alias = CASE WHEN @PLevel = 0 THEN N'p' ELSE CONCAT(N'p', @Rel) END;
    UPDATE #D SET FromSql = @DFrom, KeyExpr = REPLACE(@KeyTemplate, N'<A>', @Alias),
                  Problem = CASE WHEN @Err IS NOT NULL THEN CONCAT(@Err, N' ', @Chk, N' ', @Msg)
                                 WHEN @DLevel <> @PLevel + @Rel THEN N'CHECK: level differs from the configuration' END
     WHERE Seq = @Seq;
    SET @Seq += 1;
END;

/* ---- 1. Parent and tables below it ---- */
SELECT 0 AS LevelBelowParent, @TableConfigId AS TableConfigId, @ParentName AS TableName, @ParentName AS Path,
       @PLevel AS LevelBelowRoot, CAST(NULL AS NVARCHAR(400)) AS JoinKeys, CAST(NULL AS NVARCHAR(4000)) AS Problem
UNION ALL
SELECT d.RelLevel, d.TableConfigId, d.TableName, d.Path, @PLevel + d.RelLevel,
       (SELECT STRING_AGG(CONVERT(NVARCHAR(MAX), CONCAT(k.ChildColumn, N' = ', k.ParentColumn)), N', ') WITHIN GROUP (ORDER BY k.KeyOrdinal)
        FROM ret.RetentionParentKey AS k WHERE k.TableConfigId = d.TableConfigId),
       d.Problem
FROM #D AS d
ORDER BY LevelBelowParent, Path;

SELECT CONVERT(CHAR(10), @RunDate, 23) AS RunDate, CONVERT(CHAR(10), @Arc, 23) AS ArchiveCutoff_ExpiredBefore,
       CONVERT(CHAR(10), @Dwh, 23) AS DwhCutoff_RetainedFrom,
       (SELECT STRING_AGG(CONVERT(NVARCHAR(MAX), QUOTENAME(ParentColumn)), N', ') WITHIN GROUP (ORDER BY KeyOrdinal) FROM @PKey) AS ParentKeyColumns;

/* ---- Sample parent rows ---- */
IF OBJECT_ID(N'tempdb..#P') IS NOT NULL DROP TABLE #P;
CREATE TABLE #P (PKey NVARCHAR(400) NOT NULL PRIMARY KEY, BusinessDate DATETIME2(3) NULL, Bucket VARCHAR(10) NOT NULL);

SET @sql = N'
WITH r AS
(
    SELECT ' + @KeyExprT + N' AS PKey, ' + @PDateExpr + N' AS BusinessDate,
           CASE WHEN ' + @PDateExpr + N' IS NULL THEN ''NULL DATE''
                WHEN ' + @PDateExpr + N' < @Arc THEN ''EXPIRED''
                WHEN ' + @PDateExpr + N' < @Dwh THEN ''ARCHIVE'' ELSE ''RETAINED'' END AS Bucket' + @PFrom + N'
),
s AS (SELECT r.*, ROW_NUMBER() OVER (PARTITION BY r.Bucket ORDER BY r.BusinessDate, r.PKey) AS rn FROM r
      WHERE @KeyValue IS NULL OR r.PKey = @KeyValue)
INSERT INTO #P (PKey, BusinessDate, Bucket)
SELECT PKey, MIN(BusinessDate), MIN(Bucket) FROM s WHERE rn <= @N AND PKey IS NOT NULL GROUP BY PKey;';
EXEC sp_executesql @sql, N'@Arc DATE, @Dwh DATE, @N INT, @KeyValue NVARCHAR(400)',
     @Arc = @Arc, @Dwh = @Dwh, @N = @SampleRowsPerBucket, @KeyValue = @KeyValue;

/* ---- Rows per sample parent and table below it ---- */
IF OBJECT_ID(N'tempdb..#C') IS NOT NULL DROP TABLE #C;
CREATE TABLE #C (PKey NVARCHAR(400) NOT NULL, Seq INT NOT NULL, Rows BIGINT NOT NULL, PRIMARY KEY (PKey, Seq));

SET @Seq = 1;
WHILE @Seq <= (SELECT MAX(Seq) FROM #D)
BEGIN
    IF EXISTS (SELECT 1 FROM #D WHERE Seq = @Seq AND FromSql IS NOT NULL)
    BEGIN
        SELECT @sql = N'SELECT x.PKey, @Seq, COUNT_BIG(*) FROM (SELECT ' + KeyExpr + N' AS PKey' + FromSql + N') AS x
JOIN #P AS r ON r.PKey = x.PKey GROUP BY x.PKey;'
        FROM #D WHERE Seq = @Seq;
        INSERT INTO #C (PKey, Seq, Rows) EXEC sp_executesql @sql, N'@Seq INT', @Seq = @Seq;
    END;
    SET @Seq += 1;
END;

/* ---- 2. Sample parent rows with the rows of every table below (one column per table) ---- */
DECLARE @Cols NVARCHAR(MAX), @ColsSum NVARCHAR(MAX);
SELECT @Cols = STRING_AGG(CONVERT(NVARCHAR(MAX), N'ISNULL(MAX(CASE WHEN c.Seq = ' + CONVERT(NVARCHAR(10), Seq) + N' THEN c.Rows END), 0) AS '
                          + QUOTENAME(LEFT(CONCAT(N'L', RelLevel, N' ', TableName), 120))), N', ') WITHIN GROUP (ORDER BY Seq)
FROM #D;

SET @sql = N'SELECT p.Bucket, p.PKey AS ParentKey, p.BusinessDate, ' + @Cols + N'
FROM #P AS p LEFT JOIN #C AS c ON c.PKey = p.PKey
GROUP BY p.Bucket, p.PKey, p.BusinessDate
ORDER BY CASE p.Bucket WHEN ''EXPIRED'' THEN 1 WHEN ''ARCHIVE'' THEN 2 WHEN ''RETAINED'' THEN 3 ELSE 4 END, p.BusinessDate, p.PKey;';
EXEC sp_executesql @sql;

/* ---- 3. Totals per bucket for the sample ---- */
SELECT @ColsSum = STRING_AGG(CONVERT(NVARCHAR(MAX), N'SUM(CASE WHEN c.Seq = ' + CONVERT(NVARCHAR(10), Seq) + N' THEN c.Rows ELSE 0 END) AS '
                             + QUOTENAME(LEFT(CONCAT(N'L', RelLevel, N' ', TableName), 120))), N', ') WITHIN GROUP (ORDER BY Seq)
FROM #D;
SET @sql = N'SELECT p.Bucket, COUNT(DISTINCT p.PKey) AS ParentRows, ' + @ColsSum + N',
       CASE p.Bucket WHEN ''EXPIRED'' THEN N''deleted, not archived'' WHEN ''ARCHIVE'' THEN N''Parquet, then deleted''
                     WHEN ''RETAINED'' THEN N''stays in the DWH'' ELSE N''V-04: run fails'' END AS ActionInTheRun
FROM #P AS p LEFT JOIN #C AS c ON c.PKey = p.PKey
GROUP BY p.Bucket
ORDER BY CASE p.Bucket WHEN ''EXPIRED'' THEN 1 WHEN ''ARCHIVE'' THEN 2 WHEN ''RETAINED'' THEN 3 ELSE 4 END;';
EXEC sp_executesql @sql;
-- Whole tables (not only the sample): uat/04_check_rowcount_header_child.sql.

/* ---- 4. Rows of one parent row and of every table below it ---- */
IF @KeyValue IS NOT NULL
BEGIN
    SET @sql = N'SELECT TOP (@MaxRows) N''' + REPLACE(@ParentName, N'''', N'''''') + N''' AS SourceTable, '
             + @PDateExpr + N' AS BusinessDateFromRoot, t.*' + @PFrom + N' WHERE ' + @KeyExprT + N' = @KeyValue;';
    EXEC sp_executesql @sql, N'@KeyValue NVARCHAR(400), @MaxRows INT', @KeyValue = @KeyValue, @MaxRows = @MaxRows;

    DECLARE @DDate NVARCHAR(400);
    SET @Seq = 1;
    WHILE @Seq <= (SELECT MAX(Seq) FROM #D)
    BEGIN
        SELECT @Id = NULL, @DDate = NULL, @sql = NULL;
        SELECT @Id = TableConfigId FROM #D WHERE Seq = @Seq;
        IF @Id IS NULL BEGIN SET @Seq += 1; CONTINUE; END;
        EXEC ret.usp_GetTableSqlParts @TableConfigId = @Id, @CheckUniqueness = 0, @DateExpr = @DDate OUTPUT;
        SELECT @sql = N'SELECT TOP (@MaxRows) N''' + REPLACE(CONCAT(N'L', RelLevel, N' ', TableName), N'''', N'''''') + N''' AS SourceTable, '
                    + @DDate + N' AS BusinessDateFromRoot, t.*' + FromSql + N' WHERE ' + KeyExpr + N' = @KeyValue;'
        FROM #D WHERE Seq = @Seq AND FromSql IS NOT NULL;
        IF @sql IS NOT NULL AND @DDate IS NOT NULL
            EXEC sp_executesql @sql, N'@KeyValue NVARCHAR(400), @MaxRows INT', @KeyValue = @KeyValue, @MaxRows = @MaxRows;
        SET @Seq += 1;
    END;
END;

DROP TABLE #D; DROP TABLE #P; DROP TABLE #C;
GO
