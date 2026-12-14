-- =============================================================================
--  CrewLine: Enterprise Airline Crew Scheduling & Compliance Management System
--  03_business_queries.sql  -  Advanced analytics (Lab 3 final)
--  Squad 24 / Database Systems I            Author: Aras Ali Aydin (AI Developer)
--
--  RUN ORDER: 01_schema_ddl.sql -> 01b_roles_grants.sql -> 02_data_seed.sql -> this file
--  Every query is read-only.  Run them one by one in MySQL Workbench (cursor in the query,
--  Ctrl+Enter) to see each result grid.
--
--  The DD's 11 views answer "what is the state now?" (one value per flight, pilot or
--  certificate).  These queries answer management questions on top of them: trends, rankings,
--  comparisons and response times.
--
--   #  Business question                                   Techniques                           Rules
--   1  Which pilots have the highest rolling 30-day        CTE, SUM() OVER with a RANGE         BR-05
--      flight hours across recent and scheduled flights?    INTERVAL 30 DAY frame, RANK()
--   2  Which routes are late, and how often does a late     CTE, LAG() per duty, aggregates,     operations
--      inbound leg come before a late departure?            conditional AVG, RANK()              (no BR)
--   3  Is the workload shared fairly inside each           LEFT JOIN, AVG() OVER (PARTITION),   BR-04, BR-13
--      base and role?                                       NTILE(4), deviation from the mean
--   4  Which certificates must the officers renew first?   CTE, multi-table JOIN, view reuse,   BR-03, BR-07
--                                                           DENSE_RANK(), CASE classification
--   5  How fast is a sick crew member replaced?             CTEs, LAG(), ROW_NUMBER(), running   BR-08, BR-09
--                                                           MIN() OVER for FIFO matching
--   6  How much free standby capacity does each base have  RECURSIVE CTE (calendar), CROSS      BR-12
--      on each day of the next week?                        JOIN, correlated counts
-- =============================================================================
USE crewline;

-- -----------------------------------------------------------------------------
-- Q1. Peak rolling 30-day flight hours per pilot, recent and scheduled flights (BR-05 exposure)
--     v_pilot_hours_30d shows only today's 30-day window of flown legs.  Here the window slides over
--     every leg from 60 days ago up to the last scheduled flight: for each leg, the hours in the 30
--     days up to and including it (actual times where recorded).  The maximum is the pilot's peak
--     exposure to the 100 h limit, including the rosters already planned.  The status is decided on
--     whole minutes (limit 6,000 min), never on rounded hours: 6,001 min is a violation although it
--     displays as 100.0 h.
-- -----------------------------------------------------------------------------
WITH legs AS (
  SELECT ca.user_id, u.full_name, u.crew_role, u.home_base_code, f.flight_number, f.departure_utc,
         TIMESTAMPDIFF(MINUTE, COALESCE(fa.actual_block_out_utc, f.departure_utc),
                               COALESCE(fa.actual_block_in_utc,  f.arrival_utc)) AS block_min
    FROM CrewAssignments ca
    JOIN Users u   ON u.user_id   = ca.user_id
    JOIN Flights f ON f.flight_id = ca.flight_id
    LEFT JOIN FlightActuals fa ON fa.flight_id = f.flight_id
   WHERE u.crew_role IN ('CAPTAIN', 'FIRST_OFFICER')
     AND ca.assignment_status <> 'RELEASED'
     AND f.flight_status <> 'CANCELLED'
     AND f.departure_utc >= UTC_TIMESTAMP() - INTERVAL 60 DAY        -- recent and all scheduled legs
),
rolling AS (
  SELECT l.*,
         SUM(l.block_min) OVER (PARTITION BY l.user_id ORDER BY l.departure_utc
                                RANGE BETWEEN INTERVAL 30 DAY PRECEDING AND CURRENT ROW) AS min_30d
    FROM legs l
),
per_pilot AS (
  SELECT user_id, full_name, crew_role, home_base_code,
         SUM(CASE WHEN departure_utc <= UTC_TIMESTAMP() THEN block_min ELSE 0 END) AS flown_min_60d,
         SUM(CASE WHEN departure_utc >  UTC_TIMESTAMP() THEN block_min ELSE 0 END) AS scheduled_min,
         MAX(min_30d)                                                             AS peak_30d_min
    FROM rolling
   GROUP BY user_id, full_name, crew_role, home_base_code
)
SELECT RANK() OVER (ORDER BY peak_30d_min DESC)          AS exposure_rank,
       full_name, crew_role, home_base_code,
       ROUND(flown_min_60d / 60, 1)                        AS flown_hours_60d,
       ROUND(scheduled_min / 60, 1)                        AS scheduled_hours,
       ROUND(peak_30d_min / 60, 1)                         AS peak_rolling_30d_hours,
       peak_30d_min                                        AS peak_rolling_30d_min,
       6000 - peak_30d_min                                 AS min_headroom_min,
       CASE WHEN peak_30d_min > 6000 THEN 'VIOLATION'
            WHEN peak_30d_min >= 5100 THEN 'AT RISK (>= 85 h)'
            ELSE 'OK' END                                   AS br05_status
  FROM per_pilot
 ORDER BY exposure_rank
 LIMIT 10;

