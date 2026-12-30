# SQL_Script – all SQL of DWH Data Retention and Archiving (schema `ret`)

| Item | Value |
|---|---|
| Status | **Draft – not reviewed, not executed against any database by the author.** Compile and test in DEV first. |
| Version | SQL v0.6.2 (base) + opsi B v0.7.2 (D-8 child delete mode, D-9 order, D-10 multi-level chains) |
| Date | 2 December 2026 |
| Target | Azure SQL Database, DWH database, schema `ret`, compatibility level ≥ 130 |
| Used by | ADF package `pipeline_opsi_B/` (`PL_RETB_*`, the package in use). `pipeline-agus/` and `pipeline/` (v0.3) still work with the same objects. |
| Replaces | `pipeline/sql/` and `pipeline_opsi_B/sql/` (moved here on 28 Nov 2026, file names unchanged). Older history: `HISTORY_v0.6.md` and Git history. |

## 1. Folders

```
SQL_Script/
├── README.md                              ← this file (deployment order and checks)
├── HISTORY_v0.6.md                        ← change history v0.6 / v0.6.1 / v0.6.2 (former pipeline/sql/README.md)
├── DWH_Retention_FULL_v0.7.2.sql          ← GENERATED bundle: deploy/01..05 + deploy/20 + deploy/21 in one file
├── deploy/                                ← database objects (run in number order)
│   ├── 01_schema_tables.sql               10 tables, migration blocks
│   ├── 02_triggers_seed.sql               3 triggers, parameter row, 30 error codes
│   ├── 03_functions.sql                   10 functions (incl. fn_ParquetColumnName, D-6)
│   ├── 04_procedures.sql                  32 procedures v0.6.1 (source of deploy/20)
│   ├── 05_monitoring_views.sql            8 views (MQ-01..07, vw_ParquetColumnMap)
│   ├── 07_security_roles_TEMPLATE.sql     roles / GRANTs, commented out, placeholders – after DBA review
│   ├── 08_patch_v0.6.1_parquet_column_names.sql   upgrade of a v0.6 database (D-6)
│   ├── 09_patch_v0.6.2_view_archive_files.sql     upgrade: view vw_MQ07_ArchiveFiles
│   ├── 10_patch_v0.7.2_vw_MQ03_LevelRoot.sql  view vw_MQ03_TableStatus + column LevelRoot (chain root > ... > parent)
│   ├── 20_OpsiB_DB_Objects.sql            GENERATED opsi B v0.7.1: columns ExportParallelism / ChildDeleteMode,
│                                          9 procedures with #RetOut_, 6 wrapper procedures – after 04 / 08 / 09
│   └── 21_proc_usp_RegisterTableHierarchy.sql  procedure: register header + child tables by parameters (after 20)
├── config/                                ← configuration data
│   ├── 00_insert_default_config.sql       RetentionParameter defaults (BatchSize 20000 / pause 2 s, D-7), error codes
│   ├── 10_insert_retention_config.sql     the 31 phase-1 tables (FSD App. A.1)
│   ├── 11_insert_table_config.sql         register own-dated tables (text parameter @Tables, checks, method by size)
│   ├── 12_insert_header_child_config.sql  register one header + one child table (parameters, checks, join keys)
│   ├── 13_insert_header_multi_child_config.sql  register one header + SEVERAL child tables (text parameter @ChildTables)
│   ├── 14_exec_register_table_hierarchy.sql      same as 13 by procedure: EXEC ret.usp_RegisterTableHierarchy (parameters only)
│   └── 14_template_register_table_hierarchy.xlsx Excel template: mapping sheet -> generated EXEC of usp_RegisterTableHierarchy
├── verify/                                ← read-only checks after a deployment
│   ├── 90_verify_v06_deployment.sql       object counts (32 / 38 / 39 procedures), patches 08 / 09, archive layout
│   ├── 21_verify_opsiB.sql                opsi B objects, ChildDeleteMode, index check of child tables
│   └── 22_check_child_delete_mode.sql     JOIN vs KEY_TABLE select the same child rows (D-8)
├── monitoring/                            ← read-only queries, run when needed
│   ├── 30_monitoring_queries.sql          16 blocks: runs, reconciliation, files (MQ-07), errors, progress
│   ├── 31_check_parent_child.sql          header / child configuration and data
│   ├── 32_check_parent_key.sql            ret.RetentionParentKey
│   ├── 33_check_header_child_counts.sql   row counts per bucket, header + child
│   ├── 34_cutoff_timeline_history.sql     pipeline history per table (size, rows, durations), benchmark, estimate for the cut-off timeline
│   └── 06_reference_examples_monitoring.sql  examples, all commented out
├── uat/                                   ← UAT / implementation pack (01..07, see uat/README.md)
│   ├── 01_insert_config_own_dated.sql     register tables without header / child (copy of config/11)
│   ├── 02_check_rowcount_own_dated.sql    row counts per bucket, own-dated tables
│   ├── 03_insert_config_header_child.sql  register header + child (copy of config/12)
│   ├── 09_insert_config_header_multi_child.sql  register header + several children (copy of config/13)
│   ├── 10_exec_register_table_hierarchy.sql     same by procedure (copy of config/14)
│   ├── 04_check_rowcount_header_child.sql row counts per bucket, header + child
│   ├── 05_check_before_pipeline.sql       readiness checklist and expected table selection
│   ├── 06_monitoring_after_pipeline.sql   result, reconciliation, files, remaining rows, status
│   ├── 07_check_logs_after_pipeline.sql   run / table / step / file logs
│   └── 08_check_rows_multiple_child.sql   rows per parent row in every child table (several children, any level)
├── test/                                  ← DEV / TEST only
│   ├── 91_reset_table_for_retest.sql      reset one table after a test Initial Cut-off
│   ├── 92_insert_test_table_config.sql    register test tables
│   ├── 93_insert_header_child_config.sql  old example header/child (replaced by config/12)
│   └── 94_create_test_multilevel.sql      test tables + data (5 dates) for a chain of 3 levels below the root (D-10)
├── rollback/
│   └── 29_rollback_opsiB.sql              remove the opsi B objects
├── src/                                   ← sources of deploy/20 (not deployed on their own)
│   ├── opsiB_new_objects.sql
│   └── usp_BatchDelete_opsiB.sql
└── tools/
    ├── make_sql_opsiB.py                  builds deploy/20 from deploy/04 + src/
    └── make_full_bundle.py                builds DWH_Retention_FULL_v0.7.2.sql
```

