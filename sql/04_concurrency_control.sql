-- =============================================================================
--  CrewLine: Enterprise Airline Crew Scheduling & Compliance Management System
--  04_concurrency_control.sql  -  Race-condition-safe roster transactions (Lab 3 final)
--  Squad 24 / Database Systems I            Author: Aras Ali Aydin (AI Developer)
--
--  RUN ORDER: 01_schema_ddl.sql -> 01b_roles_grants.sql -> 02_data_seed.sql
--             -> 03_business_queries.sql -> 04_concurrency_control.sql
--  This file only creates two procedures; it changes no data.  The live demo (two Workbench
--  tabs, one scheduler waiting for the other) is in 05_live_demo.sql.
--
--  THE RACE CONDITION
--  Two schedulers assign the same crew member to two overlapping flights at the same moment.
--  Without a lock both read "no conflict", both INSERT, and the person is rostered on two
--  aircraft at once.  UNIQUE (user_id, flight_id) cannot stop it, because the flights differ.
--
--  THE FIX (sp_assign_crew)
--    1. SELECT ... FROM Users WHERE user_id = ? FOR UPDATE   -> one scheduler per crew member
--    2. SELECT ... FROM Flights WHERE flight_id = ? FOR UPDATE -> one scheduler per flight
--       (stops two schedulers from both filling the last free seat of a flight)
--       Locks are taken in the same order everywhere (Users -> Flights), which reduces the risk
--       of circular waits; no deadlock occurred in the tested workload (tools/stress_test.py).
--       If InnoDB ever reports a deadlock (error 1213), the transaction is rolled back and the
--       application simply retries the CALL.
--    3. Only after the locks: every rule is checked on the latest committed data
--       (READ COMMITTED: each SELECT sees what other sessions have committed so far).
--    4. Duty period, assignment and audit row are written in the same transaction:
--       COMMIT saves all three, any error triggers ROLLBACK of all three (BR-09).
--
--  Rules checked here (the ones a CHECK or trigger cannot see, DD report section 6):
--    BR-01/02  the flight still needs this crew role
--    BR-03/07  every certificate the role needs is issued before departure and usable until
--              landing (pilots: medical, type
--              rating and simulator check for this aircraft, instrument, language, MCC;
--              cabin crew: medical, CRM, dangerous goods)
--    BR-04     >= 10 h rest between duties: end of the previous duty (later of planned duty end and
--              actual block-in) -> start of this duty; the same measure as the DD's v_crew_rest_gaps.
--              Checked in both directions: against the previous duty and against the next duty
--              already rostered (also when this flight starts a new duty)
--    BR-11     >= 24 h rest after a time-zone change of more than 4 h
--    BR-05     <= 100 flight hours in every 30-day window that contains the flight (pilots),
--              actual times where recorded, computed in minutes
--    BR-06     airport continuity, or an approved positioning
--    BR-08     crew status ACTIVE or STANDBY
--    BR-13     duty <= 14 h unless augmented on an aircraft with a crew rest area
--    no overlapping flights.  The DD triggers add: role CREW, duty covers the flight, no approved
--    leave (trg_ca_bi) and actor = SCHEDULER + gapless audit number (trg_aal_bi).
--
--  BR-11 needs MySQL's time-zone tables for CONVERT_TZ.  If they are not loaded (default on
--  Windows), CONVERT_TZ returns NULL and the 24 h rule is skipped; the 10 h rule always applies.
--  Load them with mysql_tzinfo_to_sql (Linux/macOS) or the timezone SQL package (Windows).
-- =============================================================================
USE crewline;

DROP PROCEDURE IF EXISTS sp_assign_crew;
DROP PROCEDURE IF EXISTS sp_release_crew;

DELIMITER //

-- -----------------------------------------------------------------------------
-- sp_assign_crew: assign one crew member to one flight.
--   p_positioning = TRUE  when the crew member travels to the departure airport as a passenger
--   (BR-06 exception, stored in CrewAssignments.positioning_approved).
--   Demo only: SET @demo_pause_seconds = 15 before the CALL keeps the locks for 15 s, so a
--   second Workbench tab can be seen waiting (05_live_demo.sql).
-- -----------------------------------------------------------------------------
CREATE PROCEDURE sp_assign_crew(
    IN p_user_id      INT,
    IN p_flight_id    INT,
    IN p_scheduler_id INT,
    IN p_reason       VARCHAR(255),
    IN p_positioning  BOOLEAN)