-- -----------------------------------------------------------------------------
-- Q2. On-time performance per route and late departures that follow a late inbound leg
--     Operational delay analysis (no business rule is enforced here).  A leg is "on time" when it
--     left the gate at most 15 min after schedule.  LAG() looks at the previous leg of the same
--     captain's duty: a late departure after a late arrival is counted as "after late inbound".
--     That is a pattern worth investigating (turnaround buffer), not proof of the cause.
-- -----------------------------------------------------------------------------
WITH flown AS (
  SELECT f.flight_id, f.flight_number,
         CONCAT(f.departure_airport_code, '-', f.arrival_airport_code) AS route,
         a.aircraft_class,
         TIMESTAMPDIFF(MINUTE, f.departure_utc, fa.actual_block_out_utc) AS dep_delay_min,
         TIMESTAMPDIFF(MINUTE, f.arrival_utc,   fa.actual_block_in_utc)  AS arr_delay_min,
         ca.duty_id, f.departure_utc
    FROM Flights f
    JOIN FlightActuals fa   ON fa.flight_id = f.flight_id
    JOIN AircraftTypes a    ON a.aircraft_type_id = f.aircraft_type_id
    JOIN CrewAssignments ca ON ca.flight_id = f.flight_id AND ca.assignment_status <> 'RELEASED'
    JOIN Users u            ON u.user_id = ca.user_id AND u.crew_role = 'CAPTAIN'
),
with_inbound AS (
  SELECT fl.*,
         LAG(fl.arr_delay_min) OVER (PARTITION BY fl.duty_id ORDER BY fl.departure_utc) AS inbound_arr_delay_min
    FROM flown fl
)
SELECT RANK() OVER (ORDER BY AVG(dep_delay_min) DESC)          AS worst_rank,
       route, aircraft_class,
       COUNT(*)                                                 AS flights,
       ROUND(AVG(dep_delay_min), 1)                             AS avg_departure_delay_min,
       ROUND(100 * AVG(dep_delay_min <= 15), 1)                 AS on_time_pct,
       MAX(dep_delay_min)                                       AS worst_departure_delay_min,
       ROUND(AVG(arr_delay_min), 1)                             AS avg_arrival_delay_min,
       COALESCE(SUM(inbound_arr_delay_min > 15 AND dep_delay_min > 15), 0) AS late_after_late_inbound
  FROM with_inbound
 GROUP BY route, aircraft_class
 ORDER BY worst_rank;

