# app.py – fixes after testing on the final CrewLine database

Tested on MySQL 8.0.46 with the team's final files (Madiyar's 01_schema_ddl.sql + 01b_roles_grants.sql,
02_data_seed.sql, 04_concurrency_control.sql), Streamlit 1.68, headless (streamlit.testing AppTest).
The original app.py showed 5 SQL errors on page load, and the Assign / Release forms were disabled.
After the fixes: 19 of 19 checks pass (see test_output.txt). Every change is in app_changes.diff.

## What was broken and what changed

| # | Problem in the original | Fix |
|---|---|---|
| 1 | Operator, crew and release lists read `full_name` / `crew_status` from `v_users_masked`. The view has only `full_name_masked` and no `crew_status` (health data): error 1054, so both forms were disabled | These pickers read `Users` (the columns the scheduler role is granted). The "Masked Users" tab still uses `v_users_masked` |
| 2 | `sp_assign_crew` was called with 3 arguments `(flight, user, reason)`; it needs 5: `(user_id, flight_id, scheduler_id, reason, positioning)`: error 1318 | Correct order and count; added a "Positioning approved (BR-06 exception)" checkbox |
| 3 | `sp_release_crew` was called with `(flight_id, user_id, reason)`; it needs `(assignment_id, scheduler_id, reason)`. The flight id was used as an assignment id, so it targeted another person's assignment | The form passes the selected assignment_id and the session scheduler |
| 4 | 1062 demo copied only the flight number; the unique key is `(flight_number, departure_utc)`, so it inserted a junk flight instead of raising 1062 | Re-inserts an existing flight's number **and** departure time: error 1062, nothing written |
| 5 | `AircraftTypes.model_code` and `AssignmentAuditLogs.action_type` do not exist | `model_name` and `action` |
| 6 | "Rolling 30-Day Flight Hours (BR-05)" counted cabin crew and future flights, and used planned times | Pilots only, legs flown in the last 30 days, actual block times where recorded (Hande Sezer: 5,700 min = 95.0 h, AT RISK) |
| 7 | "Under-Crewed Legs" counted cancelled and past flights | Upcoming PLANNED/CONFIRMED flights only (equals `v_dashboard_kpis.understaffed_flights`) |
| 8 | "Delete Flight" deleted the selected flight without asking | Needs a confirmation tick first |
| 9 | Error 3819 (CHECK, e.g. empty reason) and 1318 had no friendly message | Added to `format_mysql_error` |

Not changed: layout, tabs, retry on deadlock 1213, parameterised queries, the other error messages.

## Notes
- Needs Python 3.10+ (`int | None`). `use_container_width` gives deprecation warnings on new Streamlit; it still works.
- The app connects as `root` by default (DB_USER env var). With a `crewline_scheduler` account the roster
  still works (procedures), but direct writes such as Delete Flight are denied (1142), as the DD's grants intend.
- Run: `pip install streamlit mysql-connector-python pandas` then `streamlit run app.py`
  (set DB_PASSWORD, and DB_USER if not root).
