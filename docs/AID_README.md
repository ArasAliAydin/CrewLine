# CrewLine – AI Developer (AID) files, Lab 3 – Squad 24

Author: Aras Ali Aydın (AI Developer). The DD's `01_schema_ddl.sql` and `01b_roles_grants.sql` are
included **unchanged** so the package runs on its own; they are Madiyar's final files (13 Dec 2026, with
the AI audit fixes C1, C2 and C3 merged), not AID work.

## Contents

| Path | What it is |
| --- | --- |
| `sql/01_schema_ddl.sql`, `sql/01b_roles_grants.sql` | DD's final files, unchanged (15 tables, 11 views, 12 triggers; C1–C3 fixed) |
| `sql/02_data_seed.sql` | Seed: 1,968 rows in 13 tables (79 users, 62 flights, 255 duties, 356 assignments, 365 certificates, 400 + 367 audit rows) |
| `sql/03_business_queries.sql` | Q1–Q6: window functions, CTEs, a recursive CTE |
| `sql/04_concurrency_control.sql` | `sp_assign_crew` / `sp_release_crew` – SELECT … FOR UPDATE, one InnoDB transaction |
| `sql/05_live_demo.sql` | Defense script (60-second core demo at the top) |
| `tools/generate_seed.py` | Rebuilds `02_data_seed.sql` and checks every rule first (`pip install bcrypt`); a rebuild is identical except the 79 bcrypt hashes (random salt) |
| `tools/stress_test.py` | 400 requests from 12 concurrent sessions + validation queries |
| `tools/start_mysql.sh` | Starts a local test `mysqld` (Linux sandbox helper) |
| `tests/acceptance_tests.py` | 31 acceptance checks T0–T15 (expected vs actual printed), incl. Q1/Q4/Q5 checks |
| `tests/ai_audit_repro.sql` | AI audit findings: shows C1–C3 fixed, reproduces C4–C8 (rolled-back transactions) |
| `tests/generator_check.sh` | Builds a variant seed with a 600-min CL002 return (1 FO) and checks crew per leg |
| `tests/run_all.sh` | Runs everything on a fresh database and writes `tests/output/` |
| `tests/output/*.txt` | Real output of the last full run |
| `report/AID_report.md`, `report/AID_report.pdf` | AID report source (Markdown export of the Claude Doc) and PDF |

## Run order (MySQL Workbench: File > Open SQL Script)

1. `01_schema_ddl.sql` → 2. `01b_roles_grants.sql` → 3. `02_data_seed.sql` → 4. `03_business_queries.sql`
   (run the queries one by one) → 5. `04_concurrency_control.sql` → 6. `05_live_demo.sql` step by step
   (**not** Execute All: seven steps fail on purpose).
To reset after a demo, run 01, 01b, 02 and 04 again.

`02_data_seed.sql` sets `@seed_load = 1` at the top (and NULL at the end) so its historical audit times
survive the DD's C3 trigger (only a root session may keep them). If 01b is re-run later, re-run 04 too:
01b's clean slate also removes the EXECUTE grants that 04 gives on the procedures.

## Re-running the tests

Needs Linux/macOS, Python 3, the `mysql` client and an **isolated** MySQL 8.0 server where root logs in
without a password (the scripts drop and re-create the `crewline` database and the `demo_scheduler` user).

```bash
tools/start_mysql.sh        # only in the sandbox; otherwise start your own test server
bash tests/run_all.sh       # about 30 s; output in tests/output/
```

Every connection starts with `SET SESSION sql_safe_updates = 1`. Output files: `00_environment`,
`01_acceptance_tests`, `02_stress_test` (seeds 7, 11, 23), `03_business_queries`, `04_live_demo`,
`05_dd_fixes_check`, `06_ai_audit_repro`, `07_generator_check`. The stress test's success / rejection counts vary slightly
between runs because the 12 sessions interleave differently; the validation counts must stay 0
(except "continuity gaps left by a release", which are scheduler follow-ups, not violations).

## Last recorded run

MySQL 8.0.46-0ubuntu0.24.04.6, `sql_safe_updates = 1`, 2026-12-13 11:03 UTC, on the DD's final files:
31 of 31 acceptance checks passed; 1,200 concurrent calls → 207 successes (72 assignments, 135 releases),
993 business-rule rejections, 0 technical errors; the live demo produced exactly its 7 expected errors;
C1–C3 checks: direct INSERT by a scheduler account → error 1142, CALL works; freeze / anonymisation run
with Safe Updates ON; a back-dated audit row is stored with the real time;
the 600-min generator variant loaded with 0 over-crewed legs, 0 rest and 0 continuity failures.

## Notes and limits

* Seed times are relative to the load day (`@d0 = UTC_DATE()`); clock-dependent values (hours left) change with run time.
* Demo password for every user: `CrewLine2026!` (bcrypt hash in `Users.password_hash`).
* The DD's `sp_freeze_expired_certificates()` and `sp_anonymize_deactivated()` now run with Workbench's
  Safe Updates ON (they switch it off inside and restore it); `05_live_demo.sql` section 9 calls them directly.
* BR-11 needs MySQL's time-zone tables (`mysql_tzinfo_to_sql`); without them `CONVERT_TZ` returns NULL and
  only the 10 h rule is checked. The sandbox had them loaded; a default Windows install does not.
* `tools/generate_seed.py` applies BR-01/02 per leg: the n-th member of a role flies only the legs that
  need at least n of that role; a member who skips the last leg(s) starts the next trip with a positioning
  (seed data written as the scheduler's decision). Environment overrides for tests only:
  `CREWLINE_CL002_BLOCK` (default 610) and `CREWLINE_SEED_OUT`.
* `sp_assign_crew` checks rest against the previous and the next rostered duty, also when the flight starts
  a new duty. A return leg rostered before its outbound needs a scheduler-approved positioning; the outbound
  is then added to the same duty.
* `sp_release_crew` never cancels other assignments or approves positioning; it only reports a BR-06
  follow-up in its `follow_up` column.
* Not tested here: the Windows Workbench GUI itself, and the CED application.