-- -----------------------------------------------------------------------------
-- Q3. Workload fairness: duty hours of the last 28 days against the average of the same base
--     and role.  Crew with no duty at all are included (LEFT JOIN), because an unused crew
--     member is as much a planning problem as an overloaded one.  NTILE(4) splits each group
--     into quartiles; quartile 4 = the busiest quarter.
-- -----------------------------------------------------------------------------
WITH duty_load AS (
  SELECT u.user_id, u.full_name, u.home_base_code, u.crew_role, u.crew_status,
         COUNT(d.duty_id)                                                          AS duties,
         ROUND(COALESCE(SUM(TIMESTAMPDIFF(MINUTE, d.duty_start_utc, d.duty_end_utc)), 0) / 60, 1) AS duty_hours_28d
    FROM Users u
    LEFT JOIN DutyPeriods d ON d.user_id = u.user_id
                           AND d.duty_status = 'COMPLETED'
                           AND d.duty_start_utc >= UTC_TIMESTAMP() - INTERVAL 28 DAY
   WHERE u.app_role = 'CREW' AND u.deactivated_at IS NULL
   GROUP BY u.user_id, u.full_name, u.home_base_code, u.crew_role, u.crew_status
),
compared AS (
  SELECT dl.*,
         ROUND(AVG(dl.duty_hours_28d) OVER (PARTITION BY dl.home_base_code, dl.crew_role), 1) AS group_avg_hours,
         NTILE(4) OVER (PARTITION BY dl.home_base_code, dl.crew_role ORDER BY dl.duty_hours_28d) AS load_quartile
    FROM duty_load dl
)
SELECT home_base_code, crew_role, full_name, crew_status, duties, duty_hours_28d, group_avg_hours,
       ROUND(100 * (duty_hours_28d - group_avg_hours) / NULLIF(group_avg_hours, 0), 0) AS pct_vs_group_avg,
       load_quartile,
       CASE WHEN duty_hours_28d >= 1.5 * group_avg_hours AND group_avg_hours > 0 THEN 'OVERLOADED'
            WHEN duty_hours_28d = 0 THEN 'UNUSED'
            WHEN duty_hours_28d <= 0.5 * group_avg_hours THEN 'UNDERUSED'
            ELSE 'BALANCED' END                                                    AS fairness_flag
  FROM compared
 ORDER BY home_base_code, crew_role, duty_hours_28d DESC;

