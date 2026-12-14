-- =============================================================================
--  CrewLine: Enterprise Airline Crew Scheduling & Compliance Management System
--  01_schema_ddl.sql  -  Master DDL (Lab 3 final)       Squad 24 / Database Systems I
--  Target: MySQL 8.0.16+ (CHECK constraints enforced), InnoDB, utf8mb4
--
--  HOW TO RUN (MySQL Workbench): File > Open SQL Script > select this file >
--  click the lightning bolt (Execute all).  Or:  mysql -u root -p < 01_schema_ddl.sql
--  WARNING: the script DROPS and re-creates the database `crewline`.
--  RUN ORDER: 01_schema_ddl.sql -> 01b_roles_grants.sql (REQUIRED: without it every account
--  can read table Users directly and bypass v_users_masked) -> 02_data_seed.sql
--
--  CONTENTS
--    1. Tables (15)                      - PK / FK / UNIQUE / CHECK / ON DELETE rules
--    2. Reference data                   - CertificateTypes, DocumentSequences (needed by triggers)
--    3. Stored procedures + triggers     - rules a CHECK cannot express (BR-07, 09, 10, 13)
--    4. Daily EVENT                      - automatic certificate freeze (BR-07); KVKK Art. 7 anonymisation
--    5. Steve Conger views (11)          - derived values are computed, never stored
--
--  Conventions: all times are UTC (*_utc DATETIME, BR-11). Every FK is
--  ON UPDATE RESTRICT.  ON DELETE is RESTRICT except two CASCADEs
--  (CrewCertificates -> Users, FlightActuals -> Flights).  SET NULL is never used.
-- =============================================================================

SET NAMES utf8mb4;

DROP DATABASE IF EXISTS crewline;
CREATE DATABASE crewline
  DEFAULT CHARACTER SET utf8mb4
  DEFAULT COLLATE utf8mb4_0900_ai_ci;
USE crewline;

-- =============================================================================
-- 1. TABLES  (parents are created before children, so no FK ever points forward)
-- =============================================================================

