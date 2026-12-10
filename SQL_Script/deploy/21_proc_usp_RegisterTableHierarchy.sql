/* =====================================================================================
   DWH Data Retention and Archiving - procedure ret.usp_RegisterTableHierarchy
   -------------------------------------------------------------------------------------
   Script   : SQL_Script/deploy/21_proc_usp_RegisterTableHierarchy.sql   Version 0.1 (DRAFT - not executed against any database)
   Date     : 10 December 2026
   Requires : SQL v0.7.2-opsiB (deploy/01..05 + 08 + 20). Deploy AFTER deploy/20. Re-runnable (CREATE OR ALTER).
   Purpose  : registers one header (root) and any number of child tables below it, also deeper levels (Model X, D-10),
              in ONE call. Same logic and checks as config/13_insert_header_multi_child_config.sql v0.2, as a procedure:
              the user only passes parameters (template: config/14_exec_register_table_hierarchy.sql).

   PARAMETERS
     @HeaderTable       schema.table of the header (root), e.g. N'bos.TabelA'. Without schema: @DefaultSchema.
                        May be a table that is already registered (also a child: the new tables go one level deeper).
     @HeaderDateColumn  date column of the header. Required only when the header is not registered yet.
     @ChildTables       one line per child, fields separated by |
                            schema.child | child key columns | parent key columns [| parent table] [| size] [| method]
                        key columns : comma list, same order on both sides (composite key: DocNo,Branch | DocNo,Branch)
                        parent table: empty = the header; otherwise a child of this list or a registered table
                                      (schema.table, or table only = schema of the child)
                        size        : SMALL / MEDIUM / LARGE, empty = from the used space
                        method      : BATCH_DELETE / TABLE_REBUILD, empty = by size (SMALL / MEDIUM BATCH_DELETE, LARGE TABLE_REBUILD)
                        A child without schema gets the header schema. Empty lines and lines starting with -- are
                        ignored. The characters \ and " are not allowed.
     @Apply             0 (default) = preview: inserted, checked and ROLLED BACK. 1 = COMMIT when there is no ERROR.
     @IsActive          1 (default); 0 = registered but not processed (MD-05)
     @DwhYears / @BlobYears / @LogYears   3 / 5 / 3; ignored when the header is registered (its years are used, DBR-20)
     @HeaderSize / @HeaderMethod          NULL = by used space / by size
     @DefaultSchema     N'bos'
     @TableConfigIdList OUTPUT: TableConfigIds of the whole chain, deepest level first (only after a COMMIT)

   RESULT SETS  1. tables with action   2. issues (ERROR / WARNING / INFO)   3. after COMMIT: chain with join keys and
                TableConfigIdList_DeepestFirst; otherwise one row with the result.
   RETURN       0 = no ERROR, 1 = ERROR (nothing stays in the database).
   NOTES        Must not be called inside an open transaction (the preview uses ROLLBACK).
                Tables already registered are not changed (registered child: reported and skipped).
                Needs INSERT on ret.RetentionConfig / ret.RetentionParentKey (caller's rights): for the
                configuration team, not for the ADF identity.

   EXAMPLE      A parent of B and C, B parent of D, D parent of E:
                EXEC ret.usp_RegisterTableHierarchy
                     @HeaderTable      = N'bos.TabelA',
                     @HeaderDateColumn = N'dtmDate',
                     @ChildTables      = N'
                         bos.TabelB | AId        | AId
                         bos.TabelC | AId        | AId
                         bos.TabelD | BId        | BId        | bos.TabelB
                         bos.TabelE | DId,SeqNo  | DId,SeqNo  | bos.TabelD',
                     @Apply            = 0;
   ===================================================================================== */
