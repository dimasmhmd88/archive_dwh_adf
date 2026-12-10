/* =====================================================================================
   UAT / implementation - 10  Register a header with its child tables by PROCEDURE ret.usp_RegisterTableHierarchy
   Copy of SQL_Script/config/14_exec_register_table_hierarchy.sql (identical content; change the config script and copy it again).
   DWH Data Retention and Archiving - register a header with its child tables by PROCEDURE
   -------------------------------------------------------------------------------------
   Script   : config/14_exec_register_table_hierarchy.sql   Version 0.1 (DRAFT - not executed against any database)
   Date     : 10 December 2026
   Requires : deploy/21_proc_usp_RegisterTableHierarchy.sql (procedure ret.usp_RegisterTableHierarchy)
   Use      : fill in the parameters of the EXEC below and run.
                1. @Apply = 0  -> preview (checked and rolled back). Result set 2 must have no ERROR row.
                2. @Apply = 1  -> registered. Note TableConfigIdList_DeepestFirst.
   Same logic as config/13 (script form). One own-dated table without children: config/11.

   @ChildTables: one line per child, fields separated by |
       schema.child | child key columns | parent key columns [| parent table] [| size] [| method]
     parent table empty = the header; key columns comma separated, same order on both sides.

   Example below: A parent of B and C, B parent of D, D parent of E (replace names and keys).
   ===================================================================================== */
DECLARE @rc INT, @IdList NVARCHAR(MAX);

EXEC @rc = ret.usp_RegisterTableHierarchy
     @HeaderTable       = N'bos.TabelA',          -- header (root)
     @HeaderDateColumn  = N'dtmDate',             -- date column of the header (only for a new header)
     @ChildTables       = N'
         bos.TabelB | AId       | AId
         bos.TabelC | AId       | AId
         bos.TabelD | BId       | BId       | bos.TabelB
         bos.TabelE | DId,SeqNo | DId,SeqNo | bos.TabelD
     ',
     @Apply             = 0,                      -- 0 = preview, 1 = register
     @IsActive          = 1,
     @DwhYears          = 3,
     @BlobYears         = 5,
     @LogYears          = 3,
     @TableConfigIdList = @IdList OUTPUT;

SELECT @rc AS ReturnCode,                         -- 0 = no ERROR, 1 = ERROR (nothing registered)
       @IdList AS TableConfigIdList_DeepestFirst;  -- for PL_RETB_01 TableConfigIdList (after @Apply = 1)
