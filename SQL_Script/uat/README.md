# UAT / implementation scripts

Draft, not executed against a database by the author. Run in DEV first. All scripts are run connected to the DWH database; only 01 and 03 change data (and only with `@Apply = 1`).

| # | Script | Use | Changes data |
|---|---|---|---|
| 01 | `01_insert_config_own_dated.sql` | Register tables **without** header / child (own date column). Several tables in `@List`. Method by size: SMALL / MEDIUM → BATCH_DELETE, LARGE → TABLE_REBUILD. Copy of `config/11`. | `@Apply = 1` only |
| 02 | `02_check_rowcount_own_dated.sql` | Row counts per bucket (EXPIRED / ARCHIVE / RETAINED / NULL), Parquet files to create, rows per year. Registered tables (`@TableConfigIdList`) or not yet registered (`@Manual`). | No |
| 03 | `03_insert_config_header_child.sql` | Register **one header + one child** table and the join keys (parameters). Copy of `config/12`. | `@Apply = 1` only |
| 04 | `04_check_rowcount_header_child.sql` | Row counts per bucket for header and child (child date from the header), orphan child rows, duplicate header keys. Same as `monitoring/33`. | No |
| 05 | `05_check_before_pipeline.sql` | Before a run: readiness checklist (OK / WARNING / FAIL), parameters, tables the run will select with expected PROCEED / SKIPPED, rows to archive / delete, flags, pending resume, locks. | No |
| 06 | `06_monitoring_after_pipeline.sql` | After a run: run result, reconciliation checks C1–C5 per table, Parquet files, rows left below the cut-off (must be 0), table status, open items, next step / Daily Routine readiness. | No |
| 07 | `07_check_logs_after_pipeline.sql` | After a run: run log, table log, errors with error code description, step log with durations, file log, recent runs. | No |

## Test flow

1. **Register** – 01 (own-dated) or 03 (header + child): `@Apply = 0`, no ERROR, then `@Apply = 1`. Note the TableConfigIds (03 returns `TableConfigIdList_ChildFirst`).
2. **Row counts before** – 02 or 04. Keep the numbers (rows to delete, Parquet files).
3. **Check before the run** – 05 with the same parameters as the pipeline. Every FAIL solved.
4. **Dry run** – `PL_RETB_01`, `ValidateOnly = true` → 06 / 07 (table log status SUCCEEDED).
5. **Run** – `PL_RETB_01`, `ValidateOnly = false` (or `PL_RETB_02` for the Daily Routine).
6. **Monitoring after the run** – 06: verdict OK, C1–C5 OK, rows below cut-off 0. Compare with step 2.
7. **Logs** – 07 as evidence (export the results to the UAT record).
8. **Row counts after** – 02 or 04: EXPIRED and ARCHIVE = 0 for the run date; RETAINED unchanged (plus new ETL rows).

Daily Routine: before the first run `EXEC ret.usp_ActivateDailyRoutine @StartDate = NULL, @Confirm = 1;` (06 result 8 shows when it is possible).
