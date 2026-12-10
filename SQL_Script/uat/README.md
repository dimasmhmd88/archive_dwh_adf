# UAT / implementation scripts

Draft, not executed against a database by the author. Run in DEV first. All scripts are run connected to the DWH database; only 01, 03, 09 and 10 change data (and only with `@Apply = 1`).

| # | Script | Use | Changes data |
|---|---|---|---|
| 01 | `01_insert_config_own_dated.sql` | Register tables **without** header / child (own date column). Tables in the text parameter `@Tables`, one line per table: `schema.table | date column [| size] [| method]`. Method by size: SMALL / MEDIUM → BATCH_DELETE, LARGE → TABLE_REBUILD. Copy of `config/11`. | `@Apply = 1` only |
| 02 | `02_check_rowcount_own_dated.sql` | Row counts per bucket (EXPIRED / ARCHIVE / RETAINED / NULL), Parquet files to create, rows per year. Registered tables (`@TableConfigIdList`) or not yet registered (`@Manual`). | No |
| 03 | `03_insert_config_header_child.sql` | Register **one parent + one child** table and the join keys (parameters). The parent may itself be a child (multi-level chain, D-10): run once per pair, top-down. Copy of `config/12` v0.3. | `@Apply = 1` only |
| 04 | `04_check_rowcount_header_child.sql` | Row counts per bucket for the **whole registered chain** (every level, date of the root), orphans, duplicate keys in every parent. Tables not registered yet (one level): `monitoring/33`. | No |
| 05 | `05_check_before_pipeline.sql` | Before a run: readiness checklist (OK / WARNING / FAIL), parameters, tables the run will select with expected PROCEED / SKIPPED, rows to archive / delete, flags, pending resume, locks. | No |
| 06 | `06_monitoring_after_pipeline.sql` | After a run: run result, reconciliation checks C1–C5 per table, Parquet files, rows left below the cut-off (must be 0), table status, open items, next step / Daily Routine readiness. | No |
| 07 | `07_check_logs_after_pipeline.sql` | After a run: run log, table log, errors with error code description, step log with durations, file log, recent runs. | No |
| 09 | `09_insert_config_header_multi_child.sql` | Register **one header + several child tables** (also deeper levels) in one execution. Header: scalar parameters; children: text parameter `@ChildTables`, one line per child: `schema.child | child keys | parent keys [| parent table] [| size] [| method]`. Copy of `config/13` v0.2. | `@Apply = 1` only |
| 10 | `10_exec_register_table_hierarchy.sql` | Same as 09 by **procedure**: `EXEC ret.usp_RegisterTableHierarchy` with parameters `@HeaderTable`, `@HeaderDateColumn`, `@ChildTables`, `@Apply` (needs `deploy/21`). Copy of `config/14`. Excel alternative: `config/14_template_register_table_hierarchy.xlsx` (fill sheet Input, copy sheet SQL column A). | `@Apply = 1` only |
| 08 | `08_check_rows_multiple_child.sql` | Parent table with several child tables (any level): per parent row (document) the rows of every table below it, its bucket, totals per bucket, and with `@KeyValue` the rows of one document in every table. | No |

## Test flow

1. **Register** – 01 (own-dated), 03 (header + one child) 09 / 10 (header + several children; 10 = by procedure): `@Apply = 0`, no ERROR, then `@Apply = 1`. Note the TableConfigIds (03 returns `TableConfigIdList_ChildFirst`).
2. **Row counts before** – 02 or 04. Keep the numbers (rows to delete, Parquet files).
3. **Check before the run** – 05 with the same parameters as the pipeline. Every FAIL solved.
4. **Dry run** – `PL_RETB_01`, `ValidateOnly = true` → 06 / 07 (table log status SUCCEEDED).
5. **Run** – `PL_RETB_01`, `ValidateOnly = false` (or `PL_RETB_02` for the Daily Routine).
6. **Monitoring after the run** – 06: verdict OK, C1–C5 OK, rows below cut-off 0. Compare with step 2.
7. **Logs** – 07 as evidence (export the results to the UAT record).
8. **Row counts after** – 02 or 04: EXPIRED and ARCHIVE = 0 for the run date; RETAINED unchanged (plus new ETL rows).

Daily Routine: before the first run `EXEC ret.usp_ActivateDailyRoutine @StartDate = NULL, @Confirm = 1;` (06 result 8 shows when it is possible).

## Test scenarios – multi-level chains (D-10, SQL v0.7.2)

Example chain: root 1 (own date column); 2 and 3 below 1; 4 below 2; 5 below 3. Register with 03: 1/2, 1/3, 2/4, 3/5.
Ready-made test chain (3 levels below the root, 5 business dates, orphans on every level, expected counts): `test/94_create_test_multilevel.sql`.

| # | Scenario | Expected |
|---|---|---|
| M1 | Regression: one level (e.g. 52 / 53) | Same result as v0.7.1 |
| M2 | 04 on the chain before the run | Buckets add up per table; same root dates for every level |
| M3 | 05 with `@TableConfigIdList = '1,2,3,4,5'` | Order 4, 5, 2, 3, 1; all PROCEED |
| M4 | Initial Cut-off `1,2,3,4,5` (dry run, then real) | Step log "Processing order adjusted … 4, 5, 2, 3, 1"; all COMPLETED; 06 C1–C5 OK; Parquet files of every table on the dates of the root |
| M5 | Orphans: a row of 4 whose 2 exists but 2 has no 1; a row of 4 without 2 | Not archived, not deleted; counted as OrphanRows |
| M6 | Table 4 fails (e.g. rename a key column in DEV) | 4 FAILED; 2 SKIPPED (DBR-18); 1 SKIPPED; 3 / 5 COMPLETED |
| M7 | Wrong configuration: cycle, level 6 with MaxHierarchyDepth 5, other retention years, duplicate key in 2 | 03 refuses; pipeline FAILED ERR-CFG-11 / ERR-CFG-12 |
| M8 | A LARGE table in the chain | Every member needs DowntimeReference; chain waits for SMALL / MEDIUM tables of other chains only (no deadlock) |
| M9 | Stop at the end of the Initial Cut-off window while deleting 4, run again | Resume rebuilds the key table (KEY_TABLE, level 2) and finishes |
| M10 | Daily Routine on 3 consecutive days | Order 4, 5, 2, 3, 1 every day; a failed level holds the levels above it (DBR-19) |
