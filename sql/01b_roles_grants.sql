-- =============================================================================
--  01b_roles_grants.sql  -  MySQL roles for BR-10 (role segregation) and KVKK data minimisation
--  REQUIRED, run AFTER 01_schema_ddl.sql (and again after every re-run of it), as a user that may
--  CREATE ROLE (e.g. root).  Without it any account can read table Users directly (national id,
--  e-mail, crew_status = health data) and v_users_masked is bypassed.
--  Kept in a separate file so that 01_schema_ddl.sql never fails on a server where CREATE ROLE is
--  not allowed.  Triggers, views and procedures run with their definer's rights, so these roles
--  need no privileges on DocumentSequences or on the tables a view reads.
--
--  Design: deny by default.  Nobody gets table-level SELECT on Users.
--    crewline_reader   base role: operational tables + the 11 views (incl. v_users_masked)
--    crewline_<role>   one role per app_role of the UI, built on crewline_reader
--  Roles map to Users.app_role:  SCHEDULER, OFFICER (Certificate Officer), OPERATIONS (Operations
--  Staff), AUDITOR, ADMIN.  A CREW member uses the app's own screens (no DB role needed).
--  Usage:  CREATE USER 'sara'@'localhost' IDENTIFIED BY '...';
--          GRANT 'crewline_scheduler' TO 'sara'@'localhost';
--          SET DEFAULT ROLE 'crewline_scheduler' TO 'sara'@'localhost';
-- =============================================================================
USE crewline;

CREATE ROLE IF NOT EXISTS 'crewline_reader', 'crewline_scheduler', 'crewline_officer',
                          'crewline_ops', 'crewline_auditor', 'crewline_admin';

-- NOTE: the clean slate below also removes the EXECUTE grants that 04_concurrency_control.sql gives on
-- sp_assign_crew / sp_release_crew.  Run order: 01 -> 01b -> 02 -> 03 -> 04.  If you re-run 01b later,
-- re-run the GRANT EXECUTE lines of 04 afterwards.
-- Clean slate: privileges outlive DROP DATABASE, so an older version of this script (which granted
-- SELECT on crewline.*) would still be in force after 01_schema_ddl.sql was re-run.
REVOKE ALL PRIVILEGES, GRANT OPTION FROM 'crewline_reader', 'crewline_scheduler', 'crewline_officer',
                                         'crewline_ops', 'crewline_auditor', 'crewline_admin';

-- ---- base role: everything except Users, LeaveRequests and CrewStatusHistory (health-related)

GRANT SELECT ON crewline.Airports             TO 'crewline_reader';
GRANT SELECT ON crewline.AircraftTypes        TO 'crewline_reader';
GRANT SELECT ON crewline.CertificateTypes     TO 'crewline_reader';
GRANT SELECT ON crewline.Flights              TO 'crewline_reader';
GRANT SELECT ON crewline.FlightActuals        TO 'crewline_reader';
GRANT SELECT ON crewline.DutyPeriods          TO 'crewline_reader';
GRANT SELECT ON crewline.CrewAssignments      TO 'crewline_reader';
GRANT SELECT ON crewline.CrewCertificates     TO 'crewline_reader';
GRANT SELECT ON crewline.StandbyWindows       TO 'crewline_reader';
GRANT SELECT ON crewline.AssignmentAuditLogs  TO 'crewline_reader';
GRANT SELECT ON crewline.CertificateAuditLogs TO 'crewline_reader';

GRANT SELECT ON crewline.v_flight_requirements    TO 'crewline_reader';
GRANT SELECT ON crewline.v_flight_crew_coverage   TO 'crewline_reader';
GRANT SELECT ON crewline.v_duty_summary           TO 'crewline_reader';
GRANT SELECT ON crewline.v_pilot_hours_30d        TO 'crewline_reader';
GRANT SELECT ON crewline.v_certificate_status     TO 'crewline_reader';
GRANT SELECT ON crewline.v_crew_rest_gaps         TO 'crewline_reader';
GRANT SELECT ON crewline.v_unreplaced_released    TO 'crewline_reader';
GRANT SELECT ON crewline.v_standby_pool           TO 'crewline_reader';
GRANT SELECT ON crewline.v_users_masked           TO 'crewline_reader';
GRANT SELECT ON crewline.v_audit_sequence_check   TO 'crewline_reader';
GRANT SELECT ON crewline.v_dashboard_kpis         TO 'crewline_reader';

GRANT 'crewline_reader' TO 'crewline_scheduler', 'crewline_officer', 'crewline_ops',
                           'crewline_auditor', 'crewline_admin';

-- ---- Users: column-level SELECT only (never email, national_id, password_hash for these roles)
GRANT SELECT (user_id, full_name, app_role, crew_role, crew_status, seniority_rank, home_base_code)
      ON crewline.Users TO 'crewline_scheduler';
GRANT SELECT (user_id, full_name, app_role, crew_role, home_base_code)
      ON crewline.Users TO 'crewline_officer';
GRANT SELECT (user_id, full_name, crew_role, crew_status, home_base_code)
      ON crewline.Users TO 'crewline_ops';
GRANT SELECT (user_id, full_name, app_role, crew_role)
      ON crewline.Users TO 'crewline_auditor';

-- ---- Scheduler: the roster tables CrewAssignments, DutyPeriods and AssignmentAuditLogs get NO
--      INSERT/UPDATE grant: a direct INSERT would skip the overlap, rest and 100 h checks.  A
--      scheduler writes rosters only through sp_assign_crew / sp_release_crew (they run with their
--      definer's rights; 04_concurrency_control.sql grants EXECUTE on them).  No CrewCertificates write.
GRANT INSERT, UPDATE ON crewline.Flights             TO 'crewline_scheduler';
GRANT SELECT, INSERT, UPDATE ON crewline.LeaveRequests     TO 'crewline_scheduler';
GRANT SELECT                 ON crewline.CrewStatusHistory TO 'crewline_scheduler';
GRANT INSERT, UPDATE ON crewline.StandbyWindows      TO 'crewline_scheduler';
GRANT UPDATE (crew_status) ON crewline.Users         TO 'crewline_scheduler';   -- report sickness / standby

-- ---- Certificate Officer: certificates only (no write on CrewAssignments)
GRANT INSERT, UPDATE ON crewline.CrewCertificates    TO 'crewline_officer';

-- ---- Operations Staff: actual flight times and crew availability status
GRANT INSERT, UPDATE ON crewline.FlightActuals       TO 'crewline_ops';
GRANT UPDATE (crew_status) ON crewline.Users         TO 'crewline_ops';

-- ---- Auditor: read-only (the SELECTs above)

-- ---- Admin: accounts and master data; KVKK anonymisation; manual freeze run
GRANT SELECT, INSERT, UPDATE ON crewline.Users             TO 'crewline_admin';
GRANT SELECT                 ON crewline.LeaveRequests     TO 'crewline_admin';
GRANT SELECT                 ON crewline.CrewStatusHistory TO 'crewline_admin';
GRANT INSERT, UPDATE ON crewline.AircraftTypes       TO 'crewline_admin';
GRANT INSERT, UPDATE ON crewline.Airports            TO 'crewline_admin';
GRANT INSERT, UPDATE ON crewline.CertificateTypes    TO 'crewline_admin';
GRANT EXECUTE ON PROCEDURE crewline.sp_freeze_expired_certificates TO 'crewline_admin';
GRANT EXECUTE ON PROCEDURE crewline.sp_anonymize_user              TO 'crewline_admin';
GRANT EXECUTE ON PROCEDURE crewline.sp_anonymize_deactivated       TO 'crewline_admin';