CREATE OR ALTER PROCEDURE ret.usp_RegisterTableHierarchy
    @HeaderTable        NVARCHAR(300),
    @HeaderDateColumn   SYSNAME        = NULL,
    @ChildTables        NVARCHAR(MAX),
    @Apply              BIT            = 0,
    @IsActive           BIT            = 1,
    @DwhYears           SMALLINT       = 3,
    @BlobYears          SMALLINT       = 5,
    @LogYears           SMALLINT       = 3,
    @HeaderSize         VARCHAR(10)    = NULL,
    @HeaderMethod       VARCHAR(20)    = NULL,
    @DefaultSchema      SYSNAME        = N'bos',
    @TableConfigIdList  NVARCHAR(MAX)  = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    SET @TableConfigIdList = NULL;

    IF @@TRANCOUNT > 0
    BEGIN
        ;THROW 51307, N'ret.usp_RegisterTableHierarchy must not be called inside an open transaction.', 1;
    END;
    IF @Apply IS NULL OR @IsActive IS NULL
    BEGIN
        ;THROW 51308, N'@Apply and @IsActive must be 0 or 1.', 1;
    END;
    IF PARSENAME(@HeaderTable, 1) IS NULL OR PARSENAME(@HeaderTable, 3) IS NOT NULL
    BEGIN
        ;THROW 51309, N'@HeaderTable must be schema.table (e.g. N''bos.TabelA'').', 1;
    END;
    IF @HeaderSize IS NOT NULL AND UPPER(@HeaderSize) NOT IN ('SMALL', 'MEDIUM', 'LARGE')
    BEGIN
        ;THROW 51310, N'@HeaderSize must be SMALL / MEDIUM / LARGE or NULL.', 1;
    END;
    IF @HeaderMethod IS NOT NULL AND UPPER(@HeaderMethod) NOT IN ('BATCH_DELETE', 'TABLE_REBUILD')
    BEGIN
        ;THROW 51311, N'@HeaderMethod must be BATCH_DELETE / TABLE_REBUILD or NULL.', 1;
    END;
    IF ISNULL(LTRIM(RTRIM(@ChildTables)), N'') = N''
    BEGIN
        ;THROW 51303, N'No child table in @ChildTables.', 1;
    END;

    DECLARE @HdrSchema     SYSNAME     = ISNULL(PARSENAME(@HeaderTable, 2), @DefaultSchema),
            @HdrTable      SYSNAME     = PARSENAME(@HeaderTable, 1),
            @HdrDateColumn SYSNAME     = PARSENAME(@HeaderDateColumn, 1),
            @HdrSize       VARCHAR(10) = UPPER(@HeaderSize),
            @HdrMethod     VARCHAR(20) = UPPER(@HeaderMethod);

    DECLARE @Children TABLE
    (
        Ord              INT IDENTITY(1, 1) PRIMARY KEY,
        ChdSchema        SYSNAME       NOT NULL,
        ChdTable         SYSNAME       NOT NULL,
        ChildKeyColumns  NVARCHAR(MAX) NOT NULL,
        ParentKeyColumns NVARCHAR(MAX) NOT NULL,
        ParentSchema     SYSNAME       NULL,                 -- NULL = header schema (header) / child schema (other parent)
        ParentTable      SYSNAME       NULL,                 -- NULL = header
        ChdSize          VARCHAR(10)   NULL,
        ChdMethod        VARCHAR(20)   NULL
    );

    IF CHARINDEX(N'\', @ChildTables) > 0 OR CHARINDEX(N'"', @ChildTables) > 0
    BEGIN
        ;THROW 51304, N'@ChildTables: the characters \ and " are not allowed.', 1;
    END;

    DECLARE @Line TABLE (LineNr INT PRIMARY KEY, Txt NVARCHAR(4000));
    INSERT INTO @Line (LineNr, Txt)
    SELECT CAST([key] AS INT) + 1, LTRIM(RTRIM(value))
    FROM OPENJSON(N'["' + REPLACE(STRING_ESCAPE(REPLACE(REPLACE(@ChildTables, CHAR(13), N''), CHAR(9), N' '), 'json'), N'\n', N'","') + N'"]');
    DELETE FROM @Line WHERE Txt = N'' OR Txt LIKE N'--%';

    DECLARE @Parsed TABLE (LineNr INT PRIMARY KEY, Txt NVARCHAR(4000), NFld INT, F1 NVARCHAR(400), F2 NVARCHAR(2000), F3 NVARCHAR(2000),
                           F4 NVARCHAR(400), F5 NVARCHAR(400), F6 NVARCHAR(400));
    INSERT INTO @Parsed (LineNr, Txt, NFld, F1, F2, F3, F4, F5, F6)
    SELECT l.LineNr, l.Txt, MAX(f.FldNo),
           MAX(CASE f.FldNo WHEN 1 THEN f.Val END),
           REPLACE(MAX(CASE f.FldNo WHEN 2 THEN f.Val END), N' ', N''), REPLACE(MAX(CASE f.FldNo WHEN 3 THEN f.Val END), N' ', N''),
           MAX(CASE f.FldNo WHEN 4 THEN f.Val END), MAX(CASE f.FldNo WHEN 5 THEN f.Val END), MAX(CASE f.FldNo WHEN 6 THEN f.Val END)
    FROM @Line AS l
    CROSS APPLY (SELECT CAST(j.[key] AS INT) + 1 AS FldNo, NULLIF(LTRIM(RTRIM(j.value)), N'') AS Val
                 FROM OPENJSON(N'["' + REPLACE(STRING_ESCAPE(l.Txt, 'json'), N'|', N'","') + N'"]') AS j) AS f
    GROUP BY l.LineNr, l.Txt;

    DECLARE @ParseErr NVARCHAR(MAX) =
    (
        SELECT STRING_AGG(CONVERT(NVARCHAR(MAX), CONCAT(N'line ', LineNr, N' "', Txt, N'": ', Err)), NCHAR(10))
        FROM (SELECT LineNr, Txt,
                     CASE WHEN NFld > 6                                    THEN N'more than 6 fields'
                          WHEN F1 IS NULL OR F2 IS NULL OR F3 IS NULL      THEN N'child table, child key columns and parent key columns are required'
                          WHEN PARSENAME(F1, 1) IS NULL OR PARSENAME(F1, 3) IS NOT NULL THEN N'child table name not valid (schema.table)'
                          WHEN F4 IS NOT NULL AND (PARSENAME(F4, 1) IS NULL OR PARSENAME(F4, 3) IS NOT NULL) THEN N'parent table name not valid (schema.table)'
                          WHEN (LEN(F2) - LEN(REPLACE(F2, N',', N''))) <> (LEN(F3) - LEN(REPLACE(F3, N',', N'')))
                                                                           THEN N'child and parent key lists have a different number of columns'
                          WHEN F5 IS NOT NULL AND UPPER(F5) NOT IN (N'SMALL', N'MEDIUM', N'LARGE') THEN N'size must be SMALL / MEDIUM / LARGE or empty'
                          WHEN F6 IS NOT NULL AND UPPER(F6) NOT IN (N'BATCH_DELETE', N'TABLE_REBUILD') THEN N'method must be BATCH_DELETE / TABLE_REBUILD or empty'
                     END AS Err
              FROM @Parsed) AS x
        WHERE Err IS NOT NULL
    );
    IF @ParseErr IS NOT NULL
    BEGIN
        SET @ParseErr = LEFT(N'@ChildTables: ' + NCHAR(10) + @ParseErr, 2000);
        THROW 51305, @ParseErr, 1;
    END;

    SELECT @ParseErr =
           STRING_AGG(CONVERT(NVARCHAR(MAX), CONCAT(SchemaName, N'.', TableName, N' (lines ', Lines, N')')), N', ')
    FROM (SELECT ISNULL(PARSENAME(F1, 2), @HdrSchema) AS SchemaName, PARSENAME(F1, 1) AS TableName,
                 STRING_AGG(CONVERT(NVARCHAR(20), LineNr), N',') AS Lines
          FROM @Parsed
          GROUP BY ISNULL(PARSENAME(F1, 2), @HdrSchema), PARSENAME(F1, 1)
          HAVING COUNT(*) > 1) AS d;
    IF @ParseErr IS NOT NULL
    BEGIN
        SET @ParseErr = LEFT(N'@ChildTables: child table listed more than once: ' + @ParseErr, 2000);
        THROW 51306, @ParseErr, 1;
    END;

    -- order of the lines is kept (Ord); the script itself inserts parents first
    INSERT INTO @Children (ChdSchema, ChdTable, ChildKeyColumns, ParentKeyColumns, ParentSchema, ParentTable, ChdSize, ChdMethod)
    SELECT ISNULL(PARSENAME(F1, 2), @HdrSchema), PARSENAME(F1, 1), F2, F3, PARSENAME(F4, 2), PARSENAME(F4, 1), UPPER(F5), UPPER(F6)
    FROM @Parsed
    ORDER BY LineNr;

    /* -------------------------------------------------------------------------------------
       0. Prerequisites
       ------------------------------------------------------------------------------------- */
    IF OBJECT_ID(N'ret.fn_ParquetColumnName', N'FN') IS NULL
    BEGIN
        ;THROW 51301, N'ret.fn_ParquetColumnName not found. Deploy deploy/08_patch_v0.6.1_parquet_column_names.sql first.', 1;
    END;
    IF COL_LENGTH(N'ret.RetentionParameter', N'MaxHierarchyDepth') IS NULL
       AND EXISTS (SELECT 1 FROM @Children WHERE ParentTable IS NOT NULL)
    BEGIN
        ;THROW 51302, N'Child of a child needs SQL v0.7.2-opsiB (deploy/20_OpsiB_DB_Objects.sql).', 1;
    END;
    IF NOT EXISTS (SELECT 1 FROM @Children)
    BEGIN
        ;THROW 51303, N'No child table in @ChildTables.', 1;
    END;

    /* -------------------------------------------------------------------------------------
       1. Tables of the run and checks before inserting
       ------------------------------------------------------------------------------------- */
    DECLARE @T TABLE
    (
        Ord INT PRIMARY KEY, Role VARCHAR(6), SchemaName SYSNAME, TableName SYSNAME, ParentSchema SYSNAME NULL, ParentTable SYSNAME NULL,
        ChildKeyColumns NVARCHAR(MAX) NULL, ParentKeyColumns NVARCHAR(MAX) NULL, ObjectId INT NULL, UsedSpaceMB DECIMAL(18, 2) NULL,
        SizeCategory VARCHAR(10) NULL, InitialCutoffMethod VARCHAR(20) NULL, MethodSource VARCHAR(10) NULL, BlobPath NVARCHAR(400),
        ExistingConfigId INT NULL, NewConfigId INT NULL, Action NVARCHAR(200) NULL
    );
    DECLARE @Issue TABLE (Id INT IDENTITY(1, 1), TableName NVARCHAR(300), Severity VARCHAR(7), CheckCode VARCHAR(10), Detail NVARCHAR(2000));

    INSERT INTO @T (Ord, Role, SchemaName, TableName, SizeCategory, InitialCutoffMethod, BlobPath)
    VALUES (0, 'HEADER', @HdrSchema, @HdrTable, @HdrSize, @HdrMethod, LOWER(@HdrSchema + N'.' + @HdrTable));

    INSERT INTO @T (Ord, Role, SchemaName, TableName, ParentSchema, ParentTable, ChildKeyColumns, ParentKeyColumns, SizeCategory,
                    InitialCutoffMethod, BlobPath)
    SELECT Ord, 'CHILD', ChdSchema, ChdTable, ISNULL(ParentSchema, CASE WHEN ParentTable IS NULL THEN @HdrSchema ELSE ChdSchema END),
           ISNULL(ParentTable, @HdrTable), ChildKeyColumns, ParentKeyColumns, ChdSize, ChdMethod, LOWER(ChdSchema + N'.' + ChdTable)
    FROM @Children;

    -- object, size, method, existing configuration
    UPDATE t
       SET ObjectId     = o.object_id,
           UsedSpaceMB  = CAST(sz.UsedPages * 8 / 1024.0 AS DECIMAL(18, 2)),
           SizeCategory = ISNULL(t.SizeCategory, CASE WHEN o.object_id IS NULL THEN NULL
                                                      WHEN sz.UsedPages * 8 / 1024.0 <= 500  THEN 'SMALL'
                                                      WHEN sz.UsedPages * 8 / 1024.0 <= 5120 THEN 'MEDIUM' ELSE 'LARGE' END),
           ExistingConfigId = rc.TableConfigId
      FROM @T AS t
      LEFT JOIN sys.tables AS o ON o.object_id = OBJECT_ID(QUOTENAME(t.SchemaName) + N'.' + QUOTENAME(t.TableName))
      LEFT JOIN ret.RetentionConfig AS rc ON rc.SchemaName = t.SchemaName AND rc.TableName = t.TableName
      OUTER APPLY (SELECT ISNULL(SUM(CONVERT(BIGINT, au.used_pages)), 0) AS UsedPages
                   FROM sys.partitions AS p
                   JOIN sys.allocation_units AS au ON au.container_id = CASE WHEN au.type IN (1, 3) THEN p.hobt_id ELSE p.partition_id END
                   WHERE p.object_id = o.object_id) AS sz;

    UPDATE @T SET InitialCutoffMethod = ISNULL(InitialCutoffMethod, CASE SizeCategory WHEN 'LARGE' THEN 'TABLE_REBUILD'
                                                                         WHEN 'SMALL' THEN 'BATCH_DELETE' WHEN 'MEDIUM' THEN 'BATCH_DELETE' END),
                  MethodSource = CASE WHEN InitialCutoffMethod IS NULL THEN 'BY_SIZE' ELSE 'MANUAL' END;

    -- registered header: its retention years are used (DBR-20)
    IF EXISTS (SELECT 1 FROM @T WHERE Role = 'HEADER' AND ExistingConfigId IS NOT NULL)
    BEGIN
        SELECT @DwhYears = rc.DwhRetentionYears, @BlobYears = rc.BlobRetentionYears, @LogYears = rc.LogRetentionYears
        FROM @T AS t JOIN ret.RetentionConfig AS rc ON rc.TableConfigId = t.ExistingConfigId WHERE t.Role = 'HEADER';
        INSERT INTO @Issue (TableName, Severity, CheckCode, Detail)
        SELECT SchemaName + N'.' + TableName, 'INFO', 'CONFIG',
               CONCAT(N'Header already registered (TableConfigId ', ExistingConfigId, N'): used as it is; retention ', @DwhYears, N' + ', @BlobYears,
                      N' years (log ', @LogYears, N')',
                      CASE WHEN EXISTS (SELECT 1 FROM ret.RetentionConfig WHERE TableConfigId = ExistingConfigId AND ParentTableConfigId IS NOT NULL)
                           THEN N'; it is itself a child table: the new tables go one level deeper (D-10)' ELSE N'' END)
        FROM @T WHERE Role = 'HEADER';
    END;

    -- V-01 tables
    INSERT INTO @Issue (TableName, Severity, CheckCode, Detail)
    SELECT SchemaName + N'.' + TableName, 'ERROR', 'V-01', Role + N' table not found' FROM @T WHERE ObjectId IS NULL;

    -- child already registered: skipped
    INSERT INTO @Issue (TableName, Severity, CheckCode, Detail)
    SELECT SchemaName + N'.' + TableName, 'WARNING', 'CONFIG',
           CONCAT(N'Already registered (TableConfigId ', ExistingConfigId, N'): not changed (use config/12 to change it)')
    FROM @T WHERE Role = 'CHILD' AND ExistingConfigId IS NOT NULL;

    -- same table twice / header listed as child
    INSERT INTO @Issue (TableName, Severity, CheckCode, Detail)
    SELECT SchemaName + N'.' + TableName, 'ERROR', 'INPUT', N'Table listed more than once (header and / or children)'
    FROM @T GROUP BY SchemaName, TableName HAVING COUNT(*) > 1;

    -- parent of every child: header, a table of the list or a registered table
    INSERT INTO @Issue (TableName, Severity, CheckCode, Detail)
    SELECT t.SchemaName + N'.' + t.TableName, 'ERROR', 'INPUT', N'Parent ' + t.ParentSchema + N'.' + t.ParentTable + N' is neither in the list nor registered'
    FROM @T AS t
    WHERE t.Role = 'CHILD'
      AND NOT EXISTS (SELECT 1 FROM @T AS p WHERE p.SchemaName = t.ParentSchema AND p.TableName = t.ParentTable AND p.Ord <> t.Ord)
      AND NOT EXISTS (SELECT 1 FROM ret.RetentionConfig AS rc WHERE rc.SchemaName = t.ParentSchema AND rc.TableName = t.ParentTable);

    -- header date column (only when the header is new)
    IF EXISTS (SELECT 1 FROM @T WHERE Role = 'HEADER' AND ExistingConfigId IS NULL AND ObjectId IS NOT NULL)
    BEGIN
        DECLARE @HdrObj INT = (SELECT ObjectId FROM @T WHERE Role = 'HEADER'), @HdrType SYSNAME, @HdrNullable BIT, @Nulls BIGINT, @sql NVARCHAR(MAX);
        SELECT @HdrType = TYPE_NAME(system_type_id), @HdrNullable = is_nullable
        FROM sys.columns WHERE object_id = @HdrObj AND name COLLATE DATABASE_DEFAULT = @HdrDateColumn;

        IF @HdrDateColumn IS NULL
            INSERT INTO @Issue (TableName, Severity, CheckCode, Detail) VALUES (@HdrSchema + N'.' + @HdrTable, 'ERROR', 'V-02', N'Header not registered yet: @HeaderDateColumn is required');
        ELSE IF @HdrType IS NULL
            INSERT INTO @Issue (TableName, Severity, CheckCode, Detail) VALUES (@HdrSchema + N'.' + @HdrTable, 'ERROR', 'V-02', N'Date column ' + QUOTENAME(@HdrDateColumn) + N' not found');
        ELSE IF @HdrType NOT IN (N'date', N'datetime', N'datetime2', N'smalldatetime')
            INSERT INTO @Issue (TableName, Severity, CheckCode, Detail) VALUES (@HdrSchema + N'.' + @HdrTable, 'ERROR', 'V-03', N'Date column type ' + @HdrType + N' (date / datetime / datetime2 / smalldatetime)');
        ELSE IF @HdrNullable = 1
        BEGIN
            SET @sql = N'SELECT @n = COUNT_BIG(*) FROM ' + QUOTENAME(@HdrSchema) + N'.' + QUOTENAME(@HdrTable) + N' WHERE ' + QUOTENAME(@HdrDateColumn) + N' IS NULL;';
            EXEC sp_executesql @sql, N'@n BIGINT OUTPUT', @n = @Nulls OUTPUT;
            IF @Nulls > 0
                INSERT INTO @Issue (TableName, Severity, CheckCode, Detail) VALUES (@HdrSchema + N'.' + @HdrTable, 'ERROR', 'V-04', CONCAT(@Nulls, N' NULL values in ', QUOTENAME(@HdrDateColumn)));
        END;
    END;

    -- key lists: same number of columns, no empty name
    INSERT INTO @Issue (TableName, Severity, CheckCode, Detail)
    SELECT t.SchemaName + N'.' + t.TableName, 'ERROR', 'INPUT', N'ChildKeyColumns and ParentKeyColumns: different number of columns or an empty name'
    FROM @T AS t
    CROSS APPLY (SELECT COUNT(*) AS N, SUM(CASE WHEN LTRIM(RTRIM(value)) = N'' THEN 1 ELSE 0 END) AS Empty FROM STRING_SPLIT(t.ChildKeyColumns, N',')) AS c
    CROSS APPLY (SELECT COUNT(*) AS N, SUM(CASE WHEN LTRIM(RTRIM(value)) = N'' THEN 1 ELSE 0 END) AS Empty FROM STRING_SPLIT(t.ParentKeyColumns, N',')) AS p
    WHERE t.Role = 'CHILD' AND (c.N <> p.N OR c.Empty > 0 OR p.Empty > 0);

    -- V-06 BlobPath unique
    INSERT INTO @Issue (TableName, Severity, CheckCode, Detail)
    SELECT t.SchemaName + N'.' + t.TableName, 'ERROR', 'V-06', N'BlobPath ' + t.BlobPath + N' already used by ' + rc.SchemaName + N'.' + rc.TableName
    FROM @T AS t
    JOIN ret.RetentionConfig AS rc ON rc.BlobPath = t.BlobPath AND NOT (rc.SchemaName = t.SchemaName AND rc.TableName = t.TableName)
    WHERE t.ExistingConfigId IS NULL;

    -- V-08 Parquet types and renamed column names (new tables)
    INSERT INTO @Issue (TableName, Severity, CheckCode, Detail)
    SELECT t.SchemaName + N'.' + t.TableName, 'ERROR', 'V-08', LEFT(N'Column types not supported for Parquet: ' + x.Bad, 2000)
    FROM @T AS t
    CROSS APPLY (SELECT STRING_AGG(CONVERT(NVARCHAR(MAX), CONCAT(QUOTENAME(c.name COLLATE DATABASE_DEFAULT), N' (', ty.name COLLATE DATABASE_DEFAULT, N')'))
                                   COLLATE DATABASE_DEFAULT, N', ') AS Bad
                 FROM sys.columns AS c JOIN sys.types AS ty ON ty.user_type_id = c.user_type_id
                 WHERE c.object_id = t.ObjectId AND (TYPE_NAME(c.system_type_id) = 'sql_variant' OR ty.is_assembly_type = 1)) AS x
    WHERE t.ObjectId IS NOT NULL AND t.ExistingConfigId IS NULL AND x.Bad IS NOT NULL;

    INSERT INTO @Issue (TableName, Severity, CheckCode, Detail)
    SELECT t.SchemaName + N'.' + t.TableName, 'ERROR', 'V-08', LEFT(N'Parquet column names not unique after renaming (D-6): ' + x.Dup, 2000)
    FROM @T AS t
    CROSS APPLY (SELECT STRING_AGG(CONVERT(NVARCHAR(MAX), QUOTENAME(d.ParquetColumn)) COLLATE DATABASE_DEFAULT, N', ') AS Dup
                 FROM (SELECT ISNULL(ret.fn_ParquetColumnName(c.name), CONCAT(N'column_', c.column_id)) COLLATE Latin1_General_CI_AS AS ParquetColumn
                       FROM sys.columns AS c WHERE c.object_id = t.ObjectId
                       GROUP BY ISNULL(ret.fn_ParquetColumnName(c.name), CONCAT(N'column_', c.column_id)) COLLATE Latin1_General_CI_AS
                       HAVING COUNT(*) > 1) AS d) AS x
    WHERE t.ObjectId IS NOT NULL AND t.ExistingConfigId IS NULL AND x.Dup IS NOT NULL;

    -- size category / method
    INSERT INTO @Issue (TableName, Severity, CheckCode, Detail)
    SELECT SchemaName + N'.' + TableName, 'ERROR', 'INPUT', N'Invalid SizeCategory or InitialCutoffMethod'
    FROM @T
    WHERE ObjectId IS NOT NULL AND ExistingConfigId IS NULL
      AND (ISNULL(SizeCategory, '') NOT IN ('SMALL', 'MEDIUM', 'LARGE') OR ISNULL(InitialCutoffMethod, '') NOT IN ('BATCH_DELETE', 'TABLE_REBUILD'));

    INSERT INTO @Issue (TableName, Severity, CheckCode, Detail)
    SELECT SchemaName + N'.' + TableName, 'INFO', 'BR-16', N'LARGE table: the whole chain is LARGE (DowntimeReference; runs after SMALL / MEDIUM tables of other chains, D-10)'
    FROM @T WHERE SizeCategory = 'LARGE';

    /* -------------------------------------------------------------------------------------
       2. Insert (one transaction) and 3. validation with ret.usp_GetTableSqlParts
       ------------------------------------------------------------------------------------- */
    DECLARE @PreErrors INT = (SELECT COUNT(*) FROM @Issue WHERE Severity = 'ERROR');

    IF @PreErrors = 0
    BEGIN
        BEGIN TRY
            BEGIN TRANSACTION;

            -- header
            IF EXISTS (SELECT 1 FROM @T WHERE Role = 'HEADER' AND ExistingConfigId IS NULL)
            BEGIN
                INSERT INTO ret.RetentionConfig
                    (SchemaName, TableName, RetentionColumn, ParentTableConfigId, DwhRetentionYears, BlobRetentionYears, LogRetentionYears,
                     BlobPath, InitialCutoffMethod, IsActive, SizeCategory)
                SELECT SchemaName, TableName, @HdrDateColumn, NULL, @DwhYears, @BlobYears, @LogYears, BlobPath, InitialCutoffMethod, @IsActive, SizeCategory
                FROM @T WHERE Role = 'HEADER';
                UPDATE @T SET NewConfigId = (SELECT TableConfigId FROM ret.RetentionConfig WHERE SchemaName = @HdrSchema AND TableName = @HdrTable)
                WHERE Role = 'HEADER';
            END;

            -- children, parents first: a child is inserted when its parent is registered
            DECLARE @Ord INT, @ParentId INT, @NewId INT, @Pass INT = 0;
            WHILE EXISTS (SELECT 1 FROM @T WHERE Role = 'CHILD' AND ExistingConfigId IS NULL AND NewConfigId IS NULL) AND @Pass < 20
            BEGIN
                SET @Pass += 1;
                DECLARE cur CURSOR LOCAL FAST_FORWARD FOR
                    SELECT Ord FROM @T WHERE Role = 'CHILD' AND ExistingConfigId IS NULL AND NewConfigId IS NULL ORDER BY Ord;
                OPEN cur;
                FETCH NEXT FROM cur INTO @Ord;
                WHILE @@FETCH_STATUS = 0
                BEGIN
                    SET @ParentId = (SELECT rc.TableConfigId FROM @T AS t
                                     JOIN ret.RetentionConfig AS rc ON rc.SchemaName = t.ParentSchema AND rc.TableName = t.ParentTable
                                     WHERE t.Ord = @Ord);
                    IF @ParentId IS NOT NULL
                    BEGIN
                        INSERT INTO ret.RetentionConfig
                            (SchemaName, TableName, RetentionColumn, ParentTableConfigId, DwhRetentionYears, BlobRetentionYears, LogRetentionYears,
                             BlobPath, InitialCutoffMethod, IsActive, SizeCategory)
                        SELECT SchemaName, TableName, NULL, @ParentId, @DwhYears, @BlobYears, @LogYears, BlobPath, InitialCutoffMethod, @IsActive, SizeCategory
                        FROM @T WHERE Ord = @Ord;
                        SET @NewId = (SELECT rc.TableConfigId FROM @T AS t JOIN ret.RetentionConfig AS rc ON rc.SchemaName = t.SchemaName AND rc.TableName = t.TableName
                                      WHERE t.Ord = @Ord);
                        UPDATE @T SET NewConfigId = @NewId WHERE Ord = @Ord;

                        INSERT INTO ret.RetentionParentKey (TableConfigId, KeyOrdinal, ChildColumn, ParentColumn)
                        SELECT @NewId, CONVERT(INT, c.[key]) + 1, LTRIM(RTRIM(c.[value])), LTRIM(RTRIM(p.[value]))
                        FROM @T AS t
                        CROSS APPLY OPENJSON(N'["' + REPLACE(STRING_ESCAPE(t.ChildKeyColumns, 'json'), N',', N'","') + N'"]') AS c
                        JOIN OPENJSON(N'["' + REPLACE(STRING_ESCAPE(t.ParentKeyColumns, 'json'), N',', N'","') + N'"]') AS p ON p.[key] = c.[key]
                        WHERE t.Ord = @Ord;
                    END;
                    FETCH NEXT FROM cur INTO @Ord;
                END;
                CLOSE cur; DEALLOCATE cur;
            END;

            INSERT INTO @Issue (TableName, Severity, CheckCode, Detail)
            SELECT SchemaName + N'.' + TableName, 'ERROR', 'INPUT', N'Not inserted: parent not registered (parent chain incomplete)'
            FROM @T WHERE Role = 'CHILD' AND ExistingConfigId IS NULL AND NewConfigId IS NULL;

            -- validation of every new child with the pipeline's procedure (V-10 / V-11 for every link of the chain)
            DECLARE @Id INT, @Err VARCHAR(12), @Chk VARCHAR(4), @Msg NVARCHAR(4000), @Level INT, @Name NVARCHAR(300), @Root NVARCHAR(300);
            DECLARE vcur CURSOR LOCAL FAST_FORWARD FOR
                SELECT NewConfigId, SchemaName + N'.' + TableName FROM @T WHERE Role = 'CHILD' AND NewConfigId IS NOT NULL ORDER BY Ord;
            OPEN vcur;
            FETCH NEXT FROM vcur INTO @Id, @Name;
            WHILE @@FETCH_STATUS = 0
            BEGIN
                SELECT @Err = NULL, @Chk = NULL, @Msg = NULL, @Level = NULL, @Root = NULL;
                EXEC ret.usp_GetTableSqlParts @TableConfigId = @Id, @CheckUniqueness = 1, @Level = @Level OUTPUT, @DateTableFullName = @Root OUTPUT,
                     @ErrorCode = @Err OUTPUT, @CheckCode = @Chk OUTPUT, @ErrorMessage = @Msg OUTPUT;
                IF @Err IS NOT NULL
                    INSERT INTO @Issue (TableName, Severity, CheckCode, Detail) VALUES (@Name, 'ERROR', @Chk, CONCAT(@Err, N' ', @Msg));
                ELSE
                    UPDATE @T SET Action = CONCAT(N'level ', @Level, N' below root ', @Root) WHERE NewConfigId = @Id;
                FETCH NEXT FROM vcur INTO @Id, @Name;
            END;
            CLOSE vcur; DEALLOCATE vcur;

            IF @Apply = 1 AND NOT EXISTS (SELECT 1 FROM @Issue WHERE Severity = 'ERROR')
                COMMIT TRANSACTION;
            ELSE
                ROLLBACK TRANSACTION;
        END TRY
        BEGIN CATCH
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
            THROW;
        END CATCH;
    END;

    /* -------------------------------------------------------------------------------------
       4. Results
       ------------------------------------------------------------------------------------- */
    DECLARE @Committed BIT = CASE WHEN @Apply = 1 AND NOT EXISTS (SELECT 1 FROM @Issue WHERE Severity = 'ERROR') THEN 1 ELSE 0 END;

    SELECT t.Role, t.SchemaName + N'.' + t.TableName AS TableName,
           CASE WHEN t.Role = 'CHILD' THEN t.ParentSchema + N'.' + t.ParentTable END AS ParentTable,
           t.ChildKeyColumns, t.ParentKeyColumns, t.UsedSpaceMB, t.SizeCategory, t.InitialCutoffMethod, t.MethodSource, t.BlobPath,
           ISNULL(t.ExistingConfigId, CASE WHEN @Committed = 1 THEN t.NewConfigId END) AS TableConfigId,
           CASE WHEN t.ExistingConfigId IS NOT NULL THEN N'UNCHANGED (already registered)'
                WHEN EXISTS (SELECT 1 FROM @Issue WHERE Severity = 'ERROR') THEN N'NOT APPLIED (ERROR - see the issue list)'
                WHEN @Committed = 1 THEN N'INSERTED' + ISNULL(N' - ' + t.Action, N'')
                ELSE N'OK in preview' + ISNULL(N' - ' + t.Action, N'') + N' (rolled back; run again with @Apply = 1)' END AS Action
    FROM @T AS t
    ORDER BY t.Ord;

    SELECT Id, TableName, Severity, CheckCode, Detail
    FROM @Issue
    ORDER BY CASE Severity WHEN 'ERROR' THEN 1 WHEN 'WARNING' THEN 2 ELSE 3 END, Id;

    IF @Committed = 1
    BEGIN
        DECLARE @RootId INT = (SELECT TableConfigId FROM ret.RetentionConfig WHERE SchemaName = @HdrSchema AND TableName = @HdrTable);
        WHILE (SELECT ParentTableConfigId FROM ret.RetentionConfig WHERE TableConfigId = @RootId) IS NOT NULL
            SET @RootId = (SELECT ParentTableConfigId FROM ret.RetentionConfig WHERE TableConfigId = @RootId);

        IF OBJECT_ID(N'tempdb..#F') IS NOT NULL DROP TABLE #F;
        WITH f AS
        (
            SELECT c.TableConfigId, c.ParentTableConfigId, 0 AS Lvl, CAST(c.SchemaName + N'.' + c.TableName AS NVARCHAR(4000)) AS Path
            FROM ret.RetentionConfig AS c WHERE c.TableConfigId = @RootId
            UNION ALL
            SELECT c.TableConfigId, c.ParentTableConfigId, f.Lvl + 1, CAST(f.Path + N' > ' + c.SchemaName + N'.' + c.TableName AS NVARCHAR(4000))
            FROM ret.RetentionConfig AS c JOIN f ON c.ParentTableConfigId = f.TableConfigId WHERE f.Lvl < 10
        )
        SELECT TableConfigId, ParentTableConfigId, Lvl, Path INTO #F FROM f;

        SELECT f.Lvl AS LevelBelowRoot, f.TableConfigId, f.ParentTableConfigId, f.Path, k.KeyOrdinal, k.ChildColumn, k.ParentColumn
        FROM #F AS f LEFT JOIN ret.RetentionParentKey AS k ON k.TableConfigId = f.TableConfigId
        ORDER BY f.Path, k.KeyOrdinal;

        -- TableConfigIdList for PL_RETB_01 (any order works; the run processes the deepest level first, D-10)
        SELECT @TableConfigIdList = STRING_AGG(CONVERT(NVARCHAR(MAX), TableConfigId), N',') WITHIN GROUP (ORDER BY Lvl DESC, TableConfigId) FROM #F;
        SELECT @TableConfigIdList AS TableConfigIdList_DeepestFirst;
        DROP TABLE #F;
    END
    ELSE
        SELECT CASE WHEN @Apply = 1 THEN N'Nothing inserted: fix the ERROR rows and run again.'
                    ELSE N'Preview only (@Apply = 0): checked, inserted and rolled back. No ERROR -> run again with @Apply = 1.' END AS Result;

    RETURN CASE WHEN EXISTS (SELECT 1 FROM @Issue WHERE Severity = 'ERROR') THEN 1 ELSE 0 END;
END;
GO