## 2. Deployment

Always: connected to the DWH database, whole file in one session, **no retention run RUNNING**:

```sql
SELECT RunId, ProcessType, Status FROM ret.RetentionRunLog WHERE Status = 'RUNNING';   -- must be empty
```

### A. New (empty) database

| # | Script | Expected |
|---|---|---|
| 1 | `DWH_Retention_FULL_v0.7.2.sql` **or** `deploy/01` → `02` → `03` → `04` → `05` → `20` → `21` | No error |
| 2 | `config/00_insert_default_config.sql` with `@ResetToDefault = 1` | Parameter row: BatchSize 20000, pause 2 s, window 21:00–05:00, container `dwh-archive` |
| 3 | `config/10_insert_retention_config.sql` and/or `config/11_…` / `config/12_…` (`@Apply = 0` first, then `1`) | Tables registered, status PENDING |
| 4 | `verify/90_verify_v06_deployment.sql` | Every row OK (39 procedures) |
| 5 | `verify/21_verify_opsiB.sql` | Every row OK |
| 6 | `deploy/07_security_roles_TEMPLATE.sql` | After DBA review only (ADF identity needs EXECUTE on schema `ret`) |

### B. Existing database already on v0.6 (DEV / QA)

| # | Script | Why |
|---|---|---|
| 1 | `deploy/08_patch_v0.6.1_parquet_column_names.sql` | `fn_ParquetColumnName`, `vw_ParquetColumnMap`, `usp_ExportSourceRows`, `usp_BeginTable` (D-6) |
| 2 | `deploy/09_patch_v0.6.2_view_archive_files.sql` | View `vw_MQ07_ArchiveFiles` |
| 3 | `deploy/20_OpsiB_DB_Objects.sql` | **Must run after 08 / 09**: they overwrite `usp_BeginTable` without the `#RetOut_` output that the `PL_RETB_*` pipelines need |
| 4 | `deploy/21_proc_usp_RegisterTableHierarchy.sql` | Registration procedure `ret.usp_RegisterTableHierarchy` (header + children by parameters) |
| 5 | `verify/21_verify_opsiB.sql` | Every row OK (39 procedures, ChildDeleteMode, usp_BatchDelete v0.7.1) |
| 6 | `verify/90_verify_v06_deployment.sql` | Every row OK (incl. the objects of 08 / 09) |
| 7 | `config/11_…` / `config/14_…` (or 12 / 13) | Register new tables (`@Apply = 0` first) |

Running `DWH_Retention_FULL_v0.7.2.sql` on such a database has the same result as steps 1–4.

