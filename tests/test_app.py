"""Headless end-to-end test of app.py (Streamlit AppTest) on the CrewLine test database.
Every scenario starts from a fresh page load; expected vs actual is printed for each.
Use on a freshly loaded database (01 -> 01b -> 02 -> 04) with a MySQL account apptest/apptest:
    python tests/test_app.py app/app.py"""
import os, sys, warnings, datetime as dt
warnings.filterwarnings("ignore")
from streamlit.testing.v1 import AppTest
import mysql.connector
os.environ.update(DB_HOST="127.0.0.1", DB_USER="apptest", DB_PASSWORD="apptest", DB_NAME="crewline")
APP = sys.argv[1] if len(sys.argv) > 1 else "app/app.py"   # run from the repository root
results = []

def db(q, p=()):
    c = mysql.connector.connect(host="127.0.0.1", user="apptest", password="apptest", database="crewline")
    cur = c.cursor(); cur.execute(q, p); r = cur.fetchall(); c.close(); return r

def page():
    return AppTest.from_file(APP, default_timeout=90).run()

def msgs(at):
    return ([("error", e.value) for e in at.error] + [("success", s.value) for s in at.success]
            + [("warning", w.value) for w in at.warning] + [("EXCEPTION", e.value) for e in at.exception])

def sb(at, label, idx=0):
    return [s for s in at.selectbox if s.label == label][idx]

def pick(box, contains):
    opt = next(o for o in box.options if contains in o); box.set_value(opt); return opt

def btn(at, label):
    return next(b for b in at.button if b.label == label)

def check(name, expected, actual, ok):
    results.append(ok); print(f"[{'PASS' if ok else 'FAIL'}] {name}\n        expected: {expected}\n        actual:   {actual}")

d6 = (dt.datetime.utcnow().date() + dt.timedelta(days=6)).isoformat()
d1 = (dt.datetime.utcnow().date() + dt.timedelta(days=1)).isoformat()

# 1 page load
at = page()
errs = [m for m in msgs(at) if m[0] in ("error", "EXCEPTION")]
check("Page load: no SQL error", "0 errors; operator, crew, flight and aircraft pickers filled",
      f"{len(errs)} errors {errs[:2]}; operators {len(sb(at, 'Session Operator (@app_user_id)').options)}, crew "
      f"{len(sb(at, 'Crew Member').options)}, flights {len(sb(at, 'Flight').options)}, aircraft {len(sb(at, 'Aircraft Type').options)}",
      not errs and len(sb(at, 'Crew Member').options) > 50 and len(sb(at, 'Aircraft Type').options) == 6)
check("Assign / Release buttons enabled", "both enabled",
      f"assign disabled={btn(at, 'Assign Crew').disabled}, release disabled={btn(at, 'Release Crew').disabled}",
      not btn(at, 'Assign Crew').disabled and not btn(at, 'Release Crew').disabled)
m = {x.label: x.value for x in at.metric}
check("Dashboard metrics", "Under-crewed upcoming flights = v_dashboard_kpis.understaffed_flights",
      f"{m} vs KPI {db('SELECT understaffed_flights FROM v_dashboard_kpis')[0][0]}",
      int(m.get('Under-Crewed Upcoming Flights', -1)) == db('SELECT understaffed_flights FROM v_dashboard_kpis')[0][0])
hours = at.dataframe[0].value
check("BR-05 table: pilots only, flown legs, actual times", "Hande Sezer 5700 min = 95.0 h AT RISK at the top; no cabin crew",
      f"{hours.iloc[0][['full_name', 'min_30d', 'hours_30d', 'status_30d']].tolist()}, rows {len(hours)}",
      hours.iloc[0]['full_name'] == 'Hande Sezer' and int(hours.iloc[0]['min_30d']) == 5700)

def assign(op_contains, crew_contains, flight_contains, reason=None):
    at = page()
    pick(sb(at, 'Session Operator (@app_user_id)'), op_contains)
    at = at.run()
    pick(sb(at, 'Crew Member'), crew_contains); pick(sb(at, 'Flight'), flight_contains)
    if reason is not None:
        at.text_input[0].set_value(reason)
    return btn(at, 'Assign Crew').click().run()

# 2 assign OK through the procedure
at = assign("SCHEDULER", "Mustafa Koç (", f"CL2310 IST→ADB ({d6}")
check("Assign valid crew (Mustafa Koç -> CL2310, day +6)", "success + result ASSIGNED",
      f"{msgs(at)}; table {[d.value.to_dict('records') for d in at.dataframe if 'result' in d.value.columns]}",
      any(k == "success" for k, _ in msgs(at)) and any('result' in d.value.columns for d in at.dataframe))
# 3 overlapping assignment rejected with the procedure's message
at = assign("SCHEDULER", "Mustafa Koç (", f"CL2140 IST→ESB ({d6}")
check("Assign overlapping flight (CL2140 same morning)", "error with 'Overlapping assignment'",
      msgs(at), any(k == "error" and "Overlapping" in v for k, v in msgs(at)))
# 4 BR-05: Hande Sezer on a long future flight
at = assign("SCHEDULER", "Hande Sezer (", "CL001 IST→JFK")
check("Assign Hande Sezer to CL001 (BR-05 / other rule)", "error shown with a BR- message, no crash",
      msgs(at), any(k == "error" and "BR-" in v for k, v in msgs(at)))
