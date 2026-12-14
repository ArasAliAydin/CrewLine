#!/bin/bash
# CrewLine AID - checks that tools/generate_seed.py applies BR-01/02 per leg.
# Builds a variant seed whose New York return CL002 is 600 min (1 first officer) while the outbound
# CL001 is 660 min (2 first officers), loads it on a fresh database and checks the crew per leg.
# The real seed (CL002 = 610 min) is not touched.  Needs: python3 + bcrypt, mysql client, root test server.
set -u
cd "$(dirname "$0")/.."
TMP=$(mktemp -d)
echo "== generate_seed.py with CL002 = 600 min"
CREWLINE_CL002_BLOCK=600 CREWLINE_SEED_OUT=$TMP/seed600.sql python3 tools/generate_seed.py | head -1
echo "generator exit code: ${PIPESTATUS[0]}"

mysql -uroot -e "DROP DATABASE IF EXISTS crewline; DROP USER IF EXISTS 'demo_scheduler'@'localhost';"
for f in sql/01_schema_ddl.sql sql/01b_roles_grants.sql $TMP/seed600.sql; do
  (echo "SET SESSION sql_safe_updates = 1;"; cat $f) | mysql -uroot --default-character-set=utf8mb4 --show-warnings 2>&1 | grep -E "ERROR|Warning" \
    && echo "LOAD PROBLEM: $f"
done
echo "load of 01, 01b and the variant seed: done (problems are listed above, if any)"

mysql -uroot --default-character-set=utf8mb4 -t crewline <<'SQL'
SET SESSION sql_safe_updates = 1;
SELECT flight_number, DATE(departure_utc) AS day, TIMESTAMPDIFF(MINUTE, departure_utc, arrival_utc) AS block_min,
       req_first_officers, have_first_officers, is_fully_crewed
  FROM v_flight_crew_coverage WHERE flight_number IN ('CL001', 'CL002') ORDER BY departure_utc;
SELECT 'over-crewed legs (any role)' AS check_name, COUNT(*) AS n FROM v_flight_crew_coverage
 WHERE have_captains > req_captains OR have_first_officers > req_first_officers OR have_cabin_total > req_cabin_total
UNION ALL
SELECT 'flown legs not exactly crewed', COUNT(*) FROM v_flight_crew_coverage WHERE flight_status = 'COMPLETED' AND is_fully_crewed = 0
UNION ALL
SELECT 'rest failures (v_crew_rest_gaps)', COALESCE(SUM(rest_ok_10h = 0), 0) FROM v_crew_rest_gaps
UNION ALL
SELECT 'continuity breaks without an approved positioning', COUNT(*) FROM v_crew_rest_gaps g
 WHERE g.airport_continuity_ok = 0;
-- the first officer who flew only CL001 continues with an approved positioning on the next leg
SELECT u.full_name, f.flight_number, DATE(f.departure_utc) AS day, f.departure_airport_code AS dep, ca.positioning_approved
  FROM CrewAssignments ca JOIN Users u USING (user_id) JOIN Flights f USING (flight_id)
 WHERE ca.positioning_approved = 1 ORDER BY f.departure_utc;
SQL
rm -rf "$TMP"
