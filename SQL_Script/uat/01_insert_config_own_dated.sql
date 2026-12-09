/* =====================================================================================
   UAT / implementation - 01  Register tables WITHOUT header / child (own date column)
   Copy of SQL_Script/config/11_insert_table_config.sql (identical content; change the config script and copy it again).
   DWH Data Retention and Archiving - register OWN-DATED tables (no header / parent key)
   -------------------------------------------------------------------------------------
   Script   : config/11_insert_table_config.sql   Version 0.3 (DRAFT - not executed against any database)
   Date     : 9 December 2026
   History  : 0.1  initial version
              0.2  InitialCutoffMethod from the size category: SMALL / MEDIUM -> BATCH_DELETE, LARGE -> TABLE_REBUILD
                   (empty in @Tables = this rule; an explicit value overrides it and is reported); RB-01 preview of
                   features that block a table rebuild
              0.3  tables as a text parameter @Tables (one line per table: schema.table | column | size | method) and
                   the retention years / ExportParallelism as scalar parameters; no table-variable INSERT to edit
   Requires : schema ret v0.6.1 (deploy/01..05 + 08), opsi B objects optional (ExportParallelism)
   Scope    : tables with their OWN retention column (ParentTableConfigId NULL, no ret.RetentionParentKey rows).
              Header + one child: config/12_insert_header_child_config.sql.
              Header + several children (also deeper levels): config/13_insert_header_multi_child_config.sql.
              The 31 phase-1 tables: config/10_insert_retention_config.sql.

   WHAT IT DOES (re-runnable)
     1. Checks every listed table with the rules of usp_BeginTable, so problems show before a run:
          V-01 table exists                     V-02 retention column exists
          V-03 column type date / datetime / datetime2 / smalldatetime
          V-04 no NULL in the column (counted only when the column is nullable)
          V-05 retention years >= 1             V-06 BlobPath lower case, no slash, unique
          V-08 Parquet: no sql_variant / CLR column, column names unique after renaming (D-6)
          plus: method, size category, ExportParallelism 1..16, the table is not configured as a child,
          header of child tables: retention years must stay equal to the children (DBR-20).
     2. SizeCategory from the used space when NULL: SMALL <= 500 MB, MEDIUM <= 5 GB, LARGE > 5 GB.
        InitialCutoffMethod when NULL: SMALL / MEDIUM -> BATCH_DELETE, LARGE -> TABLE_REBUILD.
        TABLE_REBUILD: the features that make usp_TableRebuildPrepare refuse the rebuild (RB-01, ERR-RBD-04)
        are listed in the column RebuildBlockers (warning only; the table is still registered).
     3. New table   -> INSERT (status row PENDING is created by trigger trg_RetentionConfig_AfterInsert).
        Registered  -> UPDATE of column, years, BlobPath, method, size, IsActive, ExportParallelism, only while
                       the Initial Cut-off status is PENDING and no archive file exists; otherwise not changed.
     @Apply = 0 (default): preview only, nothing is changed. @Apply = 1: one transaction, all or nothing
     for the rows without problem.

   NOTES
     - LARGE tables need a DowntimeReference at run time and run only after every active SMALL / MEDIUM table
       is COMPLETED (BR-16).
     - Information column HasDateIndex: without an index whose first column is the retention column every
       batch delete scans the table (recommended for MEDIUM / LARGE).
   ===================================================================================== */

SET NOCOUNT ON;
SET XACT_ABORT ON;

/* -------------------------------------------------------------------------------------
   PARAMETERS - fill in here only (nothing below this block needs to be changed)
   ------------------------------------------------------------------------------------- */
DECLARE @Apply             BIT      = 0;        -- 0 = preview, 1 = insert / update
DECLARE @IsActive          BIT      = 1;        -- IsActive of the tables (0 = registered but not processed)
DECLARE @DefaultSchema     SYSNAME  = N'bos';   -- schema for a table written without schema
DECLARE @DwhYears          SMALLINT = 3;        -- retention in the DWH (years)
DECLARE @BlobYears         SMALLINT = 5;        -- retention of the Parquet archive after the DWH period (years)
DECLARE @LogYears          SMALLINT = 3;        -- retention of the logs (years)
DECLARE @ExportParallelism TINYINT  = NULL;     -- opsi B: 1..16; NULL = global value

