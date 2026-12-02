/* =====================================================================================
   DWH Data Retention and Archiving - UAT / implementation
   05  Checks BEFORE running a pipeline (PL_RETB_01 Initial Cut-off / dry run, PL_RETB_02 Daily Routine)
   -------------------------------------------------------------------------------------
   Script  : SQL_Script/uat/05_check_before_pipeline.sql   Version 0.2 (DRAFT, not executed)   2 December 2026
   History : 0.1  initial version
             0.2  SQL v0.7.2 rules: multi-level chains (deepest level first, family size rule BR-16 / D-10)
   Read-only (SELECT only). Run connected to the DWH database with the SAME values you will give the pipeline.

   RESULTS
     1  Readiness checklist (OK / WARNING / FAIL) - every FAIL must be solved before the run
     2  Parameters (RetentionParameter)
     3  Tables the run will select, in processing order, with the expected result (PROCEED / SKIPPED + reason)
        - same rules as ret.usp_GetTablesToProcess v0.7.2 (gates BR-12, DBR-11, DBR-18, BR-16 with the family size
          rule, order D-9 / D-10: deepest level first)
     4  Rows the run will archive / delete per selected table (optional, @CountRows = 1: full scans)
     5  Flags, pending resume ranges, locks and leftover rebuild tables of the selected tables
   Write down the numbers of result 4: after the run, 06_monitoring_after_pipeline.sql must show them as
   exported / deleted.
   ===================================================================================== */
SET NOCOUNT ON;

/* ---- Parameters: the values you will give the pipeline ---- */
DECLARE @ProcessType       VARCHAR(20)   = 'INITIAL_CUTOFF';  -- INITIAL_CUTOFF | VALIDATION (= ValidateOnly true) | DAILY_ROUTINE
DECLARE @TableConfigIdList NVARCHAR(MAX) = N'';              -- PL_RETB_01 TableConfigIdList ('' = automatic mode); ignored for DAILY_ROUTINE
DECLARE @RunDate           DATE          = NULL;             -- pipeline RunDate; NULL = today (UTC+7)
DECLARE @DowntimeReference NVARCHAR(100) = NULL;             -- PL_RETB_01 DowntimeReference (needed for LARGE / TABLE_REBUILD)
DECLARE @CountRows         BIT           = 1;                -- 1 = result 4 (counts the rows of each selected table)

/* ---- Context ---- */
DECLARE @Now DATETIME2(3) = DATEADD(HOUR, 7, SYSUTCDATETIME());
DECLARE @Today DATE = CAST(@Now AS DATE);
SET @RunDate = ISNULL(@RunDate, @Today);
SET @DowntimeReference = NULLIF(LTRIM(RTRIM(@DowntimeReference)), N'');

DECLARE @DrStart DATE, @WinStart TIME(0), @WinEnd TIME(0), @Container NVARCHAR(63), @IsAuto BIT = 0;
SELECT @DrStart = DailyRoutineStartDate, @WinStart = IcWindowStart, @WinEnd = IcWindowEnd, @Container = ArchiveContainer
FROM ret.RetentionParameter WHERE ParameterSetId = 1;

IF @ProcessType NOT IN ('INITIAL_CUTOFF', 'VALIDATION', 'DAILY_ROUTINE')
BEGIN
    ;THROW 50501, N'@ProcessType must be INITIAL_CUTOFF, VALIDATION or DAILY_ROUTINE.', 1;
END;

IF OBJECT_ID(N'tempdb..#Chk') IS NOT NULL DROP TABLE #Chk;
IF OBJECT_ID(N'tempdb..#List') IS NOT NULL DROP TABLE #List;
IF OBJECT_ID(N'tempdb..#Sel') IS NOT NULL DROP TABLE #Sel;
CREATE TABLE #Chk (Ord INT IDENTITY(1, 1), CheckItem NVARCHAR(200), Expected NVARCHAR(200), Actual NVARCHAR(1000), Result VARCHAR(7));
CREATE TABLE #List (TableConfigId INT NOT NULL PRIMARY KEY, Ord INT NOT NULL);
CREATE TABLE #Sel (TableConfigId INT NOT NULL PRIMARY KEY, ProcessingOrder INT NOT NULL, Known BIT NOT NULL, SkipReason NVARCHAR(400) NULL);

