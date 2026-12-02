/* =====================================================================================
   DWH Data Retention and Archiving - UAT / implementation
   06  Monitoring AFTER a pipeline run: result, reconciliation, files, remaining data, status
   -------------------------------------------------------------------------------------
   Script  : SQL_Script/uat/06_monitoring_after_pipeline.sql   Version 0.1 (DRAFT, not executed)   2 December 2026
   Read-only (SELECT only). Run connected to the DWH database after the pipeline has finished.

   RESULTS
     1  Run: status, counters, duration
     2  Tables of the run: reconciliation with checks (OK / CHECK) - compare with result 4 of 05_check_before_pipeline
     3  Parquet files per table (count, row counts DWH / read / Parquet)
     4  Parquet files with a problem (row count difference or status not SUCCEEDED)
     5  Data left in the DWH below the cut-off of the run (must be 0 for SUCCEEDED / NODATA tables)
     6  Table status after the run (Initial Cut-off status, flags)
     7  Open items: run still RUNNING, locks, pending resume ranges
     8  Next step: tables still to complete, Daily Routine readiness
   ===================================================================================== */
SET NOCOUNT ON;

/* ---- Parameters ---- */
DECLARE @RunId         BIGINT = NULL;     -- NULL = latest run (of @TableConfigId when given)
DECLARE @TableConfigId INT    = NULL;     -- NULL = all tables of the run
DECLARE @CheckRemaining BIT   = 1;        -- 1 = result 5 (counts rows below the cut-off: full scans)

IF @RunId IS NULL
    SELECT @RunId = CASE WHEN @TableConfigId IS NULL THEN (SELECT MAX(RunId) FROM ret.RetentionRunLog)
                         ELSE (SELECT MAX(RunId) FROM ret.RetentionTableLog WHERE TableConfigId = @TableConfigId) END;

DECLARE @ProcessType VARCHAR(20) = (SELECT ProcessType FROM ret.RetentionRunLog WHERE RunId = @RunId);

/* ---- 1. Run ---- */
SELECT r.RunId, r.ProcessType, r.RunDate, r.TriggerType, r.TriggeredBy, r.DowntimeReference, r.Status,
       r.TablesSelected, r.TablesSucceeded, r.TablesFailed, r.TablesSkipped,
       r.StartTime, r.EndTime, DATEDIFF(MINUTE, r.StartTime, ISNULL(r.EndTime, ret.fn_NowUtc7())) AS DurationMinutes,
       r.ErrorCode, r.ErrorMessage,
       CASE WHEN r.Status = 'RUNNING' THEN N'Still running - wait, or check stale run (07 result 6)'
            WHEN r.Status = 'SUCCEEDED' THEN N'OK'
            ELSE N'CHECK: see result 2 and 07_check_logs_after_pipeline.sql' END AS Verdict
FROM ret.RetentionRunLog AS r
WHERE r.RunId = @RunId;

/* ---- 2. Tables of the run: reconciliation ----
   C1 EligibleRows = ArchivedSegmentRows + ExpiredSegmentRows
   C2 RowsExported = ArchivedSegmentRows                     (rows written to Parquet)
   C3 RowsDeleted = EligibleRows                              (batch delete; ResumeRowsDeleted = rows of EARLIER runs
                                                              resumed by this run, not part of this check)
   C4 RetainedRowsAfter >= RetainedRowsBefore                 (Initial Cut-off: rows that must stay were not touched;
                                                              higher when the ETL loaded rows during the run)
   C5 ExportDateCount = Parquet files SUCCEEDED of the table log */