-- TABLES: one line per table, fields separated by |
--     schema.table | retention column [| size] [| method]
--   size   : SMALL / MEDIUM / LARGE, empty = from the used space (SMALL <= 500 MB, MEDIUM <= 5 GB, LARGE > 5 GB)
--   method : BATCH_DELETE / TABLE_REBUILD, empty = by size (SMALL / MEDIUM -> BATCH_DELETE, LARGE -> TABLE_REBUILD)
--   Empty lines and lines starting with -- are ignored.
DECLARE @Tables NVARCHAR(MAX) = N'
bos.Table1 | DateColumn
-- bos.Table2 | TransDate | MEDIUM
-- bos.Table3 | dtmDate   |        | BATCH_DELETE
';

/* =====================================================================================
   Do not change below this line
   ===================================================================================== */

/* -------------------------------------------------------------------------------------
   P. Read @Tables into @List
   ------------------------------------------------------------------------------------- */
DECLARE @List TABLE
(
    SchemaName          SYSNAME         NOT NULL,
    TableName           SYSNAME         NOT NULL,
    RetentionColumn     SYSNAME         NOT NULL,
    SizeCategory        VARCHAR(10)     NULL,
    InitialCutoffMethod VARCHAR(20)     NULL,
    DwhRetentionYears   SMALLINT        NOT NULL,
    BlobRetentionYears  SMALLINT        NOT NULL,
    LogRetentionYears   SMALLINT        NOT NULL,
    BlobPath            NVARCHAR(400)   NULL,                               -- NULL = lower-case <schema>.<table> (MD-07)
    ExportParallelism   TINYINT         NULL,
    PRIMARY KEY (SchemaName, TableName)
);

