/* =====================================================================================
   DWH Data Retention and Archiving - pipeline history for the cut-off implementation timeline
   -------------------------------------------------------------------------------------
   Script   : SQL_Script/monitoring/34_cutoff_timeline_history.sql   Version 0.1 (DRAFT - not executed against any database)
   Date     : 30 December 2026
   Requires : schema ret v0.6 or later (opsi B v0.7.2 recommended). READ-ONLY: changes nothing.
   Purpose  : every pipeline execution that has run, per table, with size, row counts and durations, as the
              basis for the implementation timeline of the Initial Cut-off by table size and row count.

   RESULT SETS
     1. Runs                - one row per pipeline run (RetentionRunLog): duration, status, tables, rows.
     2. Table executions    - one row per table per run (RetentionTableLog): size, rows, method, durations per
                              step (export / delete / rebuild / checks), throughput. Data for a Gantt timeline.
     3. Per table           - totals of all executions of a table: attempts, first start, last end, net minutes,
                              rows deleted / exported, current size, Initial Cut-off status.
     4. Benchmark           - per SizeCategory and method: minutes per million rows and per GB (from SUCCEEDED
                              executions with deleted rows). Basis for the estimate.
     5. Estimate            - active tables whose Initial Cut-off is not COMPLETED: estimated minutes, proposed
                              order (SMALL / MEDIUM before LARGE, BR-16; child before header, D-10), cumulative
                              hours and estimated window day (window IcWindowStart..IcWindowEnd, BR-17).
     6. Daily timeline      - per calendar day: runs, tables, rows deleted, busy hours.

   NOTES
     - Times are UTC+7 (as stored). A RUNNING execution is measured until now.
     - Size and row count of a table are CURRENT values (sys.partitions / sys.allocation_units), i.e. AFTER the
       cut-off for tables already processed. RowsBeforeApprox = current rows + rows deleted (rows inserted since the
       run are included, so it is an approximation).
     - RowsDeleted of a table log contains also rows deleted later by a resume of another run (FR-017);
       ResumeRowsDeleted of a run shows what that run deleted for an earlier run. Totals use RowsDeleted only.
     - The estimate in result set 5 is a PLANNING FIGURE, not a measurement: it uses EligibleRows of the latest
       execution of the table when one exists (e.g. ValidateOnly run), otherwise the current total row count
       (upper bound). TABLE_REBUILD is estimated per GB.
   ===================================================================================== */
SET NOCOUNT ON;

/* -------------------------------------------------------------------------------------
   PARAMETERS
   ------------------------------------------------------------------------------------- */
DECLARE @ProcessType       VARCHAR(20)    = 'INITIAL_CUTOFF';   -- NULL = all (INITIAL_CUTOFF, DAILY_ROUTINE, VALIDATION)
DECLARE @DateFrom          DATE           = NULL;               -- run start date from (NULL = all)
DECLARE @DateTo            DATE           = NULL;               -- run start date to, inclusive (NULL = all)
DECLARE @TableConfigIdList NVARCHAR(MAX)  = NULL;               -- e.g. N'52,53'; NULL = all tables
DECLARE @WindowHoursPerDay DECIMAL(5, 2)  = NULL;               -- NULL = from ret.RetentionParameter (IcWindowStart..IcWindowEnd)

/* -------------------------------------------------------------------------------------
   0. Tables: configuration, level in the chain, current size and rows
   ------------------------------------------------------------------------------------- */
DECLARE @Now DATETIME2(3) = DATEADD(HOUR, 7, SYSUTCDATETIME());

IF @WindowHoursPerDay IS NULL
    SELECT TOP (1) @WindowHoursPerDay =
           CAST((DATEDIFF(MINUTE, IcWindowStart, IcWindowEnd) + CASE WHEN IcWindowEnd <= IcWindowStart THEN 1440 ELSE 0 END) / 60.0 AS DECIMAL(5, 2))
    FROM ret.RetentionParameter;
SET @WindowHoursPerDay = ISNULL(NULLIF(@WindowHoursPerDay, 0), 8);