SELECT l.TableLogId, l.TableConfigId, c.SchemaName + N'.' + c.TableName AS TableName,
       CASE WHEN c.ParentTableConfigId IS NOT NULL THEN 'CHILD' ELSE 'TABLE/HEADER' END AS Role,
       l.ProcessType, l.Status, l.DeleteStatus, l.MethodUsed,
       CONVERT(CHAR(10), l.ArchiveCutoffDate, 23) AS ArchiveCutoff, CONVERT(CHAR(10), l.DwhCutoffDate, 23) AS DwhCutoff,
       l.EligibleRows, l.ArchivedSegmentRows, l.ExpiredSegmentRows, l.ExportDateCount, f.FilesSucceeded, l.RowsExported,
       l.ValidatedRowCount, l.PreDeleteRecount, l.RowsDeleted, l.ResumeRowsDeleted, l.DeleteBatchCount,
       l.RetainedRowsBefore, l.RetainedRowsAfter, l.OrphanRows, l.ArchiveFoldersDeleted, l.ArchiveFilesDeleted,
       DATEDIFF(SECOND, l.StartTime, l.EndTime) AS DurationSeconds,
       CASE WHEN ISNULL(l.EligibleRows, 0) = ISNULL(l.ArchivedSegmentRows, 0) + ISNULL(l.ExpiredSegmentRows, 0) THEN 'OK' ELSE 'CHECK' END AS C1_Segments,
       CASE WHEN ISNULL(l.RowsExported, 0) = ISNULL(l.ArchivedSegmentRows, 0) THEN 'OK' ELSE 'CHECK' END AS C2_Exported,
       CASE WHEN l.MethodUsed = 'TABLE_REBUILD' THEN 'N/A'
            WHEN ISNULL(l.RowsDeleted, 0) = ISNULL(l.EligibleRows, 0) THEN 'OK' ELSE 'CHECK' END AS C3_Deleted,
       CASE WHEN l.RetainedRowsBefore IS NULL OR l.RetainedRowsAfter IS NULL THEN 'N/A'
            WHEN l.RetainedRowsAfter >= l.RetainedRowsBefore THEN 'OK' ELSE 'CHECK' END AS C4_Retained,
       CASE WHEN ISNULL(l.ExportDateCount, 0) = ISNULL(f.FilesSucceeded, 0) THEN 'OK' ELSE 'CHECK' END AS C5_Files,
       CASE WHEN l.ProcessType = 'VALIDATION' THEN CASE WHEN l.Status = 'SUCCEEDED' THEN N'OK (dry run, checks passed)' ELSE N'CHECK (dry run)' END
            WHEN l.Status = 'NODATA' THEN N'OK (nothing to archive or delete)'
            WHEN l.Status <> 'SUCCEEDED' THEN N'CHECK: ' + l.Status + ISNULL(N' ' + l.ErrorCode, N'')
            WHEN ISNULL(l.EligibleRows, 0) <> ISNULL(l.ArchivedSegmentRows, 0) + ISNULL(l.ExpiredSegmentRows, 0)
              OR ISNULL(l.RowsExported, 0) <> ISNULL(l.ArchivedSegmentRows, 0)
              OR (ISNULL(l.MethodUsed, '') <> 'TABLE_REBUILD' AND ISNULL(l.RowsDeleted, 0) <> ISNULL(l.EligibleRows, 0))
              OR ISNULL(l.ExportDateCount, 0) <> ISNULL(f.FilesSucceeded, 0) THEN N'CHECK: counters do not match'
            ELSE N'OK' END AS Verdict
FROM ret.RetentionTableLog AS l
JOIN ret.RetentionConfig AS c ON c.TableConfigId = l.TableConfigId
OUTER APPLY (SELECT COUNT(*) AS FilesSucceeded FROM ret.RetentionArchiveDate AS a
             WHERE a.TableLogId = l.TableLogId AND a.ExportStatus = 'SUCCEEDED') AS f
WHERE l.RunId = @RunId AND (@TableConfigId IS NULL OR l.TableConfigId = @TableConfigId)
ORDER BY l.TableLogId;

/* ---- 3. Parquet files per table ---- */
SELECT v.TableConfigId, v.SchemaName + N'.' + v.TableName AS TableName,
       COUNT(*) AS Files, SUM(CASE WHEN v.ExportStatus = 'SUCCEEDED' THEN 1 ELSE 0 END) AS FilesSucceeded,
       SUM(CASE WHEN v.RowCountMatch = 0 THEN 1 ELSE 0 END) AS FilesWithProblem,
       MIN(v.DataDate) AS FirstDataDate, MAX(v.DataDate) AS LastDataDate,
       SUM(v.RowCountDwh) AS RowCountDwh, SUM(v.RowCountRead) AS RowCountRead, SUM(v.RowCountParquet) AS RowCountParquet,
       SUM(v.ExportSeconds) AS ExportSeconds,
       CASE WHEN SUM(CASE WHEN v.RowCountMatch = 0 THEN 1 ELSE 0 END) = 0 THEN 'OK' ELSE 'CHECK' END AS Result
