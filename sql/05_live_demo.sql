-- =============================================================================
--  CrewLine  -  05_live_demo.sql  -  Step-by-step script for the live defense (AID part)
--  Squad 24 / Database Systems I            Author: Aras Ali Aydin (AI Developer)
--
--  Do NOT run this file with "Execute all": several steps are SUPPOSED to fail, and Workbench
--  stops at the first error.  Put the cursor in one statement and press Ctrl+Enter.
--  Needs: 01 -> 01b -> 02 -> 04 already run.  To reset the data afterwards, run 01, 01b, 02, 04 again.
-- =============================================================================
USE crewline;

--  60-SECOND CORE DEMO (inside the squad's 5-minute live part; the rest stays ready for questions):
--    1. Section 1: v_dashboard_kpis and Q1 (Hande Sezer, 95 h)                    ~10 s
--    2. Section 2, first CALL: BR-05 rejection                                       ~10 s
--    3. Section 4: the two-tab race (tab 2 waits, then is rejected)                  ~25 s
--    4. Section 6: rollback (duty count unchanged) + v_audit_sequence_check          ~15 s

-- ---- Before the demo (C7 of the AI audit) -----------------------------------------------------
SET SQL_SAFE_UPDATES = 1;   -- Workbench default; the AID procedures run with it ON (section 9 handles the DD ones)
SELECT VERSION() AS mysql_version, @@SESSION.sql_safe_updates AS safe_updates;
SELECT CONVERT_TZ('2026-12-14 12:00', '+00:00', 'America/New_York') IS NOT NULL AS tz_tables_loaded;
--  1 = BR-11 (24 h after a time-zone change > 4 h) is checked; 0 = time-zone tables missing, only BR-04 (10 h)

-- ---- 0. Names used below (looked up, so the script does not depend on id numbers) ----------
SET @elif      = (SELECT user_id FROM Users WHERE email = 'elif.yildiz@crewline.example');    -- SCHEDULER (tab 1)
SET @burak     = (SELECT user_id FROM Users WHERE email = 'burak.sahin@crewline.example');    -- SCHEDULER (tab 2)
SET @heavy_cap = (SELECT user_id FROM Users WHERE email = 'hande.sezer@crewline.example');    -- ~94 h in 30 days
SET @free_cap  = (SELECT user_id FROM Users WHERE email = 'asli.ekinci@crewline.example');    -- free wide-body captain
SET @race_cap  = (SELECT user_id FROM Users WHERE email = 'mustafa.koc@crewline.example');    -- free narrow-body captain
SET @leave_cap = (SELECT user_id FROM Users WHERE email = 'yasemin.polat@crewline.example');  -- approved leave days +3..+7
SET @sick_cc   = (SELECT user_id FROM Users WHERE email = 'gamze.polat@crewline.example');    -- reported sick today
SET @free_fo   = (SELECT user_id FROM Users WHERE email = 'nihan.ozkan@crewline.example');    -- free narrow-body first officer
SET @sim_cap   = (SELECT user_id FROM Users WHERE email = 'nazli.ucar@crewline.example');     -- A321neo simulator check expired
SET @rest_fo   = (SELECT user_id FROM Users WHERE email = 'volkan.avci@crewline.example');    -- duty ends day +3 at 12:50 UTC
SET @rest_fail = (SELECT flight_id FROM Flights WHERE flight_number = 'CL2150' AND departure_utc > UTC_TIMESTAMP());  -- duty from 22:49
SET @rest_ok   = (SELECT flight_id FROM Flights WHERE flight_number = 'CL2350' AND departure_utc > UTC_TIMESTAMP());  -- duty from 22:50
SET @jfk_out   = (SELECT flight_id FROM Flights WHERE flight_number = 'CL001' AND departure_utc > UTC_TIMESTAMP());
SET @jfk_back  = (SELECT flight_id FROM Flights WHERE flight_number = 'CL002' AND departure_utc > UTC_TIMESTAMP());
SET @esb_out   = (SELECT flight_id FROM Flights WHERE flight_number = 'CL2140' AND DATE(departure_utc) = UTC_DATE() + INTERVAL 6 DAY);
SET @esb_back  = (SELECT flight_id FROM Flights WHERE flight_number = 'CL2141' AND DATE(departure_utc) = UTC_DATE() + INTERVAL 6 DAY);
SET @adb_out   = (SELECT flight_id FROM Flights WHERE flight_number = 'CL2310' AND DATE(departure_utc) = UTC_DATE() + INTERVAL 6 DAY);

-- ---- 1. The situation today ------------------------------------------------------------------
SELECT * FROM v_dashboard_kpis;
SELECT flight_number, departure_utc, short_captains, short_first_officers, short_cabin_total
  FROM v_flight_crew_coverage
 WHERE is_fully_crewed = 0 AND flight_status IN ('PLANNED', 'CONFIRMED') AND departure_utc > UTC_TIMESTAMP()
 ORDER BY departure_utc;

-- ---- 2. Business rules the transaction enforces (each CALL must FAIL) --------------------------
CALL sp_assign_crew(@heavy_cap, @jfk_out, @elif, 'Captain for New York', FALSE);   -- BR-05: 100 h limit
CALL sp_assign_crew(@leave_cap, @esb_out, @elif, 'Day +6 roster', FALSE);          -- approved leave (DD trigger)
CALL sp_assign_crew(@sick_cc,   @esb_out, @elif, 'Day +6 roster', FALSE);          -- BR-08: crew member is SICK
CALL sp_assign_crew(@free_cap,  @esb_out, @elif, 'Day +6 roster', FALSE);          -- BR-03: no A320neo type rating
CALL sp_assign_crew(@sim_cap,   @adb_out, @elif, 'Day +6 roster', FALSE);          -- BR-03: A321neo simulator check expired

-- ---- 2b. BR-04 boundary: rest = end of the previous duty -> start of the new duty ------------------
SELECT duty_end_utc FROM DutyPeriods WHERE user_id = @rest_fo ORDER BY duty_start_utc DESC LIMIT 1;   -- 12:50
CALL sp_assign_crew(@rest_fo, @rest_fail, @elif, 'Night flight to Ankara', FALSE);  -- FAILS: only 9 h 59 min rest
CALL sp_assign_crew(@rest_fo, @rest_ok,   @elif, 'Night flight to Izmir',  FALSE);  -- OK: exactly 10 h 00 min

-- ---- 3. A correct assignment, then the return leg ----------------------------------------------
CALL sp_assign_crew(@free_cap, @jfk_out,  @elif, 'Captain for New York', FALSE);   -- OK
CALL sp_assign_crew(@free_cap, @jfk_back, @elif, 'Captain for New York return', FALSE);   -- OK (layover >= 24 h, BR-11)
SELECT * FROM AssignmentAuditLogs ORDER BY audit_no DESC LIMIT 2;                   -- audit rows, gapless numbers

-- ---- 4. THE RACE CONDITION: two schedulers, same captain, overlapping flights ------------------
--  Open a second query tab (tab 2) and run section 0 there too.
--  TAB 1 (Elif): keeps the locks for 15 seconds so the waiting is visible
SET @demo_pause_seconds = 15;
CALL sp_assign_crew(@race_cap, @esb_out, @elif, 'Day +6 roster (tab 1)', FALSE);
SET @demo_pause_seconds = 0;
--  TAB 2 (Burak): run this within the 15 seconds.  It WAITS on the FOR UPDATE lock of the
--  captain's Users row; when tab 1 commits, it sees tab 1's assignment and is rejected:
--  "Overlapping assignment: crew member is already on a flight at that time"
--    CALL sp_assign_crew(@race_cap, @adb_out, @burak, 'Day +6 roster (tab 2)', FALSE);
--  Without FOR UPDATE both tabs would read "no conflict" and the captain would fly two aircraft.

-- What a waiting session looks like (run in a third tab while tab 2 waits):
SELECT r.trx_mysql_thread_id AS waiting_thread, b.trx_mysql_thread_id AS blocking_thread,
       w.OBJECT_NAME AS locked_table, w.LOCK_MODE
  FROM performance_schema.data_lock_waits lw
  JOIN performance_schema.data_locks w ON w.ENGINE_LOCK_ID = lw.REQUESTING_ENGINE_LOCK_ID
  JOIN information_schema.INNODB_TRX r ON r.trx_id = lw.REQUESTING_ENGINE_TRANSACTION_ID
  JOIN information_schema.INNODB_TRX b ON b.trx_id = lw.BLOCKING_ENGINE_TRANSACTION_ID;

-- ---- 5. The return leg joins the same duty period (round trip = one duty) ----------------------
CALL sp_assign_crew(@race_cap, @esb_back, @elif, 'Day +6 roster', FALSE);
SELECT d.duty_id, d.duty_start_utc, d.duty_end_utc, f.flight_number
  FROM CrewAssignments ca JOIN Flights f USING (flight_id) JOIN DutyPeriods d ON d.duty_id = ca.duty_id
 WHERE ca.user_id = @race_cap AND f.departure_utc > UTC_TIMESTAMP();

-- ---- 6. ROLLBACK: a failing step undoes the whole transaction ---------------------------------
--  Every check passes, the duty period and the assignment are inserted, but the audit row has an
--  empty reason -> error 3819 at the LAST step.  The handler rolls back the duty and the assignment too.
SET @before = (SELECT COUNT(*) FROM DutyPeriods);
CALL sp_assign_crew(@free_fo, @esb_out, @elif, '   ', FALSE);   -- fails: Check constraint 'ck_aal_reason'
SELECT @before AS duties_before, COUNT(*) AS duties_after FROM DutyPeriods;   -- same number: nothing half-written
SELECT COUNT(*) AS assignments_of_free_fo FROM CrewAssignments WHERE user_id = @free_fo AND flight_id = @esb_out;   -- 0

-- ---- 7. Release (BR-08) and the gapless audit trail --------------------------------------------
SET @a = (SELECT assignment_id FROM CrewAssignments WHERE user_id = @race_cap AND flight_id = @esb_back);
CALL sp_release_crew(@a, @elif, 'Crew member unavailable');
SELECT * FROM v_audit_sequence_check;          -- empty result = no gap in the legal numbering
-- ---- 8. The only write path is the procedure (C1 of the AI audit) -------------------------------
--  01b_roles_grants.sql gives crewline_scheduler no INSERT/UPDATE on CrewAssignments, DutyPeriods
--  and AssignmentAuditLogs; 04 grants EXECUTE on the procedures.
--  As root, create a demo scheduler account once:
CREATE USER IF NOT EXISTS 'demo_scheduler'@'localhost' IDENTIFIED BY 'CrewLine2026!';
GRANT 'crewline_scheduler' TO 'demo_scheduler'@'localhost';
SET DEFAULT ROLE 'crewline_scheduler' TO 'demo_scheduler'@'localhost';
--  Then open a NEW Workbench connection as demo_scheduler (password CrewLine2026!) and run:
--    USE crewline;
--    INSERT INTO CrewAssignments (user_id, flight_id, duty_id) VALUES (1, 1, 1);
--        -> ERROR 1142: INSERT command denied (a direct write is impossible)
--    CALL sp_assign_crew((SELECT user_id FROM Users WHERE full_name = 'Nihan Özkan'),
--                        (SELECT flight_id FROM Flights WHERE flight_number = 'CL2140'
--                            AND DATE(departure_utc) = UTC_DATE() + INTERVAL 6 DAY),
--                        1, 'Roster via the procedure', FALSE);
--        -> works: every rule is checked, the assignment and its audit row are written

-- ---- 9. DD procedures from the BO demo plan (C2 fixed: they run with Safe Updates ON) ------------
CALL sp_freeze_expired_certificates();              -- BR-07: freezes the expired certificates
CALL sp_anonymize_deactivated(1095);                -- KVKK Art. 7: anonymises the employee who left 1,300 days ago
SELECT @@SESSION.sql_safe_updates AS safe_updates_after_calls;   -- still 1: the procedures restore it
SELECT full_name, certificate_type, cert_state FROM v_certificate_status WHERE cert_state = 'FROZEN';
SELECT user_id, full_name, email, deactivated_at FROM Users WHERE deactivated_at IS NOT NULL;
-- ===================================== END ===================================