IF CHARINDEX(N'\', @Tables) > 0 OR CHARINDEX(N'"', @Tables) > 0
BEGIN
    ;THROW 50973, N'@Tables: the characters \ and " are not allowed.', 1;
END;

DECLARE @Line TABLE (LineNr INT PRIMARY KEY, Txt NVARCHAR(4000));
INSERT INTO @Line (LineNr, Txt)
SELECT CAST([key] AS INT) + 1, LTRIM(RTRIM(value))
FROM OPENJSON(N'["' + REPLACE(STRING_ESCAPE(REPLACE(REPLACE(@Tables, CHAR(13), N''), CHAR(9), N' '), 'json'), N'\n', N'","') + N'"]');
DELETE FROM @Line WHERE Txt = N'' OR Txt LIKE N'--%';

DECLARE @Parsed TABLE (LineNr INT PRIMARY KEY, Txt NVARCHAR(4000), NFld INT, F1 NVARCHAR(400), F2 NVARCHAR(400), F3 NVARCHAR(400), F4 NVARCHAR(400));
INSERT INTO @Parsed (LineNr, Txt, NFld, F1, F2, F3, F4)
SELECT l.LineNr, l.Txt, MAX(f.FldNo),
       MAX(CASE f.FldNo WHEN 1 THEN f.Val END), MAX(CASE f.FldNo WHEN 2 THEN f.Val END),
       MAX(CASE f.FldNo WHEN 3 THEN f.Val END), MAX(CASE f.FldNo WHEN 4 THEN f.Val END)
FROM @Line AS l
CROSS APPLY (SELECT CAST(j.[key] AS INT) + 1 AS FldNo, NULLIF(LTRIM(RTRIM(j.value)), N'') AS Val
             FROM OPENJSON(N'["' + REPLACE(STRING_ESCAPE(l.Txt, 'json'), N'|', N'","') + N'"]') AS j) AS f
GROUP BY l.LineNr, l.Txt;

DECLARE @ParseErr NVARCHAR(MAX) =
(
    SELECT STRING_AGG(CONVERT(NVARCHAR(MAX), CONCAT(N'line ', LineNr, N' "', Txt, N'": ', Err)), NCHAR(10))
    FROM (SELECT LineNr, Txt,
                 CASE WHEN NFld > 4                                    THEN N'more than 4 fields'
                      WHEN F1 IS NULL OR F2 IS NULL                    THEN N'table and retention column are required'
                      WHEN PARSENAME(F1, 1) IS NULL OR PARSENAME(F1, 3) IS NOT NULL THEN N'table name not valid (schema.table)'
                      WHEN F3 IS NOT NULL AND UPPER(F3) NOT IN (N'SMALL', N'MEDIUM', N'LARGE') THEN N'size must be SMALL / MEDIUM / LARGE or empty'
                      WHEN F4 IS NOT NULL AND UPPER(F4) NOT IN (N'BATCH_DELETE', N'TABLE_REBUILD') THEN N'method must be BATCH_DELETE / TABLE_REBUILD or empty'
                 END AS Err
          FROM @Parsed) AS x
    WHERE Err IS NOT NULL
);
IF @ParseErr IS NOT NULL
BEGIN
    SET @ParseErr = LEFT(N'@Tables: ' + NCHAR(10) + @ParseErr, 2000);
    THROW 50974, @ParseErr, 1;
END;

SELECT @ParseErr =
       STRING_AGG(CONVERT(NVARCHAR(MAX), CONCAT(SchemaName, N'.', TableName, N' (lines ', Lines, N')')), N', ')
FROM (SELECT ISNULL(PARSENAME(F1, 2), @DefaultSchema) AS SchemaName, PARSENAME(F1, 1) AS TableName,
             STRING_AGG(CONVERT(NVARCHAR(20), LineNr), N',') AS Lines
      FROM @Parsed
      GROUP BY ISNULL(PARSENAME(F1, 2), @DefaultSchema), PARSENAME(F1, 1)
      HAVING COUNT(*) > 1) AS d;
IF @ParseErr IS NOT NULL
BEGIN
    SET @ParseErr = LEFT(N'@Tables: table listed more than once: ' + @ParseErr, 2000);
    THROW 50975, @ParseErr, 1;
END;

IF NOT EXISTS (SELECT 1 FROM @Parsed)
BEGIN
    ;THROW 50976, N'@Tables: no table listed.', 1;
END;

INSERT INTO @List (SchemaName, TableName, RetentionColumn, SizeCategory, InitialCutoffMethod,
                   DwhRetentionYears, BlobRetentionYears, LogRetentionYears, BlobPath, ExportParallelism)
SELECT ISNULL(PARSENAME(F1, 2), @DefaultSchema), PARSENAME(F1, 1), PARSENAME(F2, 1), UPPER(F3), UPPER(F4),
       @DwhYears, @BlobYears, @LogYears, NULL, @ExportParallelism
FROM @Parsed;

/* -------------------------------------------------------------------------------------
   0. Prerequisites
   ------------------------------------------------------------------------------------- */
IF OBJECT_ID(N'ret.RetentionConfig', N'U') IS NULL OR COL_LENGTH(N'ret.RetentionConfig', N'LogRetentionYears') IS NULL
BEGIN
    ;THROW 50971, N'Schema ret v0.6 not found. Deploy deploy/01..05 first.', 1;
END;
IF OBJECT_ID(N'ret.fn_ParquetColumnName', N'FN') IS NULL
BEGIN
    ;THROW 50972, N'ret.fn_ParquetColumnName not found. Deploy deploy/08_patch_v0.6.1_parquet_column_names.sql first.', 1;
END;

DECLARE @HasExportPar BIT = CASE WHEN COL_LENGTH(N'ret.RetentionConfig', N'ExportParallelism') IS NULL THEN 0 ELSE 1 END;

/* -------------------------------------------------------------------------------------
   1. Checks
   ------------------------------------------------------------------------------------- */
IF OBJECT_ID(N'tempdb..#Chk') IS NOT NULL DROP TABLE #Chk;
CREATE TABLE #Chk
(
    SchemaName SYSNAME, TableName SYSNAME, RetentionColumn SYSNAME, InitialCutoffMethod VARCHAR(20) NULL,
    MethodSource VARCHAR(10) NULL, RebuildBlockers NVARCHAR(MAX) NULL,
    DwhRetentionYears SMALLINT, BlobRetentionYears SMALLINT, LogRetentionYears SMALLINT, ExportParallelism TINYINT NULL,
    ObjectId INT NULL, ColumnType SYSNAME NULL, ColumnNullable BIT NULL, HasDateIndex BIT NULL,
    UsedSpaceMB DECIMAL(18, 2) NULL, SizeCategory VARCHAR(10) NULL, BlobPath NVARCHAR(400), NullDates BIGINT NULL,
    BadTypes NVARCHAR(MAX) NULL, DupParquetNames NVARCHAR(MAX) NULL,
    ExistingConfigId INT NULL, ExistingParentId INT NULL, ExistingStatus VARCHAR(10) NULL,
    HasArchiveFiles BIT NOT NULL DEFAULT (0), ChildYearsMismatch NVARCHAR(400) NULL, Problem NVARCHAR(400) NULL
);

INSERT INTO #Chk (SchemaName, TableName, RetentionColumn, InitialCutoffMethod, MethodSource, DwhRetentionYears, BlobRetentionYears,
                  LogRetentionYears, ExportParallelism, ObjectId, ColumnType, ColumnNullable, UsedSpaceMB, SizeCategory, BlobPath)