-- -----------------------------------------------------------------------------
-- Q4. Certificate renewal priority list for the Certificate Officers (BR-03, BR-07)
--     Every certificate that is frozen, expired or expires within 45 days.  Each one is compared
--     with every flight its holder is rostered on in the next 7 days that needs it (a medical:
--     every flight; a type rating or simulator check: flights on its aircraft type): it blocks a
--     flight when it is expired or frozen, or expires before that flight lands, AND the holder has
--     no equivalent certificate (same type and aircraft) that is unfrozen, issued on or before the
--     flight's departure date and valid until its arrival date (the same test as sp_assign_crew).
--     A certificate that blocks no flight and has an equivalent usable today is listed last.
--     Expiry comes from v_certificate_status (never stored).
-- -----------------------------------------------------------------------------
WITH upcoming AS (
  SELECT ca.user_id, f.flight_id, f.aircraft_type_id, f.departure_utc, f.arrival_utc
    FROM CrewAssignments ca
    JOIN Flights f ON f.flight_id = ca.flight_id
   WHERE ca.assignment_status <> 'RELEASED'
     AND f.flight_status IN ('PLANNED', 'CONFIRMED')
     AND f.departure_utc BETWEEN UTC_TIMESTAMP() AND UTC_TIMESTAMP() + INTERVAL 7 DAY
),
risky AS (
  SELECT cs.certificate_id, cs.user_id, cs.full_name, u.crew_role, u.home_base_code,
         cs.certificate_type, cs.aircraft_type_id, at.model_name AS aircraft,
         cs.issued_on, cs.expires_on, cs.days_to_expiry, cs.cert_state,
         EXISTS (SELECT 1 FROM v_certificate_status alt
                  WHERE alt.user_id = cs.user_id AND alt.certificate_type = cs.certificate_type
                    AND alt.aircraft_type_id <=> cs.aircraft_type_id
                    AND alt.certificate_id <> cs.certificate_id AND alt.is_usable = 1
                    AND alt.issued_on <= UTC_DATE()) AS has_usable_equivalent
    FROM v_certificate_status cs
    JOIN Users u ON u.user_id = cs.user_id
    LEFT JOIN AircraftTypes at ON at.aircraft_type_id = cs.aircraft_type_id
   WHERE u.deactivated_at IS NULL
     AND (cs.cert_state IN ('EXPIRED', 'FROZEN') OR cs.expires_on <= UTC_DATE() + INTERVAL 45 DAY)
),
impact AS (
  SELECT r.*,
         COUNT(up.flight_id) AS rostered_flights_7d,
         COALESCE(SUM(up.flight_id IS NOT NULL
                      AND (r.cert_state IN ('EXPIRED', 'FROZEN') OR r.expires_on < DATE(up.arrival_utc))
                      AND NOT EXISTS (SELECT 1 FROM v_certificate_status eq          -- covers THIS flight
                                       WHERE eq.user_id = r.user_id AND eq.certificate_type = r.certificate_type
                                         AND eq.aircraft_type_id <=> r.aircraft_type_id
                                         AND eq.certificate_id <> r.certificate_id AND eq.is_frozen = 0
                                         AND eq.issued_on <= DATE(up.departure_utc)
                                         AND COALESCE(eq.expires_on, '9999-12-31') >= DATE(up.arrival_utc))), 0) AS flights_blocked
    FROM risky r
    LEFT JOIN upcoming up ON up.user_id = r.user_id
                         AND (r.aircraft_type_id IS NULL OR up.aircraft_type_id = r.aircraft_type_id)
   GROUP BY r.certificate_id, r.user_id, r.full_name, r.crew_role, r.home_base_code, r.certificate_type,
            r.aircraft_type_id, r.aircraft, r.issued_on, r.expires_on, r.days_to_expiry, r.cert_state,
            r.has_usable_equivalent
),
ranked AS (
  SELECT i.*,
         CASE WHEN i.flights_blocked > 0                    THEN 1   -- blocks a rostered flight
              WHEN i.has_usable_equivalent                  THEN 5   -- superseded by a usable one
              WHEN i.cert_state IN ('EXPIRED', 'FROZEN')    THEN 2   -- blocks future rostering
              WHEN i.days_to_expiry <= 30                   THEN 3
              ELSE 4 END AS urgency_class
    FROM impact i
)
SELECT DENSE_RANK() OVER (ORDER BY urgency_class, days_to_expiry) AS priority,
       CASE urgency_class WHEN 1 THEN 'Blocks a rostered flight'
                          WHEN 2 THEN 'Blocks rostering'
                          WHEN 3 THEN 'Renew within 30 days'
                          WHEN 4 THEN 'Renew within 45 days'
                          ELSE 'Superseded by a usable certificate' END AS reason,
       full_name, crew_role, home_base_code, certificate_type, aircraft,
       issued_on, expires_on, days_to_expiry, cert_state, rostered_flights_7d, flights_blocked
  FROM ranked
 ORDER BY priority, full_name;