-- 1.1 Airports -- natural IATA key (Design Decision 1)
CREATE TABLE Airports (
  airport_code  CHAR(3)      NOT NULL,
  airport_name  VARCHAR(100) NOT NULL,
  city          VARCHAR(70)  NOT NULL,
  time_zone     VARCHAR(50)  NOT NULL,                 -- IANA name, e.g. Europe/Istanbul (BR-11)
  CONSTRAINT pk_airports PRIMARY KEY (airport_code),
  CONSTRAINT ck_airports_code CHECK (CHAR_LENGTH(airport_code) = 3)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

-- 1.2 AircraftTypes
CREATE TABLE AircraftTypes (
  aircraft_type_id  INT          NOT NULL AUTO_INCREMENT,
  model_name        VARCHAR(80)  NOT NULL,
  aircraft_class    VARCHAR(20)  NOT NULL,
  seat_capacity     INT          NOT NULL,
  relief_rest_area  BOOLEAN      NOT NULL,             -- crew rest quarters on board (BR-13)
  CONSTRAINT pk_aircrafttypes PRIMARY KEY (aircraft_type_id),
  CONSTRAINT uq_aircrafttypes_model UNIQUE (model_name),
  CONSTRAINT ck_at_class CHECK (aircraft_class IN ('NARROW_BODY','WIDE_BODY','CARGO')),
  CONSTRAINT ck_at_seats CHECK (seat_capacity >= 0),
  CONSTRAINT ck_at_cargo_seats CHECK (aircraft_class <> 'CARGO' OR seat_capacity = 0),
  CONSTRAINT ck_at_pax_seats  CHECK (aircraft_class = 'CARGO'  OR seat_capacity > 0)   -- NEW in Lab 3
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

-- 1.3 Users -- every system actor (login role + crew data)
CREATE TABLE Users (
  user_id         INT          NOT NULL AUTO_INCREMENT,
  full_name       VARCHAR(100) NOT NULL,
  email           VARCHAR(120) NOT NULL,
  password_hash   VARCHAR(255) NOT NULL,               -- bcrypt / Argon2 hash, never plain text
  national_id     CHAR(11)     NULL,                   -- NEW: TCKN or passport no.; shown only masked (KVKK)
  app_role        VARCHAR(25)  NOT NULL,               -- UI actors: Scheduler, Certificate Officer, Crew Member, Auditor, Admin (ADMIN), Operations Staff (OPERATIONS)
  crew_role       VARCHAR(25)  NULL,
  crew_status     VARCHAR(20)  NULL,
  seniority_rank  INT          NULL,
  home_base_code  CHAR(3)      NULL,
  deactivated_at  DATETIME     NULL,                   -- NEW: leaving date -> retention job (KVKK Art. 7)
  CONSTRAINT pk_users PRIMARY KEY (user_id),
  CONSTRAINT uq_users_email UNIQUE (email),
  CONSTRAINT uq_users_national_id UNIQUE (national_id),
  CONSTRAINT ck_users_app_role CHECK (app_role IN ('SCHEDULER','OFFICER','CREW','AUDITOR','ADMIN','OPERATIONS')),
  CONSTRAINT ck_users_crew_role CHECK (crew_role IN
      ('CAPTAIN','FIRST_OFFICER','CABIN_CHIEF','HEAD_CABIN_CHIEF','SENIOR_CABIN','CABIN_CREW')),
  CONSTRAINT ck_users_crew_status CHECK (crew_status IN ('ACTIVE','STANDBY','SICK','UNAVAILABLE')),
  CONSTRAINT ck_users_seniority CHECK (seniority_rank > 0),
  CONSTRAINT ck_users_national_id CHECK (national_id REGEXP '^[0-9]{11}$'),
  CONSTRAINT ck_users_crew_consistency CHECK (app_role <> 'CREW' OR
      (crew_role IS NOT NULL AND home_base_code IS NOT NULL AND crew_status IS NOT NULL)),
  CONSTRAINT fk_users_airport FOREIGN KEY (home_base_code) REFERENCES Airports (airport_code)
      ON DELETE RESTRICT ON UPDATE RESTRICT,
  INDEX idx_users_status_base (crew_status, home_base_code)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

-- 1.4 CertificateTypes -- NEW lookup: validity per type (BR-03). Removes a transitive
--     dependency certificate_type -> validity_months from CrewCertificates (3NF).
CREATE TABLE CertificateTypes (
  certificate_type  VARCHAR(35)       NOT NULL,
  validity_months   SMALLINT UNSIGNED NULL,            -- NULL = lifetime (MCC)
  description       VARCHAR(120)      NOT NULL,
  CONSTRAINT pk_certificatetypes PRIMARY KEY (certificate_type),
  CONSTRAINT ck_ct_validity CHECK (validity_months IS NULL OR validity_months > 0)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

-- 1.5 DocumentSequences -- NEW: gapless legal numbering of audit records (KVKK / audit)
CREATE TABLE DocumentSequences (
  series_code  VARCHAR(30) NOT NULL,
  last_number  BIGINT      NOT NULL DEFAULT 0,
  CONSTRAINT pk_documentsequences PRIMARY KEY (series_code),
  CONSTRAINT ck_ds_last CHECK (last_number >= 0)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

-- 1.6 CrewCertificates -- expires_on is NOT stored: it is issued_on + CertificateTypes.validity_months,
--     computed in view v_certificate_status (Steve Conger rule; 3NF proof C in the report).
CREATE TABLE CrewCertificates (
  certificate_id    INT          NOT NULL AUTO_INCREMENT,
  user_id           INT          NOT NULL,
  certificate_type  VARCHAR(35)  NOT NULL,
  aircraft_type_id  INT          NULL,
  issued_on         DATE         NOT NULL,
  is_frozen         BOOLEAN      NOT NULL DEFAULT FALSE,
  CONSTRAINT pk_crewcertificates PRIMARY KEY (certificate_id),
  CONSTRAINT ck_cc_aircraft_link CHECK
      ((certificate_type IN ('TYPE_RATING','SIMULATOR')) = (aircraft_type_id IS NOT NULL)),
  CONSTRAINT fk_cc_user FOREIGN KEY (user_id) REFERENCES Users (user_id)
      ON DELETE CASCADE ON UPDATE RESTRICT,
  CONSTRAINT fk_cc_type FOREIGN KEY (certificate_type) REFERENCES CertificateTypes (certificate_type)
      ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT fk_cc_aircraft FOREIGN KEY (aircraft_type_id) REFERENCES AircraftTypes (aircraft_type_id)
      ON DELETE RESTRICT ON UPDATE RESTRICT,
  INDEX idx_cc_user_type_issued (user_id, certificate_type, issued_on)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

-- 1.7 Flights
CREATE TABLE Flights (
  flight_id               INT         NOT NULL AUTO_INCREMENT,
  flight_number           VARCHAR(12) NOT NULL,
  aircraft_type_id        INT         NOT NULL,
  departure_airport_code  CHAR(3)     NOT NULL,
  arrival_airport_code    CHAR(3)     NOT NULL,
  departure_utc           DATETIME    NOT NULL,
  arrival_utc             DATETIME    NOT NULL,
  flight_status           VARCHAR(20) NOT NULL DEFAULT 'PLANNED',
  CONSTRAINT pk_flights PRIMARY KEY (flight_id),
  CONSTRAINT uq_flights_number_dep UNIQUE (flight_number, departure_utc),
  CONSTRAINT ck_flights_times CHECK (arrival_utc > departure_utc),
  CONSTRAINT ck_flights_route CHECK (departure_airport_code <> arrival_airport_code),
  CONSTRAINT ck_flights_status CHECK (flight_status IN ('PLANNED','CONFIRMED','CANCELLED','COMPLETED')),
  CONSTRAINT fk_flights_aircraft FOREIGN KEY (aircraft_type_id) REFERENCES AircraftTypes (aircraft_type_id)
      ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT fk_flights_dep FOREIGN KEY (departure_airport_code) REFERENCES Airports (airport_code)
      ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT fk_flights_arr FOREIGN KEY (arrival_airport_code) REFERENCES Airports (airport_code)
      ON DELETE RESTRICT ON UPDATE RESTRICT,
  INDEX idx_flights_departure (departure_utc)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

-- 1.8 FlightActuals -- 1:1 weak entity of Flights (shared PK, Design Decision 4)
CREATE TABLE FlightActuals (
  flight_id              INT      NOT NULL,
  actual_block_out_utc   DATETIME NOT NULL,
  actual_block_in_utc    DATETIME NULL,                -- NULL while the aircraft is airborne
  recorded_at_utc        DATETIME NOT NULL DEFAULT (UTC_TIMESTAMP()),
  CONSTRAINT pk_flightactuals PRIMARY KEY (flight_id),
  CONSTRAINT ck_fa_times CHECK (actual_block_in_utc > actual_block_out_utc),
  CONSTRAINT fk_fa_flight FOREIGN KEY (flight_id) REFERENCES Flights (flight_id)
      ON DELETE CASCADE ON UPDATE RESTRICT
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

-- 1.9 DutyPeriods -- is_augmented NEW (BR-13). UNIQUE (duty_id, user_id) lets
--     CrewAssignments reference BOTH columns, so assignment.user_id can never
--     disagree with the owner of its duty period (see normalization proof, BCNF note).
CREATE TABLE DutyPeriods (
  duty_id         INT         NOT NULL AUTO_INCREMENT,
  user_id         INT         NOT NULL,
  duty_start_utc  DATETIME    NOT NULL,
  duty_end_utc    DATETIME    NOT NULL,
  duty_status     VARCHAR(20) NOT NULL DEFAULT 'PLANNED',
  is_augmented    BOOLEAN     NOT NULL DEFAULT FALSE,
  CONSTRAINT pk_dutyperiods PRIMARY KEY (duty_id),
  CONSTRAINT uq_duty_id_user UNIQUE (duty_id, user_id),
  CONSTRAINT ck_duty_times CHECK (duty_end_utc > duty_start_utc),
  CONSTRAINT ck_duty_status CHECK (duty_status IN ('PLANNED','COMPLETED','CANCELLED')),
  CONSTRAINT ck_duty_14h CHECK (is_augmented OR TIMESTAMPDIFF(MINUTE, duty_start_utc, duty_end_utc) <= 840),
  CONSTRAINT fk_duty_user FOREIGN KEY (user_id) REFERENCES Users (user_id)
      ON DELETE RESTRICT ON UPDATE RESTRICT,
  INDEX idx_duty_user_start (user_id, duty_start_utc)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

-- 1.10 CrewAssignments -- junction table resolving Users <-> Flights (M:N)
CREATE TABLE CrewAssignments (
  assignment_id        INT         NOT NULL AUTO_INCREMENT,
  user_id              INT         NOT NULL,
  flight_id            INT         NOT NULL,
  duty_id              INT         NOT NULL,
  assignment_status    VARCHAR(20) NOT NULL DEFAULT 'ASSIGNED',
  assignment_time_utc  DATETIME    NOT NULL DEFAULT (UTC_TIMESTAMP()),
  positioning_approved BOOLEAN     NOT NULL DEFAULT FALSE,
  CONSTRAINT pk_crewassignments PRIMARY KEY (assignment_id),
  CONSTRAINT uq_ca_user_flight UNIQUE (user_id, flight_id),
  CONSTRAINT ck_ca_status CHECK (assignment_status IN ('ASSIGNED','CONFIRMED','RELEASED')),
  CONSTRAINT fk_ca_user FOREIGN KEY (user_id) REFERENCES Users (user_id)
      ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT fk_ca_flight FOREIGN KEY (flight_id) REFERENCES Flights (flight_id)
      ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT fk_ca_duty_owner FOREIGN KEY (duty_id, user_id) REFERENCES DutyPeriods (duty_id, user_id)
      ON DELETE RESTRICT ON UPDATE RESTRICT,           -- NEW: composite FK, fixes hidden FD duty_id -> user_id
  INDEX idx_ca_flight_status (flight_id, assignment_status)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

-- 1.11 AssignmentAuditLogs -- BR-09; audit_no is gapless (assigned by trigger)
CREATE TABLE AssignmentAuditLogs (
  audit_id            INT          NOT NULL AUTO_INCREMENT,
  audit_no            BIGINT       NOT NULL,           -- gapless legal number, set by trg_aal_bi
  assignment_id       INT          NOT NULL,
  changed_by_user_id  INT          NOT NULL,
  action              VARCHAR(20)  NOT NULL,
  reason              VARCHAR(255) NOT NULL,
  changed_at_utc      DATETIME     NOT NULL DEFAULT (UTC_TIMESTAMP()),
  CONSTRAINT pk_assignmentauditlogs PRIMARY KEY (audit_id),
  CONSTRAINT uq_aal_audit_no UNIQUE (audit_no),
  CONSTRAINT ck_aal_action CHECK (action IN ('INSERT','UPDATE','RELEASE')),
  CONSTRAINT ck_aal_reason CHECK (CHAR_LENGTH(TRIM(reason)) > 0),
  CONSTRAINT fk_aal_assignment FOREIGN KEY (assignment_id) REFERENCES CrewAssignments (assignment_id)
      ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT fk_aal_user FOREIGN KEY (changed_by_user_id) REFERENCES Users (user_id)
      ON DELETE RESTRICT ON UPDATE RESTRICT,
  INDEX idx_aal_assignment (assignment_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

-- 1.12 CertificateAuditLogs -- NEW (gap noted in Lab 2 section 3.4). changed_by NULL = system job.
CREATE TABLE CertificateAuditLogs (
  cert_audit_id       INT         NOT NULL AUTO_INCREMENT,
  audit_no            BIGINT      NOT NULL,            -- gapless, set by trg_cal_bi
  certificate_id      INT         NOT NULL,
  changed_by_user_id  INT         NULL,
  action              VARCHAR(20) NOT NULL,
  old_issued_on       DATE        NULL,
  new_issued_on       DATE        NULL,
  old_is_frozen       BOOLEAN     NULL,
  new_is_frozen       BOOLEAN     NULL,
  changed_at_utc      DATETIME    NOT NULL DEFAULT (UTC_TIMESTAMP()),
  CONSTRAINT pk_certificateauditlogs PRIMARY KEY (cert_audit_id),
  CONSTRAINT uq_cal_audit_no UNIQUE (audit_no),
  CONSTRAINT ck_cal_action CHECK (action IN ('INSERT','UPDATE','FREEZE','UNFREEZE')),
  CONSTRAINT fk_cal_cert FOREIGN KEY (certificate_id) REFERENCES CrewCertificates (certificate_id)
      ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT fk_cal_user FOREIGN KEY (changed_by_user_id) REFERENCES Users (user_id)
      ON DELETE RESTRICT ON UPDATE RESTRICT,
  INDEX idx_cal_cert (certificate_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

-- 1.13 CrewStatusHistory -- NEW (BR-08 72 h window can now be verified)
CREATE TABLE CrewStatusHistory (
  history_id           INT         NOT NULL AUTO_INCREMENT,
  user_id              INT         NOT NULL,
  old_status           VARCHAR(20) NULL,
  new_status           VARCHAR(20) NOT NULL,
  changed_at_utc       DATETIME    NOT NULL DEFAULT (UTC_TIMESTAMP()),
  reported_by_user_id  INT         NULL,               -- NULL = automatic (BR-07 job)
  CONSTRAINT pk_crewstatushistory PRIMARY KEY (history_id),
  CONSTRAINT ck_csh_old CHECK (old_status IN ('ACTIVE','STANDBY','SICK','UNAVAILABLE')),
  CONSTRAINT ck_csh_new CHECK (new_status IN ('ACTIVE','STANDBY','SICK','UNAVAILABLE')),
  CONSTRAINT fk_csh_user FOREIGN KEY (user_id) REFERENCES Users (user_id)
      ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT fk_csh_reporter FOREIGN KEY (reported_by_user_id) REFERENCES Users (user_id)
      ON DELETE RESTRICT ON UPDATE RESTRICT,
  INDEX idx_csh_user_time (user_id, changed_at_utc)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

-- 1.14 LeaveRequests -- NEW (gap noted in Lab 2 section 3.2)
CREATE TABLE LeaveRequests (
  leave_id            INT         NOT NULL AUTO_INCREMENT,
  user_id             INT         NOT NULL,
  leave_start_date    DATE        NOT NULL,
  leave_end_date      DATE        NOT NULL,
  leave_status        VARCHAR(20) NOT NULL DEFAULT 'PENDING',
  requested_at_utc    DATETIME    NOT NULL DEFAULT (UTC_TIMESTAMP()),
  decided_by_user_id  INT         NULL,
  CONSTRAINT pk_leaverequests PRIMARY KEY (leave_id),
  CONSTRAINT ck_leave_dates CHECK (leave_end_date >= leave_start_date),
  CONSTRAINT ck_leave_status CHECK (leave_status IN ('PENDING','APPROVED','REJECTED','CANCELLED')),
  CONSTRAINT ck_leave_decider CHECK (leave_status IN ('PENDING','CANCELLED') OR decided_by_user_id IS NOT NULL),
  CONSTRAINT fk_leave_user FOREIGN KEY (user_id) REFERENCES Users (user_id)
      ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT fk_leave_decider FOREIGN KEY (decided_by_user_id) REFERENCES Users (user_id)
      ON DELETE RESTRICT ON UPDATE RESTRICT,
  INDEX idx_leave_user_dates (user_id, leave_start_date, leave_end_date)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

-- 1.15 StandbyWindows -- NEW (BR-12: is the person on standby at departure time?)
CREATE TABLE StandbyWindows (
  standby_id        INT      NOT NULL AUTO_INCREMENT,
  user_id           INT      NOT NULL,
  airport_code      CHAR(3)  NOT NULL,
  window_start_utc  DATETIME NOT NULL,
  window_end_utc    DATETIME NOT NULL,
  CONSTRAINT pk_standbywindows PRIMARY KEY (standby_id),
  CONSTRAINT ck_sw_times CHECK (window_end_utc > window_start_utc),
  CONSTRAINT fk_sw_user FOREIGN KEY (user_id) REFERENCES Users (user_id)
      ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT fk_sw_airport FOREIGN KEY (airport_code) REFERENCES Airports (airport_code)
      ON DELETE RESTRICT ON UPDATE RESTRICT,
  INDEX idx_sw_user_window (user_id, window_start_utc, window_end_utc)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

-- =============================================================================
-- 2. REFERENCE DATA (required for the triggers to work; do NOT repeat in 02_data_seed.sql)
-- =============================================================================
-- Validity months are the squad's reading of BR-03 ("6 months to lifetime").
-- Adjust to the exact Assignment 1 values if they differ; triggers pick them up automatically.
INSERT INTO CertificateTypes (certificate_type, validity_months, description) VALUES
  ('MEDICAL',           6,   'Class 1 medical fitness certificate'),
  ('TYPE_RATING',       6,   'Aircraft type rating (per aircraft type)'),
  ('SIMULATOR',         6,   'Recurrent simulator check (per aircraft type)'),
  ('INSTRUMENT',       12,   'Instrument rating renewal'),
  ('CRM',              12,   'Crew resource management training'),
  ('DANGEROUS_GOODS',  24,   'Dangerous goods handling training'),
  ('LANGUAGE',         60,   'English language proficiency'),
  ('MCC',            NULL,   'Multi-crew cooperation course (lifetime)');

INSERT INTO DocumentSequences (series_code, last_number) VALUES
  ('ASSIGNMENT_AUDIT', 0),
  ('CERTIFICATE_AUDIT', 0);

-- =============================================================================
-- 3. STORED PROCEDURES AND TRIGGERS
--    The application sets two session variables before writing:
--       SET @app_user_id = <logged-in Users.user_id>;   (NULL = system job)
-- =============================================================================
DELIMITER //

-- 3.1 Cross-table assignment rules a CHECK cannot express (BR-13, BR-02, BR-08)
CREATE PROCEDURE sp_check_assignment_rules(
  IN p_user_id INT, IN p_flight_id INT, IN p_duty_id INT, IN p_check_status TINYINT)
BEGIN
  DECLARE v_app_role  VARCHAR(25);
  DECLARE v_status    VARCHAR(20);
  DECLARE v_dep       DATETIME;
  DECLARE v_arr       DATETIME;
  DECLARE v_relief    BOOLEAN;
  DECLARE v_ds        DATETIME;
  DECLARE v_de        DATETIME;
  DECLARE v_aug       BOOLEAN;
  DECLARE v_leave     INT;

  SELECT app_role, crew_status INTO v_app_role, v_status FROM Users WHERE user_id = p_user_id;
  IF v_app_role IS NULL OR v_app_role <> 'CREW' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Only users with app_role CREW can be assigned to flights';
  END IF;
  IF p_check_status = 1 AND v_status NOT IN ('ACTIVE','STANDBY') THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Crew member is not available (status must be ACTIVE or STANDBY)';
  END IF;

  SELECT f.departure_utc, f.arrival_utc, a.relief_rest_area
    INTO v_dep, v_arr, v_relief
    FROM Flights f JOIN AircraftTypes a ON a.aircraft_type_id = f.aircraft_type_id
   WHERE f.flight_id = p_flight_id;

  SELECT duty_start_utc, duty_end_utc, is_augmented INTO v_ds, v_de, v_aug
    FROM DutyPeriods WHERE duty_id = p_duty_id;

  IF v_ds > v_dep OR v_de < v_arr THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Duty period must cover the whole flight';
  END IF;
  IF v_aug AND NOT v_relief THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-13: augmented duty needs an aircraft with a relief rest area';
  END IF;

  SELECT COUNT(*) INTO v_leave FROM LeaveRequests
   WHERE user_id = p_user_id AND leave_status = 'APPROVED'
     AND leave_start_date <= DATE(v_arr) AND leave_end_date >= DATE(v_dep);
  IF v_leave > 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Crew member is on approved leave';
  END IF;
END //

CREATE TRIGGER trg_ca_bi BEFORE INSERT ON CrewAssignments FOR EACH ROW
BEGIN
  IF NEW.assignment_status <> 'RELEASED' THEN
    CALL sp_check_assignment_rules(NEW.user_id, NEW.flight_id, NEW.duty_id, 1);
  END IF;
END //

CREATE TRIGGER trg_ca_bu BEFORE UPDATE ON CrewAssignments FOR EACH ROW
BEGIN
  IF NEW.assignment_status <> 'RELEASED' THEN
    CALL sp_check_assignment_rules(NEW.user_id, NEW.flight_id, NEW.duty_id, 0);
  END IF;
END //

-- 3.2 Certificates (BR-03, BR-07): validity is computed in v_certificate_status; triggers only
--     (a) unfreeze on renewal and (b) write the certificate audit trail.
CREATE TRIGGER trg_crewcert_bu BEFORE UPDATE ON CrewCertificates FOR EACH ROW
BEGIN
  DECLARE v_months SMALLINT UNSIGNED;
  SELECT validity_months INTO v_months FROM CertificateTypes WHERE certificate_type = NEW.certificate_type;
  -- renewal (new issue date) unfreezes the certificate when the new validity period is still running
  IF NEW.issued_on <> OLD.issued_on
     AND (v_months IS NULL OR DATE_ADD(NEW.issued_on, INTERVAL v_months MONTH) >= UTC_DATE()) THEN
    SET NEW.is_frozen = FALSE;
  END IF;
END //

CREATE TRIGGER trg_crewcert_ai AFTER INSERT ON CrewCertificates FOR EACH ROW
BEGIN
  INSERT INTO CertificateAuditLogs (certificate_id, changed_by_user_id, action,
                                    old_issued_on, new_issued_on, old_is_frozen, new_is_frozen)
  VALUES (NEW.certificate_id, @app_user_id, 'INSERT', NULL, NEW.issued_on, NULL, NEW.is_frozen);
END //

CREATE TRIGGER trg_crewcert_au AFTER UPDATE ON CrewCertificates FOR EACH ROW
BEGIN
  IF NOT (OLD.issued_on <=> NEW.issued_on AND OLD.is_frozen <=> NEW.is_frozen
          AND OLD.certificate_type <=> NEW.certificate_type AND OLD.aircraft_type_id <=> NEW.aircraft_type_id) THEN
    INSERT INTO CertificateAuditLogs (certificate_id, changed_by_user_id, action,
                                      old_issued_on, new_issued_on, old_is_frozen, new_is_frozen)
    VALUES (NEW.certificate_id, @app_user_id,
            CASE WHEN OLD.is_frozen = FALSE AND NEW.is_frozen = TRUE  THEN 'FREEZE'
                 WHEN OLD.is_frozen = TRUE  AND NEW.is_frozen = FALSE THEN 'UNFREEZE'
                 ELSE 'UPDATE' END,
            OLD.issued_on, NEW.issued_on, OLD.is_frozen, NEW.is_frozen);
  END IF;
END //

-- 3.3 Gapless numbering + role check + real time (BR-09, BR-10). The sequence row is locked with
--     FOR UPDATE; if the caller's transaction rolls back, the counter rolls back too -> no gaps.
--     changed_at_utc is always the real time, so the application cannot back-date audit rows.
--     Only the seed loader (a root session with @seed_load = 1) may keep historical times.
CREATE TRIGGER trg_aal_bi BEFORE INSERT ON AssignmentAuditLogs FOR EACH ROW
BEGIN
  DECLARE v_role VARCHAR(25);
  DECLARE v_next BIGINT;
  SELECT app_role INTO v_role FROM Users WHERE user_id = NEW.changed_by_user_id;
  IF v_role IS NULL OR v_role <> 'SCHEDULER' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-10: only a SCHEDULER may change rosters';
  END IF;
  IF NOT (COALESCE(@seed_load, 0) = 1 AND USER() LIKE 'root@%') THEN
    SET NEW.changed_at_utc = UTC_TIMESTAMP();            -- no back-dating by the application
  END IF;
  SELECT last_number + 1 INTO v_next FROM DocumentSequences
   WHERE series_code = 'ASSIGNMENT_AUDIT' FOR UPDATE;
  UPDATE DocumentSequences SET last_number = v_next WHERE series_code = 'ASSIGNMENT_AUDIT';
  SET NEW.audit_no = v_next;
END //

CREATE TRIGGER trg_cal_bi BEFORE INSERT ON CertificateAuditLogs FOR EACH ROW
BEGIN
  DECLARE v_role VARCHAR(25);
  DECLARE v_next BIGINT;
  IF NEW.changed_by_user_id IS NOT NULL THEN
    SELECT app_role INTO v_role FROM Users WHERE user_id = NEW.changed_by_user_id;
    IF v_role IS NULL OR v_role <> 'OFFICER' THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-10: only a Certificate OFFICER may change certificates';
    END IF;
  END IF;
  IF NOT (COALESCE(@seed_load, 0) = 1 AND USER() LIKE 'root@%') THEN
    SET NEW.changed_at_utc = UTC_TIMESTAMP();
  END IF;
  SELECT last_number + 1 INTO v_next FROM DocumentSequences
   WHERE series_code = 'CERTIFICATE_AUDIT' FOR UPDATE;
  UPDATE DocumentSequences SET last_number = v_next WHERE series_code = 'CERTIFICATE_AUDIT';
  SET NEW.audit_no = v_next;
END //

-- 3.4 Audit tables are append-only (immutable)
CREATE TRIGGER trg_aal_bu BEFORE UPDATE ON AssignmentAuditLogs FOR EACH ROW
  SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'AssignmentAuditLogs is append-only: UPDATE not allowed' //
CREATE TRIGGER trg_aal_bd BEFORE DELETE ON AssignmentAuditLogs FOR EACH ROW
  SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'AssignmentAuditLogs is append-only: DELETE not allowed' //
CREATE TRIGGER trg_cal_bu BEFORE UPDATE ON CertificateAuditLogs FOR EACH ROW
  SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'CertificateAuditLogs is append-only: UPDATE not allowed' //
CREATE TRIGGER trg_cal_bd BEFORE DELETE ON CertificateAuditLogs FOR EACH ROW
  SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'CertificateAuditLogs is append-only: DELETE not allowed' //

-- 3.5 Status history (BR-08): every change of Users.crew_status is recorded
CREATE TRIGGER trg_users_au AFTER UPDATE ON Users FOR EACH ROW
BEGIN
  IF NOT (OLD.crew_status <=> NEW.crew_status) AND NEW.crew_status IS NOT NULL THEN
    INSERT INTO CrewStatusHistory (user_id, old_status, new_status, reported_by_user_id)
    VALUES (NEW.user_id, OLD.crew_status, NEW.crew_status, @app_user_id);
  END IF;
END //

-- =============================================================================
-- 4. AUTOMATIC FREEZE (BR-07): procedure + daily EVENT
--    The scheduler is switched on in 4.3 below (and must stay ON for the presentation).
-- =============================================================================
CREATE PROCEDURE sp_freeze_expired_certificates()
BEGIN
  -- Safe Updates (MySQL Workbench default) rejects UPDATEs without a key in WHERE (error 1175):
  -- switch it off inside, and restore the caller's setting at the end, also when an error occurs.
  DECLARE v_safe INT DEFAULT @@SESSION.sql_safe_updates;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    SET SESSION sql_safe_updates = v_safe;
    RESIGNAL;
  END;
  SET SESSION sql_safe_updates = 0;
  SET @app_user_id = NULL;                               -- NULL = system job in the audit tables
  UPDATE CrewCertificates c
    JOIN CertificateTypes t ON t.certificate_type = c.certificate_type
     SET c.is_frozen = TRUE
   WHERE t.validity_months IS NOT NULL
     AND DATE_ADD(c.issued_on, INTERVAL t.validity_months MONTH) < UTC_DATE()
     AND c.is_frozen = FALSE;

  -- a crew member who has an expired medical and no usable medical becomes UNAVAILABLE
  -- (subqueries read base tables, not views over Users: MySQL error 1093)
  UPDATE Users u
     SET u.crew_status = 'UNAVAILABLE'
   WHERE u.app_role = 'CREW' AND u.crew_status IN ('ACTIVE','STANDBY')
     AND EXISTS (SELECT 1 FROM CrewCertificates m
                   JOIN CertificateTypes mt ON mt.certificate_type = m.certificate_type
                  WHERE m.user_id = u.user_id AND m.certificate_type = 'MEDICAL'
                    AND mt.validity_months IS NOT NULL
                    AND DATE_ADD(m.issued_on, INTERVAL mt.validity_months MONTH) < UTC_DATE())
     AND NOT EXISTS (SELECT 1 FROM CrewCertificates v
                   JOIN CertificateTypes vt ON vt.certificate_type = v.certificate_type
                  WHERE v.user_id = u.user_id AND v.certificate_type = 'MEDICAL' AND v.is_frozen = FALSE
                    AND (vt.validity_months IS NULL
                         OR DATE_ADD(v.issued_on, INTERVAL vt.validity_months MONTH) >= UTC_DATE()));
  SET SESSION sql_safe_updates = v_safe;
END //

-- 4.1 KVKK Art. 7: anonymisation of a leaving employee (irreversible).  Operational records
--     (flights, duties, assignments, audit rows) are kept because other laws require it
--     (Art. 7(2)); they refer to user_id only.  Direct identifiers are overwritten:
--     name, e-mail, national id, credential, and the quasi-identifier seniority_rank.
--     An anonymised account is recognisable by its e-mail  anonymized-<id>@anonymized.invalid
CREATE PROCEDURE sp_anonymize_user(IN p_user_id INT)
BEGIN
  DECLARE v_found INT DEFAULT 0;
  DECLARE v_deactivated DATETIME;
  DECLARE v_email VARCHAR(120);
  SELECT COUNT(*) INTO v_found FROM Users WHERE user_id = p_user_id;
  IF v_found = 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'KVKK Art. 7: user does not exist';
  END IF;
  SELECT deactivated_at, email INTO v_deactivated, v_email FROM Users WHERE user_id = p_user_id FOR UPDATE;
  IF v_deactivated IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'KVKK Art. 7: only a deactivated user (processing purpose ended) can be anonymised';
  END IF;
  IF v_email LIKE '%@anonymized.invalid' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'KVKK Art. 7: user is already anonymised';
  END IF;
  UPDATE Users
     SET full_name = 'ANONYMIZED',
         email = CONCAT('anonymized-', user_id, '@anonymized.invalid'),
         password_hash = '!',                            -- not a valid hash: login is impossible
         national_id = NULL,
         seniority_rank = NULL
   WHERE user_id = p_user_id;
END //

-- 4.2 Batch version for the retention job: every user deactivated at least p_min_days ago.
--     The retention period itself is a policy decision of the business owner (no default here).
CREATE PROCEDURE sp_anonymize_deactivated(IN p_min_days INT)
BEGIN
  DECLARE v_safe INT DEFAULT @@SESSION.sql_safe_updates;  -- see sp_freeze_expired_certificates
  DECLARE v_rows INT DEFAULT 0;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    SET SESSION sql_safe_updates = v_safe;
    RESIGNAL;
  END;
  IF p_min_days IS NULL OR p_min_days < 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'KVKK Art. 7: p_min_days must be 0 or more';
  END IF;
  SET SESSION sql_safe_updates = 0;
  UPDATE Users
     SET full_name = 'ANONYMIZED',
         email = CONCAT('anonymized-', user_id, '@anonymized.invalid'),
         password_hash = '!',
         national_id = NULL,
         seniority_rank = NULL
   WHERE deactivated_at IS NOT NULL
     AND deactivated_at <= UTC_TIMESTAMP() - INTERVAL p_min_days DAY
     AND email NOT LIKE '%@anonymized.invalid';
  SET v_rows = ROW_COUNT();
  SET SESSION sql_safe_updates = v_safe;
  SELECT v_rows AS users_anonymized;
END //

DELIMITER ;

CREATE EVENT ev_freeze_expired_certificates
  ON SCHEDULE EVERY 1 DAY STARTS (CURRENT_TIMESTAMP + INTERVAL 1 DAY)
  DO CALL sp_freeze_expired_certificates();

-- 4.3 The event only fires while the scheduler runs.  Switch it on now (needs SYSTEM_VARIABLES_ADMIN,
--     root has it).  Without the privilege the attempt is skipped; the last line of the script shows
--     the real state.  To keep it after a server restart:  SET PERSIST event_scheduler = ON;
DELIMITER //
CREATE PROCEDURE sp_tmp_enable_scheduler()
BEGIN
  DECLARE CONTINUE HANDLER FOR SQLEXCEPTION BEGIN END;
  SET GLOBAL event_scheduler = ON;
END //
DELIMITER ;
CALL sp_tmp_enable_scheduler();
DROP PROCEDURE sp_tmp_enable_scheduler;

-- =============================================================================
-- 5. STEVE CONGER VIEWS -- every derived value is computed on demand, never stored
-- =============================================================================

-- 5.1 Required crew per flight (BR-01 flight deck, BR-02 cabin) and block hours
CREATE VIEW v_flight_requirements AS
SELECT f.flight_id, f.flight_number, f.flight_status,
       f.departure_airport_code, f.arrival_airport_code, f.departure_utc, f.arrival_utc,
       a.model_name, a.aircraft_class, a.seat_capacity,
       ROUND(TIMESTAMPDIFF(MINUTE, f.departure_utc, f.arrival_utc) / 60, 2) AS block_hours,
       1 AS req_captains,
       CASE WHEN TIMESTAMPDIFF(MINUTE, f.departure_utc, f.arrival_utc) <= 600 THEN 1
            WHEN TIMESTAMPDIFF(MINUTE, f.departure_utc, f.arrival_utc) <= 900 THEN 2
            ELSE 3 END AS req_first_officers,
       CASE WHEN a.aircraft_class = 'NARROW_BODY' THEN 1 ELSE 0 END AS req_cabin_chiefs,
       CASE WHEN a.aircraft_class = 'WIDE_BODY'   THEN 1 ELSE 0 END AS req_head_cabin_chiefs,
       CASE WHEN a.aircraft_class = 'WIDE_BODY'   THEN 3 ELSE 0 END AS req_senior_cabin,
       CASE WHEN a.aircraft_class = 'CARGO' THEN 0
            ELSE GREATEST(CEIL(a.seat_capacity / 50),
                          CASE WHEN a.aircraft_class = 'WIDE_BODY' THEN 4 ELSE 1 END) END AS req_cabin_total
FROM Flights f
JOIN AircraftTypes a ON a.aircraft_type_id = f.aircraft_type_id;

-- 5.2 Required vs assigned crew and shortage per flight (released assignments do not count)
CREATE VIEW v_flight_crew_coverage AS
SELECT r.*,
       COALESCE(c.have_captains, 0)     AS have_captains,
       COALESCE(c.have_first_officers,0) AS have_first_officers,
       COALESCE(c.have_cabin_total, 0)  AS have_cabin_total,
       GREATEST(r.req_captains       - COALESCE(c.have_captains, 0), 0)      AS short_captains,
       GREATEST(r.req_first_officers - COALESCE(c.have_first_officers, 0), 0) AS short_first_officers,
       GREATEST(r.req_cabin_chiefs      - COALESCE(c.have_cabin_chiefs, 0), 0)      AS short_cabin_chiefs,
       GREATEST(r.req_head_cabin_chiefs - COALESCE(c.have_head_chiefs, 0), 0)       AS short_head_cabin_chiefs,
       GREATEST(r.req_senior_cabin      - COALESCE(c.have_senior_cabin, 0), 0)      AS short_senior_cabin,
       GREATEST(r.req_cabin_total       - COALESCE(c.have_cabin_total, 0), 0)       AS short_cabin_total,
       (GREATEST(r.req_captains       - COALESCE(c.have_captains, 0), 0)
      + GREATEST(r.req_first_officers - COALESCE(c.have_first_officers, 0), 0)
      + GREATEST(r.req_cabin_chiefs      - COALESCE(c.have_cabin_chiefs, 0), 0)
      + GREATEST(r.req_head_cabin_chiefs - COALESCE(c.have_head_chiefs, 0), 0)
      + GREATEST(r.req_senior_cabin      - COALESCE(c.have_senior_cabin, 0), 0)
      + GREATEST(r.req_cabin_total       - COALESCE(c.have_cabin_total, 0), 0)) = 0 AS is_fully_crewed
FROM v_flight_requirements r
LEFT JOIN (
    SELECT ca.flight_id,
           SUM(u.crew_role = 'CAPTAIN')          AS have_captains,
           SUM(u.crew_role = 'FIRST_OFFICER')    AS have_first_officers,
           SUM(u.crew_role = 'CABIN_CHIEF')      AS have_cabin_chiefs,
           SUM(u.crew_role = 'HEAD_CABIN_CHIEF') AS have_head_chiefs,
           SUM(u.crew_role = 'SENIOR_CABIN')     AS have_senior_cabin,
           SUM(u.crew_role IN ('CABIN_CHIEF','HEAD_CABIN_CHIEF','SENIOR_CABIN','CABIN_CREW')) AS have_cabin_total
      FROM CrewAssignments ca
      JOIN Users u ON u.user_id = ca.user_id
     WHERE ca.assignment_status <> 'RELEASED'
     GROUP BY ca.flight_id) c ON c.flight_id = r.flight_id;

-- 5.3 Duty length per duty period (BR-13)
CREATE VIEW v_duty_summary AS
SELECT d.duty_id, d.user_id, u.full_name, d.duty_start_utc, d.duty_end_utc, d.duty_status, d.is_augmented,
       ROUND(TIMESTAMPDIFF(MINUTE, d.duty_start_utc, d.duty_end_utc) / 60, 2) AS duty_hours,
       (TIMESTAMPDIFF(MINUTE, d.duty_start_utc, d.duty_end_utc) <= 840) AS within_14h_limit
FROM DutyPeriods d
JOIN Users u ON u.user_id = d.user_id;

-- 5.4 Rolling 30-day flight hours per pilot, actual time if recorded else planned (BR-05)
CREATE VIEW v_pilot_hours_30d AS
SELECT u.user_id, u.full_name, u.crew_role,
       ROUND(COALESCE(SUM(TIMESTAMPDIFF(MINUTE,
             COALESCE(fa.actual_block_out_utc, f.departure_utc),
             COALESCE(fa.actual_block_in_utc,  f.arrival_utc))), 0) / 60, 2) AS flight_hours_30d,
       ROUND(100 - COALESCE(SUM(TIMESTAMPDIFF(MINUTE,
             COALESCE(fa.actual_block_out_utc, f.departure_utc),
             COALESCE(fa.actual_block_in_utc,  f.arrival_utc))), 0) / 60, 2) AS hours_remaining
FROM Users u
LEFT JOIN CrewAssignments ca ON ca.user_id = u.user_id AND ca.assignment_status <> 'RELEASED'
LEFT JOIN Flights f ON f.flight_id = ca.flight_id
                   AND f.departure_utc >= UTC_TIMESTAMP() - INTERVAL 30 DAY
                   AND f.departure_utc <= UTC_TIMESTAMP()
LEFT JOIN FlightActuals fa ON fa.flight_id = f.flight_id
WHERE u.crew_role IN ('CAPTAIN','FIRST_OFFICER')
GROUP BY u.user_id, u.full_name, u.crew_role;

-- 5.5 Certificate state = THE source of expires_on (issued_on + validity of the type) (BR-03, BR-07)
--     VALID / EXPIRING_30D / EXPIRED / FROZEN / LIFETIME
CREATE VIEW v_certificate_status AS
SELECT x.*,
       DATEDIFF(x.expires_on, UTC_DATE()) AS days_to_expiry,
       CASE WHEN x.is_frozen THEN 'FROZEN'
            WHEN x.expires_on IS NULL THEN 'LIFETIME'
            WHEN x.expires_on < UTC_DATE() THEN 'EXPIRED'
            WHEN x.expires_on <= UTC_DATE() + INTERVAL 30 DAY THEN 'EXPIRING_30D'
            ELSE 'VALID' END AS cert_state,
       (x.is_frozen = FALSE AND (x.expires_on IS NULL OR x.expires_on >= UTC_DATE())) AS is_usable
FROM (
  SELECT c.certificate_id, c.user_id, u.full_name, c.certificate_type, c.aircraft_type_id,
         c.issued_on, t.validity_months,
         CASE WHEN t.validity_months IS NULL THEN NULL
              ELSE DATE_ADD(c.issued_on, INTERVAL t.validity_months MONTH) END AS expires_on,
         c.is_frozen
    FROM CrewCertificates c
    JOIN CertificateTypes t ON t.certificate_type = c.certificate_type
    JOIN Users u ON u.user_id = c.user_id
) x;

-- 5.6 Rest between DUTIES (BR-04) and airport continuity between consecutive legs (BR-06).
--     BR-04 applies between duty periods: legs of the same duty (IST -> ESB -> IST) need no rest,
--     so same_duty = 1 and rest_ok_10h = 1 for them.  Between two duties:
--     rest = start of the next duty - end of the previous duty (the later of the planned duty end
--     and the actual / planned block-in of the previous leg).
CREATE VIEW v_crew_rest_gaps AS
WITH legs AS (
  SELECT ca.assignment_id, ca.user_id, ca.flight_id, ca.duty_id, ca.positioning_approved,
         f.departure_utc, f.departure_airport_code, f.arrival_airport_code,
         d.duty_start_utc, d.duty_end_utc,
         COALESCE(fa.actual_block_in_utc, f.arrival_utc) AS block_in_utc
    FROM CrewAssignments ca
    JOIN Flights f     ON f.flight_id = ca.flight_id
    JOIN DutyPeriods d ON d.duty_id   = ca.duty_id
    LEFT JOIN FlightActuals fa ON fa.flight_id = f.flight_id
   WHERE ca.assignment_status <> 'RELEASED'),
seq AS (
  SELECT l.*,
         LAG(l.flight_id)                                OVER w AS prev_flight_id,
         LAG(l.duty_id)                                  OVER w AS prev_duty_id,
         LAG(GREATEST(l.duty_end_utc, l.block_in_utc))   OVER w AS prev_duty_end_utc,
         LAG(l.arrival_airport_code)                     OVER w AS prev_arrival_airport
    FROM legs l
  WINDOW w AS (PARTITION BY l.user_id ORDER BY l.departure_utc))
SELECT s.assignment_id, s.user_id, s.prev_flight_id, s.flight_id, s.prev_duty_id, s.duty_id,
       (s.prev_duty_id = s.duty_id) AS same_duty,
       s.prev_duty_end_utc, s.duty_start_utc,
       CASE WHEN s.prev_duty_id = s.duty_id THEN NULL
            ELSE ROUND(TIMESTAMPDIFF(MINUTE, s.prev_duty_end_utc, s.duty_start_utc) / 60, 2) END AS rest_hours,
       (s.prev_duty_id = s.duty_id
        OR TIMESTAMPDIFF(MINUTE, s.prev_duty_end_utc, s.duty_start_utc) >= 600)                  AS rest_ok_10h,
       (s.prev_arrival_airport = s.departure_airport_code OR s.positioning_approved)             AS airport_continuity_ok
FROM seq s
WHERE s.prev_flight_id IS NOT NULL;

-- 5.7 Released duties of the next 72 h whose flight is still short of crew (BR-08)
CREATE VIEW v_unreplaced_released AS
SELECT ca.assignment_id, ca.user_id AS released_user_id, u.crew_role AS released_role,
       cov.flight_id, cov.flight_number, cov.departure_utc,
       TIMESTAMPDIFF(HOUR, UTC_TIMESTAMP(), cov.departure_utc) AS hours_to_departure,
       cov.short_captains, cov.short_first_officers, cov.short_cabin_total
FROM CrewAssignments ca
JOIN Users u ON u.user_id = ca.user_id
JOIN v_flight_crew_coverage cov ON cov.flight_id = ca.flight_id
WHERE ca.assignment_status = 'RELEASED'
  AND cov.is_fully_crewed = 0
  AND cov.flight_status IN ('PLANNED','CONFIRMED')
  AND cov.departure_utc BETWEEN UTC_TIMESTAMP() AND UTC_TIMESTAMP() + INTERVAL 72 HOUR;

-- 5.8 Ranked standby pool per base and role (BR-12): least recent duty first, then seniority
CREATE VIEW v_standby_pool AS
SELECT t.*,
       ROW_NUMBER() OVER (PARTITION BY t.home_base_code, t.crew_role
                          ORDER BY t.duty_hours_30d ASC, t.seniority_rank ASC) AS standby_rank
FROM (
  SELECT s.user_id, s.full_name, s.crew_role, s.home_base_code, s.seniority_rank,
         ROUND(COALESCE(SUM(TIMESTAMPDIFF(MINUTE, d.duty_start_utc, d.duty_end_utc)), 0) / 60, 2) AS duty_hours_30d,
         (SELECT COUNT(*) FROM v_certificate_status tr
           WHERE tr.user_id = s.user_id AND tr.certificate_type = 'TYPE_RATING' AND tr.is_usable = 1) AS valid_type_ratings,
         EXISTS (SELECT 1 FROM v_certificate_status m
                  WHERE m.user_id = s.user_id AND m.certificate_type = 'MEDICAL' AND m.is_usable = 1) AS medical_valid,
         EXISTS (SELECT 1 FROM StandbyWindows w
                  WHERE w.user_id = s.user_id
                    AND UTC_TIMESTAMP() BETWEEN w.window_start_utc AND w.window_end_utc) AS in_standby_window_now
    FROM Users s
    LEFT JOIN DutyPeriods d ON d.user_id = s.user_id AND d.duty_status <> 'CANCELLED'
                           AND d.duty_start_utc >= UTC_TIMESTAMP() - INTERVAL 30 DAY
   WHERE s.crew_status = 'STANDBY'
   GROUP BY s.user_id, s.full_name, s.crew_role, s.home_base_code, s.seniority_rank
) t;

-- 5.9 PII masking for non-privileged screens (KVKK / GDPR data minimisation).
--     National id: 9 asterisks + last 2 digits; no crew_status (health data, KVKK Art. 6).
--     Only effective together with 01b_roles_grants.sql, which removes direct access to Users.
CREATE VIEW v_users_masked AS
SELECT user_id,
       CONCAT(LEFT(full_name, 1), REPEAT('*', GREATEST(CHAR_LENGTH(full_name) - 1, 0))) AS full_name_masked,
       CONCAT(LEFT(email, 1), '***@', SUBSTRING_INDEX(email, '@', -1))                  AS email_masked,
       CASE WHEN national_id IS NULL THEN NULL
            ELSE CONCAT(REPEAT('*', 9), RIGHT(national_id, 2)) END                      AS national_id_masked,
       app_role, crew_role, home_base_code               -- crew_status (health data) is NOT exposed here
FROM Users;

-- 5.10 Gapless numbering audit: any row returned is a gap (empty result = compliant)
CREATE VIEW v_audit_sequence_check AS
SELECT t.series_code, t.audit_no, t.prev_no, t.audit_no - t.prev_no - 1 AS missing_numbers
FROM (
  SELECT 'ASSIGNMENT_AUDIT' AS series_code, audit_no,
         LAG(audit_no, 1, 0) OVER (ORDER BY audit_no) AS prev_no
    FROM AssignmentAuditLogs
  UNION ALL
  SELECT 'CERTIFICATE_AUDIT', audit_no,
         LAG(audit_no, 1, 0) OVER (ORDER BY audit_no)
    FROM CertificateAuditLogs
) t
WHERE t.audit_no - t.prev_no <> 1;

-- 5.11 One-row KPI summary for the live dashboard
CREATE VIEW v_dashboard_kpis AS
SELECT
  (SELECT COUNT(*) FROM Flights
    WHERE flight_status IN ('PLANNED','CONFIRMED')
      AND departure_utc BETWEEN UTC_TIMESTAMP() AND UTC_TIMESTAMP() + INTERVAL 7 DAY)  AS flights_next_7d,
  (SELECT COUNT(*) FROM v_flight_crew_coverage
    WHERE is_fully_crewed = 0 AND flight_status IN ('PLANNED','CONFIRMED')
      AND departure_utc >= UTC_TIMESTAMP())                                           AS understaffed_flights,
  (SELECT COUNT(*) FROM v_certificate_status WHERE cert_state = 'EXPIRING_30D')       AS certs_expiring_30d,
  (SELECT COUNT(*) FROM v_certificate_status WHERE cert_state IN ('EXPIRED','FROZEN')) AS certs_blocked,
  (SELECT COUNT(*) FROM Users WHERE crew_status = 'SICK')                             AS crew_sick,
  (SELECT COUNT(*) FROM Users WHERE crew_status = 'STANDBY')                          AS crew_standby,
  (SELECT COUNT(*) FROM v_unreplaced_released)                                        AS unreplaced_released_72h;

-- ===================================== END ===================================
SELECT 'NEXT: run 01b_roles_grants.sql (masking depends on it)' AS next_step,
       @@GLOBAL.event_scheduler AS event_scheduler;   -- must be ON for BR-07 (automatic freeze)
