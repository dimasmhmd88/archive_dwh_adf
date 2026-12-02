/* =====================================================================================
   DWH Data Retention and Archiving - patch: view ret.vw_MQ03_TableStatus with column LevelRoot (D-10)
   -------------------------------------------------------------------------------------
   Script  : SQL_Script/deploy/10_patch_v0.7.2_vw_MQ03_LevelRoot.sql   Version 0.1 (DRAFT, not executed)   2 December 2026
   Change  : new column LevelRoot next to HeaderTable = chain of parent tables from the root (top level) down to the
             direct parent, e.g. 'bos.RETTEST_L0_Header > bos.RETTEST_L1_Item > bos.RETTEST_L2_ItemDetail'.
             NULL for tables with their own retention column. Same text as SQL_Script/deploy/05_monitoring_views.sql.
   Use     : existing database; only this view is changed (no procedure, no data). Re-runnable.
   ===================================================================================== */
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER VIEW ret.vw_MQ03_TableStatus
AS
WITH chain AS
(
    SELECT c.TableConfigId, c.ParentTableConfigId AS AncestorId, 1 AS Depth,
           CAST(p.SchemaName + N'.' + p.TableName AS NVARCHAR(4000)) AS Path
    FROM ret.RetentionConfig AS c
    JOIN ret.RetentionConfig AS p ON p.TableConfigId = c.ParentTableConfigId
    UNION ALL
    SELECT ch.TableConfigId, a.ParentTableConfigId, ch.Depth + 1,
           CAST(g.SchemaName + N'.' + g.TableName + N' > ' + ch.Path AS NVARCHAR(4000))
    FROM chain AS ch
    JOIN ret.RetentionConfig AS a ON a.TableConfigId = ch.AncestorId
    JOIN ret.RetentionConfig AS g ON g.TableConfigId = a.ParentTableConfigId
    WHERE ch.Depth < 10
)
SELECT c.TableConfigId, c.SchemaName, c.TableName, c.RetentionColumn,
       h.SchemaName + N'.' + h.TableName AS HeaderTable, lr.Path AS LevelRoot, c.IsActive, c.SizeCategory,
       c.InitialCutoffMethod, c.LogRetentionYears, s.InitialCutoffStatus, s.InitialCutoffCompletionDate,
       s.HasOrphanFiles, s.HasIntegrityIssue, s.HasReconciliationWarning, s.FlagComment
FROM ret.RetentionConfig AS c
JOIN ret.RetentionTableStatus AS s ON s.TableConfigId = c.TableConfigId
LEFT JOIN ret.RetentionConfig AS h ON h.TableConfigId = c.ParentTableConfigId
OUTER APPLY (SELECT TOP (1) ch.Path FROM chain AS ch WHERE ch.TableConfigId = c.TableConfigId ORDER BY ch.Depth DESC) AS lr;
GO

-- check
SELECT TableConfigId, SchemaName, TableName, HeaderTable, LevelRoot, InitialCutoffStatus
FROM ret.vw_MQ03_TableStatus
WHERE HeaderTable IS NOT NULL
ORDER BY LevelRoot, TableConfigId;
GO