-- -----------------------------------------------------------------------------
-- Q5. Sickness response time (BR-08: replace within the 72 h window; BR-09: audit trail)
--     For every release: the crew member's latest status change before the release (it counts as a
--     sick call only if that change was to SICK), the release time, and the replacement.
--     Events are read from the audit trail per flight and crew role, in audit_no order:
--       * a release is a RELEASE row;
--       * an arrival is an INSERT row, or an UPDATE row that re-activates a released assignment
--         (the previous audit row of that assignment is RELEASE).  An UPDATE that only confirms a
--         roster (ASSIGNED -> CONFIRMED) is not an arrival.
--     Arrivals are matched to releases first-in, first-out, and only to a release that happened
--     before them: arrival j is the k-th replacement when k = j + LEAST(0, min over i <= j of
--     (releases before arrival i - i)).  An arrival with no open release (filling a seat that was
--     never released) is not a replacement.  So "release A, insert B, release B, insert C" gives
--     A -> B and B -> C, and a replacement that was released later stays in the history.
-- -----------------------------------------------------------------------------
WITH events AS (
  SELECT l.audit_no, l.assignment_id, l.action, l.changed_at_utc, ca.flight_id, ca.user_id,
         u.full_name, u.crew_role, ca.assignment_status,
         LAG(l.action) OVER (PARTITION BY l.assignment_id ORDER BY l.audit_no) AS previous_action
    FROM AssignmentAuditLogs l
    JOIN CrewAssignments ca ON ca.assignment_id = l.assignment_id
    JOIN Users u            ON u.user_id = ca.user_id
),
releases AS (
  SELECT e.*, ROW_NUMBER() OVER (PARTITION BY e.flight_id, e.crew_role ORDER BY e.audit_no) AS rel_no
    FROM events e
   WHERE e.action = 'RELEASE'
),
arrivals AS (                                         -- INSERT, or re-activation of a released row
  SELECT e.*,
         ROW_NUMBER() OVER (PARTITION BY e.flight_id, e.crew_role ORDER BY e.audit_no) AS arr_no,
         (SELECT COUNT(*) FROM releases r
           WHERE r.flight_id = e.flight_id AND r.crew_role = e.crew_role AND r.audit_no < e.audit_no) AS releases_before
    FROM events e
   WHERE e.action = 'INSERT' OR (e.action = 'UPDATE' AND e.previous_action = 'RELEASE')
),
matched AS (                                          -- FIFO: the k-th replacement answers the k-th release
  SELECT a.*,
         CAST(a.arr_no AS SIGNED) + LEAST(0, MIN(CAST(a.releases_before AS SIGNED) - CAST(a.arr_no AS SIGNED))
                               OVER (PARTITION BY a.flight_id, a.crew_role ORDER BY a.audit_no
                                     ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)) AS replaced_so_far
    FROM arrivals a
),
replacements AS (
  SELECT m.*
    FROM (SELECT m0.*, LAG(m0.replaced_so_far, 1, 0) OVER (PARTITION BY m0.flight_id, m0.crew_role
                                                           ORDER BY m0.audit_no) AS replaced_before
            FROM matched m0) m
   WHERE m.replaced_so_far > m.replaced_before         -- this arrival answered an open release
),
last_status AS (                                      -- latest status change at or before the release
  SELECT r.audit_no, h.new_status, h.changed_at_utc,
         ROW_NUMBER() OVER (PARTITION BY r.audit_no ORDER BY h.changed_at_utc DESC, h.history_id DESC) AS rn
    FROM releases r
    JOIN CrewStatusHistory h ON h.user_id = r.user_id AND h.changed_at_utc <= r.changed_at_utc
)
SELECT f.flight_number, f.departure_utc, r.full_name AS released_crew, r.crew_role,
       CASE WHEN s.new_status = 'SICK' THEN s.changed_at_utc END        AS reported_sick_at,
       r.changed_at_utc                                                  AS released_at,
       rp.full_name                                                      AS replacement_crew,
       CASE WHEN rp.action = 'UPDATE' THEN 're-activated' WHEN rp.action = 'INSERT' THEN 'new' END
                                                                         AS replacement_kind,
       rp.assignment_status                                              AS replacement_status_now,
       rp.changed_at_utc                                                 AS replaced_at,
       TIMESTAMPDIFF(MINUTE, CASE WHEN s.new_status = 'SICK' THEN s.changed_at_utc END, r.changed_at_utc)
                                                                         AS minutes_report_to_release,
       TIMESTAMPDIFF(MINUTE, r.changed_at_utc, rp.changed_at_utc)        AS minutes_release_to_replacement,
       ROUND(TIMESTAMPDIFF(MINUTE, COALESCE(rp.changed_at_utc, UTC_TIMESTAMP()), f.departure_utc) / 60, 1)
                                                                         AS hours_left_before_departure,
       CASE WHEN rp.audit_no IS NOT NULL THEN 'REPLACED'
            WHEN f.departure_utc <= UTC_TIMESTAMP() THEN 'NOT REPLACED (departed)'
            WHEN f.departure_utc <= UTC_TIMESTAMP() + INTERVAL 72 HOUR THEN 'OPEN - inside 72 h window'
            ELSE 'OPEN' END                                              AS br08_status
  FROM releases r
  JOIN Flights f ON f.flight_id = r.flight_id
  LEFT JOIN last_status s   ON s.audit_no = r.audit_no AND s.rn = 1
  LEFT JOIN replacements rp ON rp.flight_id = r.flight_id AND rp.crew_role = r.crew_role
                           AND rp.replaced_so_far = r.rel_no
 ORDER BY f.departure_utc, r.audit_no;

