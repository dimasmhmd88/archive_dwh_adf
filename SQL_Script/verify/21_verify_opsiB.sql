/* =====================================================================================
   DWH Data Retention and Archiving - check that the OPSI B objects are deployed (read-only)
   -------------------------------------------------------------------------------------
   Script  : SQL_Script/verify/21_verify_opsiB.sql   Version 0.4 (DRAFT)   10 December 2026
   0.2: checks of ChildDeleteMode (D-8, SQL v0.7.1-opsiB) and index check of child tables.
   0.3: checks of SQL v0.7.2-opsiB (D-9 order, D-10 multi-level chain, MaxHierarchyDepth); index check for every level.
   0.4: procedure ret.usp_RegisterTableHierarchy (deploy/21); procedure count 39.
   Run after 20_OpsiB_DB_Objects.sql and 21_proc_usp_RegisterTableHierarchy.sql. Every row must show OK.
   ===================================================================================== */
SET NOCOUNT ON;

IF OBJECT_ID(N'tempdb..#Check') IS NOT NULL DROP TABLE #Check;
CREATE TABLE #Check (Ord INT IDENTITY(1, 1), CheckName NVARCHAR(200), Expected NVARCHAR(400), Actual NVARCHAR(400));

-- 1. New procedures
INSERT INTO #Check (CheckName, Expected, Actual)
SELECT N'Procedure ' + n.Name, N'exists', CASE WHEN OBJECT_ID(n.Name, N'P') IS NULL THEN N'missing' ELSE N'exists' END
FROM (VALUES (N'ret.usp_StartRunAndGetTables'), (N'ret.usp_BeginTableAndIdentify'), (N'ret.usp_GetExportChunk'),
             (N'ret.usp_ValidateDeleteAndCheck'), (N'ret.usp_GetCleanupDecision'), (N'ret.usp_GetExpiredArchiveItems')) AS n (Name);

-- 2. v0.6 procedures with the #RetOut_ output option
INSERT INTO #Check (CheckName, Expected, Actual)
SELECT N'#RetOut_ option in ' + n.Name, N'yes',
       CASE WHEN OBJECT_DEFINITION(OBJECT_ID(n.Name)) LIKE N'%#RetOut[_]%' THEN N'yes' ELSE N'no' END
FROM (VALUES (N'ret.usp_StartRun'), (N'ret.usp_GetTablesToProcess'), (N'ret.usp_BeginTable'), (N'ret.usp_IdentifyEligibleData'),
             (N'ret.usp_ValidateArchive'), (N'ret.usp_BatchDelete'), (N'ret.usp_PostCheck'),
             (N'ret.usp_GetExpiredArchiveFolders'), (N'ret.usp_EndRun')) AS n (Name);

-- 3. Columns and constraints
INSERT INTO #Check (CheckName, Expected, Actual)
SELECT N'Column RetentionParameter.ExportParallelism', N'exists',
       CASE WHEN COL_LENGTH(N'ret.RetentionParameter', N'ExportParallelism') IS NULL THEN N'missing' ELSE N'exists' END
UNION ALL
SELECT N'Column RetentionConfig.ExportParallelism', N'exists',
       CASE WHEN COL_LENGTH(N'ret.RetentionConfig', N'ExportParallelism') IS NULL THEN N'missing' ELSE N'exists' END
UNION ALL
SELECT N'Constraint ' + c.Name, N'exists', CASE WHEN EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = c.Name) THEN N'exists' ELSE N'missing' END
FROM (VALUES (N'CK_RetentionParameter_ExportParallelism'), (N'CK_RetentionConfig_ExportParallelism'),
             (N'CK_RetentionParameter_ChildDeleteMode'), (N'CK_RetentionParameter_MaxHierarchyDepth')) AS c (Name)
UNION ALL
SELECT N'Column RetentionParameter.MaxHierarchyDepth', N'exists',
       CASE WHEN COL_LENGTH(N'ret.RetentionParameter', N'MaxHierarchyDepth') IS NULL THEN N'missing' ELSE N'exists' END
UNION ALL
SELECT N'usp_GetTableSqlParts version v0.7.2 (multi-level, D-10)', N'yes',
       CASE WHEN OBJECT_DEFINITION(OBJECT_ID(N'ret.usp_GetTableSqlParts')) LIKE N'%@ParentFromSql%' THEN N'yes' ELSE N'no' END
UNION ALL
SELECT N'usp_GetTablesToProcess version v0.7.2 (level order, D-10)', N'yes',
       CASE WHEN OBJECT_DEFINITION(OBJECT_ID(N'ret.usp_GetTablesToProcess')) LIKE N'%#Hier%' THEN N'yes' ELSE N'no' END
UNION ALL
SELECT N'usp_BatchDelete version v0.7.2 (KEY_TABLE through the chain)', N'yes',
       CASE WHEN OBJECT_DEFINITION(OBJECT_ID(N'ret.usp_BatchDelete')) LIKE N'%@ParentKeyAlias%' THEN N'yes' ELSE N'no' END
UNION ALL
SELECT N'Column RetentionParameter.ChildDeleteMode', N'exists',
       CASE WHEN COL_LENGTH(N'ret.RetentionParameter', N'ChildDeleteMode') IS NULL THEN N'missing' ELSE N'exists' END