BEGIN
  DECLARE v_app_role, v_crew_role VARCHAR(25);
  DECLARE v_status, v_flight_status VARCHAR(20);
  DECLARE v_base, v_dep_ap, v_arr_ap CHAR(3);
  DECLARE v_dep, v_arr, v_duty_start, v_duty_end, v_prev_end, v_next_start DATETIME;
  DECLARE v_ac_id INT;
  DECLARE v_relief, v_aug BOOLEAN;
  DECLARE v_short, v_conflicts, v_duty_id, v_assignment_id, v_prev_duty, v_next_duty INT;
  DECLARE v_prev_ap, v_next_ap CHAR(3);
  DECLARE v_prev_tz_gap, v_this_tz_gap, v_need INT;
  DECLARE v_hours DECIMAL(8,2);
  DECLARE v_msg VARCHAR(200);
  DECLARE v_missing VARCHAR(35);
  DECLARE v_rest_min INT;
  DECLARE v_max_window_min INT;
  DECLARE v_next_pos BOOLEAN;
  DECLARE v_released_row, v_old_duty INT;
  DECLARE v_extend_back BOOLEAN DEFAULT FALSE;

  -- any error (including our own SIGNALs and the triggers' SIGNALs): undo everything, report it
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    ROLLBACK;
    SET @app_user_id = NULL;
    RESIGNAL;
  END;

  SET @app_user_id = p_scheduler_id;        -- actor for trg_aal_bi (must be a SCHEDULER, BR-10)
  SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
  START TRANSACTION;

  -- 1. Lock the crew member.  A second scheduler working on the same person waits here.
  SELECT app_role, crew_role, crew_status, home_base_code
    INTO v_app_role, v_crew_role, v_status, v_base
    FROM Users WHERE user_id = p_user_id
     FOR UPDATE;
  IF v_app_role IS NULL OR v_app_role <> 'CREW' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Only an active crew member can be assigned';
  END IF;
  IF v_status NOT IN ('ACTIVE', 'STANDBY') THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-08: crew member is not available (status must be ACTIVE or STANDBY)';
  END IF;

  -- 2. Lock the flight (always after the person).
  SELECT f.departure_utc, f.arrival_utc, f.departure_airport_code, f.arrival_airport_code,
         f.aircraft_type_id, f.flight_status, a.relief_rest_area
    INTO v_dep, v_arr, v_dep_ap, v_arr_ap, v_ac_id, v_flight_status, v_relief
    FROM Flights f JOIN AircraftTypes a ON a.aircraft_type_id = f.aircraft_type_id
   WHERE f.flight_id = p_flight_id
     FOR UPDATE OF f;
  IF v_dep IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Flight does not exist';
  END IF;
  IF v_flight_status NOT IN ('PLANNED', 'CONFIRMED') OR v_dep <= UTC_TIMESTAMP() THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Flight is not open for crewing (cancelled, completed or departed)';
  END IF;

  IF COALESCE(@demo_pause_seconds, 0) > 0 THEN   -- demo only: hold both locks so tab 2 must wait
    DO SLEEP(@demo_pause_seconds);
  END IF;

  -- 3. BR-03 / BR-07: every certificate the role needs must be usable (issued, not expired, not
  --    frozen) until the flight lands.  Pilots: medical, type rating AND simulator check for this
  --    aircraft type, instrument rating, language proficiency, MCC.  Cabin crew: medical, CRM,
  --    dangerous goods.  Expiry comes from v_certificate_status (never stored).
  SELECT r.certificate_type INTO v_missing
      FROM (SELECT 'MEDICAL' AS certificate_type, CAST(NULL AS SIGNED) AS aircraft_type_id
            UNION ALL SELECT 'TYPE_RATING',     v_ac_id FROM DUAL WHERE v_crew_role IN ('CAPTAIN', 'FIRST_OFFICER')
            UNION ALL SELECT 'SIMULATOR',       v_ac_id FROM DUAL WHERE v_crew_role IN ('CAPTAIN', 'FIRST_OFFICER')
            UNION ALL SELECT 'INSTRUMENT',      NULL    FROM DUAL WHERE v_crew_role IN ('CAPTAIN', 'FIRST_OFFICER')
            UNION ALL SELECT 'LANGUAGE',        NULL    FROM DUAL WHERE v_crew_role IN ('CAPTAIN', 'FIRST_OFFICER')
            UNION ALL SELECT 'MCC',             NULL    FROM DUAL WHERE v_crew_role IN ('CAPTAIN', 'FIRST_OFFICER')
            UNION ALL SELECT 'CRM',             NULL    FROM DUAL WHERE v_crew_role NOT IN ('CAPTAIN', 'FIRST_OFFICER')
            UNION ALL SELECT 'DANGEROUS_GOODS', NULL    FROM DUAL WHERE v_crew_role NOT IN ('CAPTAIN', 'FIRST_OFFICER')) r
     WHERE NOT EXISTS (SELECT 1 FROM v_certificate_status c
                        WHERE c.user_id = p_user_id AND c.certificate_type = r.certificate_type
                          AND (r.aircraft_type_id IS NULL OR c.aircraft_type_id = r.aircraft_type_id)
                          AND c.is_usable = 1
                          AND c.issued_on <= DATE(v_dep)                    -- issued before the flight
                          AND (c.expires_on IS NULL OR c.expires_on >= DATE(v_arr)))  -- valid until landing
     LIMIT 1;
  IF v_missing IS NOT NULL THEN
    SET v_msg = CONCAT('BR-03: no usable ', v_missing, ' certificate',
                       IF(v_missing IN ('TYPE_RATING', 'SIMULATOR'), ' for this aircraft type', ''),
                       ' (missing, expired or frozen)');
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
  END IF;

  -- 4. BR-01 / BR-02: the flight must still need this role (v_flight_crew_coverage, released rows do not count)
  SELECT CASE v_crew_role
           WHEN 'CAPTAIN'          THEN short_captains
           WHEN 'FIRST_OFFICER'    THEN short_first_officers
           WHEN 'CABIN_CHIEF'      THEN GREATEST(short_cabin_chiefs, short_cabin_total - short_head_cabin_chiefs - short_senior_cabin)
           WHEN 'HEAD_CABIN_CHIEF' THEN GREATEST(short_head_cabin_chiefs, short_cabin_total - short_cabin_chiefs - short_senior_cabin)
           WHEN 'SENIOR_CABIN'     THEN GREATEST(short_senior_cabin, short_cabin_total - short_cabin_chiefs - short_head_cabin_chiefs)
           ELSE short_cabin_total - short_cabin_chiefs - short_head_cabin_chiefs - short_senior_cabin
         END
    INTO v_short
    FROM v_flight_crew_coverage WHERE flight_id = p_flight_id;
  IF v_short <= 0 THEN
    SET v_msg = CONCAT('BR-01/BR-02: the flight already has enough crew with role ', v_crew_role);
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
  END IF;

  -- 5. No overlapping flight for this person
  SELECT COUNT(*) INTO v_conflicts
    FROM CrewAssignments ca
    JOIN Flights f ON f.flight_id = ca.flight_id
   WHERE ca.user_id = p_user_id
     AND ca.assignment_status <> 'RELEASED'
     AND f.departure_utc < v_arr
     AND f.arrival_utc   > v_dep;
  IF v_conflicts > 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Overlapping assignment: crew member is already on a flight at that time';
  END IF;

  -- A person released earlier from this same flight keeps the RELEASED row (audit trail), and
  -- UNIQUE (user_id, flight_id) forbids a second row: that row will be re-activated below.
  SELECT assignment_id, duty_id INTO v_released_row, v_old_duty
    FROM CrewAssignments
   WHERE user_id = p_user_id AND flight_id = p_flight_id AND assignment_status = 'RELEASED'
     FOR UPDATE;

  -- 6. Duty period: (a) reuse a planned duty of this person that already covers the whole flight
  --    (e.g. a leg given back after a release); (b) otherwise extend today's duty when the previous
  --    leg arrives at this airport at most 3 h before departure (second leg of a round trip);
  --    (b2) or start the duty earlier when the next rostered leg departs from this flight's arrival
  --    airport at most 3 h after it lands (first leg added after its return leg);
  --    (c) otherwise start a new duty.
  SELECT d.duty_id INTO v_duty_id
    FROM DutyPeriods d
   WHERE d.user_id = p_user_id
     AND (d.duty_status = 'PLANNED' OR d.duty_id = v_old_duty)    -- incl. the re-activated leg's own duty
     AND d.duty_start_utc <= v_dep AND d.duty_end_utc >= v_arr
   ORDER BY (d.duty_id = v_old_duty) DESC, d.duty_start_utc LIMIT 1;
  IF v_duty_id IS NULL THEN
    SELECT ca.duty_id INTO v_duty_id
      FROM CrewAssignments ca
      JOIN Flights f     ON f.flight_id = ca.flight_id
      JOIN DutyPeriods d ON d.duty_id   = ca.duty_id
     WHERE ca.user_id = p_user_id AND ca.assignment_status <> 'RELEASED'
       AND d.duty_status = 'PLANNED'
       AND f.arrival_airport_code = v_dep_ap
       AND f.arrival_utc <= v_dep AND f.arrival_utc >= v_dep - INTERVAL 3 HOUR
     ORDER BY f.arrival_utc DESC LIMIT 1;
  END IF;
  IF v_duty_id IS NULL THEN
    SELECT ca.duty_id INTO v_duty_id
      FROM CrewAssignments ca
      JOIN Flights f     ON f.flight_id = ca.flight_id
      JOIN DutyPeriods d ON d.duty_id   = ca.duty_id
     WHERE ca.user_id = p_user_id AND ca.assignment_status <> 'RELEASED'
       AND d.duty_status = 'PLANNED'
       AND f.departure_airport_code = v_arr_ap
       AND f.departure_utc >= v_arr AND f.departure_utc <= v_arr + INTERVAL 3 HOUR
     ORDER BY f.departure_utc LIMIT 1;
    SET v_extend_back = v_duty_id IS NOT NULL;
  END IF;
  IF v_duty_id IS NOT NULL THEN
    SELECT IF(v_extend_back, LEAST(duty_start_utc, v_dep - INTERVAL 60 MINUTE), duty_start_utc),
           GREATEST(duty_end_utc, v_arr + INTERVAL 30 MINUTE)
      INTO v_duty_start, v_duty_end FROM DutyPeriods WHERE duty_id = v_duty_id FOR UPDATE;
  ELSE
    SET v_duty_start = v_dep - INTERVAL 60 MINUTE;
    SET v_duty_end   = v_arr + INTERVAL 30 MINUTE;
  END IF;
  -- BR-13: more than 14 h only as an augmented duty on an aircraft with a crew rest area
  SET v_aug = TIMESTAMPDIFF(MINUTE, v_duty_start, v_duty_end) > 840;
  IF v_aug AND NOT v_relief THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-13: duty would exceed 14 h and this aircraft has no crew rest area';
  END IF;

  -- 7. BR-04 / BR-11 / BR-06 against the previous leg of a DIFFERENT duty (or the home base)
  SELECT ca.duty_id, GREATEST(d.duty_end_utc, COALESCE(fa.actual_block_in_utc, f.arrival_utc)), f.arrival_airport_code,
         ABS(TIMESTAMPDIFF(MINUTE, CONVERT_TZ(f.arrival_utc, '+00:00', ad.time_zone),
                                   CONVERT_TZ(f.arrival_utc, '+00:00', aa.time_zone)))
    INTO v_prev_duty, v_prev_end, v_prev_ap, v_prev_tz_gap
    FROM CrewAssignments ca
    JOIN Flights f     ON f.flight_id = ca.flight_id
    JOIN DutyPeriods d ON d.duty_id   = ca.duty_id
    JOIN Airports ad   ON ad.airport_code = f.departure_airport_code
    JOIN Airports aa   ON aa.airport_code = f.arrival_airport_code
    LEFT JOIN FlightActuals fa ON fa.flight_id = f.flight_id
   WHERE ca.user_id = p_user_id AND ca.assignment_status <> 'RELEASED'
     AND f.arrival_utc <= v_dep
   ORDER BY f.departure_utc DESC LIMIT 1;

  IF NOT p_positioning AND COALESCE(v_prev_ap, v_base) <> v_dep_ap THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-06: crew member is not at the departure airport (approve positioning first)';
  END IF;
  IF v_prev_duty IS NOT NULL AND (v_duty_id IS NULL OR v_prev_duty <> v_duty_id) THEN
    SET v_need = IF(COALESCE(v_prev_tz_gap, 0) > 240, 1440, 600);      -- 24 h after > 4 h zone change
    SET v_rest_min = TIMESTAMPDIFF(MINUTE, v_prev_end, v_duty_start);   -- previous duty end -> this duty start
    IF v_rest_min < v_need THEN
      SET v_msg = CONCAT(IF(v_need = 1440, 'BR-11', 'BR-04'), ': only ', GREATEST(v_rest_min, 0) DIV 60, ' h ',
                         LPAD(GREATEST(v_rest_min, 0) MOD 60, 2, '0'), ' min rest since the previous duty, ',
                         v_need DIV 60, ' h 00 min required');
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    END IF;
  END IF;

  -- ... and against the next leg already rostered after this flight
  SELECT ca.duty_id, d.duty_start_utc, f.departure_airport_code, ca.positioning_approved
    INTO v_next_duty, v_next_start, v_next_ap, v_next_pos
    FROM CrewAssignments ca
    JOIN Flights f     ON f.flight_id = ca.flight_id
    JOIN DutyPeriods d ON d.duty_id   = ca.duty_id
   WHERE ca.user_id = p_user_id AND ca.assignment_status <> 'RELEASED'
     AND f.departure_utc >= v_arr
   ORDER BY f.departure_utc LIMIT 1;
  IF v_next_duty IS NOT NULL THEN
    IF v_next_ap <> v_arr_ap AND NOT v_next_pos THEN      -- an approved positioning on the next leg is the BR-06 exception
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-06: the next rostered flight does not depart from this arrival airport';
    END IF;
    SELECT ABS(TIMESTAMPDIFF(MINUTE, CONVERT_TZ(v_arr, '+00:00', ad.time_zone), CONVERT_TZ(v_arr, '+00:00', aa.time_zone)))
      INTO v_this_tz_gap FROM Airports ad, Airports aa
     WHERE ad.airport_code = v_dep_ap AND aa.airport_code = v_arr_ap;
    SET v_need = IF(COALESCE(v_this_tz_gap, 0) > 240, 1440, 600);
    SET v_rest_min = TIMESTAMPDIFF(MINUTE, v_duty_end, v_next_start);     -- this duty end -> next duty start
    -- a new duty (v_duty_id still NULL) is always a different duty; the same duty needs no rest
    IF (v_duty_id IS NULL OR v_next_duty <> v_duty_id) AND v_rest_min < v_need THEN
      SET v_msg = CONCAT(IF(v_need = 1440, 'BR-11', 'BR-04'), ': only ', GREATEST(v_rest_min, 0) DIV 60, ' h ',
                         LPAD(GREATEST(v_rest_min, 0) MOD 60, 2, '0'), ' min rest before the next rostered duty, ',
                         v_need DIV 60, ' h 00 min required');
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    END IF;
  END IF;

  -- 8. BR-05: pilots fly at most 100 h (6,000 min) in ANY 30 days.  The new flight is placed among the
  --    pilot's existing legs (actual minutes where recorded), and every 30-day window that contains it
  --    is summed: the windows ending at the new flight and at each later leg up to 30 days after it.
  --    So a flight inserted between existing assignments cannot push a later window over the limit.
  IF v_crew_role IN ('CAPTAIN', 'FIRST_OFFICER') THEN
    SELECT MAX(w.window_min) INTO v_max_window_min
      FROM (SELECT l.dep,
                   SUM(l.minutes) OVER (ORDER BY l.dep
                                        RANGE BETWEEN INTERVAL 30 DAY PRECEDING AND CURRENT ROW) AS window_min
              FROM (SELECT f.departure_utc AS dep,
                           TIMESTAMPDIFF(MINUTE, COALESCE(fa.actual_block_out_utc, f.departure_utc),
                                                 COALESCE(fa.actual_block_in_utc,  f.arrival_utc)) AS minutes
                      FROM CrewAssignments ca
                      JOIN Flights f ON f.flight_id = ca.flight_id
                      LEFT JOIN FlightActuals fa ON fa.flight_id = f.flight_id
                     WHERE ca.user_id = p_user_id AND ca.assignment_status <> 'RELEASED'
                       AND f.departure_utc >= v_dep - INTERVAL 30 DAY
                       AND f.departure_utc <= v_dep + INTERVAL 30 DAY
                    UNION ALL
                    SELECT v_dep, TIMESTAMPDIFF(MINUTE, v_dep, v_arr)) l) w
     WHERE w.dep >= v_dep;
    IF v_max_window_min > 6000 THEN
      SET v_msg = CONCAT('BR-05: with this flight a 30-day window reaches ', v_max_window_min DIV 60, ' h ',
                         LPAD(v_max_window_min MOD 60, 2, '0'), ' min (limit 100 h)');
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    END IF;
  END IF;

  -- 9. Write duty, assignment and audit row: saved together or not at all (BR-09)
  IF v_duty_id IS NULL THEN
    INSERT INTO DutyPeriods (user_id, duty_start_utc, duty_end_utc, duty_status, is_augmented)
    VALUES (p_user_id, v_duty_start, v_duty_end, 'PLANNED', v_aug);
    SET v_duty_id = LAST_INSERT_ID();
  ELSE
    UPDATE DutyPeriods SET duty_start_utc = v_duty_start, duty_end_utc = v_duty_end, is_augmented = (is_augmented OR v_aug),
                           duty_status = 'PLANNED'                      -- a re-used cancelled duty is planned again
     WHERE duty_id = v_duty_id;
  END IF;

  IF v_released_row IS NULL THEN
    INSERT INTO CrewAssignments (user_id, flight_id, duty_id, assignment_status, positioning_approved)
    VALUES (p_user_id, p_flight_id, v_duty_id, 'ASSIGNED', p_positioning);    -- trg_ca_bi checks too
    SET v_assignment_id = LAST_INSERT_ID();
    INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason)
    VALUES (v_assignment_id, p_scheduler_id, 'INSERT', p_reason);              -- trg_aal_bi numbers it
  ELSE
    SET v_assignment_id = v_released_row;
    UPDATE CrewAssignments
       SET assignment_status = 'ASSIGNED', duty_id = v_duty_id, positioning_approved = p_positioning,
           assignment_time_utc = UTC_TIMESTAMP()
     WHERE assignment_id = v_assignment_id;                                   -- trg_ca_bu checks too
    INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason)
    VALUES (v_assignment_id, p_scheduler_id, 'UPDATE', p_reason);
    -- the leg moved to another duty: an old cancelled duty with no leg left is removed
    IF v_old_duty <> v_duty_id
       AND NOT EXISTS (SELECT 1 FROM CrewAssignments WHERE duty_id = v_old_duty) THEN
      DELETE FROM DutyPeriods WHERE duty_id = v_old_duty AND duty_status = 'CANCELLED';
    END IF;
  END IF;

  COMMIT;
  SET @app_user_id = NULL;
  SELECT v_assignment_id AS assignment_id, v_duty_id AS duty_id, 'ASSIGNED' AS result;