-- level below the root, family (root) and family size of every configured table (D-10)
IF OBJECT_ID(N'tempdb..#Hier') IS NOT NULL DROP TABLE #Hier;
CREATE TABLE #Hier (TableConfigId INT NOT NULL PRIMARY KEY, RootId INT NOT NULL, Lvl INT NOT NULL, FamilyLarge BIT NOT NULL DEFAULT (0));
WITH h AS
(
    SELECT c.TableConfigId, c.TableConfigId AS RootId, 0 AS Lvl FROM ret.RetentionConfig AS c WHERE c.ParentTableConfigId IS NULL
    UNION ALL
    SELECT c.TableConfigId, h.RootId, h.Lvl + 1 FROM ret.RetentionConfig AS c JOIN h ON c.ParentTableConfigId = h.TableConfigId WHERE h.Lvl < 10
)
INSERT INTO #Hier (TableConfigId, RootId, Lvl) SELECT TableConfigId, RootId, Lvl FROM h;
INSERT INTO #Hier (TableConfigId, RootId, Lvl)
SELECT c.TableConfigId, c.TableConfigId, 0 FROM ret.RetentionConfig AS c
WHERE NOT EXISTS (SELECT 1 FROM #Hier AS h WHERE h.TableConfigId = c.TableConfigId);
UPDATE h SET FamilyLarge = 1 FROM #Hier AS h
WHERE EXISTS (SELECT 1 FROM #Hier AS f JOIN ret.RetentionConfig AS c ON c.TableConfigId = f.TableConfigId
              WHERE f.RootId = h.RootId AND c.IsActive = 1 AND c.SizeCategory = 'LARGE');

/* ---- 3a. Table selection (same rules as ret.usp_GetTablesToProcess) ---- */
IF @ProcessType = 'DAILY_ROUTINE'
BEGIN
    IF @DrStart IS NOT NULL AND @RunDate >= @DrStart
        INSERT INTO #Sel (TableConfigId, ProcessingOrder, Known, SkipReason)
        SELECT c.TableConfigId,
               ROW_NUMBER() OVER (ORDER BY h.Lvl DESC, c.TableConfigId), 1, NULL
        FROM ret.RetentionConfig AS c
        JOIN ret.RetentionTableStatus AS s ON s.TableConfigId = c.TableConfigId
        JOIN #Hier AS h ON h.TableConfigId = c.TableConfigId
        WHERE c.IsActive = 1 AND s.InitialCutoffStatus = 'COMPLETED' AND s.InitialCutoffCompletionDate < @RunDate;
END
ELSE
BEGIN
    IF NULLIF(LTRIM(RTRIM(@TableConfigIdList)), N'') IS NULL
    BEGIN
        SET @IsAuto = 1;
        INSERT INTO #List (TableConfigId, Ord)
        SELECT c.TableConfigId,
               ROW_NUMBER() OVER (ORDER BY h.FamilyLarge, h.Lvl DESC, c.TableConfigId)
        FROM ret.RetentionConfig AS c
        JOIN #Hier AS h ON h.TableConfigId = c.TableConfigId
        LEFT JOIN ret.RetentionTableStatus AS s ON s.TableConfigId = c.TableConfigId
        WHERE c.IsActive = 1 AND ISNULL(s.InitialCutoffStatus, 'PENDING') <> 'COMPLETED';
    END
    ELSE
    BEGIN
        IF EXISTS (SELECT 1 FROM STRING_SPLIT(@TableConfigIdList, N',') AS x
                   WHERE LTRIM(RTRIM(x.value)) <> N'' AND TRY_CONVERT(INT, LTRIM(RTRIM(x.value))) IS NULL)
        BEGIN
            ;THROW 50502, N'@TableConfigIdList must contain comma-separated integer TableConfigId values only.', 1;
        END;

        INSERT INTO #List (TableConfigId, Ord)
        SELECT TRY_CONVERT(INT, LTRIM(RTRIM(x.value))), CONVERT(INT, MIN(x.ordinal))
        FROM STRING_SPLIT(@TableConfigIdList, N',', 1) AS x
        WHERE LTRIM(RTRIM(x.value)) <> N''
        GROUP BY TRY_CONVERT(INT, LTRIM(RTRIM(x.value)));

        -- D-9 / D-10: listed tables of one family grouped at the first position, deepest level first
        UPDATE li
           SET Ord = n.NewOrd
          FROM #List AS li
          JOIN (SELECT x.TableConfigId, ROW_NUMBER() OVER (ORDER BY x.FamPos, x.Lvl DESC, x.Ord) AS NewOrd
                FROM (SELECT l.TableConfigId, l.Ord, ISNULL(h.Lvl, 0) AS Lvl,
                             MIN(l.Ord) OVER (PARTITION BY ISNULL(h.RootId, -l.TableConfigId)) AS FamPos
                      FROM #List AS l
                      LEFT JOIN #Hier AS h ON h.TableConfigId = l.TableConfigId) AS x) AS n
            ON n.TableConfigId = li.TableConfigId;
    END;

    INSERT INTO #Sel (TableConfigId, ProcessingOrder, Known, SkipReason)
    SELECT li.TableConfigId, li.Ord, CASE WHEN c.TableConfigId IS NULL THEN 0 ELSE 1 END,
           CASE
               WHEN c.TableConfigId IS NULL THEN N'Unknown TableConfigId (step SELECT_TABLES ends WARNING, no table log).'
               WHEN @ProcessType = 'VALIDATION' THEN NULL
               WHEN c.IsActive = 0 THEN N'ERR-CFG-07 Table is inactive (DBR-11).'
               WHEN s.InitialCutoffStatus = 'COMPLETED' THEN N'ERR-CFG-07 Initial Cut-off Run already completed (BR-12).'
               WHEN s.InitialCutoffStatus = 'RUNNING' THEN N'ERR-CFG-07 Initial Cut-off status is RUNNING (usp_AdminCloseStaleRun).'
               WHEN EXISTS (SELECT 1 FROM ret.RetentionConfig AS ch
                            JOIN ret.RetentionTableStatus AS chs ON chs.TableConfigId = ch.TableConfigId
                            WHERE ch.ParentTableConfigId = c.TableConfigId AND ch.IsActive = 1 AND chs.InitialCutoffStatus <> 'COMPLETED'
                              AND NOT EXISTS (SELECT 1 FROM #List AS li2 WHERE li2.TableConfigId = ch.TableConfigId AND li2.Ord < li.Ord))
                   THEN N'ERR-CFG-07 Parent table: an active child table is not COMPLETED and not in the list (DBR-18).'
               WHEN h.FamilyLarge = 1 AND @DowntimeReference IS NULL
                   THEN N'ERR-CFG-07 LARGE table / family with a LARGE table requires a DowntimeReference (BR-16, D-10).'
               WHEN h.FamilyLarge = 1
                    AND EXISTS (SELECT 1 FROM ret.RetentionConfig AS c2
                                JOIN ret.RetentionTableStatus AS s2 ON s2.TableConfigId = c2.TableConfigId
                                JOIN #Hier AS h2 ON h2.TableConfigId = c2.TableConfigId
                                WHERE c2.IsActive = 1 AND h2.FamilyLarge = 0 AND s2.InitialCutoffStatus <> 'COMPLETED')
                   THEN N'ERR-CFG-07 SMALL and MEDIUM tables of other families must complete their Initial Cut-off Run first (BR-16, D-10).'
               WHEN c.InitialCutoffMethod = 'TABLE_REBUILD' AND @DowntimeReference IS NULL
                   THEN N'ERR-CFG-07 Method TABLE_REBUILD requires a DowntimeReference (BR-16).'
           END
    FROM #List AS li
    LEFT JOIN ret.RetentionConfig AS c ON c.TableConfigId = li.TableConfigId
    LEFT JOIN ret.RetentionTableStatus AS s ON s.TableConfigId = li.TableConfigId
    LEFT JOIN #Hier AS h ON h.TableConfigId = li.TableConfigId;
END;

/* ---- 1. Readiness checklist ---- */
INSERT INTO #Chk (CheckItem, Expected, Actual, Result)
SELECT N'No retention run RUNNING', N'0 runs',
       CONCAT(COUNT(*), N' run(s)', CASE WHEN COUNT(*) > 0 THEN N': RunId ' + STRING_AGG(CONVERT(NVARCHAR(20), RunId), N', ') END),
       CASE WHEN COUNT(*) = 0 THEN 'OK' ELSE 'FAIL' END
FROM ret.RetentionRunLog WHERE Status = 'RUNNING';

INSERT INTO #Chk (CheckItem, Expected, Actual, Result)
SELECT N'No table lock held', N'0 locks', CONCAT(COUNT(*), N' lock(s)'), CASE WHEN COUNT(*) = 0 THEN 'OK' ELSE 'FAIL' END
FROM ret.RetentionTableLock;

INSERT INTO #Chk (CheckItem, Expected, Actual, Result)
SELECT N'No leftover __RBD_ rebuild table', N'0 tables', CONCAT(COUNT(*), N' table(s)'), CASE WHEN COUNT(*) = 0 THEN 'OK' ELSE 'WARNING' END
FROM sys.tables WHERE name LIKE N'%[_][_]RBD[_]%';

INSERT INTO #Chk (CheckItem, Expected, Actual, Result)
SELECT N'Opsi B objects deployed (deploy/20)', N'usp_GetExportChunk exists, 38 procedures',
       CONCAT(CASE WHEN OBJECT_ID(N'ret.usp_GetExportChunk', N'P') IS NULL THEN N'missing' ELSE N'exists' END, N', ',
              (SELECT COUNT(*) FROM sys.procedures WHERE schema_id = SCHEMA_ID(N'ret')), N' procedures'),
       CASE WHEN OBJECT_ID(N'ret.usp_GetExportChunk', N'P') IS NOT NULL
             AND (SELECT COUNT(*) FROM sys.procedures WHERE schema_id = SCHEMA_ID(N'ret')) = 38 THEN 'OK' ELSE 'FAIL' END;

INSERT INTO #Chk (CheckItem, Expected, Actual, Result)
SELECT N'Patch v0.6.1 deployed (deploy/08, D-6)', N'fn_ParquetColumnName exists',
       CASE WHEN OBJECT_ID(N'ret.fn_ParquetColumnName') IS NULL THEN N'missing' ELSE N'exists' END,
       CASE WHEN OBJECT_ID(N'ret.fn_ParquetColumnName') IS NULL THEN 'FAIL' ELSE 'OK' END;

INSERT INTO #Chk (CheckItem, Expected, Actual, Result)
SELECT N'Archive container configured', N'not empty', ISNULL(@Container, N'NULL'), CASE WHEN @Container IS NULL THEN 'FAIL' ELSE 'OK' END;

INSERT INTO #Chk (CheckItem, Expected, Actual, Result)
SELECT N'RunDate not in the future (UTC+7)', CONCAT(N'<= ', CONVERT(CHAR(10), @Today, 23)), CONVERT(CHAR(10), @RunDate, 23),
       CASE WHEN @RunDate <= @Today THEN 'OK' ELSE 'FAIL' END;

IF @ProcessType = 'INITIAL_CUTOFF'
    INSERT INTO #Chk (CheckItem, Expected, Actual, Result)
    SELECT N'Initial Cut-off window (deletes stop outside it)',
           CASE WHEN @WinStart = @WinEnd THEN N'window disabled (start = end)'
                ELSE CONCAT(CONVERT(CHAR(5), @WinStart, 108), N' - ', CONVERT(CHAR(5), @WinEnd, 108), N' WIB') END,
           CONCAT(N'now ', CONVERT(CHAR(5), CAST(@Now AS TIME(0)), 108), N' WIB'),
           CASE WHEN ret.fn_IsWithinWindow(CAST(@Now AS TIME(0)), @WinStart, @WinEnd) = 1 THEN 'OK' ELSE 'WARNING' END;

IF @ProcessType = 'DAILY_ROUTINE'
BEGIN
    INSERT INTO #Chk (CheckItem, Expected, Actual, Result)
    SELECT N'Daily Routine activated (usp_ActivateDailyRoutine)', N'DailyRoutineStartDate <= RunDate',
           CONCAT(N'DailyRoutineStartDate = ', ISNULL(CONVERT(CHAR(10), @DrStart, 23), N'NULL')),
           CASE WHEN @DrStart IS NOT NULL AND @RunDate >= @DrStart THEN 'OK' ELSE 'FAIL' END;

    INSERT INTO #Chk (CheckItem, Expected, Actual, Result)
    SELECT N'Every active table COMPLETED its Initial Cut-off (AC-15)', N'0 tables not COMPLETED',
           CONCAT(COUNT(*), N' table(s)', CASE WHEN COUNT(*) > 0 THEN N': ' + LEFT(STRING_AGG(CONVERT(NVARCHAR(MAX), CONCAT(c.TableConfigId, N' ', c.TableName, N' (', s.InitialCutoffStatus, N')')), N', '), 800) END),
           CASE WHEN COUNT(*) = 0 THEN 'OK' ELSE 'WARNING' END
    FROM ret.RetentionConfig AS c JOIN ret.RetentionTableStatus AS s ON s.TableConfigId = c.TableConfigId
    WHERE c.IsActive = 1 AND s.InitialCutoffStatus <> 'COMPLETED';
END;

INSERT INTO #Chk (CheckItem, Expected, Actual, Result)
SELECT N'Tables selected by the run', N'>= 1 PROCEED',
       CONCAT(SUM(CASE WHEN Known = 1 AND SkipReason IS NULL THEN 1 ELSE 0 END), N' PROCEED, ',
              SUM(CASE WHEN SkipReason IS NOT NULL THEN 1 ELSE 0 END), N' SKIPPED',
              CASE WHEN @IsAuto = 1 THEN N' (automatic mode)' ELSE N'' END),
       CASE WHEN SUM(CASE WHEN Known = 1 AND SkipReason IS NULL THEN 1 ELSE 0 END) > 0 THEN
                 CASE WHEN SUM(CASE WHEN SkipReason IS NOT NULL THEN 1 ELSE 0 END) > 0 THEN 'WARNING' ELSE 'OK' END
            ELSE 'FAIL' END
FROM #Sel;

INSERT INTO #Chk (CheckItem, Expected, Actual, Result)
SELECT N'Selected tables without pending resume range', N'0',
       CONCAT(COUNT(*), N' range(s) - resumed first by the run (FR-017)'), CASE WHEN COUNT(*) = 0 THEN 'OK' ELSE 'WARNING' END
FROM ret.RetentionTableLog AS l JOIN #Sel AS k ON k.TableConfigId = l.TableConfigId
WHERE l.IsValidated = 1 AND l.DeleteStatus IN ('NOT_STARTED', 'IN_PROGRESS', 'FAILED');

IF @ProcessType = 'INITIAL_CUTOFF'
    INSERT INTO #Chk (CheckItem, Expected, Actual, Result)
    SELECT N'No archive file of an earlier run for a date to archive (D-1, ERR-EXP-02)', N'0 files',
           CONCAT(COUNT(*), N' file(s) in ', COUNT(DISTINCT a.TableConfigId), N' table(s) - reset with test/91 or handle manually (D-1)'),
           CASE WHEN COUNT(*) = 0 THEN 'OK' ELSE 'FAIL' END
    FROM (SELECT DISTINCT a.TableConfigId, a.BusinessDate
          FROM ret.RetentionArchiveDate AS a
          JOIN #Sel AS k ON k.TableConfigId = a.TableConfigId AND k.Known = 1 AND k.SkipReason IS NULL
          JOIN ret.RetentionConfig AS c ON c.TableConfigId = a.TableConfigId
          CROSS APPLY ret.fn_GetCutoffDates(@RunDate, c.DwhRetentionYears, c.BlobRetentionYears) AS cd
          WHERE a.ExportStatus = 'SUCCEEDED' AND a.BusinessDate >= cd.ArchiveCutoffDate AND a.BusinessDate < cd.DwhCutoffDate) AS a;

SELECT Ord, CheckItem, Expected, Actual, Result FROM #Chk ORDER BY Ord;

/* ---- 2. Parameters ---- */
SELECT * FROM ret.RetentionParameter WHERE ParameterSetId = 1;

/* ---- 3. Tables the run will select ---- */
SELECT k.ProcessingOrder, k.TableConfigId, c.SchemaName + N'.' + c.TableName AS TableName,
       CASE WHEN c.ParentTableConfigId IS NOT NULL THEN 'CHILD'
            WHEN EXISTS (SELECT 1 FROM ret.RetentionConfig AS ch WHERE ch.ParentTableConfigId = c.TableConfigId) THEN 'ROOT'
            ELSE 'TABLE' END AS Role,
       hh.Lvl AS LevelBelowRoot, hh.RootId, c.ParentTableConfigId, c.SizeCategory,
       CASE WHEN hh.FamilyLarge = 1 THEN 'LARGE' ELSE c.SizeCategory END AS EffectiveSize, c.InitialCutoffMethod, c.IsActive, s.InitialCutoffStatus, s.InitialCutoffCompletionDate,
       CONVERT(CHAR(10), cd.ArchiveCutoffDate, 23) AS ArchiveCutoff, CONVERT(CHAR(10), cd.DwhCutoffDate, 23) AS DwhCutoff,
       CASE WHEN k.Known = 0 THEN 'UNKNOWN' WHEN k.SkipReason IS NULL THEN 'PROCEED' ELSE 'SKIPPED' END AS ExpectedResult,
       k.SkipReason
FROM #Sel AS k
LEFT JOIN ret.RetentionConfig AS c ON c.TableConfigId = k.TableConfigId
LEFT JOIN ret.RetentionTableStatus AS s ON s.TableConfigId = k.TableConfigId
LEFT JOIN #Hier AS hh ON hh.TableConfigId = k.TableConfigId
OUTER APPLY ret.fn_GetCutoffDates(@RunDate, c.DwhRetentionYears, c.BlobRetentionYears) AS cd
ORDER BY k.ProcessingOrder;

IF @ProcessType = 'DAILY_ROUTINE' AND NOT EXISTS (SELECT 1 FROM #Sel)
    SELECT N'No table selected: Daily Routine not active for this RunDate, or no active table COMPLETED before the RunDate.' AS Note;

/* ---- 4. Rows the run will archive / delete (EXPIRED + ARCHIVE = rows deleted from the DWH) ---- */
IF @CountRows = 1 AND @ProcessType <> 'VALIDATION'
BEGIN
    IF OBJECT_ID(N'tempdb..#Cnt') IS NOT NULL DROP TABLE #Cnt;
    CREATE TABLE #Cnt (TableConfigId INT PRIMARY KEY, TotalRows BIGINT, ExpiredRows BIGINT, ArchiveRows BIGINT, RetainedRows BIGINT,
                       NullDateRows BIGINT, OrphanRows BIGINT, ParquetFiles INT, Problem NVARCHAR(1000));

    DECLARE @Id INT, @IsChild BIT, @DateExpr NVARCHAR(400), @From NVARCHAR(MAX), @Orphan NVARCHAR(400), @Err VARCHAR(12), @Chk VARCHAR(4),
            @Msg NVARCHAR(4000), @Dwh DATE, @Arc DATE, @sql NVARCHAR(MAX),
            @tot BIGINT, @exp BIGINT, @arch BIGINT, @ret BIGINT, @nul BIGINT, @orp BIGINT, @files INT;
    DECLARE cur CURSOR LOCAL FAST_FORWARD FOR
        SELECT TableConfigId FROM #Sel WHERE Known = 1 AND SkipReason IS NULL ORDER BY ProcessingOrder;
    OPEN cur;
    FETCH NEXT FROM cur INTO @Id;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SELECT @Err = NULL, @Msg = NULL, @Orphan = N'1 = 0';
        EXEC ret.usp_GetTableSqlParts @TableConfigId = @Id, @CheckUniqueness = 0, @IsChild = @IsChild OUTPUT,
             @DateExpr = @DateExpr OUTPUT, @FromSql = @From OUTPUT, @OrphanExpr = @Orphan OUTPUT,
             @ErrorCode = @Err OUTPUT, @CheckCode = @Chk OUTPUT, @ErrorMessage = @Msg OUTPUT;
        SELECT @Dwh = cd.DwhCutoffDate, @Arc = cd.ArchiveCutoffDate
        FROM ret.RetentionConfig AS c CROSS APPLY ret.fn_GetCutoffDates(@RunDate, c.DwhRetentionYears, c.BlobRetentionYears) AS cd
        WHERE c.TableConfigId = @Id;

        IF @Err IS NOT NULL
            INSERT INTO #Cnt (TableConfigId, Problem) VALUES (@Id, CONCAT(@Err, N' ', @Chk, N' ', @Msg));
        ELSE
        BEGIN
            SET @sql = N'SELECT @tot = COUNT_BIG(*),
       @exp = COUNT_BIG(CASE WHEN ' + @DateExpr + N' < @Arc THEN 1 END),
       @arch = COUNT_BIG(CASE WHEN ' + @DateExpr + N' >= @Arc AND ' + @DateExpr + N' < @Dwh THEN 1 END),
       @ret = COUNT_BIG(CASE WHEN ' + @DateExpr + N' >= @Dwh THEN 1 END),
       @nul = COUNT_BIG(CASE WHEN ' + @DateExpr + N' IS NULL AND NOT (' + @Orphan + N') THEN 1 END),
       @orp = COUNT_BIG(CASE WHEN ' + @Orphan + N' THEN 1 END),
       @files = COUNT(DISTINCT CASE WHEN ' + @DateExpr + N' >= @Arc AND ' + @DateExpr + N' < @Dwh THEN CAST(' + @DateExpr + N' AS DATE) END)'
                     + @From + N';';
            EXEC sp_executesql @sql,
                 N'@Arc DATE, @Dwh DATE, @tot BIGINT OUTPUT, @exp BIGINT OUTPUT, @arch BIGINT OUTPUT, @ret BIGINT OUTPUT,
                   @nul BIGINT OUTPUT, @orp BIGINT OUTPUT, @files INT OUTPUT',
                 @Arc = @Arc, @Dwh = @Dwh, @tot = @tot OUTPUT, @exp = @exp OUTPUT, @arch = @arch OUTPUT, @ret = @ret OUTPUT,
                 @nul = @nul OUTPUT, @orp = @orp OUTPUT, @files = @files OUTPUT;
            INSERT INTO #Cnt VALUES (@Id, @tot, @exp, @arch, @ret, @nul, CASE WHEN @IsChild = 1 THEN @orp END, @files, NULL);
        END;
        FETCH NEXT FROM cur INTO @Id;
    END;
    CLOSE cur; DEALLOCATE cur;

    SELECT k.ProcessingOrder, n.TableConfigId, c.SchemaName + N'.' + c.TableName AS TableName,
           n.TotalRows, n.ExpiredRows, n.ArchiveRows, n.RetainedRows, n.NullDateRows, n.OrphanRows,
           n.ExpiredRows + n.ArchiveRows AS RowsToDelete, n.ParquetFiles AS ParquetFilesToCreate,
           CASE WHEN n.Problem IS NOT NULL THEN n.Problem
                WHEN @ProcessType = 'INITIAL_CUTOFF' AND n.NullDateRows > 0 THEN N'V-04 NULL dates: the table will FAIL'
                WHEN n.ExpiredRows + n.ArchiveRows = 0 THEN N'Nothing to delete: table ends NODATA'
                ELSE N'OK' END AS Result
    FROM #Cnt AS n
    JOIN #Sel AS k ON k.TableConfigId = n.TableConfigId
    JOIN ret.RetentionConfig AS c ON c.TableConfigId = n.TableConfigId
    ORDER BY k.ProcessingOrder;
    -- Daily Routine: ArchiveRows shows the archive window; normally only the last day(s) are new.

    DROP TABLE #Cnt;
END;

/* ---- 5. Flags, pending resume, locks, leftover rebuild tables of the selected tables ---- */
SELECT v.* FROM ret.vw_MQ03_TableStatus AS v JOIN #Sel AS k ON k.TableConfigId = v.TableConfigId
WHERE v.HasOrphanFiles = 1 OR v.HasIntegrityIssue = 1 OR v.HasReconciliationWarning = 1;

SELECT l.TableLogId, l.RunId, l.TableConfigId, l.ValidatedRangeFrom, l.ValidatedRangeTo, l.ValidatedRowCount, l.RowsDeleted, l.DeleteStatus
FROM ret.RetentionTableLog AS l JOIN #Sel AS k ON k.TableConfigId = l.TableConfigId
WHERE l.IsValidated = 1 AND l.DeleteStatus IN ('NOT_STARTED', 'IN_PROGRESS', 'FAILED');

SELECT * FROM ret.vw_MQ06_LocksAndRebuildTables;

DROP TABLE #Chk; DROP TABLE #List; DROP TABLE #Sel; DROP TABLE #Hier;
GO
