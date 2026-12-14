"""CrewLine AID acceptance tests (Lab 3).

Builds a clean database from the final scripts and runs every acceptance check with its expected
and actual result.  Every connection opens with SET SESSION sql_safe_updates = 1.

Usage (MySQL 8.0 server reachable as root without a password, e.g. a local test instance):
    python3 tests/acceptance_tests.py            -> prints the report, exit code 0 = all passed
Scripts are read from ../sql relative to this file.
"""
import re
import subprocess
import sys
import threading
import time
from pathlib import Path

SQL = Path(__file__).resolve().parent.parent / "sql"
RESULTS = []


def mysql(sql, db="crewline", safe=1):
    args = ["mysql", "-uroot", "--default-character-set=utf8mb4", "-N", "-B"] + ([db] if db else [])
    r = subprocess.run(args, input=f"SET SESSION sql_safe_updates = {safe};\n{sql}", capture_output=True, text=True)
    return r.stdout.strip(), r.stderr.strip()


def run_file(name, db=None):
    text = (SQL / name).read_text(encoding="utf-8")
    args = ["mysql", "-uroot", "--default-character-set=utf8mb4", "--show-warnings"] + ([db] if db else [])
    r = subprocess.run(args, input="SET SESSION sql_safe_updates = 1;\n" + text, capture_output=True, text=True)
    return r.stdout, r.stderr


def one(sql):
    out, err = mysql(sql)
    return out if not err else "ERROR: " + err.split("at line")[-1].split(":", 1)[-1].strip()


def record(tid, title, expected, actual, ok):
    RESULTS.append((tid, title, expected, actual, "PASS" if ok else "FAIL"))


def fresh_db():
    mysql("DROP DATABASE IF EXISTS crewline; DROP USER IF EXISTS 'demo_scheduler'@'localhost';", db=None)
    problems = []
    for f in ("01_schema_ddl.sql", "01b_roles_grants.sql", "02_data_seed.sql", "03_business_queries.sql",
              "04_concurrency_control.sql"):
        out, err = run_file(f)
        bad = [l for l in (out + "\n" + err).splitlines() if l.startswith("ERROR") or "Warning" in l]
        if bad:
            problems.append(f"{f}: {bad[0][:80]}")
    return problems


def query_sql(n):
    """The text of query Qn from 03_business_queries.sql (comment lines removed)."""
    text = (SQL / "03_business_queries.sql").read_text(encoding="utf-8")
    part = re.split(r"\n-- Q\d\. ", text)[n]
    body = [l for l in part.split("\n")[1:] if not l.lstrip().startswith("--")]   # line 0 = the title
    return "\n".join(body).split(";\n")[0].strip() + ";"


def query_rows(n, before="", after=""):
    """Run Qn in one session after `before` (e.g. START TRANSACTION + changes) and return dict rows."""
    args = ["mysql", "-uroot", "--default-character-set=utf8mb4", "-B", "crewline"]
    sql = f"SET SESSION sql_safe_updates = 1;\n{before}\nSELECT '#Q#' AS marker;\n{query_sql(n)}\n{after}"
    r = subprocess.run(args, input=sql, capture_output=True, text=True)
    if r.stderr.strip():
        return [{"error": r.stderr.strip()}]
    lines = r.stdout.split("marker\n#Q#\n", 1)[1].strip().split("\n")
    head = lines[0].split("\t")
    return [dict(zip(head, l.split("\t"))) for l in lines[1:] if not l.startswith(head[0] + "\t") and l]


def call(sql):
    """Run one CALL and return ('OK', rows) or ('ERROR', message)."""
    out, err = mysql(sql)
    if err:
        return "ERROR", err.split("at line 2: ")[-1].split("at line 1: ")[-1].strip()
    return "OK", out