SELECT l.SchemaName, l.TableName, l.RetentionColumn,
       ISNULL(l.InitialCutoffMethod, CASE cat.SizeCategory WHEN 'LARGE' THEN 'TABLE_REBUILD'
                                                           WHEN 'SMALL' THEN 'BATCH_DELETE' WHEN 'MEDIUM' THEN 'BATCH_DELETE' END),
       CASE WHEN l.InitialCutoffMethod IS NULL THEN 'BY_SIZE' ELSE 'MANUAL' END,
       l.DwhRetentionYears, l.BlobRetentionYears, l.LogRetentionYears, l.ExportParallelism,
       o.object_id, TYPE_NAME(c.system_type_id), c.is_nullable,
       CAST(sz.UsedPages * 8 / 1024.0 AS DECIMAL(18, 2)),
       cat.SizeCategory,
       ISNULL(l.BlobPath, LOWER(l.SchemaName + N'.' + l.TableName))
FROM @List AS l
LEFT JOIN sys.tables AS o ON o.object_id = OBJECT_ID(QUOTENAME(l.SchemaName) + N'.' + QUOTENAME(l.TableName))
LEFT JOIN sys.columns AS c ON c.object_id = o.object_id AND c.name COLLATE DATABASE_DEFAULT = l.RetentionColumn
-- catalog views instead of sys.dm_db_partition_stats: no VIEW DATABASE PERFORMANCE STATE permission needed
OUTER APPLY (SELECT ISNULL(SUM(CONVERT(BIGINT, au.used_pages)), 0) AS UsedPages
             FROM sys.partitions AS p
             JOIN sys.allocation_units AS au
               ON au.container_id = CASE WHEN au.type IN (1, 3) THEN p.hobt_id ELSE p.partition_id END
             WHERE p.object_id = o.object_id) AS sz
CROSS APPLY (SELECT ISNULL(l.SizeCategory, CASE WHEN o.object_id IS NULL THEN NULL
                                                WHEN sz.UsedPages * 8 / 1024.0 <= 500  THEN 'SMALL'
                                                WHEN sz.UsedPages * 8 / 1024.0 <= 5120 THEN 'MEDIUM' ELSE 'LARGE' END) AS SizeCategory) AS cat;

