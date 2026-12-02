/* =====================================================================================
   DWH Data Retention and Archiving - UAT / implementation
   07  Log tables AFTER a pipeline run: run log, table log, step log, errors, file log
   -------------------------------------------------------------------------------------
   Script  : SQL_Script/uat/07_check_logs_after_pipeline.sql   Version 0.1 (DRAFT, not executed)   2 December 2026
   Read-only (SELECT only). Run connected to the DWH database. Evidence for the UAT test record.

   RESULTS
     1  ret.RetentionRunLog            the run
     2  ret.RetentionTableLog          one row per table of the run (all columns)
     3  Errors of the run              tables FAILED / STOPPED / SKIPPED and failed steps, with the error code description
     4  ret.RetentionStepLog           every step of the run in order, with duration
     5  Duration per step type         where the time went
     6  ret.RetentionArchiveDate       one row per Parquet file (business date) of the run
     7  Recent runs                    the last 10 runs (to find the RunId)
   ===================================================================================== */
SET NOCOUNT ON;

/* ---- Parameters ---- */
DECLARE @RunId         BIGINT = NULL;     -- NULL = latest run (of @TableConfigId when given)
DECLARE @TableConfigId INT    = NULL;     -- NULL = all tables of the run

IF @RunId IS NULL
    SELECT @RunId = CASE WHEN @TableConfigId IS NULL THEN (SELECT MAX(RunId) FROM ret.RetentionRunLog)
                         ELSE (SELECT MAX(RunId) FROM ret.RetentionTableLog WHERE TableConfigId = @TableConfigId) END;

SELECT @RunId AS RunId, @TableConfigId AS TableConfigId;

/* ---- 1. Run log ---- */
SELECT r.*, DATEDIFF(SECOND, r.StartTime, ISNULL(r.EndTime, ret.fn_NowUtc7())) AS DurationSeconds
FROM ret.RetentionRunLog AS r
WHERE r.RunId = @RunId;

/* ---- 2. Table log ---- */
SELECT c.SchemaName + N'.' + c.TableName AS TableName, l.*, DATEDIFF(SECOND, l.StartTime, l.EndTime) AS DurationSeconds
FROM ret.RetentionTableLog AS l
JOIN ret.RetentionConfig AS c ON c.TableConfigId = l.TableConfigId
WHERE l.RunId = @RunId AND (@TableConfigId IS NULL OR l.TableConfigId = @TableConfigId)
ORDER BY l.TableLogId;

/* ---- 3. Errors of the run ---- */
SELECT N'TABLE' AS Level, l.TableConfigId, c.SchemaName + N'.' + c.TableName AS TableName, l.Status,
       l.ErrorStep AS Step, CAST(NULL AS VARCHAR(4)) AS CheckCode, l.ErrorCode, e.Description AS ErrorCodeDescription,
       l.ErrorNumber, l.ErrorMessage, l.EndTime AS EventTime
FROM ret.RetentionTableLog AS l
JOIN ret.RetentionConfig AS c ON c.TableConfigId = l.TableConfigId
LEFT JOIN ret.RetentionErrorCode AS e ON e.ErrorCode = l.ErrorCode
WHERE l.RunId = @RunId AND (@TableConfigId IS NULL OR l.TableConfigId = @TableConfigId)
  AND (l.Status IN ('FAILED', 'STOPPED', 'SKIPPED') OR l.ErrorCode IS NOT NULL)
UNION ALL
SELECT N'STEP', s.TableConfigId, c.SchemaName + N'.' + c.TableName, s.Status,
       s.StepCode, s.ValidationCheckCode, s.ErrorCode, e.Description, s.ErrorNumber,
       ISNULL(s.ErrorMessage, s.Message), s.EndTime
FROM ret.RetentionStepLog AS s
LEFT JOIN ret.RetentionConfig AS c ON c.TableConfigId = s.TableConfigId
LEFT JOIN ret.RetentionErrorCode AS e ON e.ErrorCode = s.ErrorCode
WHERE s.RunId = @RunId AND (@TableConfigId IS NULL OR s.TableConfigId = @TableConfigId OR s.TableConfigId IS NULL)
  AND (s.Status IN ('FAILED', 'STOPPED', 'SKIPPED', 'WARNING') OR s.ErrorCode IS NOT NULL)
ORDER BY EventTime;

/* ---- 4. Step log of the run ---- */
SELECT s.StepLogId, s.TableConfigId, c.SchemaName + N'.' + c.TableName AS TableName, s.StepCode, s.ValidationCheckCode,
       s.Status, s.BusinessDate, s.ExpectedRows, s.RowsRead, s.RowsWritten, s.FileCount, s.BatchCount, s.RowsProcessed,
       s.StartTime, s.EndTime, DATEDIFF(SECOND, s.StartTime, s.EndTime) AS DurationSeconds,
       s.ErrorCode, s.Message, s.ErrorMessage, s.FilePath, s.ReferenceRunId
FROM ret.RetentionStepLog AS s
LEFT JOIN ret.RetentionConfig AS c ON c.TableConfigId = s.TableConfigId
WHERE s.RunId = @RunId AND (@TableConfigId IS NULL OR s.TableConfigId = @TableConfigId OR s.TableConfigId IS NULL)
ORDER BY s.StepLogId;

/* ---- 5. Duration per step type ---- */
SELECT s.StepCode, COUNT(*) AS Steps,
       SUM(CASE WHEN s.Status IN ('FAILED', 'STOPPED') THEN 1 ELSE 0 END) AS StepsFailed,
       SUM(DATEDIFF(SECOND, s.StartTime, s.EndTime)) AS TotalSeconds,
       MAX(DATEDIFF(SECOND, s.StartTime, s.EndTime)) AS MaxSeconds,
       SUM(s.RowsProcessed) AS RowsProcessed, SUM(s.BatchCount) AS Batches
FROM ret.RetentionStepLog AS s
WHERE s.RunId = @RunId AND (@TableConfigId IS NULL OR s.TableConfigId = @TableConfigId OR s.TableConfigId IS NULL)
GROUP BY s.StepCode
ORDER BY TotalSeconds DESC;

/* ---- 6. Archive file log (one row per Parquet file / business date) ---- */
SELECT v.TableConfigId, v.SchemaName + N'.' + v.TableName AS TableName, v.DataDate, v.RowCountDwh, v.RowCountRead,
       v.RowCountParquet, v.RowDifference, v.RowCountMatch, v.ExportStatus, v.ValidationResult, v.FilePath,
       v.ExportStartTime, v.ExportEndTime, v.ExportSeconds, v.ErrorMessage
FROM ret.vw_MQ07_ArchiveFiles AS v
WHERE v.RunId = @RunId AND (@TableConfigId IS NULL OR v.TableConfigId = @TableConfigId)
ORDER BY v.TableConfigId, v.DataDate;

/* ---- 7. Recent runs ---- */
SELECT TOP (10) r.RunId, r.ProcessType, r.RunDate, r.TriggeredBy, r.Status, r.TablesSelected, r.TablesSucceeded,
       r.TablesFailed, r.TablesSkipped, r.StartTime, r.EndTime, r.ErrorMessage
FROM ret.RetentionRunLog AS r
ORDER BY r.RunId DESC;
GO
