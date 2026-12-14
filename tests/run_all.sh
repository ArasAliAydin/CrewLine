#!/bin/bash
# CrewLine AID - runs every test and stores the real output in tests/output/.
# Needs a MySQL 8.0 server where root can log in without a password (an isolated test instance).
# Every connection starts with SET SESSION sql_safe_updates = 1.
set -u
cd "$(dirname "$0")/.."
OUT=tests/output; mkdir -p $OUT
SQL=sql
fresh() {   # clean database from the final scripts, Safe Updates ON in every connection
  mysql -uroot -e "DROP DATABASE IF EXISTS crewline; DROP USER IF EXISTS 'demo_scheduler'@'localhost';"
  for f in "$@"; do
    (echo "SET SESSION sql_safe_updates = 1;"; cat $SQL/$f) | mysql -uroot --default-character-set=utf8mb4 --show-warnings >/tmp/run_$f.log 2>&1 \
      || { echo "LOAD FAILED: $f"; cat /tmp/run_$f.log; }
  done
}
BASE="01_schema_ddl.sql 01b_roles_grants.sql 02_data_seed.sql 04_concurrency_control.sql"

{
  echo "== Environment"
  mysql -uroot -N -e "SET SESSION sql_safe_updates = 1; SELECT CONCAT('MySQL ', VERSION(), ' (', @@version_comment, '), sql_safe_updates = ', @@SESSION.sql_safe_updates, ', transaction_isolation default = ', @@GLOBAL.transaction_isolation);"
  date -u +"run at %Y-%m-%d %H:%M UTC"
} > $OUT/00_environment.txt

echo "1/7 acceptance tests";   python3 tests/acceptance_tests.py > $OUT/01_acceptance_tests.txt 2>&1

echo "2/7 stress test (3 seeds)"
: > $OUT/02_stress_test.txt
for seed in 7 11 23; do fresh $BASE; python3 tools/stress_test.py $seed >> $OUT/02_stress_test.txt 2>&1; echo >> $OUT/02_stress_test.txt; done

echo "3/7 analytics queries";  fresh $BASE
(echo "SET SESSION sql_safe_updates = 1;"; cat $SQL/03_business_queries.sql) | mysql -uroot --default-character-set=utf8mb4 -t > $OUT/03_business_queries.txt 2>&1

echo "4/7 live demo script";   fresh $BASE
{
  echo "05_live_demo.sql run statement by statement (--force) with Safe Updates ON; the 30-second race pause is skipped."
  echo "Expected errors are the steps marked FAILS / must FAIL in the script."
  echo
  (echo "SET SESSION sql_safe_updates = 1;"; grep -v "demo_pause_seconds = 15" $SQL/05_live_demo.sql) \
    | mysql -uroot --default-character-set=utf8mb4 --force -t 2>&1
} > $OUT/04_live_demo.txt

echo "5/7 DD fixes C1-C3 (merged by the DD)";  fresh $BASE
{
  echo "Order: 01 -> 01b -> 02 -> 03 -> 04 (all with Safe Updates ON): load logs below are empty when clean"
  for f in 01_schema_ddl.sql 01b_roles_grants.sql 02_data_seed.sql 04_concurrency_control.sql; do
    echo "-- $f: $(grep -cE 'ERROR|Warning' /tmp/run_$f.log) errors/warnings"; done
  echo; echo "C3: oldest / newest seeded audit time and a back-dating attempt by the application"
  mysql -uroot crewline -t -e "SET SESSION sql_safe_updates = 1; SELECT MIN(changed_at_utc) oldest, MAX(changed_at_utc) newest FROM AssignmentAuditLogs;
    SET @app_user_id = 1; INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES (1, 1, 'UPDATE', 'back-dating attempt', '2020-01-01');
    SELECT changed_at_utc AS stored_time_of_attempt FROM AssignmentAuditLogs ORDER BY audit_no DESC LIMIT 1;"
  echo "C1: account with role crewline_scheduler"
  mysql -uroot -e "CREATE USER 'demo_scheduler'@'localhost' IDENTIFIED BY 'CrewLine2026!'; GRANT 'crewline_scheduler' TO 'demo_scheduler'@'localhost'; SET DEFAULT ROLE 'crewline_scheduler' TO 'demo_scheduler'@'localhost';"
  echo "direct INSERT:"; mysql -udemo_scheduler -pCrewLine2026! --default-character-set=utf8mb4 crewline -e "SET SESSION sql_safe_updates = 1; INSERT INTO CrewAssignments (user_id, flight_id, duty_id) VALUES (1, 1, 1);" 2>&1 | grep -v Warning
  echo "CALL sp_assign_crew:"; mysql -udemo_scheduler -pCrewLine2026! --default-character-set=utf8mb4 crewline -e "SET SESSION sql_safe_updates = 1;
    CALL sp_assign_crew((SELECT user_id FROM Users WHERE full_name = 'Nihan Özkan'),
                        (SELECT flight_id FROM Flights WHERE flight_number = 'CL2140' AND DATE(departure_utc) = UTC_DATE() + INTERVAL 6 DAY),
                        1, 'Roster via the procedure', FALSE);" 2>&1 | grep -v Warning
  echo; echo "C2: the DD's freeze and anonymisation procedures with Safe Updates ON (as root)"
  mysql -uroot --default-character-set=utf8mb4 crewline -t -e "SET SESSION sql_safe_updates = 1;
    CALL sp_freeze_expired_certificates();
    CALL sp_anonymize_deactivated(1095);
    SELECT @@SESSION.sql_safe_updates AS safe_updates_after_calls,
           (SELECT COUNT(*) FROM CertificateAuditLogs WHERE action = 'FREEZE' AND changed_by_user_id IS NULL) AS frozen_by_job,
           (SELECT crew_status FROM Users WHERE email = 'levent.duman@crewline.example') AS crew_with_expired_medical;" 2>&1
} > $OUT/05_dd_fixes_check.txt 2>&1

echo "6/7 AI audit reproduction"; fresh $BASE
mysql -uroot --default-character-set=utf8mb4 --force -t < tests/ai_audit_repro.sql > $OUT/06_ai_audit_repro.txt 2>&1

echo "7/7 seed generator: per-leg crew requirements (CL002 = 600 min variant)"
bash tests/generator_check.sh > $OUT/07_generator_check.txt 2>&1

fresh $BASE   # leave a clean database behind
grep -h "checks passed" $OUT/01_acceptance_tests.txt