FROM ret.vw_MQ07_ArchiveFiles AS v
WHERE v.RunId = @RunId AND (@TableConfigId IS NULL OR v.TableConfigId = @TableConfigId)
GROUP BY v.TableConfigId, v.SchemaName, v.TableName
ORDER BY v.TableConfigId;

/* ---- 4. Parquet files with a problem ---- */
SELECT v.TableConfigId, v.SchemaName + N'.' + v.TableName AS TableName, v.DataDate, v.RowCountDwh, v.RowCountRead,
       v.RowCountParquet, v.RowDifference, v.ExportStatus, v.ValidationResult, v.FilePath, v.ErrorMessage
FROM ret.vw_MQ07_ArchiveFiles AS v
WHERE v.RunId = @RunId AND (@TableConfigId IS NULL OR v.TableConfigId = @TableConfigId) AND v.RowCountMatch = 0
ORDER BY v.TableConfigId, v.DataDate;

/* ---- 5. Data left in the DWH below the DWH cut-off of the run (expected 0; orphan child rows are not counted) ---- */
IF @CheckRemaining = 1 AND @ProcessType IN ('INITIAL_CUTOFF', 'DAILY_ROUTINE')
BEGIN
    IF OBJECT_ID(N'tempdb..#Rem') IS NOT NULL DROP TABLE #Rem;
    CREATE TABLE #Rem (TableLogId BIGINT PRIMARY KEY, TableConfigId INT, Status VARCHAR(10), DwhCutoff DATE,
                       RowsBelowCutoffNow BIGINT NULL, RetainedRowsNow BIGINT NULL, RetainedRowsAfter BIGINT NULL, Problem NVARCHAR(1000) NULL);
    INSERT INTO #Rem (TableLogId, TableConfigId, Status, DwhCutoff, RetainedRowsAfter)
    SELECT TableLogId, TableConfigId, Status, DwhCutoffDate, RetainedRowsAfter
    FROM ret.RetentionTableLog
    WHERE RunId = @RunId AND (@TableConfigId IS NULL OR TableConfigId = @TableConfigId) AND DwhCutoffDate IS NOT NULL;

    DECLARE @LogId BIGINT, @Id INT, @Cut DATE, @DateExpr NVARCHAR(400), @From NVARCHAR(MAX), @Orphan NVARCHAR(400),
            @Err VARCHAR(12), @Chk VARCHAR(4), @Msg NVARCHAR(4000), @sql NVARCHAR(MAX), @below BIGINT, @kept BIGINT;
    DECLARE cur CURSOR LOCAL FAST_FORWARD FOR SELECT TableLogId, TableConfigId, DwhCutoff FROM #Rem ORDER BY TableLogId;
    OPEN cur;
    FETCH NEXT FROM cur INTO @LogId, @Id, @Cut;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SELECT @Err = NULL, @Msg = NULL, @Orphan = N'1 = 0';
        EXEC ret.usp_GetTableSqlParts @TableConfigId = @Id, @CheckUniqueness = 0,
             @DateExpr = @DateExpr OUTPUT, @FromSql = @From OUTPUT, @OrphanExpr = @Orphan OUTPUT,
             @ErrorCode = @Err OUTPUT, @CheckCode = @Chk OUTPUT, @ErrorMessage = @Msg OUTPUT;
        IF @Err IS NOT NULL
            UPDATE #Rem SET Problem = CONCAT(@Err, N' ', @Chk, N' ', @Msg) WHERE TableLogId = @LogId;
        ELSE
        BEGIN
            SET @sql = N'SELECT @below = COUNT_BIG(CASE WHEN ' + @DateExpr + N' < @Cut THEN 1 END),
       @kept = COUNT_BIG(CASE WHEN ' + @DateExpr + N' >= @Cut OR ' + @DateExpr + N' IS NULL THEN 1 END)' + @From + N';';
            EXEC sp_executesql @sql, N'@Cut DATE, @below BIGINT OUTPUT, @kept BIGINT OUTPUT', @Cut = @Cut, @below = @below OUTPUT, @kept = @kept OUTPUT;
            UPDATE #Rem SET RowsBelowCutoffNow = @below, RetainedRowsNow = @kept WHERE TableLogId = @LogId;
        END;
        FETCH NEXT FROM cur INTO @LogId, @Id, @Cut;
    END;
    CLOSE cur; DEALLOCATE cur;

    SELECT r.TableLogId, r.TableConfigId, c.SchemaName + N'.' + c.TableName AS TableName, r.Status,
           CONVERT(CHAR(10), r.DwhCutoff, 23) AS DwhCutoff, r.RowsBelowCutoffNow, r.RetainedRowsAfter, r.RetainedRowsNow,
           CASE WHEN r.Problem IS NOT NULL THEN r.Problem
                WHEN r.Status IN ('SUCCEEDED', 'NODATA') AND r.RowsBelowCutoffNow = 0 THEN N'OK'
                WHEN r.Status IN ('SUCCEEDED', 'NODATA') THEN N'CHECK: rows below the cut-off still in the DWH (loaded after the run, or not deleted)'
                ELSE N'Table not SUCCEEDED: rows below the cut-off expected until the table is completed / resumed' END AS Result
    FROM #Rem AS r JOIN ret.RetentionConfig AS c ON c.TableConfigId = r.TableConfigId
    ORDER BY r.TableLogId;
    -- RetainedRowsNow can be higher than RetainedRowsAfter when the ETL loaded new rows after the run.
    DROP TABLE #Rem;
