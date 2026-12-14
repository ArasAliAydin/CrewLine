-- =============================================================================
--  CrewLine  -  tests/ai_audit_repro.sql  -  AI audit findings C1-C8 on the final DD files
--  C1, C2 and C3 were fixed by the DD (01_schema_ddl.sql / 01b_roles_grants.sql, 13 Dec 2026): their
--  blocks show the fixed behaviour.  C4-C8 are still open and are reproduced.
--  Run as root on a fresh database (01 -> 01b -> 02 -> 04).
--  Every change is made inside a transaction and rolled back, so the data is unchanged.
--  Use:  mysql -uroot --force -t < tests/ai_audit_repro.sql
-- =============================================================================
USE crewline;
SET SESSION sql_safe_updates = 1;
SELECT VERSION() AS mysql_version, @@SESSION.sql_safe_updates AS safe_updates;

-- C1  FIXED.  Overlap / rest / 100 h checks live only in sp_assign_crew.  The triggers still accept two
--     overlapping legs written directly by a privileged account (root, below), but the scheduler role no
--     longer has INSERT/UPDATE on the roster tables: its only write path is the procedures.
--     (Denied direct INSERT for a crewline_scheduler account: tests/output/05_dd_fixes_check.txt, error 1142.)
START TRANSACTION;
SET @app_user_id = 1;
SET @u  = (SELECT user_id FROM Users WHERE email = 'mustafa.koc@crewline.example');
SET @f1 = (SELECT flight_id FROM Flights WHERE flight_number = 'CL2140' AND DATE(departure_utc) = UTC_DATE() + INTERVAL 6 DAY);
SET @f2 = (SELECT flight_id FROM Flights WHERE flight_number = 'CL2310' AND DATE(departure_utc) = UTC_DATE() + INTERVAL 6 DAY);
INSERT INTO DutyPeriods (user_id, duty_start_utc, duty_end_utc)
  SELECT @u, departure_utc - INTERVAL 1 HOUR, arrival_utc + INTERVAL 2 HOUR FROM Flights WHERE flight_id = @f1;
SET @d = LAST_INSERT_ID();
INSERT INTO CrewAssignments (user_id, flight_id, duty_id) VALUES (@u, @f1, @d), (@u, @f2, @d);
SELECT 'C1' AS finding, COUNT(*) AS overlapping_legs_accepted_from_root
  FROM CrewAssignments WHERE user_id = @u AND flight_id IN (@f1, @f2);
SELECT 'C1' AS finding, COUNT(*) AS scheduler_write_grants_on_roster_tables
  FROM information_schema.TABLE_PRIVILEGES
 WHERE GRANTEE = "'crewline_scheduler'@'%'"
   AND TABLE_NAME IN ('CrewAssignments', 'DutyPeriods', 'AssignmentAuditLogs')
   AND PRIVILEGE_TYPE IN ('INSERT', 'UPDATE');                       -- expected: 0
ROLLBACK;

-- C2  FIXED.  The DD's freeze / anonymisation procedures switch Safe Updates off inside and restore the
--     caller's setting, so they run in Workbench's default mode.  Run inside our transaction and rolled back.
START TRANSACTION;
CALL sp_freeze_expired_certificates();          -- expected: no error
SELECT 'C2' AS finding,
       (SELECT COUNT(*) FROM CertificateAuditLogs WHERE action = 'FREEZE' AND changed_by_user_id IS NULL) AS certificates_frozen_by_job,
       (SELECT crew_status FROM Users WHERE email = 'levent.duman@crewline.example') AS status_of_crew_with_expired_medical,
       @@SESSION.sql_safe_updates AS safe_updates_after_call;
CALL sp_anonymize_deactivated(1095);            -- expected: no error, 1 user anonymised
ROLLBACK;

-- C3  FIXED.  An application session cannot back-date an audit row: the trigger stores the real time.
START TRANSACTION;
SET @app_user_id = 1;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
VALUES (1, 1, 'UPDATE', 'back-dated entry', '2020-01-01 00:00:00');
SELECT 'C3' AS finding, audit_no, changed_at_utc AS stored_time,
       changed_at_utc >= UTC_TIMESTAMP() - INTERVAL 1 MINUTE AS real_time_kept
  FROM AssignmentAuditLogs ORDER BY audit_no DESC LIMIT 1;
ROLLBACK;

-- C4  OPEN.  A renewal silently lifts a manual freeze
START TRANSACTION;
SET @app_user_id = (SELECT user_id FROM Users WHERE email = 'murat.koc@crewline.example');   -- OFFICER
SET @c = (SELECT certificate_id FROM CertificateAuditLogs WHERE action = 'FREEZE' LIMIT 1);
UPDATE CrewCertificates SET issued_on = UTC_DATE() WHERE certificate_id = @c;
SELECT 'C4' AS finding, action, old_is_frozen, new_is_frozen FROM CertificateAuditLogs
 WHERE certificate_id = @c ORDER BY audit_no;
ROLLBACK;

-- C5  OPEN.  No plausibility checks: a 2-year augmented duty for an office user, actual times in 2099
START TRANSACTION;
INSERT INTO DutyPeriods (user_id, duty_start_utc, duty_end_utc, is_augmented)
VALUES (1, '2030-01-01 00:00', '2031-12-31 00:00', TRUE);
INSERT INTO FlightActuals (flight_id, actual_block_out_utc, actual_block_in_utc)
  SELECT flight_id, '2099-01-01 00:00', '2099-01-01 03:00' FROM Flights
   WHERE flight_number = 'CL3240' AND departure_utc > UTC_TIMESTAMP() LIMIT 1;
SELECT 'C5' AS finding, (SELECT COUNT(*) FROM DutyPeriods WHERE user_id = 1) AS duties_of_office_user,
       (SELECT COUNT(*) FROM FlightActuals WHERE YEAR(actual_block_out_utc) = 2099) AS actuals_in_2099;
ROLLBACK;

-- C6  OPEN (design).  One counter row serialises every audit insert (design evidence: a single row per series)
SELECT 'C6' AS finding, series_code, last_number FROM DocumentSequences;
--     Contention under load: see tests/output/02_stress_test.txt (12 workers, 0 lock-wait timeouts)

-- C7  OPEN.  BR-11 depends on MySQL's time-zone tables
SELECT 'C7' AS finding, CONVERT_TZ('2026-12-14 12:00', '+00:00', 'America/New_York') AS converted,
       (SELECT COUNT(*) FROM mysql.time_zone_name) AS time_zone_names_loaded;
--     NULL / 0 on a server without the tables (the Windows default); BR-11 is then skipped.

-- C8  OPEN.  Status history starts only at the first change
SELECT 'C8' AS finding, COUNT(*) AS crew_without_history,
       (SELECT COUNT(*) FROM Users WHERE app_role = 'CREW') AS crew_total
  FROM Users u WHERE app_role = 'CREW'
   AND NOT EXISTS (SELECT 1 FROM CrewStatusHistory h WHERE h.user_id = u.user_id);
-- ===================================== END ===================================