IF OBJECT_ID(N'tempdb..#Ids') IS NOT NULL DROP TABLE #Ids;
CREATE TABLE #Ids (TableConfigId INT PRIMARY KEY);
IF @TableConfigIdList IS NOT NULL
    INSERT INTO #Ids (TableConfigId)
    SELECT DISTINCT TRY_CONVERT(INT, LTRIM(RTRIM(value))) FROM STRING_SPLIT(@TableConfigIdList, N',')
    WHERE TRY_CONVERT(INT, LTRIM(RTRIM(value))) IS NOT NULL;

IF OBJECT_ID(N'tempdb..#Cfg') IS NOT NULL DROP TABLE #Cfg;
CREATE TABLE #Cfg
(
    TableConfigId INT PRIMARY KEY, TableName NVARCHAR(300), ParentTableConfigId INT NULL, RootTableConfigId INT, Lvl INT,
    RootTable NVARCHAR(300), SizeCategory VARCHAR(10), InitialCutoffMethod VARCHAR(20), IsActive BIT,
    InitialCutoffStatus VARCHAR(10) NULL, InitialCutoffCompletionDate DATE NULL,
    CurrentRows BIGINT NULL, CurrentUsedMB DECIMAL(18, 2) NULL
);

WITH h AS
(
    SELECT c.TableConfigId, c.TableConfigId AS RootTableConfigId, 0 AS Lvl
    FROM ret.RetentionConfig AS c WHERE c.ParentTableConfigId IS NULL
    UNION ALL
    SELECT c.TableConfigId, h.RootTableConfigId, h.Lvl + 1
    FROM ret.RetentionConfig AS c JOIN h ON c.ParentTableConfigId = h.TableConfigId
    WHERE h.Lvl < 10
)
INSERT INTO #Cfg (TableConfigId, TableName, ParentTableConfigId, RootTableConfigId, Lvl, RootTable, SizeCategory, InitialCutoffMethod,
                  IsActive, InitialCutoffStatus, InitialCutoffCompletionDate)
SELECT c.TableConfigId, c.SchemaName + N'.' + c.TableName, c.ParentTableConfigId, ISNULL(h.RootTableConfigId, c.TableConfigId),
       ISNULL(h.Lvl, 0), r.SchemaName + N'.' + r.TableName, c.SizeCategory, c.InitialCutoffMethod, c.IsActive,
       s.InitialCutoffStatus, s.InitialCutoffCompletionDate