-- RB-01 preview for TABLE_REBUILD (same list as ret.usp_TableRebuildPrepare; the run refuses with ERR-RBD-04)
UPDATE k
   SET RebuildBlockers = (
        SELECT STRING_AGG(CONVERT(NVARCHAR(MAX), x.Reason) COLLATE DATABASE_DEFAULT, N'; ')
        FROM (
            SELECT CONCAT(N'referenced by foreign key ', QUOTENAME(fk.name COLLATE DATABASE_DEFAULT), N' of ',
                          QUOTENAME(OBJECT_SCHEMA_NAME(fk.parent_object_id)), N'.', QUOTENAME(OBJECT_NAME(fk.parent_object_id))) AS Reason
            FROM sys.foreign_keys AS fk WHERE fk.referenced_object_id = k.ObjectId
            UNION ALL
            SELECT CONCAT(N'referenced by schema-bound module ', QUOTENAME(OBJECT_SCHEMA_NAME(m.object_id)), N'.', QUOTENAME(OBJECT_NAME(m.object_id)))
            FROM sys.sql_expression_dependencies AS d JOIN sys.sql_modules AS m ON m.object_id = d.referencing_id
            WHERE d.referenced_id = k.ObjectId AND m.is_schema_bound = 1
            UNION ALL
            SELECT N'system-versioned temporal or history table' FROM sys.tables AS t WHERE t.object_id = k.ObjectId AND t.temporal_type <> 0
            UNION ALL
            SELECT N'memory-optimized table' FROM sys.tables AS t WHERE t.object_id = k.ObjectId AND t.is_memory_optimized = 1
            UNION ALL
            SELECT N'graph table' FROM sys.tables AS t WHERE t.object_id = k.ObjectId AND (t.is_node = 1 OR t.is_edge = 1)
            UNION ALL
            SELECT N'ledger table' FROM sys.tables AS t WHERE t.object_id = k.ObjectId AND t.ledger_type <> 0
            UNION ALL
            SELECT N'tracked by change data capture' FROM sys.tables AS t WHERE t.object_id = k.ObjectId AND t.is_tracked_by_cdc = 1
            UNION ALL
            SELECT N'change tracking enabled' FROM sys.change_tracking_tables AS ct WHERE ct.object_id = k.ObjectId
            UNION ALL
            SELECT N'replicated table' FROM sys.tables AS t WHERE t.object_id = k.ObjectId AND (t.is_replicated = 1 OR t.is_merge_published = 1)
            UNION ALL
            SELECT DISTINCT N'partitioned table' FROM sys.indexes AS i JOIN sys.data_spaces AS ds ON ds.data_space_id = i.data_space_id
            WHERE i.object_id = k.ObjectId AND ds.type = 'PS'
            UNION ALL
            SELECT CONCAT(N'rowversion column ', QUOTENAME(c.name COLLATE DATABASE_DEFAULT)) FROM sys.columns AS c
            WHERE c.object_id = k.ObjectId AND TYPE_NAME(c.system_type_id) = 'timestamp'
            UNION ALL
            SELECT CONCAT(N'GENERATED ALWAYS column ', QUOTENAME(c.name COLLATE DATABASE_DEFAULT)) FROM sys.columns AS c
            WHERE c.object_id = k.ObjectId AND c.generated_always_type <> 0
            UNION ALL
            SELECT CONCAT(N'sparse column or column set ', QUOTENAME(c.name COLLATE DATABASE_DEFAULT)) FROM sys.columns AS c
            WHERE c.object_id = k.ObjectId AND (c.is_sparse = 1 OR c.is_column_set = 1)
            UNION ALL
            SELECT CONCAT(N'masked column ', QUOTENAME(c.name COLLATE DATABASE_DEFAULT)) FROM sys.columns AS c
            WHERE c.object_id = k.ObjectId AND c.is_masked = 1
            UNION ALL
            SELECT CONCAT(N'encrypted column ', QUOTENAME(c.name COLLATE DATABASE_DEFAULT)) FROM sys.columns AS c
            WHERE c.object_id = k.ObjectId AND c.encryption_type IS NOT NULL
            UNION ALL
            SELECT CONCAT(N'typed xml column ', QUOTENAME(c.name COLLATE DATABASE_DEFAULT)) FROM sys.columns AS c
            WHERE c.object_id = k.ObjectId AND c.xml_collection_id <> 0
            UNION ALL
            SELECT CONCAT(N'index type ', i.type_desc COLLATE DATABASE_DEFAULT, N' ', QUOTENAME(i.name COLLATE DATABASE_DEFAULT)) FROM sys.indexes AS i
            WHERE i.object_id = k.ObjectId AND i.type NOT IN (0, 1, 2)
            UNION ALL
            SELECT N'full-text index' FROM sys.fulltext_indexes AS f WHERE f.object_id = k.ObjectId
            UNION ALL
            SELECT CONCAT(N'trigger without readable definition ', QUOTENAME(tr.name COLLATE DATABASE_DEFAULT))
            FROM sys.triggers AS tr LEFT JOIN sys.sql_modules AS m ON m.object_id = tr.object_id
            WHERE tr.parent_id = k.ObjectId AND m.definition COLLATE DATABASE_DEFAULT IS NULL
            UNION ALL
            SELECT CONCAT(N'NOT FOR REPLICATION constraint ', QUOTENAME(ck.name COLLATE DATABASE_DEFAULT)) FROM sys.check_constraints AS ck
            WHERE ck.parent_object_id = k.ObjectId AND ck.is_not_for_replication = 1
            UNION ALL
            SELECT CONCAT(N'NOT FOR REPLICATION constraint ', QUOTENAME(fk.name COLLATE DATABASE_DEFAULT)) FROM sys.foreign_keys AS fk
            WHERE fk.parent_object_id = k.ObjectId AND fk.is_not_for_replication = 1
        ) AS x)
  FROM #Chk AS k
 WHERE k.ObjectId IS NOT NULL AND k.InitialCutoffMethod = 'TABLE_REBUILD';

