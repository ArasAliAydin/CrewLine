"""Concurrency stress test for sp_assign_crew and sp_release_crew (CrewLine, Lab 3).

Twelve worker threads, each with its own MySQL connection per call, send 400 mixed requests at the
same time: about 85 % assignments of random crew to random open flights and 15 % releases of random
active future assignments.  Every connection runs with Safe Updates ON.  Results are classified as
success, business-rule rejection (SQLSTATE 45000 / CHECK 3819 / FK errors) or technical error
(deadlock 1213, lock-wait timeout 1205, connection errors), which are reported separately.

Before and after the run the same validation queries check the database state.  A stress test
cannot prove that a race is impossible; it shows that this workload produced no violation.

Usage: python3 tools/stress_test.py [seed]   (database `crewline` loaded with 01, 01b, 02, 04)
"""
import random
import subprocess
import sys
from collections import Counter
from concurrent.futures import ThreadPoolExecutor

MYSQL = ["mysql", "-uroot", "crewline", "-N", "-B"]


def q(sql):
    r = subprocess.run(MYSQL + ["-e", "SET SESSION sql_safe_updates = 1; " + sql], capture_output=True, text=True)
    return r.stdout.strip(), r.stderr.strip()


CHECKS = {
    "overlapping legs of one person": """
        SELECT COUNT(*) FROM CrewAssignments a JOIN Flights fa ON fa.flight_id = a.flight_id
          JOIN CrewAssignments b ON b.user_id = a.user_id AND b.assignment_id < a.assignment_id
          JOIN Flights fb ON fb.flight_id = b.flight_id
         WHERE a.assignment_status <> 'RELEASED' AND b.assignment_status <> 'RELEASED'
           AND fa.departure_utc < fb.arrival_utc AND fa.arrival_utc > fb.departure_utc""",
    "over-crewed flights (any role)": """
        SELECT COUNT(*) FROM v_flight_crew_coverage
         WHERE have_captains > req_captains OR have_first_officers > req_first_officers
            OR have_cabin_total > req_cabin_total""",
    "rest failures (BR-04, v_crew_rest_gaps)": """
        SELECT COUNT(*) FROM v_crew_rest_gaps WHERE rest_ok_10h = 0""",
    "continuity breaks NOT explained by a release (BR-06)": """
        SELECT COUNT(*) FROM v_crew_rest_gaps g
          JOIN Flights fp ON fp.flight_id = g.prev_flight_id JOIN Flights fn ON fn.flight_id = g.flight_id
         WHERE g.airport_continuity_ok = 0
           AND NOT EXISTS (SELECT 1 FROM CrewAssignments r JOIN Flights fr ON fr.flight_id = r.flight_id
                            WHERE r.user_id = g.user_id AND r.assignment_status = 'RELEASED'
                              AND fr.departure_utc > fp.departure_utc AND fr.departure_utc < fn.departure_utc)""",
    "continuity gaps left by a release (follow-up for the scheduler)": """
        SELECT COUNT(*) FROM v_crew_rest_gaps g
          JOIN Flights fp ON fp.flight_id = g.prev_flight_id JOIN Flights fn ON fn.flight_id = g.flight_id
         WHERE g.airport_continuity_ok = 0
           AND EXISTS (SELECT 1 FROM CrewAssignments r JOIN Flights fr ON fr.flight_id = r.flight_id
                        WHERE r.user_id = g.user_id AND r.assignment_status = 'RELEASED'
                          AND fr.departure_utc > fp.departure_utc AND fr.departure_utc < fn.departure_utc)""",
    "30-day windows over 100 h (BR-05)": """
        SELECT COUNT(*) FROM (
          SELECT SUM(TIMESTAMPDIFF(MINUTE, COALESCE(fa.actual_block_out_utc, f.departure_utc),
                                           COALESCE(fa.actual_block_in_utc, f.arrival_utc)))
                 OVER (PARTITION BY ca.user_id ORDER BY f.departure_utc
                       RANGE BETWEEN INTERVAL 30 DAY PRECEDING AND CURRENT ROW) AS w
            FROM CrewAssignments ca JOIN Flights f ON f.flight_id = ca.flight_id
            JOIN Users u ON u.user_id = ca.user_id AND u.crew_role IN ('CAPTAIN', 'FIRST_OFFICER')
            LEFT JOIN FlightActuals fa ON fa.flight_id = f.flight_id
           WHERE ca.assignment_status <> 'RELEASED') x WHERE w > 6000""",
    "gaps in audit_no": "SELECT COUNT(*) FROM v_audit_sequence_check",
    "assignments without an audit row": """
        SELECT COUNT(*) FROM CrewAssignments ca
         WHERE NOT EXISTS (SELECT 1 FROM AssignmentAuditLogs l WHERE l.assignment_id = ca.assignment_id)""",
    "released assignments without a RELEASE audit row": """
        SELECT COUNT(*) FROM CrewAssignments ca WHERE ca.assignment_status = 'RELEASED'
           AND NOT EXISTS (SELECT 1 FROM AssignmentAuditLogs l
                            WHERE l.assignment_id = ca.assignment_id AND l.action = 'RELEASE')""",
    "duty periods without any assignment": """
        SELECT COUNT(*) FROM DutyPeriods d
         WHERE NOT EXISTS (SELECT 1 FROM CrewAssignments ca WHERE ca.duty_id = d.duty_id)""",
    "planned duties whose legs are all released": """
        SELECT COUNT(*) FROM DutyPeriods d WHERE d.duty_status = 'PLANNED'
           AND NOT EXISTS (SELECT 1 FROM CrewAssignments ca
                            WHERE ca.duty_id = d.duty_id AND ca.assignment_status <> 'RELEASED')""",
}