END;

/* ---- 6. Table status after the run ---- */
SELECT v.*
FROM ret.vw_MQ03_TableStatus AS v
WHERE v.TableConfigId IN (SELECT TableConfigId FROM ret.RetentionTableLog WHERE RunId = @RunId)
  AND (@TableConfigId IS NULL OR v.TableConfigId = @TableConfigId)
ORDER BY v.TableConfigId;

/* ---- 7. Open items ---- */
SELECT N'RUN RUNNING' AS Item, CONVERT(NVARCHAR(20), RunId) AS Ref, ProcessType AS Detail, StartTime AS Since
FROM ret.RetentionRunLog WHERE Status = 'RUNNING'
UNION ALL
SELECT N'LOCK', CONVERT(NVARCHAR(20), k.RunId), c.SchemaName + N'.' + c.TableName, k.AcquiredAt
FROM ret.RetentionTableLock AS k JOIN ret.RetentionConfig AS c ON c.TableConfigId = k.TableConfigId
UNION ALL
SELECT N'PENDING RESUME', CONVERT(NVARCHAR(20), l.TableLogId), c.SchemaName + N'.' + c.TableName + N' (' + l.DeleteStatus + N')', l.StartTime
FROM ret.RetentionTableLog AS l JOIN ret.RetentionConfig AS c ON c.TableConfigId = l.TableConfigId
WHERE l.IsValidated = 1 AND l.DeleteStatus IN ('NOT_STARTED', 'IN_PROGRESS', 'FAILED');

/* ---- 8. Next step ---- */
SELECT c.TableConfigId, c.SchemaName + N'.' + c.TableName AS TableName, c.SizeCategory, s.InitialCutoffStatus
FROM ret.RetentionConfig AS c JOIN ret.RetentionTableStatus AS s ON s.TableConfigId = c.TableConfigId
WHERE c.IsActive = 1 AND s.InitialCutoffStatus <> 'COMPLETED'
ORDER BY CASE WHEN c.SizeCategory = 'LARGE' THEN 1 ELSE 0 END, CASE WHEN c.ParentTableConfigId IS NOT NULL THEN 0 ELSE 1 END, c.TableConfigId;

SELECT p.DailyRoutineStartDate,
       CASE WHEN EXISTS (SELECT 1 FROM ret.RetentionConfig AS c JOIN ret.RetentionTableStatus AS s ON s.TableConfigId = c.TableConfigId
                         WHERE c.IsActive = 1 AND s.InitialCutoffStatus <> 'COMPLETED') THEN N'NOT READY: active tables not COMPLETED (list above)'
            WHEN p.DailyRoutineStartDate IS NULL THEN N'READY: run EXEC ret.usp_ActivateDailyRoutine @StartDate = NULL, @Confirm = 1;'
            ELSE N'ACTIVE since ' + CONVERT(CHAR(10), p.DailyRoutineStartDate, 23) END AS DailyRoutine,
       (SELECT CONVERT(CHAR(10), DATEADD(DAY, 1, MAX(s.InitialCutoffCompletionDate)), 23)
        FROM ret.RetentionConfig AS c JOIN ret.RetentionTableStatus AS s ON s.TableConfigId = c.TableConfigId
        WHERE c.IsActive = 1) AS EarliestStartDate
FROM ret.RetentionParameter AS p WHERE p.ParameterSetId = 1;
GO