UNION ALL
SELECT N'usp_BatchDelete version v0.7.1-opsiB (KEY_TABLE)', N'yes',
       CASE WHEN OBJECT_DEFINITION(OBJECT_ID(N'ret.usp_BatchDelete')) LIKE N'%#RetBdParentKey%' THEN N'yes' ELSE N'no' END;

-- 4. v0.6 deployment still complete (procedures: 32 + 6 new + 1 registration procedure of deploy/21)
INSERT INTO #Check (CheckName, Expected, Actual)
SELECT N'Procedure ret.usp_RegisterTableHierarchy (deploy/21)', N'exists',
       CASE WHEN OBJECT_ID(N'ret.usp_RegisterTableHierarchy', N'P') IS NULL THEN N'missing' ELSE N'exists' END;
INSERT INTO #Check (CheckName, Expected, Actual)
SELECT N'Procedure count schema ret', N'39', CONVERT(NVARCHAR(10), COUNT(*))
FROM sys.procedures WHERE schema_id = SCHEMA_ID(N'ret');

SELECT Ord, CheckName, Expected, Actual, CASE WHEN Expected = Actual THEN 'OK' ELSE 'FAIL' END AS Result
FROM #Check ORDER BY Ord;
DROP TABLE #Check;

-- 5. Current export parallelism (N) and child delete mode: global and per-table overrides
IF COL_LENGTH(N'ret.RetentionParameter', N'ExportParallelism') IS NOT NULL
    EXEC (N'SELECT ExportParallelism AS GlobalExportParallelism FROM ret.RetentionParameter WHERE ParameterSetId = 1;
            SELECT TableConfigId, SchemaName, TableName, SizeCategory, ExportParallelism AS TableOverride
            FROM ret.RetentionConfig WHERE ExportParallelism IS NOT NULL ORDER BY TableConfigId;');
IF COL_LENGTH(N'ret.RetentionParameter', N'ChildDeleteMode') IS NOT NULL
    EXEC (N'SELECT ChildDeleteMode, BatchSize, BatchPauseSeconds FROM ret.RetentionParameter WHERE ParameterSetId = 1;');
IF COL_LENGTH(N'ret.RetentionParameter', N'MaxHierarchyDepth') IS NOT NULL
    EXEC (N'SELECT MaxHierarchyDepth FROM ret.RetentionParameter WHERE ParameterSetId = 1;');

-- 6. Child tables (every level): index on the join key of the child, of the parent, and on the date of the root
--    (information; "missing" = joins / batches scan the table). Leading index column = first join key column.
SELECT c.TableConfigId, c.SchemaName + N'.' + c.TableName AS ChildTable, h.SchemaName + N'.' + h.TableName AS ParentTable,
       CASE WHEN h.ParentTableConfigId IS NULL THEN N'root' ELSE N'below root' END AS ParentKind,
       k.ChildColumn AS FirstChildKey, k.ParentColumn AS FirstParentKey,
       CASE WHEN EXISTS (SELECT 1 FROM sys.index_columns AS ic JOIN sys.columns AS col
                                ON col.object_id = ic.object_id AND col.column_id = ic.column_id
                         WHERE ic.object_id = OBJECT_ID(QUOTENAME(c.SchemaName) + N'.' + QUOTENAME(c.TableName))
                           AND ic.key_ordinal = 1 AND col.name COLLATE DATABASE_DEFAULT = k.ChildColumn)
            THEN N'yes' ELSE N'missing' END AS ChildKeyIndex,
       CASE WHEN EXISTS (SELECT 1 FROM sys.index_columns AS ic JOIN sys.columns AS col
                                ON col.object_id = ic.object_id AND col.column_id = ic.column_id
                         WHERE ic.object_id = OBJECT_ID(QUOTENAME(h.SchemaName) + N'.' + QUOTENAME(h.TableName))
                           AND ic.key_ordinal = 1 AND col.name COLLATE DATABASE_DEFAULT = k.ParentColumn)
            THEN N'yes' ELSE N'missing' END AS ParentKeyIndex,
       CASE WHEN h.RetentionColumn IS NULL THEN N'n/a (date from the root)'
            WHEN EXISTS (SELECT 1 FROM sys.index_columns AS ic JOIN sys.columns AS col
                                ON col.object_id = ic.object_id AND col.column_id = ic.column_id
                         WHERE ic.object_id = OBJECT_ID(QUOTENAME(h.SchemaName) + N'.' + QUOTENAME(h.TableName))
                           AND ic.key_ordinal = 1 AND col.name COLLATE DATABASE_DEFAULT = h.RetentionColumn)
            THEN N'yes' ELSE N'missing' END AS RootDateIndex
FROM ret.RetentionConfig AS c
JOIN ret.RetentionConfig AS h ON h.TableConfigId = c.ParentTableConfigId
LEFT JOIN ret.RetentionParentKey AS k ON k.TableConfigId = c.TableConfigId AND k.KeyOrdinal = 1
WHERE c.ParentTableConfigId IS NOT NULL
ORDER BY c.TableConfigId;
GO