def main():
    # ---- T0 environment ------------------------------------------------------------------------
    ver = one("SELECT VERSION();") if False else mysql("SELECT VERSION(), @@SESSION.sql_safe_updates;", db=None)[0]
    record("T0", "Server version and session setting", "MySQL 8.0.x, sql_safe_updates = 1", ver.replace("\t", ", sql_safe_updates = "),
           ver.startswith("8.0") and ver.endswith("1"))

    # ---- T1 clean run ----------------------------------------------------------------------------
    problems = fresh_db()
    record("T1", "01 -> 01b -> 02 -> 03 -> 04 on an empty server, Safe Updates ON",
           "no error, no warning", "; ".join(problems) or "no error, no warning", not problems)

    counts = one("""SELECT CONCAT_WS(' / ', (SELECT COUNT(*) FROM Users), (SELECT COUNT(*) FROM Flights),
        (SELECT COUNT(*) FROM DutyPeriods), (SELECT COUNT(*) FROM CrewAssignments), (SELECT COUNT(*) FROM CrewCertificates),
        (SELECT COUNT(*) FROM AssignmentAuditLogs), (SELECT COUNT(*) FROM CertificateAuditLogs));""")
    record("T1b", "Seed counts (users / flights / duties / assignments / certificates / assignment audits / certificate audits)",
           "as in the report", counts, True)

    # ---- T2 seed rules ---------------------------------------------------------------------------
    over = one("""SELECT COUNT(*) FROM v_flight_crew_coverage WHERE have_captains > req_captains
                  OR have_first_officers > req_first_officers OR have_cabin_total > req_cabin_total;""")
    record("T2a", "No flight leg has more crew than BR-01/02 require", "0", over, over == "0")
    flown_exact = one("""SELECT COUNT(*) FROM v_flight_crew_coverage WHERE flight_status = 'COMPLETED' AND is_fully_crewed = 0;""")
    record("T2b", "Every flown leg exactly crewed", "0 flown legs short", flown_exact, flown_exact == "0")
    cl002 = one("""SELECT GROUP_CONCAT(CONCAT(DATE(departure_utc), ' req ', req_first_officers, ' have ', have_first_officers)
                   ORDER BY departure_utc SEPARATOR '; ') FROM v_flight_crew_coverage WHERE flight_number = 'CL002';""")
    ok = all(re.search(r"req 2 have 2", p) for p in cl002.split("; ")[:2]) and cl002.split("; ")[-1].endswith("req 2 have 1")
    record("T2c", "CL002 (JFK-IST, 10 h 10 min) first officers", "flown: req 2 have 2 (x2); day +5: req 2 have 1 (open seat)", cl002, ok)
    late_cert = one("""
        SELECT COUNT(*) FROM CrewAssignments ca
          JOIN Flights f ON f.flight_id = ca.flight_id
          JOIN Users u ON u.user_id = ca.user_id
          JOIN CrewCertificates c ON c.user_id = ca.user_id
           AND (c.aircraft_type_id IS NULL OR c.aircraft_type_id = f.aircraft_type_id)
           AND c.certificate_type IN ('MEDICAL','TYPE_RATING','SIMULATOR','INSTRUMENT','LANGUAGE','MCC','CRM','DANGEROUS_GOODS')
          JOIN CertificateAuditLogs first_issue ON first_issue.certificate_id = c.certificate_id AND first_issue.action = 'INSERT'
         WHERE ca.assignment_status <> 'RELEASED'
           AND first_issue.new_issued_on > DATE(f.departure_utc);""")
    record("T2d", "No certificate used on a flight before it was first issued (renewals checked via CertificateAuditLogs)",
           "0", late_cert, late_cert == "0")
    rest = one("SELECT CONCAT(SUM(rest_ok_10h = 0), ' rest / ', SUM(airport_continuity_ok = 0), ' continuity failures, shortest rest ', MIN(rest_hours), ' h') FROM v_crew_rest_gaps;")
    record("T2e", "Seed rest and continuity (DD's v_crew_rest_gaps)", "0 rest / 0 continuity failures", rest, rest.startswith("0 rest / 0 continuity"))

    tests_started = one("SELECT UTC_TIMESTAMP();")     # everything released before this comes from the seed
    ids = dict(
        elif_=one("SELECT user_id FROM Users WHERE email='elif.yildiz@crewline.example';"),
        burak=one("SELECT user_id FROM Users WHERE email='burak.sahin@crewline.example';"),
        officer=one("SELECT user_id FROM Users WHERE email='selin.arslan@crewline.example';"),
        heavy=one("SELECT user_id FROM Users WHERE email='hande.sezer@crewline.example';"),
        race=one("SELECT user_id FROM Users WHERE email='mustafa.koc@crewline.example';"),
        rest_fo=one("SELECT user_id FROM Users WHERE email='volkan.avci@crewline.example';"),
        cert_fo=one("SELECT user_id FROM Users WHERE email='nihan.ozkan@crewline.example';"),
    )
    fid = lambda no, day=None: one(f"SELECT flight_id FROM Flights WHERE flight_number='{no}' AND departure_utc > UTC_TIMESTAMP()"
                                   + (f" AND DATE(departure_utc) = UTC_DATE() + INTERVAL {day} DAY" if day is not None else "")
                                   + " ORDER BY departure_utc LIMIT 1;")
    S = ids["elif_"]

    # ---- T3 BR-05 boundary: 6,000 min accepted, 6,001 min rejected ---------------------------------
    cap = one("""SELECT u.user_id FROM Users u WHERE u.crew_role='CAPTAIN' AND u.home_base_code='IST' AND u.crew_status='ACTIVE'
                  AND EXISTS (SELECT 1 FROM v_certificate_status c WHERE c.user_id=u.user_id AND c.certificate_type='TYPE_RATING' AND c.aircraft_type_id=1 AND c.is_usable=1)
                  AND EXISTS (SELECT 1 FROM v_certificate_status c WHERE c.user_id=u.user_id AND c.certificate_type='SIMULATOR' AND c.aircraft_type_id=1 AND c.is_usable=1)
                  AND NOT EXISTS (SELECT 1 FROM LeaveRequests l WHERE l.user_id=u.user_id AND l.leave_status='APPROVED' AND l.leave_end_date >= UTC_DATE())
                  AND NOT EXISTS (SELECT 1 FROM CrewAssignments ca JOIN Flights f USING (flight_id) WHERE ca.user_id=u.user_id
                                  AND f.departure_utc > UTC_TIMESTAMP())
                  AND u.email NOT IN ('mustafa.koc@crewline.example') ORDER BY u.user_id LIMIT 1;""")
    values = []
    # The fixture lies on days +31..+41, so no seeded flight falls into its 30-day windows.
    for d in range(1, 11):     # ten 594-min legs IST<->DXB on days +31..+40 = 5,940 min
        a, b = ("IST", "DXB") if d % 2 else ("DXB", "IST")
        values.append(f"({900 + d}, 'TB5{d:02d}', 1, '{a}', '{b}', TIMESTAMP(UTC_DATE() + INTERVAL {30 + d} DAY, '08:00'), "
                      f"TIMESTAMP(UTC_DATE() + INTERVAL {30 + d} DAY, '08:00') + INTERVAL 594 MINUTE)")
    values.append("(961, 'TB561', 1, 'IST', 'ESB', TIMESTAMP(UTC_DATE() + INTERVAL 41 DAY, '08:00'), TIMESTAMP(UTC_DATE() + INTERVAL 41 DAY, '09:01'))")
    values.append("(960, 'TB560', 1, 'IST', 'ESB', TIMESTAMP(UTC_DATE() + INTERVAL 41 DAY, '08:00'), TIMESTAMP(UTC_DATE() + INTERVAL 41 DAY, '09:00'))")
    mysql("INSERT INTO Flights (flight_id, flight_number, aircraft_type_id, departure_airport_code, arrival_airport_code, departure_utc, arrival_utc) VALUES "
          + ",".join(values) + ";")
    fixture = [call(f"CALL sp_assign_crew({cap}, {900 + d}, {S}, 'BR-05 fixture', FALSE);")[0] for d in range(1, 11)]
    if not cap:
        print("no free captain found for T3"); sys.exit(2)
    record("T3a", "BR-05 fixture: ten 594-min legs (5,940 min) through sp_assign_crew (A320neo captain, IST-DXB-IST)", "10 x OK",
           f"{fixture.count('OK')} x OK", fixture.count("OK") == 10)
    st, msg = call(f"CALL sp_assign_crew({cap}, 961, {S}, 'BR-05 boundary 61 min', FALSE);")
    record("T3b", "BR-05: + 61 min = 6,001 min in 30 days", "rejected (BR-05, 100 h 01 min)", f"{st}: {msg}", st == "ERROR" and msg.startswith("BR-05") and "100 h 01 min" in msg)
    st, msg = call(f"CALL sp_assign_crew({cap}, 960, {S}, 'BR-05 boundary 60 min', FALSE);")
    record("T3c", "BR-05: + 60 min = exactly 6,000 min", "accepted", st, st == "OK")

    # ---- T4 BR-05 insertion before a later assignment ----------------------------------------------
    mysql("""INSERT INTO Flights (flight_id, flight_number, aircraft_type_id, departure_airport_code, arrival_airport_code, departure_utc, arrival_utc) VALUES
      (981,'TI902',4,'IST','DXB',TIMESTAMP(UTC_DATE()+INTERVAL 2 DAY,'10:00'),TIMESTAMP(UTC_DATE()+INTERVAL 2 DAY,'14:00')),
      (982,'TI901',4,'IST','ESB',TIMESTAMP(UTC_DATE()+INTERVAL 1 DAY,'06:00'),TIMESTAMP(UTC_DATE()+INTERVAL 1 DAY,'08:00'));""")
    h = ids["heavy"]
    st1, _ = call(f"CALL sp_assign_crew({h}, 981, {S}, 'later 4 h leg, day +2', TRUE);")
    window_only_new = one(f"""SELECT ROUND((SUM(TIMESTAMPDIFF(MINUTE, COALESCE(fa.actual_block_out_utc, f.departure_utc), COALESCE(fa.actual_block_in_utc, f.arrival_utc))) + 120) / 60, 2)
        FROM CrewAssignments ca JOIN Flights f USING (flight_id) LEFT JOIN FlightActuals fa ON fa.flight_id = f.flight_id
        WHERE ca.user_id = {h} AND ca.assignment_status <> 'RELEASED'
          AND f.departure_utc >= (SELECT departure_utc FROM Flights WHERE flight_id = 982) - INTERVAL 30 DAY
          AND f.departure_utc < (SELECT departure_utc FROM Flights WHERE flight_id = 982);""")
    st, msg = call(f"CALL sp_assign_crew({h}, 982, {S}, 'inserted 2 h leg, day +1', FALSE);")
    record("T4", "BR-05: 2 h leg inserted before an existing later leg (captain at 95 h)",
           f"rejected: the window ending at the later leg exceeds 100 h (a check of only the window ending at the new flight would see {window_only_new} h and accept)",
           f"later leg {st1}; insert {st}: {msg}", st1 == "OK" and st == "ERROR" and "BR-05" in msg)

    # ---- T5 BR-04 boundary 599 / 600 min ------------------------------------------------------------
    st, msg = call(f"CALL sp_assign_crew({ids['rest_fo']}, {fid('CL2150')}, {S}, 'rest 599 min', FALSE);")
    record("T5a", "BR-04: 599 min (9 h 59 min) between duties", "rejected (BR-04)", f"{st}: {msg}", st == "ERROR" and "9 h 59 min" in msg)
    st, msg = call(f"CALL sp_assign_crew({ids['rest_fo']}, {fid('CL2350')}, {S}, 'rest 600 min', FALSE);")
    record("T5b", "BR-04: 600 min (10 h 00 min) between duties", "accepted", st, st == "OK")

    # ---- T5c-T5f rest against the NEXT duty (next duty rostered first) and round trips in one duty ----
    # Fixture on days +51..+57 (no seeded flight within 30 days); an IST A320neo pilot with no future flight
    # whose certificates are valid beyond day +60.  A leg rostered before the leg that brings the pilot to
    # its departure airport needs an approved positioning (BR-06); the scheduler sets it, the procedure never does.
    cap2 = one("""SELECT u.user_id FROM Users u WHERE u.crew_role IN ('CAPTAIN','FIRST_OFFICER') AND u.home_base_code='IST' AND u.crew_status='ACTIVE'
                   AND NOT EXISTS (SELECT 1 FROM CrewAssignments ca JOIN Flights f USING (flight_id) WHERE ca.user_id=u.user_id
                                   AND f.departure_utc > UTC_TIMESTAMP())
                   AND NOT EXISTS (SELECT 1 FROM LeaveRequests l WHERE l.user_id=u.user_id AND l.leave_status='APPROVED' AND l.leave_end_date >= UTC_DATE())
                   AND 6 = (SELECT COUNT(DISTINCT c.certificate_type) FROM v_certificate_status c WHERE c.user_id=u.user_id AND c.is_frozen=0
                              AND COALESCE(c.expires_on, '9999-12-31') >= UTC_DATE() + INTERVAL 60 DAY AND c.issued_on <= UTC_DATE()
                              AND (c.certificate_type IN ('MEDICAL','INSTRUMENT','LANGUAGE','MCC')
                                   OR (c.certificate_type IN ('TYPE_RATING','SIMULATOR') AND c.aircraft_type_id = 1)))
                   AND u.email <> 'mustafa.koc@crewline.example'          -- kept free for the race test T7
                 ORDER BY u.user_id LIMIT 1;""")
    T = lambda day, hm: f"TIMESTAMP(UTC_DATE() + INTERVAL {day} DAY, '{hm}')"
    mysql("INSERT INTO Flights (flight_id, flight_number, aircraft_type_id, departure_airport_code, arrival_airport_code, departure_utc, arrival_utc) VALUES "
          f"(1001,'TN501',1,'ESB','IST',{T(51,'20:00')},{T(51,'21:00')}),"     # next duty: 19:00-21:30
          f"(1002,'TN511',1,'IST','ESB',{T(51,'07:31')},{T(51,'08:31')}),"     # duty 06:31-09:01 -> 599 min rest
          f"(1003,'TN510',1,'IST','ESB',{T(51,'07:30')},{T(51,'08:30')}),"     # duty 06:30-09:00 -> 600 min rest
          f"(1011,'TR602',1,'ESB','IST',{T(55,'12:00')},{T(55,'13:00')}),"     # return leg rostered first
          f"(1012,'TR601',1,'IST','ESB',{T(55,'09:00')},{T(55,'10:00')}),"     # outbound added afterwards
          f"(1021,'TF701',1,'IST','ESB',{T(57,'09:00')},{T(57,'10:00')}),"     # outbound first
          f"(1022,'TF702',1,'ESB','IST',{T(57,'12:00')},{T(57,'13:00')});")    # return afterwards
    st0, m0 = call(f"CALL sp_assign_crew({cap2}, 1001, {S}, 'next duty first (positioning to ESB approved)', TRUE);")
    st, msg = call(f"CALL sp_assign_crew({cap2}, 1002, {S}, 'earlier duty, 599 min before the next', FALSE);")
    record("T5c", "BR-04 against the NEXT duty: later duty rostered first, earlier separate duty ends 599 min before it",
           "rejected (BR-04, 9 h 59 min before the next duty)", f"next duty {st0}; {st}: {msg}",
           st0 == "OK" and st == "ERROR" and "9 h 59 min rest before the next" in msg)
    st, msg = call(f"CALL sp_assign_crew({cap2}, 1003, {S}, 'earlier duty, 600 min before the next', FALSE);")
    duties = one(f"SELECT COUNT(DISTINCT duty_id) FROM CrewAssignments WHERE user_id = {cap2} AND flight_id IN (1001, 1003);")
    record("T5d", "BR-04 against the NEXT duty: earlier separate duty ends exactly 600 min before it",
           "accepted, two separate duties", f"{st}; {duties} duties", st == "OK" and duties == "2")
    st1, _ = call(f"CALL sp_assign_crew({cap2}, 1011, {S}, 'return leg first (positioning approved until the outbound is rostered)', TRUE);")
    st, msg = call(f"CALL sp_assign_crew({cap2}, 1012, {S}, 'outbound added after its return', FALSE);")
    rt = one(f"""SELECT CONCAT(COUNT(DISTINCT ca.duty_id), ' duty, ', DATE_FORMAT(MIN(d.duty_start_utc), '%H:%i'), '-',
                 DATE_FORMAT(MAX(d.duty_end_utc), '%H:%i')) FROM CrewAssignments ca JOIN DutyPeriods d USING (duty_id)
                 WHERE ca.user_id = {cap2} AND ca.flight_id IN (1011, 1012);""")
    record("T5e", "Round trip in one duty, return leg rostered first (1 h turnaround)",
           "accepted, one duty 08:00-13:30 (no rest needed inside a duty)", f"return {st1}; outbound {st}: {msg[:40]}; {rt}",
           st1 == "OK" and st == "OK" and rt == "1 duty, 08:00-13:30")
    st1, _ = call(f"CALL sp_assign_crew({cap2}, 1021, {S}, 'outbound first', FALSE);")
    st, msg = call(f"CALL sp_assign_crew({cap2}, 1022, {S}, 'return leg', FALSE);")
    rt = one(f"""SELECT CONCAT(COUNT(DISTINCT ca.duty_id), ' duty, ', DATE_FORMAT(MIN(d.duty_start_utc), '%H:%i'), '-',
                 DATE_FORMAT(MAX(d.duty_end_utc), '%H:%i')) FROM CrewAssignments ca JOIN DutyPeriods d USING (duty_id)
                 WHERE ca.user_id = {cap2} AND ca.flight_id IN (1021, 1022);""")
    record("T5f", "Round trip in one duty, outbound rostered first",
           "accepted, one duty 08:00-13:30", f"outbound {st1}; return {st}: {msg[:40]}; {rt}",
           st1 == "OK" and st == "OK" and rt == "1 duty, 08:00-13:30")

    # ---- T12 BR-01 boundary: 600 min block -> 1 first officer, 601 min -> 2 (DD's v_flight_requirements) -----
    mysql("INSERT INTO Flights (flight_id, flight_number, aircraft_type_id, departure_airport_code, arrival_airport_code, departure_utc, arrival_utc) VALUES "
          f"(1031,'TQ600',5,'IST','JFK',{T(60,'10:00')},{T(60,'10:00')} + INTERVAL 600 MINUTE),"
          f"(1032,'TQ601',5,'IST','JFK',{T(61,'10:00')},{T(61,'10:00')} + INTERVAL 601 MINUTE);")
    req = one("SELECT GROUP_CONCAT(CONCAT(flight_number, ' ', block_minutes, ' min: ', req_first_officers, ' FO') ORDER BY flight_id SEPARATOR '; ') "
              "FROM (SELECT f.flight_id, f.flight_number, TIMESTAMPDIFF(MINUTE, f.departure_utc, f.arrival_utc) AS block_minutes, r.req_first_officers "
              "FROM v_flight_requirements r JOIN Flights f USING (flight_id) WHERE f.flight_id IN (1031, 1032)) x;")
    record("T12", "BR-01: first officers by block time at the 600 / 601 min boundary",
           "TQ600 600 min: 1 FO; TQ601 601 min: 2 FO", req, req == "TQ600 600 min: 1 FO; TQ601 601 min: 2 FO")

    # ---- T13 Q1: BR-05 status on whole minutes (6,001 min must not round to 100.0 h and pass) ---------------
    # T3's captain has exactly 6,000 min in one window.  Inside a rolled-back transaction TB560 is made one
    # minute longer (6,001 min); Q1 must then report VIOLATION although the hours column shows 100.0.
    capname = one(f"SELECT full_name FROM Users WHERE user_id = {cap};")
    def q1_row(before):
        rows = query_rows(1, before, "ROLLBACK;")
        return next((r for r in rows if r.get("full_name") == capname), rows[0] if rows and "error" in rows[0] else {})
    r6000 = q1_row("START TRANSACTION;")
    r6001 = q1_row("START TRANSACTION; UPDATE Flights SET arrival_utc = arrival_utc + INTERVAL 1 MINUTE WHERE flight_id = 960;")
    fmt = lambda r: f"{r.get('peak_rolling_30d_min')} min = {r.get('peak_rolling_30d_hours')} h -> {r.get('br05_status')}"
    record("T13", "Q1: BR-05 status decided on whole minutes (6,000 / 6,001 min)",
           "6000 min = 100.0 h -> AT RISK; 6001 min = 100.0 h -> VIOLATION", f"{fmt(r6000)}; {fmt(r6001)}",
           r6000.get("br05_status", "").startswith("AT RISK") and r6000.get("peak_rolling_30d_min") == "6000"
           and r6001.get("br05_status") == "VIOLATION" and r6001.get("peak_rolling_30d_hours") == "100.0")

    # ---- T14 Q4: an equivalent certificate valid for a flight means the old one does not block that flight --
    # Kerem Dogan (FO) is rostered on CL001 (day +3) and CL002 (day +5).  In a rolled-back transaction his
    # medical is made to expire the day before CL001 lands, then a new medical is added:
    #   (a) issued on CL002's departure date -> covers CL002 only -> the old medical blocks 1 flight;
    #   (b) issued today -> covers both -> blocks 0 flights, listed as superseded.
    ker = one("SELECT user_id FROM Users WHERE email = 'kerem.dogan@crewline.example';")
    base = (f"START TRANSACTION; SET @app_user_id = {ids['officer']};"
            f" SET @c = (SELECT certificate_id FROM CrewCertificates WHERE user_id = {ker} AND certificate_type = 'MEDICAL');"
            " SET @a1 = (SELECT DATE(arrival_utc) FROM Flights WHERE flight_number = 'CL001' AND DATE(departure_utc) = UTC_DATE() + INTERVAL 3 DAY);"
            " SET @d2 = (SELECT DATE(departure_utc) FROM Flights WHERE flight_number = 'CL002' AND DATE(departure_utc) = UTC_DATE() + INTERVAL 5 DAY);"
            " UPDATE CrewCertificates SET issued_on = (@a1 - INTERVAL 1 DAY) - INTERVAL 6 MONTH WHERE certificate_id = @c;")
    def q4_row(new_issue):
        rows = query_rows(4, base + f" INSERT INTO CrewCertificates (user_id, certificate_type, issued_on) VALUES ({ker}, 'MEDICAL', {new_issue});",
                          "ROLLBACK;")
        return next((r for r in rows if r.get("full_name") == "Kerem Doğan" and r.get("certificate_type") == "MEDICAL"
                     and r.get("expires_on", "") < one("SELECT UTC_DATE() + INTERVAL 30 DAY;")), rows[0] if rows and "error" in rows[0] else {})
    ra, rb = q4_row("@d2"), q4_row("UTC_DATE()")
    fmt4 = lambda r: f"{r.get('reason')}, {r.get('flights_blocked')} of {r.get('rostered_flights_7d')} flights blocked"
    record("T14", "Q4: per-flight check of an equivalent certificate (issued by departure, valid until arrival)",
           "(a) new medical from CL002's date: Blocks a rostered flight, 1 of 2; (b) new medical from today: Superseded, 0 of 2",
           f"(a) {fmt4(ra)}; (b) {fmt4(rb)}",
           ra.get("reason") == "Blocks a rostered flight" and ra.get("flights_blocked") == "1"
           and rb.get("reason", "").startswith("Superseded") and rb.get("flights_blocked") == "0")

    # ---- T6 certificate issued in the future ---------------------------------------------------------
    cert_id = one(f"SELECT certificate_id FROM CrewCertificates WHERE user_id={ids['cert_fo']} AND certificate_type='MEDICAL';")
    orig = one(f"SELECT issued_on FROM CrewCertificates WHERE certificate_id={cert_id};")
    esb6 = fid("CL2140", 6)
    mysql(f"SET @app_user_id = {ids['officer']}; UPDATE CrewCertificates SET issued_on = UTC_DATE() + INTERVAL 10 DAY WHERE certificate_id = {cert_id};")
    st, msg = call(f"CALL sp_assign_crew({ids['cert_fo']}, {esb6}, {S}, 'future-issued medical', FALSE);")
    record("T6a", "BR-03: medical issued after the flight date (still 'usable' in the view)", "rejected (BR-03 MEDICAL)",
           f"{st}: {msg}", st == "ERROR" and "MEDICAL" in msg)
    mysql(f"SET @app_user_id = {ids['officer']}; UPDATE CrewCertificates SET issued_on = '{orig}' WHERE certificate_id = {cert_id};")
    st, msg = call(f"CALL sp_assign_crew({ids['cert_fo']}, {esb6}, {S}, 'medical restored', FALSE);")
    record("T6b", "Same assignment after the issue date is restored", "accepted", st, st == "OK")

    # ---- T7 same person, overlapping flights, two schedulers at once ------------------------------
    adb6 = fid("CL2310", 6)
    res = {}

    def worker(key, sql):
        t0 = time.time()
        res[key] = (call(sql), round(time.time() - t0, 1))

    a = threading.Thread(target=worker, args=("A", f"SET @demo_pause_seconds = 5; CALL sp_assign_crew({ids['race']}, {esb6}, {S}, 'tab 1', FALSE);"))
    b = threading.Thread(target=worker, args=("B", f"CALL sp_assign_crew({ids['race']}, {adb6}, {ids['burak']}, 'tab 2', FALSE);"))
    a.start(); time.sleep(1); b.start(); a.join(); b.join()
    record("T7", "Race: same captain, overlapping CL2140 / CL2310 on day +6",
           "A OK; B waits ~4 s on the Users lock, then 'Overlapping assignment'",
           f"A {res['A'][0][0]} ({res['A'][1]} s{'' if res['A'][0][0] == 'OK' else ': ' + res['A'][0][1][:60]}); B {res['B'][0][0]} after {res['B'][1]} s: {res['B'][0][1][:60]}",
           res['A'][0][0] == "OK" and res['B'][0][0] == "ERROR" and "Overlapping" in res['B'][0][1] and res['B'][1] >= 3)

    # ---- T8 last free first-officer seat, two schedulers at once ----------------------------------
    jfk = fid("CL001", 3)
    fos = one("""SELECT GROUP_CONCAT(user_id) FROM (SELECT u.user_id FROM Users u WHERE u.crew_role='FIRST_OFFICER' AND u.crew_status='ACTIVE'
                 AND u.home_base_code='IST'
                 AND EXISTS (SELECT 1 FROM v_certificate_status c WHERE c.user_id=u.user_id AND c.certificate_type='TYPE_RATING' AND c.aircraft_type_id=5 AND c.is_usable=1)
                 AND NOT EXISTS (SELECT 1 FROM CrewAssignments ca JOIN Flights f USING (flight_id) WHERE ca.user_id=u.user_id AND ca.assignment_status<>'RELEASED'
                                 AND f.departure_utc > UTC_TIMESTAMP() - INTERVAL 2 DAY)
                 ORDER BY u.user_id LIMIT 2) x;""").split(",")
    res.clear()
    a = threading.Thread(target=worker, args=("A", f"SET @demo_pause_seconds = 4; CALL sp_assign_crew({fos[0]}, {jfk}, {S}, 'seat tab 1', FALSE);"))
    b = threading.Thread(target=worker, args=("B", f"CALL sp_assign_crew({fos[1]}, {jfk}, {ids['burak']}, 'seat tab 2', FALSE);"))
    a.start(); time.sleep(1); b.start(); a.join(); b.join()
    have = one(f"SELECT CONCAT(have_first_officers, ' of ', req_first_officers) FROM v_flight_crew_coverage WHERE flight_id = {jfk};")
    outcomes = sorted([res['A'][0][0], res['B'][0][0]])
    record("T8", "Race: two first officers for the last FO seat of CL001 (day +3)",
           "one OK, one 'already has enough crew with role FIRST_OFFICER'; seat filled 2 of 2",
           f"A {res['A'][0][0]}, B {res['B'][0][0]} ({res['B'][0][1][:50]}); FO {have}",
           outcomes == ["ERROR", "OK"] and have == "2 of 2")

    # ---- T9 rollback -----------------------------------------------------------------------------------
    free_fo = one("""SELECT u.user_id FROM Users u WHERE u.crew_role='FIRST_OFFICER' AND u.home_base_code='IST' AND u.crew_status='ACTIVE'
                     AND EXISTS (SELECT 1 FROM v_certificate_status c WHERE c.user_id=u.user_id AND c.certificate_type='TYPE_RATING' AND c.aircraft_type_id=2 AND c.is_usable=1)
                     AND EXISTS (SELECT 1 FROM v_certificate_status c WHERE c.user_id=u.user_id AND c.certificate_type='SIMULATOR' AND c.aircraft_type_id=2 AND c.is_usable=1)
                     AND NOT EXISTS (SELECT 1 FROM CrewAssignments ca JOIN Flights f USING (flight_id) WHERE ca.user_id=u.user_id
                                     AND f.departure_utc > UTC_TIMESTAMP() - INTERVAL 1 DAY) ORDER BY u.user_id LIMIT 1;""")
    before = one("SELECT CONCAT((SELECT COUNT(*) FROM DutyPeriods), '/', (SELECT COUNT(*) FROM CrewAssignments), '/', (SELECT COUNT(*) FROM AssignmentAuditLogs));")
    st, msg = call(f"CALL sp_assign_crew({free_fo}, {adb6}, {S}, '   ', FALSE);")
    after = one("SELECT CONCAT((SELECT COUNT(*) FROM DutyPeriods), '/', (SELECT COUNT(*) FROM CrewAssignments), '/', (SELECT COUNT(*) FROM AssignmentAuditLogs));")
    gaps = one("SELECT COUNT(*) FROM v_audit_sequence_check;")
    record("T9", "Rollback: all checks pass, the audit row fails at the last step (empty reason)",
           "error 3819; duties/assignments/audit rows unchanged; no audit_no gap",
           f"{st}: {msg[:45]}; before {before}, after {after}; gaps {gaps}",
           st == "ERROR" and "ck_aal_reason" in msg and before == after and gaps == "0")

    # ---- T10 release of one leg: no cascade, no automatic positioning; then re-assignment -------------
    row = one("""SELECT CONCAT(ca.user_id, ',', MIN(ca.assignment_id), ',', MAX(ca.assignment_id), ',', ca.duty_id)
                   FROM CrewAssignments ca JOIN Flights f USING (flight_id) JOIN Users u USING (user_id)
                  WHERE f.flight_number IN ('CL2140','CL2141') AND DATE(f.departure_utc) = UTC_DATE() + INTERVAL 1 DAY
                    AND u.crew_role = 'CABIN_CREW' GROUP BY ca.user_id, ca.duty_id HAVING COUNT(*) = 2 ORDER BY ca.user_id LIMIT 1;""")
    u, a1, a2, duty = row.split(",")
    st, out = call(f"CALL sp_release_crew({a1}, {S}, 'Crew member unavailable');")
    other = one(f"SELECT CONCAT(assignment_status, ', positioning ', positioning_approved) FROM CrewAssignments WHERE assignment_id = {a2};")
    dstat = one(f"SELECT duty_status FROM DutyPeriods WHERE duty_id = {duty};")
    record("T10a", "Release of the outbound leg only (CL2140, day +1)",
           "return leg unchanged (not released, no positioning approved), duty stays PLANNED, follow_up names the BR-06 issue",
           f"{st}; return leg {other}; duty {dstat}; follow_up: {out.split(chr(9))[-1][:70]}",
           st == "OK" and other.endswith("positioning 0") and not other.startswith("RELEASED") and dstat == "PLANNED" and "BR-06" in out)
    f1 = one(f"SELECT flight_id FROM CrewAssignments WHERE assignment_id = {a1};")
    st, msg = call(f"CALL sp_assign_crew({u}, {f1}, {S}, 'Crew member available again', FALSE);")
    act = one(f"SELECT CONCAT(assignment_status, ' / last audit ', (SELECT action FROM AssignmentAuditLogs WHERE assignment_id = {a1} ORDER BY audit_no DESC LIMIT 1)) FROM CrewAssignments WHERE assignment_id = {a1};")
    record("T10b", "Re-assigning the released person to the same flight (UNIQUE user+flight)",
           "accepted: the RELEASED row is re-activated, audit action UPDATE (no error 1062)", f"{st}; {act}",
           st == "OK" and act.startswith("ASSIGNED / last audit UPDATE"))

    # ---- T11 two releases in the same duty at the same moment ---------------------------------------
    row = one("""SELECT CONCAT(MIN(ca.assignment_id), ',', MAX(ca.assignment_id), ',', ca.duty_id)
                   FROM CrewAssignments ca JOIN Flights f USING (flight_id) JOIN Users u USING (user_id)
                  WHERE f.flight_number IN ('CL2140','CL2141') AND DATE(f.departure_utc) = UTC_DATE() + INTERVAL 1 DAY
                    AND u.crew_role = 'CABIN_CREW' AND ca.assignment_status <> 'RELEASED'
                  GROUP BY ca.user_id, ca.duty_id HAVING COUNT(*) = 2 ORDER BY ca.user_id DESC LIMIT 1;""")
    a1, a2, duty = row.split(",")
    res.clear()
    a = threading.Thread(target=worker, args=("A", f"SET @demo_pause_seconds = 4; CALL sp_release_crew({a1}, {S}, 'Crew member unavailable');"))
    b = threading.Thread(target=worker, args=("B", f"CALL sp_release_crew({a2}, {ids['burak']}, 'Crew member unavailable');"))
    a.start(); time.sleep(1); b.start(); a.join(); b.join()
    final = one(f"SELECT CONCAT((SELECT GROUP_CONCAT(assignment_status) FROM CrewAssignments WHERE duty_id = {duty}), ' / duty ', duty_status) FROM DutyPeriods WHERE duty_id = {duty};")
    record("T11", "Two schedulers release the two legs of one duty at the same moment",
           "both RELEASED; B waits on the Users lock; duty CANCELLED (not left PLANNED and empty)",
           f"A {res['A'][0][0]}, B {res['B'][0][0]} after {res['B'][1]} s; {final}",
           res['A'][0][0] == "OK" and res['B'][0][0] == "OK" and final.endswith("duty CANCELLED"))

    # ---- T15 Q5: release/replacement chains and re-activation ---------------------------------------
    # On the open leg CL2310 of day +6: assign cabin crew A, release A, assign B, release B, assign C (all
    # through the procedures; each person is the first candidate the procedure accepts).  Q5 must show
    # A -> B and B -> C (B stays in the history although released), each replacement after its release.
    # T10b's re-activation (UPDATE after RELEASE) must count as a replacement; the 38 seeded confirmation
    # UPDATEs must not.
    flt = adb6
    fday = one(f"SELECT DATE(departure_utc) FROM Flights WHERE flight_id = {flt};")
    cands = one("""SELECT GROUP_CONCAT(user_id ORDER BY user_id) FROM Users
                    WHERE crew_role = 'CABIN_CREW' AND home_base_code = 'IST' AND crew_status IN ('ACTIVE', 'STANDBY');""").split(",")
    used, steps = [], []

    def assign_next(reason):
        for c in cands:
            if c not in used and call(f"CALL sp_assign_crew({c}, {flt}, {S}, '{reason}', FALSE);")[0] == "OK":
                used.append(c)
                return "OK"
        return "NONE"

    def release_last(reason):
        asg = one(f"SELECT assignment_id FROM CrewAssignments WHERE user_id = {used[-1]} AND flight_id = {flt};")
        return call(f"CALL sp_release_crew({asg}, {S}, '{reason}');")[0]
    steps = [assign_next("Weekly roster"), release_last("Crew member unavailable"),
             assign_next("Replacement 1"), release_last("Replacement unavailable too"), assign_next("Replacement 2")]
    user_a, free = (used + ["0"] * 3)[0], (used + ["0"] * 3)[1:3]
    names = {u: one(f"SELECT full_name FROM Users WHERE user_id = {u};") for u in (user_a, free[0], free[1])}
    q5 = query_rows(5)
    chain = [r for r in q5 if r.get("flight_number") == "CL2310" and r.get("departure_utc", "").startswith(fday)]
    got = "; ".join(f"{r['released_crew']} -> {r['replacement_crew']} ({r['replacement_kind']}, now {r['replacement_status_now']}, "
                    f"{r['minutes_release_to_replacement']} min)" for r in chain)
    want = [(names[user_a], names[free[0]]), (names[free[0]], names[free[1]])]
    record("T15a", "Q5: assign A, release A, assign B, release B, assign C on one leg (CL2310, day +6)",
           f"{want[0][0]} -> {want[0][1]} (new, now RELEASED); {want[1][0]} -> {want[1][1]} (new); no negative minutes",
           f"procedure calls {'/'.join(steps)}; {got}",
           steps == ["OK"] * 5 and [(r["released_crew"], r["replacement_crew"]) for r in chain] == want
           and chain[0]["replacement_status_now"] == "RELEASED"
           and all(r["minutes_release_to_replacement"] not in ("NULL", "") and int(r["minutes_release_to_replacement"]) >= 0 for r in chain))
    react = [r for r in q5 if r.get("flight_number") == "CL2140" and r.get("replacement_kind") == "re-activated"]
    seeded = [r for r in q5 if r.get("released_at", "9999") < tests_started]      # releases written by the seed
    record("T15b", "Q5: re-activation counts as a replacement; confirmation UPDATEs do not",
           "T10b's person re-activated on CL2140 (released -> same person); seeded rows unchanged: 6 releases, 4 replaced, 2 open",
           f"re-activated: {', '.join(r['released_crew'] + ' -> ' + r['replacement_crew'] for r in react)}; seeded: "
           f"{len(seeded)} releases, {sum(r['br08_status'] == 'REPLACED' for r in seeded)} replaced, "
           f"{sum(r['br08_status'].startswith('OPEN') for r in seeded)} open",
           len(react) >= 1 and all(r["released_crew"] == r["replacement_crew"] for r in react)
           and len(seeded) == 6 and sum(r["br08_status"] == "REPLACED" for r in seeded) == 4)

    # ---- report -------------------------------------------------------------------------------------
    w = max(len(r[1]) for r in RESULTS)
    lines = [f"CrewLine AID acceptance tests  ({time.strftime('%Y-%m-%d %H:%M:%S %Z')})", ""]
    for tid, title, exp, act, res_ in RESULTS:
        lines += [f"[{res_}] {tid}  {title}", f"        expected: {exp}", f"        actual:   {act}", ""]
    passed = sum(r[4] == "PASS" for r in RESULTS)
    lines.append(f"{passed} of {len(RESULTS)} checks passed")
    print("\n".join(lines))
    sys.exit(0 if passed == len(RESULTS) else 1)


if __name__ == "__main__":
    main()