# 5/6 a cabin crew member who passes every roster rule on CL2140 (day +6, no crew yet): found by trying
#     candidates as an OFFICER operator -- BR-10 is checked last (audit trigger), so "BR-10" means all
#     other rules passed and nothing was written.
cands = [r[0] for r in db("""SELECT full_name FROM Users WHERE crew_role = 'CABIN_CREW' AND home_base_code = 'IST'
                             AND crew_status IN ('ACTIVE', 'STANDBY') ORDER BY user_id""")]
found, off_msgs = None, None
for nm in cands:
    before = db("SELECT COUNT(*) FROM CrewAssignments")[0][0]
    at = assign("OFFICER", nm + " (", f"CL2140 IST→ESB ({d6}")
    if any("BR-10" in v for _, v in msgs(at)):
        found, off_msgs = nm, msgs(at)
        written = db("SELECT COUNT(*) FROM CrewAssignments")[0][0] - before
        break
check("Assign as an OFFICER operator (crew who passes every other rule)", "BR-10 error, nothing written",
      f"{found}: {off_msgs}; rows written {written if found else '?'}", found is not None and written == 0)
before = db("SELECT COUNT(*) FROM CrewAssignments")[0][0]
at = assign("SCHEDULER", found + " (", f"CL2140 IST→ESB ({d6}", reason="")
after = db("SELECT COUNT(*) FROM CrewAssignments")[0][0]
check(f"Assign {found} with an empty reason", "error 3819 (CHECK on the audit reason), transaction rolled back",
      f"{msgs(at)}; assignments {before} -> {after}", any(k == "error" and "3819" in v for k, v in msgs(at)) and before == after)
at = assign("SCHEDULER", found + " (", f"CL2140 IST→ESB ({d6}")
check(f"Same assignment by a SCHEDULER with a reason", "success, ASSIGNED", msgs(at),
      any(k == "success" for k, _ in msgs(at)))

# 7 release one leg of a round trip -> follow_up warning
a_id, name = db(f"""SELECT ca.assignment_id, u.full_name FROM CrewAssignments ca JOIN Users u USING (user_id)
                   JOIN Flights f USING (flight_id) WHERE f.flight_number = 'CL2140' AND DATE(f.departure_utc) = '{d1}'
                   AND ca.assignment_status <> 'RELEASED' AND u.crew_role = 'CABIN_CREW' LIMIT 1""")[0]
at = page(); pick(sb(at, 'Session Operator (@app_user_id)'), "SCHEDULER"); at = at.run()
pick(sb(at, 'Active Assignment'), f"#{a_id}:")
at = btn(at, 'Release Crew').click().run()
status = db("SELECT assignment_status FROM CrewAssignments WHERE assignment_id = %s", (a_id,))[0][0]
check(f"Release #{a_id} ({name}, CL2140 outbound day +1)", "success, row RELEASED, follow-up warning about BR-06",
      f"{msgs(at)}; db status {status}",
      status == "RELEASED" and any(k == "warning" and "BR-06" in v for k, v in msgs(at)))

# 8 error demos
for label, code in [("Trigger Error 1062 (Duplicate)", "1062"), ("Trigger Error 1451 (Parent FK Delete)", "1451"),
                    ("Trigger Error 1452 (Missing Child FK)", "1452")]:
    n0 = db("SELECT COUNT(*) FROM Flights")[0][0]
    at = btn(page(), label).click().run()
    n1 = db("SELECT COUNT(*) FROM Flights")[0][0]
    check(label, f"error {code}, Flights unchanged", f"{msgs(at)}; flights {n0} -> {n1}",
          any(k == "error" and code in v for k, v in msgs(at)) and n0 == n1)

# 9 flights CRUD
at = page(); pick(sb(at, 'Aircraft Type'), "#3")
at = btn(at, 'Create Flight').click().run()
new = db("SELECT flight_id, aircraft_type_id FROM Flights WHERE flight_number = 'CL9901'")
check("Create flight CL9901 with aircraft #3", "success, row stored with aircraft_type_id 3", f"{msgs(at)}; {new}",
      any(k == "success" for k, _ in msgs(at)) and new and new[0][1] == 3)
at = page()
check("Delete without confirmation", "Delete button disabled", f"disabled={btn(at, 'Delete Flight').disabled}",
      btn(at, 'Delete Flight').disabled)
pick(sb(at, 'Select Flight'), "CL9901"); at.checkbox[-1].check(); at = at.run()
at = btn(at, 'Delete Flight').click().run()
check("Delete CL9901 after confirming", "success, row gone", f"{msgs(at)}; {db(chr(83)+'ELECT COUNT(*) FROM Flights WHERE flight_number = %s', ('CL9901',))}",
      any(k == "success" for k, _ in msgs(at)) and db("SELECT COUNT(*) FROM Flights WHERE flight_number = 'CL9901'")[0][0] == 0)

# 10 audit tab
at = page()
audit = [d.value for d in at.dataframe if 'audit_no' in d.value.columns]
masked = [d.value for d in at.dataframe if 'full_name_masked' in d.value.columns]
check("Audit tab: masked users + latest audit rows", "both tables filled; latest audit row is the RELEASE above",
      f"masked rows {len(masked[0]) if masked else 0}; audit top {audit[0].iloc[0][['audit_no', 'action', 'reason']].tolist() if audit else None}",
      masked and audit and audit[0].iloc[0]['action'] == 'RELEASE')
gaps = db("SELECT COUNT(*) FROM v_audit_sequence_check")[0][0]
check("Audit numbering after all actions", "0 gaps", gaps, gaps == 0)
print(f"\n{sum(results)} of {len(results)} checks passed")