-- index with the retention column as first key column (information)
UPDATE k
   SET HasDateIndex = CASE WHEN EXISTS (SELECT 1 FROM sys.index_columns AS ic
                                        JOIN sys.columns AS c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
                                        WHERE ic.object_id = k.ObjectId AND ic.key_ordinal = 1
                                          AND c.name COLLATE DATABASE_DEFAULT = k.RetentionColumn) THEN 1 ELSE 0 END
  FROM #Chk AS k
 WHERE k.ObjectId IS NOT NULL;

-- V-08 column types Parquet cannot hold
UPDATE k
   SET BadTypes = (SELECT STRING_AGG(CONVERT(NVARCHAR(MAX), CONCAT(QUOTENAME(c.name COLLATE DATABASE_DEFAULT), N' (',
                                     t.name COLLATE DATABASE_DEFAULT, N')')) COLLATE DATABASE_DEFAULT, N', ')
                   FROM sys.columns AS c JOIN sys.types AS t ON t.user_type_id = c.user_type_id
                   WHERE c.object_id = k.ObjectId AND (TYPE_NAME(c.system_type_id) = 'sql_variant' OR t.is_assembly_type = 1)),
       DupParquetNames = (SELECT STRING_AGG(CONVERT(NVARCHAR(MAX), QUOTENAME(d.ParquetColumn)) COLLATE DATABASE_DEFAULT, N', ')
                          FROM (SELECT ISNULL(ret.fn_ParquetColumnName(c.name), CONCAT(N'column_', c.column_id)) COLLATE Latin1_General_CI_AS AS ParquetColumn
                                FROM sys.columns AS c
                                WHERE c.object_id = k.ObjectId
                                GROUP BY ISNULL(ret.fn_ParquetColumnName(c.name), CONCAT(N'column_', c.column_id)) COLLATE Latin1_General_CI_AS
                                HAVING COUNT(*) > 1) AS d)
  FROM #Chk AS k
 WHERE k.ObjectId IS NOT NULL;

-- existing configuration
UPDATE k
   SET ExistingConfigId = rc.TableConfigId,
       ExistingParentId = rc.ParentTableConfigId,
       ExistingStatus   = s.InitialCutoffStatus,
       HasArchiveFiles  = CASE WHEN EXISTS (SELECT 1 FROM ret.RetentionArchiveDate AS a
                                            WHERE a.TableConfigId = rc.TableConfigId AND a.ExportStatus <> 'REMOVED') THEN 1 ELSE 0 END,
       ChildYearsMismatch = (SELECT STRING_AGG(CONVERT(NVARCHAR(MAX), CONCAT(ch.SchemaName, N'.', ch.TableName, N' (', ch.DwhRetentionYears,
                                               N' + ', ch.BlobRetentionYears, N')')), N', ')
                             FROM ret.RetentionConfig AS ch
                             WHERE ch.ParentTableConfigId = rc.TableConfigId
                               AND (ch.DwhRetentionYears <> k.DwhRetentionYears OR ch.BlobRetentionYears <> k.BlobRetentionYears))
  FROM #Chk AS k
  JOIN ret.RetentionConfig AS rc ON rc.SchemaName = k.SchemaName AND rc.TableName = k.TableName
  LEFT JOIN ret.RetentionTableStatus AS s ON s.TableConfigId = rc.TableConfigId;

-- V-04 NULL count, only for valid nullable columns
DECLARE @s SYSNAME, @t SYSNAME, @col SYSNAME, @n BIGINT, @sql NVARCHAR(MAX);
DECLARE cur CURSOR LOCAL FAST_FORWARD FOR
    SELECT SchemaName, TableName, RetentionColumn FROM #Chk
    WHERE ObjectId IS NOT NULL AND ColumnNullable = 1 AND ColumnType IN (N'date', N'datetime', N'datetime2', N'smalldatetime');
OPEN cur;
FETCH NEXT FROM cur INTO @s, @t, @col;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @sql = N'SELECT @n = COUNT_BIG(*) FROM ' + QUOTENAME(@s) + N'.' + QUOTENAME(@t) + N' WHERE ' + QUOTENAME(@col) + N' IS NULL;';
    EXEC sp_executesql @sql, N'@n BIGINT OUTPUT', @n = @n OUTPUT;
    UPDATE #Chk SET NullDates = @n WHERE SchemaName = @s AND TableName = @t;
    FETCH NEXT FROM cur INTO @s, @t, @col;
END;
CLOSE cur; DEALLOCATE cur;

