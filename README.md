# CrewLine – Airline Crew Scheduling & Compliance Management System

Squad 24 · Database Systems I · Lab 3 final project

| Member | Role |
|---|---|
| Deniz Yüce | Business Owner (BO) |
| Madiyar Orakbay | Database Designer (DD) |
| Aras Ali Aydın | AI Developer (AID) |
| Mohammed Sinani Ally | Client & Endpoint Developer (CED) |

## Repository layout

| Path | Content |
|---|---|
| `sql/01_schema_ddl.sql` | Schema: 15 tables, 11 views, 12 triggers, stored procedures, daily event (DD) |
| `sql/01b_roles_grants.sql` | MySQL roles and grants, deny by default (DD) |
| `sql/02_data_seed.sql` | Seed data: 1,968 rows obeying business rules BR-01 to BR-13 (AID) |
| `sql/03_business_queries.sql` | Six analytics queries with window functions and CTEs (AID) |
| `sql/04_concurrency_control.sql` | `sp_assign_crew` / `sp_release_crew`: SELECT … FOR UPDATE transactions (AID) |
| `sql/05_live_demo.sql` | Step-by-step live demo script (run statement by statement) |
| `app/app.py` | Streamlit operations & rostering portal (CED) |
| `tools/` | Seed generator, concurrency stress test |
| `tests/` | Acceptance tests, AI audit reproduction, app test, recorded outputs |
| `docs/` | Reports |

## Quick start

1. MySQL 8.0 (tested on 8.0.46). With Docker:
   ```
   docker run --name crewline-mysql -e MYSQL_ROOT_PASSWORD=<password> -p 127.0.0.1:3306:3306 -d mysql:8.0
   ```
2. Run the scripts in this order (MySQL Workbench: open each file and run the whole script):
   `01_schema_ddl.sql` → `01b_roles_grants.sql` → `02_data_seed.sql` → `03_business_queries.sql` → `04_concurrency_control.sql`.
   Running them again resets the database.
3. Start the application (Python 3.10+):
   ```
   pip install streamlit mysql-connector-python pandas
   cd app
   streamlit run app.py --server.address 127.0.0.1
   ```
   Connection settings come from the environment variables `DB_HOST`, `DB_PORT`, `DB_USER`,
   `DB_PASSWORD` and `DB_NAME` (defaults: 127.0.0.1, 3306, root, empty, crewline).

All people, national IDs and e-mail addresses in the seed data are fictitious.
Details of the AID deliverables and the test suite: `docs/AID_README.md`.