-- -----------------------------------------------------------------------------
-- Q6. Free standby capacity for each day of the next week and each base (BR-12)
--     A recursive CTE builds the calendar (today + 6 days; it stops when day_no reaches 6).  For each
--     day and base: departures, crew rostered, and FREE standby crew: status STANDBY, a standby window
--     that overlaps the day, and no flight of their own that day.  This is a capacity indicator; who
--     may actually replace whom (role, rest, certificates) is checked by sp_assign_crew.
-- -----------------------------------------------------------------------------
WITH RECURSIVE calendar (day_no, day_start) AS (
  SELECT 0, CAST(UTC_DATE() AS DATETIME)
  UNION ALL
  SELECT day_no + 1, day_start + INTERVAL 1 DAY FROM calendar WHERE day_no < 6
),
bases AS (
  SELECT DISTINCT home_base_code AS base FROM Users WHERE app_role = 'CREW' AND home_base_code IS NOT NULL
),
per_day AS (
  SELECT DATE(c.day_start) AS day, DAYNAME(c.day_start) AS weekday, b.base,
         (SELECT COUNT(*) FROM Flights f
           WHERE f.departure_airport_code = b.base AND f.flight_status IN ('PLANNED', 'CONFIRMED')
             AND f.departure_utc >= c.day_start AND f.departure_utc < c.day_start + INTERVAL 1 DAY) AS departures,
         (SELECT COUNT(DISTINCT ca.user_id) FROM CrewAssignments ca JOIN Flights f ON f.flight_id = ca.flight_id
           WHERE f.departure_airport_code = b.base AND ca.assignment_status <> 'RELEASED'
             AND f.departure_utc >= c.day_start AND f.departure_utc < c.day_start + INTERVAL 1 DAY) AS crew_rostered,
         (SELECT COUNT(DISTINCT w.user_id) FROM StandbyWindows w JOIN Users u ON u.user_id = w.user_id
           WHERE w.airport_code = b.base AND u.crew_status = 'STANDBY'
             AND w.window_start_utc < c.day_start + INTERVAL 1 DAY AND w.window_end_utc > c.day_start
             AND NOT EXISTS (SELECT 1 FROM CrewAssignments ca JOIN Flights f ON f.flight_id = ca.flight_id
                              WHERE ca.user_id = w.user_id AND ca.assignment_status <> 'RELEASED'
                                AND f.departure_utc < c.day_start + INTERVAL 1 DAY
                                AND f.arrival_utc > c.day_start))                                  AS free_standby_crew,
         (SELECT COUNT(*) FROM v_unreplaced_released r
           WHERE r.flight_id IN (SELECT f.flight_id FROM Flights f WHERE f.departure_airport_code = b.base)
             AND r.departure_utc >= c.day_start AND r.departure_utc < c.day_start + INTERVAL 1 DAY)    AS open_released_duties
    FROM calendar c
   CROSS JOIN bases b
)
SELECT day, weekday, base, departures, crew_rostered, free_standby_crew, open_released_duties,
       ROUND(departures / NULLIF(free_standby_crew, 0), 1) AS departures_per_standby,
       CASE WHEN departures > 0 AND free_standby_crew = 0 THEN 'NO STANDBY COVER'
            WHEN open_released_duties > free_standby_crew THEN 'NOT ENOUGH STANDBY'
            WHEN departures = 0 THEN 'no departures'
            ELSE 'covered' END                     AS coverage
  FROM per_day
 ORDER BY day, base;
-- ===================================== END ===================================