END //

-- -----------------------------------------------------------------------------
-- sp_release_crew: release one assignment (sickness, BR-08).  The row is kept (status
-- RELEASED) and an audit row with the reason is written in the same transaction (BR-09).
-- The duty period is cancelled when no other active leg uses it.  No other assignment is
-- changed and no positioning is approved automatically; if the remaining legs no longer connect
-- (BR-06), the result column follow_up tells the scheduler which leg to deal with.
-- -----------------------------------------------------------------------------
CREATE PROCEDURE sp_release_crew(
    IN p_assignment_id INT,
    IN p_scheduler_id  INT,
    IN p_reason        VARCHAR(255))
BEGIN
  DECLARE v_status VARCHAR(20);
  DECLARE v_duty_id, v_left, v_user_id INT;
  DECLARE v_dep DATETIME;
  DECLARE v_prev_ap, v_next_ap CHAR(3);
  DECLARE v_next_flight VARCHAR(12);
  DECLARE v_next_pos BOOLEAN;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    ROLLBACK;
    SET @app_user_id = NULL;
    RESIGNAL;
  END;

  SET @app_user_id = p_scheduler_id;
  SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
  START TRANSACTION;

  -- Lock the crew member first, as sp_assign_crew does: two schedulers releasing two legs of the same
  -- duty are serialised, so the second one sees the first release and cancels the empty duty.
  SELECT user_id INTO v_user_id FROM CrewAssignments WHERE assignment_id = p_assignment_id;   -- plain read
  IF v_user_id IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Assignment does not exist';
  END IF;
  SELECT user_id INTO v_user_id FROM Users WHERE user_id = v_user_id FOR UPDATE;

  IF COALESCE(@demo_pause_seconds, 0) > 0 THEN   -- demo / test only
    DO SLEEP(@demo_pause_seconds);
  END IF;

  SELECT assignment_status, duty_id INTO v_status, v_duty_id     -- re-read under the lock
    FROM CrewAssignments WHERE assignment_id = p_assignment_id
     FOR UPDATE;
  IF v_status IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Assignment does not exist';
  END IF;
  IF v_status = 'RELEASED' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Assignment is already released';
  END IF;

  UPDATE CrewAssignments SET assignment_status = 'RELEASED' WHERE assignment_id = p_assignment_id;

  SELECT COUNT(*) INTO v_left FROM CrewAssignments
   WHERE duty_id = v_duty_id AND assignment_status <> 'RELEASED';
  IF v_left = 0 THEN
    UPDATE DutyPeriods SET duty_status = 'CANCELLED' WHERE duty_id = v_duty_id;
  END IF;

  INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason)
  VALUES (p_assignment_id, p_scheduler_id, 'RELEASE', p_reason);

  COMMIT;
  SET @app_user_id = NULL;

  -- Information only (nothing else is changed): if the person's remaining legs no longer connect
  -- (BR-06), the scheduler must release or re-plan the following leg, or approve a positioning.
  SELECT f.departure_utc INTO v_dep FROM CrewAssignments ca JOIN Flights f ON f.flight_id = ca.flight_id
   WHERE ca.assignment_id = p_assignment_id;
  SELECT f.arrival_airport_code INTO v_prev_ap FROM CrewAssignments ca JOIN Flights f ON f.flight_id = ca.flight_id
   WHERE ca.user_id = v_user_id AND ca.assignment_status <> 'RELEASED' AND f.departure_utc < v_dep
   ORDER BY f.departure_utc DESC LIMIT 1;
  SELECT f.departure_airport_code, f.flight_number, ca.positioning_approved
    INTO v_next_ap, v_next_flight, v_next_pos
    FROM CrewAssignments ca JOIN Flights f ON f.flight_id = ca.flight_id
   WHERE ca.user_id = v_user_id AND ca.assignment_status <> 'RELEASED' AND f.departure_utc > v_dep
   ORDER BY f.departure_utc LIMIT 1;
  SELECT p_assignment_id AS assignment_id, 'RELEASED' AS result,
         CASE WHEN v_next_ap IS NOT NULL AND NOT v_next_pos
                   AND COALESCE(v_prev_ap, (SELECT home_base_code FROM Users WHERE user_id = v_user_id)) <> v_next_ap
              THEN CONCAT('Check BR-06: the next leg ', v_next_flight, ' departs from ', v_next_ap,
                          '; release or re-plan it, or approve a positioning')
              ELSE 'OK' END AS follow_up;
END //

DELIMITER ;

-- Optional: give the scheduler role the right to call them (run 01b_roles_grants.sql first)
GRANT EXECUTE ON PROCEDURE crewline.sp_assign_crew  TO 'crewline_scheduler';
GRANT EXECUTE ON PROCEDURE crewline.sp_release_crew TO 'crewline_scheduler';

SELECT 'sp_assign_crew and sp_release_crew created; live demo: 05_live_demo.sql' AS next_step;
-- ===================================== END ===================================