def validate():
    return {name: int(q(sql)[0] or 0) for name, sql in CHECKS.items()}


def classify(err):
    if not err:
        return "success"
    code = err.split("ERROR ", 1)[-1].split(" ", 1)[0]
    if code in ("1213", "1205"):
        return f"technical: error {code}"
    if code in ("1644", "3819", "1452", "1451", "1062"):
        return f"rule rejection ({code})"
    return f"technical: {err[:60]}"


def main():
    seed = int(sys.argv[1]) if len(sys.argv) > 1 else 1
    random.seed(seed)
    flights = [int(x) for x in q("SELECT flight_id FROM Flights WHERE departure_utc > UTC_TIMESTAMP() "
                                 "AND flight_status <> 'CANCELLED'")[0].split()]
    crew = [int(x) for x in q("SELECT user_id FROM Users WHERE app_role = 'CREW' "
                              "AND crew_status IN ('ACTIVE','STANDBY')")[0].split()]
    releasable = [int(x) for x in q("SELECT ca.assignment_id FROM CrewAssignments ca JOIN Flights f USING (flight_id) "
                                    "WHERE ca.assignment_status <> 'RELEASED' AND f.departure_utc > UTC_TIMESTAMP()")[0].split()]
    jobs = []
    for _ in range(400):
        if random.random() < 0.15 and releasable:
            jobs.append(("release", random.choice(releasable)))
        else:
            jobs.append(("assign", random.choice(crew), random.choice(flights), random.choice([1, 2])))

    before = validate()

    def run(job):
        if job[0] == "release":
            _, err = q(f"CALL sp_release_crew({job[1]}, 1, 'stress test release')")
        else:
            _, u, f, s = job
            _, err = q(f"CALL sp_assign_crew({u}, {f}, {s}, 'stress test', FALSE)")
        return job[0], classify(err)

    with ThreadPoolExecutor(12) as ex:
        results = list(ex.map(run, jobs))
    after = validate()

    print(f"{len(jobs)} requests from 12 concurrent workers (seed {seed}):")
    for (kind, outcome), n in sorted(Counter(results).items()):
        print(f"  {kind:7s} {outcome:28s} {n:4d}")
    ok = sum(1 for _, o in results if o == "success")
    tech = sum(1 for _, o in results if o.startswith("technical"))
    print(f"  totals: {ok} success, {len(results) - ok - tech} business-rule rejections, "
          f"{tech} technical errors (deadlock 1213, lock wait 1205, other)")
    print("\nValidation" + " " * 58 + "before  after")
    for name in CHECKS:
        print(f"  {name:64s} {before[name]:5d} {after[name]:5d}")


if __name__ == "__main__":
    main()