FROM ret.RetentionConfig AS c
LEFT JOIN h ON h.TableConfigId = c.TableConfigId
LEFT JOIN ret.RetentionConfig AS r ON r.TableConfigId = ISNULL(h.RootTableConfigId, c.TableConfigId)
LEFT JOIN ret.RetentionTableStatus AS s ON s.TableConfigId = c.TableConfigId
WHERE @TableConfigIdList IS NULL OR c.TableConfigId IN (SELECT TableConfigId FROM #Ids);

-- current rows and used space (catalog views: no VIEW DATABASE PERFORMANCE STATE permission needed)
UPDATE k
   SET CurrentRows   = rw.RowCnt,
       CurrentUsedMB = CAST(sz.UsedPages * 8 / 1024.0 AS DECIMAL(18, 2))
  FROM #Cfg AS k
  JOIN ret.RetentionConfig AS c ON c.TableConfigId = k.TableConfigId
  CROSS APPLY (SELECT OBJECT_ID(QUOTENAME(c.SchemaName) + N'.' + QUOTENAME(c.TableName)) AS ObjId) AS o
  OUTER APPLY (SELECT SUM(p.rows) AS RowCnt FROM sys.partitions AS p WHERE p.object_id = o.ObjId AND p.index_id IN (0, 1)) AS rw
  OUTER APPLY (SELECT ISNULL(SUM(CONVERT(BIGINT, au.used_pages)), 0) AS UsedPages
               FROM sys.partitions AS p
               JOIN sys.allocation_units AS au ON au.container_id = CASE WHEN au.type IN (1, 3) THEN p.hobt_id ELSE p.partition_id END
               WHERE p.object_id = o.ObjId) AS sz
 WHERE o.ObjId IS NOT NULL;

/* -------------------------------------------------------------------------------------
   1. Executions in scope (table log + run log + step durations)
   ------------------------------------------------------------------------------------- */
IF OBJECT_ID(N'tempdb..#L') IS NOT NULL DROP TABLE #L;
SELECT tl.TableLogId, tl.RunId, rl.AdfPipelineRunId, tl.ProcessType, rl.TriggerType, rl.DowntimeReference, tl.RunDate,
       tl.TableConfigId, tl.MethodUsed, tl.DwhCutoffDate, tl.ArchiveCutoffDate,
       tl.EligibleRows, tl.ArchivedSegmentRows, tl.ExpiredSegmentRows, tl.ExportDateCount, tl.RowsExported,
       tl.RowsDeleted, tl.ResumeRowsDeleted, tl.DeleteBatchCount, tl.OrphanRows, tl.DeleteStatus,
       tl.Status, tl.StartTime, tl.EndTime, tl.ErrorCode, LEFT(tl.ErrorMessage, 400) AS ErrorMessage,
       CAST(DATEDIFF(SECOND, tl.StartTime, ISNULL(tl.EndTime, @Now)) / 60.0 AS DECIMAL(12, 2)) AS DurationMin,
       CAST(st.ExportSec  / 60.0 AS DECIMAL(12, 2)) AS ExportMin,
       CAST(st.DeleteSec  / 60.0 AS DECIMAL(12, 2)) AS DeleteMin,
       CAST(st.RebuildSec / 60.0 AS DECIMAL(12, 2)) AS RebuildMin,
       CAST(st.CheckSec   / 60.0 AS DECIMAL(12, 2)) AS CheckMin
INTO #L
FROM ret.RetentionTableLog AS tl
JOIN ret.RetentionRunLog AS rl ON rl.RunId = tl.RunId
JOIN #Cfg AS k ON k.TableConfigId = tl.TableConfigId
OUTER APPLY (SELECT SUM(CASE WHEN sl.StepCode = 'EXPORT' THEN d.Sec END)                                       AS ExportSec,
                    SUM(CASE WHEN sl.StepCode IN ('DELETE', 'RESUME', 'EXPIRE') THEN d.Sec END)              AS DeleteSec,
                    SUM(CASE WHEN sl.StepCode = 'REBUILD' THEN d.Sec END)                                      AS RebuildSec,
                    SUM(CASE WHEN sl.StepCode IN ('VALIDATE', 'COUNT', 'VALIDATE-ARCHIVE', 'RECOUNT', 'POSTCHECK') THEN d.Sec END) AS CheckSec
             FROM ret.RetentionStepLog AS sl
             CROSS APPLY (SELECT DATEDIFF(SECOND, sl.StartTime, ISNULL(sl.EndTime, @Now)) AS Sec) AS d
             WHERE sl.TableLogId = tl.TableLogId) AS st
WHERE (@ProcessType IS NULL OR tl.ProcessType = @ProcessType)
  AND (@DateFrom IS NULL OR CAST(tl.StartTime AS DATE) >= @DateFrom)
  AND (@DateTo   IS NULL OR CAST(tl.StartTime AS DATE) <= @DateTo);

/* -------------------------------------------------------------------------------------
   Result 1. Runs
   ------------------------------------------------------------------------------------- */
SELECT rl.RunId, rl.AdfPipelineRunId, rl.ProcessType, rl.TriggerType, rl.TriggeredBy, rl.DowntimeReference, rl.RunDate,
       rl.StartTime, rl.EndTime,
       CAST(DATEDIFF(SECOND, rl.StartTime, ISNULL(rl.EndTime, @Now)) / 60.0 AS DECIMAL(12, 2)) AS DurationMin,
       rl.Status, rl.TablesSelected, rl.TablesSucceeded, rl.TablesFailed, rl.TablesSkipped,
       x.TablesInLog, x.EligibleRows, x.RowsExported, x.RowsDeleted, x.ResumeRowsDeleted, x.ParquetDates,
       rl.ErrorCode, LEFT(rl.ErrorMessage, 400) AS ErrorMessage
FROM ret.RetentionRunLog AS rl
JOIN (SELECT RunId, COUNT(*) AS TablesInLog, SUM(EligibleRows) AS EligibleRows, SUM(RowsExported) AS RowsExported,
             SUM(RowsDeleted) AS RowsDeleted, SUM(ResumeRowsDeleted) AS ResumeRowsDeleted, SUM(ExportDateCount) AS ParquetDates
      FROM #L GROUP BY RunId) AS x ON x.RunId = rl.RunId
ORDER BY rl.StartTime;

/* -------------------------------------------------------------------------------------
   Result 2. Table executions (one row per table per run) - data for the Gantt timeline
   ------------------------------------------------------------------------------------- */
SELECT l.StartTime, l.EndTime, l.DurationMin,
       l.RunId, l.TableLogId, l.ProcessType, l.TriggerType, l.DowntimeReference,
       k.TableConfigId, k.TableName, k.Lvl AS LevelBelowRoot, k.RootTable, k.SizeCategory,
       ISNULL(l.MethodUsed, k.InitialCutoffMethod) AS Method,
       k.CurrentUsedMB, k.CurrentRows,
       l.DwhCutoffDate, l.ArchiveCutoffDate,
       l.EligibleRows, l.ArchivedSegmentRows, l.ExpiredSegmentRows, l.OrphanRows,
       l.ExportDateCount AS ParquetDates, l.RowsExported, l.RowsDeleted, l.ResumeRowsDeleted, l.DeleteBatchCount,
       l.ExportMin, l.DeleteMin, l.RebuildMin, l.CheckMin,
       CAST(l.RowsDeleted / NULLIF(l.DurationMin, 0) AS DECIMAL(18, 0))                         AS RowsDeletedPerMin,
       CAST(l.DurationMin * 1000000.0 / NULLIF(l.RowsDeleted, 0) AS DECIMAL(12, 2))               AS MinPerMillionRows,
       l.Status, l.DeleteStatus, l.ErrorCode, l.ErrorMessage
FROM #L AS l
JOIN #Cfg AS k ON k.TableConfigId = l.TableConfigId
ORDER BY l.StartTime, l.TableLogId;

/* -------------------------------------------------------------------------------------
   Result 3. Per table (all executions in scope)
   ------------------------------------------------------------------------------------- */
SELECT k.TableConfigId, k.TableName, k.Lvl AS LevelBelowRoot, k.RootTable, k.SizeCategory, k.InitialCutoffMethod, k.IsActive,
       k.InitialCutoffStatus, k.InitialCutoffCompletionDate,
       a.Executions, a.Succeeded, a.Failed, a.Skipped, a.NoData, a.Stopped,
       a.FirstStart, a.LastEnd,
       CAST(DATEDIFF(SECOND, a.FirstStart, a.LastEnd) / 3600.0 AS DECIMAL(12, 2))   AS ElapsedHours_FirstToLast,
       a.NetMinutes, a.ExportMin, a.DeleteMin, a.RebuildMin,
       a.MaxEligibleRows, a.RowsExported, a.RowsDeleted, a.ParquetDates,
       k.CurrentRows, k.CurrentUsedMB,
       k.CurrentRows + ISNULL(a.RowsDeleted, 0)                                     AS RowsBeforeApprox,
       CAST(a.RowsDeleted / NULLIF(a.NetMinutes, 0) AS DECIMAL(18, 0))              AS RowsDeletedPerMin
FROM #Cfg AS k
JOIN (SELECT TableConfigId, COUNT(*) AS Executions,
             SUM(CASE WHEN Status = 'SUCCEEDED' THEN 1 ELSE 0 END) AS Succeeded,
             SUM(CASE WHEN Status = 'FAILED'    THEN 1 ELSE 0 END) AS Failed,
             SUM(CASE WHEN Status = 'SKIPPED'   THEN 1 ELSE 0 END) AS Skipped,
             SUM(CASE WHEN Status = 'NODATA'    THEN 1 ELSE 0 END) AS NoData,
             SUM(CASE WHEN Status = 'STOPPED'   THEN 1 ELSE 0 END) AS Stopped,
             MIN(StartTime) AS FirstStart, MAX(ISNULL(EndTime, @Now)) AS LastEnd,
             SUM(DurationMin) AS NetMinutes, SUM(ExportMin) AS ExportMin, SUM(DeleteMin) AS DeleteMin, SUM(RebuildMin) AS RebuildMin,
             MAX(EligibleRows) AS MaxEligibleRows, SUM(RowsExported) AS RowsExported, SUM(RowsDeleted) AS RowsDeleted,
             SUM(ExportDateCount) AS ParquetDates
      FROM #L GROUP BY TableConfigId) AS a ON a.TableConfigId = k.TableConfigId
ORDER BY a.FirstStart, k.TableConfigId;

/* -------------------------------------------------------------------------------------
   Result 4. Benchmark per SizeCategory and method (SUCCEEDED executions with deleted rows)
   ------------------------------------------------------------------------------------- */
IF OBJECT_ID(N'tempdb..#B') IS NOT NULL DROP TABLE #B;
SELECT k.SizeCategory, ISNULL(l.MethodUsed, k.InitialCutoffMethod) AS Method,
       COUNT(*)                                       AS Executions,
       COUNT(DISTINCT l.TableConfigId)                AS Tables,
       SUM(l.RowsDeleted)                             AS RowsDeleted,
       SUM(k.CurrentRows + l.RowsDeleted)             AS RowsBeforeApprox,
       SUM(l.DurationMin)                             AS Minutes,
       SUM(k.CurrentUsedMB)                           AS CurrentUsedMB,
       CAST(SUM(l.DurationMin) * 1000000.0 / NULLIF(SUM(l.RowsDeleted), 0) AS DECIMAL(12, 3))                 AS MinPerMillionRowsDeleted,
       CAST(SUM(l.DurationMin) * 1024.0 / NULLIF(SUM(k.CurrentUsedMB), 0) AS DECIMAL(12, 3))              AS MinPerGBCurrentSize,
       CAST(SUM(l.RowsDeleted) / NULLIF(SUM(l.DurationMin), 0) AS DECIMAL(18, 0))                             AS RowsDeletedPerMin,
       MIN(l.DurationMin) AS MinDurationMin, MAX(l.DurationMin) AS MaxDurationMin
INTO #B
FROM #L AS l
JOIN #Cfg AS k ON k.TableConfigId = l.TableConfigId
WHERE l.Status = 'SUCCEEDED' AND l.RowsDeleted > 0
GROUP BY k.SizeCategory, ISNULL(l.MethodUsed, k.InitialCutoffMethod);

SELECT * FROM #B ORDER BY CASE SizeCategory WHEN 'SMALL' THEN 1 WHEN 'MEDIUM' THEN 2 ELSE 3 END, Method;

/* -------------------------------------------------------------------------------------
   Result 5. Estimate for active tables whose Initial Cut-off is not COMPLETED (planning figure)
   ------------------------------------------------------------------------------------- */
IF OBJECT_ID(N'tempdb..#E') IS NOT NULL DROP TABLE #E;
SELECT k.TableConfigId, k.TableName, k.Lvl AS LevelBelowRoot, k.RootTableConfigId, k.RootTable, k.SizeCategory,
       k.InitialCutoffMethod AS Method, k.InitialCutoffStatus, k.CurrentRows, k.CurrentUsedMB,
       le.EligibleRows AS LastEligibleRows, le.RunId AS EligibleFromRunId,
       CASE WHEN le.EligibleRows IS NOT NULL THEN 'LAST_RUN_ELIGIBLE' ELSE 'CURRENT_ROWS (upper bound)' END AS RowBasis,
       ISNULL(le.EligibleRows, k.CurrentRows) AS RowsForEstimate,
       ISNULL(b.MinPerMillionRowsDeleted, bm.MinPerMillionRowsDeleted) AS MinPerMillionRows,
       ISNULL(b.MinPerGBCurrentSize, bm.MinPerGBCurrentSize)           AS MinPerGB,
       CASE WHEN b.Method IS NOT NULL THEN 'SAME SIZE + METHOD' WHEN bm.Method IS NOT NULL THEN 'SAME METHOD (all sizes)'
            ELSE 'NO HISTORY' END AS BenchmarkSource
INTO #E
FROM #Cfg AS k
OUTER APPLY (SELECT TOP (1) tl.EligibleRows, tl.RunId
             FROM ret.RetentionTableLog AS tl
             WHERE tl.TableConfigId = k.TableConfigId AND tl.EligibleRows IS NOT NULL
             ORDER BY tl.TableLogId DESC) AS le
LEFT JOIN #B AS b ON b.SizeCategory = k.SizeCategory AND b.Method = k.InitialCutoffMethod
OUTER APPLY (SELECT MAX(x.Method) AS Method,
                    CAST(SUM(x.Minutes) * 1000000.0 / NULLIF(SUM(x.RowsDeleted), 0) AS DECIMAL(12, 3)) AS MinPerMillionRowsDeleted,
                    CAST(SUM(x.Minutes) * 1024.0 / NULLIF(SUM(x.CurrentUsedMB), 0) AS DECIMAL(12, 3))  AS MinPerGBCurrentSize
             FROM #B AS x WHERE x.Method = k.InitialCutoffMethod) AS bm
WHERE k.IsActive = 1 AND ISNULL(k.InitialCutoffStatus, 'PENDING') <> 'COMPLETED';

IF OBJECT_ID(N'tempdb..#E2') IS NOT NULL DROP TABLE #E2;
SELECT e.*,
       CAST(CASE WHEN e.Method = 'TABLE_REBUILD' AND e.MinPerGB IS NOT NULL THEN e.CurrentUsedMB / 1024.0 * e.MinPerGB
                 ELSE e.RowsForEstimate / 1000000.0 * e.MinPerMillionRows END AS DECIMAL(12, 1)) AS EstimatedMinutes,
       ROW_NUMBER() OVER (ORDER BY CASE e.SizeCategory WHEN 'LARGE' THEN 2 ELSE 1 END,     -- BR-16: LARGE after SMALL / MEDIUM
                                   e.RootTableConfigId,                                    -- one chain together
                                   e.LevelBelowRoot DESC,                                  -- D-10: deepest level first
                                   e.TableConfigId) AS ProposedOrder
INTO #E2
FROM #E AS e;

SELECT e.ProposedOrder, e.TableConfigId, e.TableName, e.LevelBelowRoot, e.RootTable, e.SizeCategory, e.Method, e.InitialCutoffStatus,
       e.CurrentRows, e.CurrentUsedMB, e.RowBasis, e.RowsForEstimate, e.BenchmarkSource, e.MinPerMillionRows, e.MinPerGB,
       e.EstimatedMinutes,
       CAST(SUM(ISNULL(e.EstimatedMinutes, 0)) OVER (ORDER BY e.ProposedOrder ROWS UNBOUNDED PRECEDING) / 60.0 AS DECIMAL(12, 2)) AS CumulativeHours,
       CEILING(SUM(ISNULL(e.EstimatedMinutes, 0)) OVER (ORDER BY e.ProposedOrder ROWS UNBOUNDED PRECEDING) / 60.0 / @WindowHoursPerDay)
           AS EstimatedWindowDay,
       @WindowHoursPerDay AS WindowHoursPerDay
FROM #E2 AS e
ORDER BY e.ProposedOrder;

/* -------------------------------------------------------------------------------------
   Result 6. Daily timeline (per calendar day of the table start time)
   ------------------------------------------------------------------------------------- */
SELECT CAST(l.StartTime AS DATE)                    AS RunDay,
       COUNT(DISTINCT l.RunId)                      AS Runs,
       COUNT(*)                                     AS TableExecutions,
       COUNT(DISTINCT l.TableConfigId)              AS Tables,
       SUM(CASE WHEN l.Status = 'SUCCEEDED' THEN 1 ELSE 0 END) AS Succeeded,
       SUM(CASE WHEN l.Status = 'FAILED'    THEN 1 ELSE 0 END) AS Failed,
       SUM(CASE WHEN k.SizeCategory = 'SMALL'  THEN 1 ELSE 0 END) AS SmallTables,
       SUM(CASE WHEN k.SizeCategory = 'MEDIUM' THEN 1 ELSE 0 END) AS MediumTables,
       SUM(CASE WHEN k.SizeCategory = 'LARGE'  THEN 1 ELSE 0 END) AS LargeTables,
       SUM(l.RowsExported)                          AS RowsExported,
       SUM(l.RowsDeleted)                           AS RowsDeleted,
       MIN(l.StartTime)                             AS FirstStart,
       MAX(ISNULL(l.EndTime, @Now))                 AS LastEnd,
       CAST(SUM(l.DurationMin) / 60.0 AS DECIMAL(12, 2)) AS TableHours
FROM #L AS l
JOIN #Cfg AS k ON k.TableConfigId = l.TableConfigId
GROUP BY CAST(l.StartTime AS DATE)
ORDER BY RunDay;

DROP TABLE #L; DROP TABLE #B; DROP TABLE #E; DROP TABLE #E2; DROP TABLE #Cfg; DROP TABLE #Ids;