**Rule:** `deploy/20` always runs after `deploy/04`, `08` and `09` (`deploy/21` only adds a new procedure and may follow it). After `deploy/04`, `deploy/08` or the full bundle part 04 has run on its own, run `deploy/20` again, otherwise the opsi B pipelines cannot read the procedure results.

## 3. Parameters after deployment

```sql
SELECT BatchSize, BatchPauseSeconds, IcWindowStart, IcWindowEnd, ExportParallelism, ChildDeleteMode,
       DailyRoutineStartDate, ArchiveContainer
FROM ret.RetentionParameter WHERE ParameterSetId = 1;
```

| Parameter | Default | Decision |
|---|---|---|
| BatchSize / BatchPauseSeconds | 20000 / 2 (config/00 v0.2; column defaults in deploy/01 stay 10000 / 3) | D-7 (UAT), to record in FSD v1.2 |
| ExportParallelism | 4 | opsi B (DEC-07 change) |
| ChildDeleteMode | JOIN (`KEY_TABLE` after `verify/22`) | D-8, to record in FSD v1.2 |

**Table order (D-9, 28 Nov 2026, safeguard for tests):** in an explicit `TableConfigIdList` a child table listed after its header is moved directly before the header (`52,53` → 53, 52; `10,52,20,53` → 10, 53, 52, 20). Other tables keep their listed position; the step log `SELECT_TABLES` names every move. A header whose active child is neither COMPLETED nor listed is still SKIPPED (DBR-18). The Daily Routine and the automatic mode (empty list) already process child tables first. FSD says "in the given order": record D-9 in FSD v1.2.

### 3.1 Multi-level parent / child chains (D-10, Model X, SQL v0.7.2)

| Item | Rule |
|---|---|
| Structure | One **root** table with its own retention column; below it any number of child tables, each joined to its **direct parent** with its own rows of `ret.RetentionParentKey`; up to `RetentionParameter.MaxHierarchyDepth` levels below the root (default **5**, allowed 1–10). Replaces the one-level rule DBR-20. |
| Business date | Every table takes the date of the **root** through the chain of joins (`t → p1 → … → p`); tables below the root have `RetentionColumn = NULL`. One document and all its details are archived and deleted together. |
| Orphans | A row with a missing link anywhere in the chain is an orphan: never archived or deleted (DBR-21). |
| Order | Deepest level first: Daily Routine and automatic mode `Level DESC, TableConfigId`; an explicit list groups the tables of one chain at the first listed position, deepest level first (`1,2,3,4,5` with 4 below 2 and 5 below 3 → 4, 5, 2, 3, 1). |
| Gates | DBR-18 / DBR-19 check the direct children; with the order above they apply level by level (a failed level holds every level above it). |
| Size rule | A chain with an active LARGE table is LARGE as a whole: DowntimeReference for every member; BR-16 waits only for SMALL / MEDIUM tables of other chains. |
| Checks (V-10 / V-11) | Every link: tables exist and are active, same retention years as the root, join keys valid, key unique in every parent; no cycle; depth ≤ MaxHierarchyDepth. |
| Delete | Level 1: `ChildDeleteMode` (JOIN / KEY_TABLE). Level 2 and deeper: always KEY_TABLE (keys of the direct parent read once through the chain). |
| Registration | `config/12` (= `uat/03`) once per parent / child pair, top-down (1/2, 1/3, 2/4, 3/5). |
| Row counts | `uat/04` v0.2: the whole chain with the pipeline SQL. |
| Indexes | Every join key column (child and parent) and the root date column – `verify/21` result 6. |

## 4. Changing the SQL

- `deploy/20_OpsiB_DB_Objects.sql` and `DWH_Retention_FULL_v0.7.2.sql` are generated – never edit them by hand.
- After a change of `deploy/04_procedures.sql` or `src/`:

```bash
python3 SQL_Script/tools/make_sql_opsiB.py .      # from the repository root
python3 SQL_Script/tools/make_full_bundle.py .
```

- Change of `usp_BatchDelete`: edit `src/usp_BatchDelete_opsiB.sql` (opsi B source); `deploy/04` keeps the v0.6 text.

## 5. Known limitations

- No SQL Server was available to the author: all scripts are checked statically only.
- Child tables (header / detail) are out of go-live phase 1 (MD-05); activating them is a scope decision.
- Decisions D-6, D-7, D-8, D-9, D-10 and the disabled Initial Cut-off window (`IcWindowStart = IcWindowEnd`) are not yet in the FSD.