UPDATE k
   SET Problem = CASE
        WHEN k.ObjectId IS NULL THEN N'V-01: table not found'
        WHEN k.ColumnType IS NULL THEN N'V-02: retention column not found'
        WHEN k.ColumnType NOT IN (N'date', N'datetime', N'datetime2', N'smalldatetime')
             THEN N'V-03: retention column type ' + k.ColumnType + N' (must be date / datetime / datetime2 / smalldatetime)'
        WHEN k.NullDates > 0 THEN N'V-04: ' + CONVERT(NVARCHAR(20), k.NullDates) + N' NULL values in the retention column'
        WHEN NOT (k.DwhRetentionYears >= 1 AND k.BlobRetentionYears >= 1 AND k.LogRetentionYears >= 1)
             THEN N'V-05: DWH, archive and log retention must each be >= 1 year'
        WHEN k.BlobPath COLLATE Latin1_General_100_BIN2 <> LOWER(k.BlobPath) COLLATE Latin1_General_100_BIN2
             OR CHARINDEX(N'/', k.BlobPath) > 0 OR CHARINDEX(N'\', k.BlobPath) > 0 OR LEN(k.BlobPath) = 0
             THEN N'V-06: BlobPath must be lower case without slash'
        WHEN EXISTS (SELECT 1 FROM ret.RetentionConfig AS rc
                     WHERE rc.BlobPath = k.BlobPath AND NOT (rc.SchemaName = k.SchemaName AND rc.TableName = k.TableName))
          OR EXISTS (SELECT 1 FROM #Chk AS o
                     WHERE o.BlobPath = k.BlobPath AND NOT (o.SchemaName = k.SchemaName AND o.TableName = k.TableName))
             THEN N'V-06: BlobPath ' + k.BlobPath + N' already used by another table'
        WHEN k.BadTypes IS NOT NULL THEN LEFT(N'V-08: column types not supported for Parquet: ' + k.BadTypes, 400)
        WHEN k.DupParquetNames IS NOT NULL THEN LEFT(N'V-08: Parquet column names not unique after renaming: ' + k.DupParquetNames, 400)
        WHEN ISNULL(k.InitialCutoffMethod, '') NOT IN ('BATCH_DELETE', 'TABLE_REBUILD') THEN N'Invalid InitialCutoffMethod'
        WHEN k.SizeCategory NOT IN ('SMALL', 'MEDIUM', 'LARGE') THEN N'Invalid SizeCategory'
        WHEN k.ExportParallelism IS NOT NULL AND @HasExportPar = 0 THEN N'ExportParallelism given but opsi B column not deployed'
        WHEN k.ExportParallelism IS NOT NULL AND k.ExportParallelism NOT BETWEEN 1 AND 16 THEN N'ExportParallelism must be 1..16'
        WHEN k.ExistingParentId IS NOT NULL
             THEN N'Registered as CHILD table (TableConfigId ' + CONVERT(NVARCHAR(10), k.ExistingConfigId)
                  + N') - not changed; use test/93_insert_header_child_config.sql'
        WHEN k.ChildYearsMismatch IS NOT NULL
             THEN LEFT(N'DBR-20: header of child tables with other retention years: ' + k.ChildYearsMismatch, 400)
        WHEN k.ExistingConfigId IS NOT NULL AND (ISNULL(k.ExistingStatus, 'PENDING') <> 'PENDING' OR k.HasArchiveFiles = 1)
             THEN N'Already registered and archiving started (status ' + ISNULL(k.ExistingStatus, N'?')
                  + N') - not changed; reset with test/91_reset_table_for_retest.sql'
        END
  FROM #Chk AS k;

SELECT k.SchemaName, k.TableName, k.RetentionColumn, k.ColumnType, k.UsedSpaceMB, k.SizeCategory, k.InitialCutoffMethod,
       k.MethodSource, k.RebuildBlockers,
       k.DwhRetentionYears, k.BlobRetentionYears, k.LogRetentionYears, k.BlobPath, k.ExportParallelism,
       k.NullDates, k.HasDateIndex, k.ExistingConfigId, k.ExistingStatus,
       CASE WHEN k.Problem IS NOT NULL THEN N'NOT APPLIED: ' + k.Problem
            WHEN k.ExistingConfigId IS NULL THEN N'INSERT'
            ELSE N'UPDATE (status PENDING, no archive file)' END AS Action,
       CASE WHEN k.SizeCategory = 'LARGE' THEN N'LARGE: needs DowntimeReference; runs after all SMALL / MEDIUM are COMPLETED. ' ELSE N'' END
       + CASE WHEN k.HasDateIndex = 0 AND k.SizeCategory IN ('MEDIUM', 'LARGE') THEN N'No index on the retention column. ' ELSE N'' END
       + CASE WHEN k.MethodSource = 'MANUAL'
                   AND k.InitialCutoffMethod <> CASE k.SizeCategory WHEN 'LARGE' THEN 'TABLE_REBUILD' ELSE 'BATCH_DELETE' END
              THEN N'Method set manually, differs from the size rule. ' ELSE N'' END
       + CASE WHEN k.RebuildBlockers IS NOT NULL
              THEN N'TABLE_REBUILD will be refused (RB-01, ERR-RBD-04): see RebuildBlockers; set InitialCutoffMethod = ''BATCH_DELETE'' for this table or remove the blocker. '
              ELSE N'' END AS Note
FROM #Chk AS k
ORDER BY k.SchemaName, k.TableName;

/* -------------------------------------------------------------------------------------
   2. Apply
   ------------------------------------------------------------------------------------- */
IF @Apply = 1
BEGIN
    BEGIN TRANSACTION;

    INSERT INTO ret.RetentionConfig
        (SchemaName, TableName, RetentionColumn, ParentTableConfigId, DwhRetentionYears, BlobRetentionYears, LogRetentionYears,
         BlobPath, InitialCutoffMethod, IsActive, SizeCategory)
    SELECT k.SchemaName, k.TableName, k.RetentionColumn, NULL, k.DwhRetentionYears, k.BlobRetentionYears, k.LogRetentionYears,
           k.BlobPath, k.InitialCutoffMethod, @IsActive, k.SizeCategory
    FROM #Chk AS k
    WHERE k.Problem IS NULL AND k.ExistingConfigId IS NULL;

    UPDATE rc
       SET RetentionColumn = k.RetentionColumn, DwhRetentionYears = k.DwhRetentionYears, BlobRetentionYears = k.BlobRetentionYears,
           LogRetentionYears = k.LogRetentionYears, BlobPath = k.BlobPath, InitialCutoffMethod = k.InitialCutoffMethod,
           SizeCategory = k.SizeCategory, IsActive = @IsActive,
           ModifiedBy = ORIGINAL_LOGIN(), ModifiedAt = DATEADD(HOUR, 7, SYSUTCDATETIME())
      FROM ret.RetentionConfig AS rc
      JOIN #Chk AS k ON k.ExistingConfigId = rc.TableConfigId
     WHERE k.Problem IS NULL;

    -- opsi B: per-table export parallelism (NULL = global value)
    IF @HasExportPar = 1
        EXEC sp_executesql N'UPDATE rc SET ExportParallelism = k.ExportParallelism
                             FROM ret.RetentionConfig AS rc
                             JOIN #Chk AS k ON k.SchemaName = rc.SchemaName AND k.TableName = rc.TableName
                             WHERE k.Problem IS NULL;';

    COMMIT TRANSACTION;

    SELECT rc.TableConfigId, rc.SchemaName, rc.TableName, rc.RetentionColumn, rc.SizeCategory, rc.InitialCutoffMethod,
           rc.DwhRetentionYears, rc.BlobRetentionYears, rc.LogRetentionYears, rc.BlobPath, rc.IsActive, s.InitialCutoffStatus
    FROM ret.RetentionConfig AS rc
    JOIN #Chk AS k ON k.SchemaName = rc.SchemaName AND k.TableName = rc.TableName
    LEFT JOIN ret.RetentionTableStatus AS s ON s.TableConfigId = rc.TableConfigId
    WHERE k.Problem IS NULL
    ORDER BY rc.TableConfigId;

    -- TableConfigIdList for the ADF parameter of PL_RETB_01 (Initial Cut-off), e.g. "36,41"
    SELECT STRING_AGG(CONVERT(NVARCHAR(MAX), rc.TableConfigId), N',') WITHIN GROUP (ORDER BY rc.TableConfigId) AS TableConfigIdList
    FROM ret.RetentionConfig AS rc
    JOIN #Chk AS k ON k.SchemaName = rc.SchemaName AND k.TableName = rc.TableName
    WHERE k.Problem IS NULL;
END
ELSE
    SELECT N'Preview only (@Apply = 0). Nothing changed. Check the Action column, then set @Apply = 1.' AS Result;

DROP TABLE #Chk;
GO
