# CrewLine — Lab 3, Role 3: AI Developer (AID) Report

Dec 12, 2026 · @Aras Ali

**Author:** Aras Ali Aydın (AI Developer). Table, column, view and trigger names follow the Database Designer's 01\_schema\_ddl.sql (15 tables, 11 views, 12 triggers); business-rule numbers follow the Business Owner's traceability matrix (BR-01 to BR-13).

All AID files were tested on a clean MySQL 8.0.46 server with SQL\_SAFE\_UPDATES = 1 in every connection. tests/run\_all.sh rebuilds the database from the final scripts, reproduces every result in this report and stores the real output in tests/output/: 31 of 31 acceptance checks pass, and 1,200 concurrent calls produced no technical error.

| File (repository) | Content | Spec item |
| --- | --- | --- |
| sql/02\_data\_seed.sql | 1,968 coherent rows in 13 tables; rosters that obey BR-01 to BR-13; deliberate edge cases | High-volume seed data |
| sql/03\_business\_queries.sql | 6 analytics queries: joins, aggregates, window functions, CTEs, a recursive CTE | 5+ advanced queries |
| sql/04\_concurrency\_control.sql | sp\_assign\_crew and sp\_release\_crew: SELECT … FOR UPDATE in one InnoDB transaction | Concurrency control |
| sql/05\_live\_demo.sql | Step-by-step defense script with a 60-second core demo | Live demo |
| tools/generate\_seed.py | Builds the seed and checks every rule before writing SQL | Seed reproducibility |
| tools/stress\_test.py, tests/ | Concurrency stress test, 31 acceptance checks, AI audit reproduction (ai\_audit\_repro.sql), seed-generator check, run\_all.sh, recorded output | Evidence |

**Run order:** 01\_schema\_ddl.sql → 01b\_roles\_grants.sql → 02\_data\_seed.sql → 03\_business\_queries.sql → 04\_concurrency\_control.sql. To reset after a demo, run 01, 01b, 02 and 04 again.

## 1. High-Volume Seed Data (02\_data\_seed.sql)

The seed loads 1,968 rows into 13 tables for one fictional carrier (flight prefix "CL") with crew bases IST and SAW. Every flown leg is crewed exactly as BR-01/02 require, no leg has more crew than required, and the DD's views report no rest, continuity or duty-length violation.

| Table | Rows | Content |
| --- | --- | --- |
| Users | 79 | 7 office users (2 schedulers, 2 officers, auditor, admin, operations), 70 active crew, 2 former employees |
| Airports / AircraftTypes | 10 / 6 | 5 Turkish and 5 international airports; A320neo, A321neo, 737-800, A330-300, 777-300ER, 777F (cargo) |
| Flights / FlightActuals | 62 / 36 | 36 flown legs (last 28 days) with actual block times; 24 planned or confirmed legs (next 7 days); 2 cancelled |
| DutyPeriods | 255 | One per crew member and duty; 40 augmented duties on the Tokyo flights |
| CrewAssignments | 356 | 292 confirmed, 58 assigned, 6 released |
| AssignmentAuditLogs | 400 | 356 INSERT, 38 UPDATE (roster confirmed by scheduler), 6 RELEASE; gapless audit\_no |
| CrewCertificates / CertificateAuditLogs | 365 / 367 | Medical, type rating and simulator check per rated aircraft type, instrument, language, MCC, CRM, dangerous goods |
| CrewStatusHistory | 14 | Sick calls, a recovery, standby changes, leavers |
| StandbyWindows / LeaveRequests | 13 / 5 | Standby blocks at IST and SAW; approved, pending, rejected and cancelled leave |

**Times are relative to the load day.** The script sets @d0 = UTC\_DATE() and writes every time as an offset from it, for example TIMESTAMP(@d0 - INTERVAL 3 DAY, '06:30'). Views about "the last 30 days" or "the next 72 hours" therefore show data on any day the seed is loaded. Results that depend on the clock (hours left before a departure) change with the time a query runs.

**Rules the rosters obey.** tools/generate\_seed.py builds each roster and checks it before writing SQL:

- **BR-01 / BR-02:** crew per leg as v\_flight\_requirements computes it; the generator takes each leg's own requirement, so a trip member flies only the legs that need them (tests/generator\_check.sh builds a variant with a 600-min return leg). The New York return (JFK–IST, 10 h 10 min) needs 2 first officers like the outbound leg, so the trip crew is exact on both legs.
- **BR-03:** every certificate the role needs is issued on or before the flight and valid until it lands. One medical renewed today keeps its original issue date in CertificateAuditLogs.
- **BR-04 / BR-11:** at least 10 h rest between duties, 24 h after a time-zone change of more than 4 h. **BR-05:** at most 100 h (6,000 min) in any 30 days; the highest seeded pilot reaches 95.0 h. **BR-06:** each leg departs where the previous one landed, except one approved positioning. **BR-13:** duty over 14 h only as an augmented duty on an aircraft with a crew rest area.
- **BR-09 / BR-10:** every roster change has an audit row written by a SCHEDULER, every certificate change one by an OFFICER (@app\_user\_id set before each block). @seed\_load = 1 marks the seed loader, so historical audit times survive the DD's C3 trigger fix (Section 4).

**Realistic details.** National IDs are random but checksum-valid TCKNs. Passwords are bcrypt hashes (demo password CrewLine2026!), so the CED application can log in. Observed departure delays range from 0 to 74 min; a late first leg delays the return leg of the same duty.

**Edge cases placed on purpose**

| Case | Seeded as | Shown by |
| --- | --- | --- |
| Pilot near the 100 h limit | Captain Hande Sezer, 95.0 h in 30 days | Q1; BR-05 rejection in the demo |
| Sick call today, replaced | First officer Nevin Uçar released from CL3120/3121; standby Ozan Arslan assigned | Q5 |
| Sick call today, not replaced | Cabin crew Gamze Polat released from CL2310/2311 (day +2) | v\_unreplaced\_released, Q5, Q6 |
| Expired, not yet frozen | A320neo type rating (5 days ago), A321neo simulator check (2 days ago), a medical (3 days ago) | Q4; BR-03 rejection; sp\_freeze\_expired\_certificates() |
| Frozen by an officer / renewed | A321neo type rating frozen; one medical renewed | Q4, CertificateAuditLogs |
| Approved leave | Captain Yasemin Polat, days +3 to +7 | Trigger rejection in the demo |
| BR-04 boundary | Volkan Avci's duty ends on day +3 at 12:50; open flights CL2150 (duty from 22:49) and CL2350 (from 22:50) | 599 min rejected, 600 min accepted |
| Open seats | New York CL001/CL002 (days +3/+5) short a captain and a first officer; 8 planned legs with no crew yet (days +3, +5, +6) | Live sp\_assign\_crew demo |
| Former employees | Deactivated 1,300 and 200 days ago | sp\_anonymize\_deactivated(1095) anonymises only the first |

**Verification (tests T2a–T2e).** 0 legs with more crew than required; every flown leg exactly crewed; 0 certificates used before their first issue date; v\_crew\_rest\_gaps reports 0 rest and 0 continuity failures over 281 consecutive leg pairs (shortest rest between duties 10.8 h); v\_audit\_sequence\_check reports no gap.

## 2. Advanced Analytics Queries (03\_business\_queries.sql)

Six read-only queries answer management questions on top of the DD's views: the views give the current state of one flight, pilot or certificate, and the queries add trends, rankings, comparisons and response times. Results are from the clean seed on 12 December 2026 (tests/output/03\_business\_queries.txt).

| # | Business question | Techniques | Rules |
| --- | --- | --- | --- |
| Q1 | Which pilots have the highest rolling 30-day flight hours across recent and scheduled flights? | CTE, SUM() OVER with RANGE INTERVAL 30 DAY, RANK() | BR-05 |
| Q2 | Which routes are late, and how often does a late departure follow a late inbound leg? | CTE, LAG() per duty, aggregates, RANK() | Operations (no BR) |
| Q3 | Is the workload shared fairly within each base and role? | LEFT JOIN, AVG() OVER (PARTITION BY), NTILE(4) | BR-04, BR-13 |
| Q4 | Which certificates must the officers renew first? | CTEs, view reuse, per-flight comparison, DENSE\_RANK() | BR-03, BR-07 |
| Q5 | How fast is a sick crew member replaced? | Three CTEs, ROW\_NUMBER() for one-to-one matching | BR-08, BR-09 |
| Q6 | How much free standby capacity does each base have on each day of the next week? | Recursive CTE (calendar), CROSS JOIN, correlated counts | BR-12 |

### Q1 — Peak rolling 30-day flight hours

The frame slides over every leg from 60 days ago to the last scheduled flight; v\_pilot\_hours\_30d covers only today's window of flown legs. Flown and scheduled hours are reported separately. The window sums whole minutes and the status is decided on minutes (over 6,000 = VIOLATION, from 5,100 = AT RISK), so 6,001 min is a violation even though it displays as 100.0 h.

```sql
SUM(l.block_min) OVER (PARTITION BY l.user_id ORDER BY l.departure_utc
                       RANGE BETWEEN INTERVAL 30 DAY PRECEDING AND CURRENT ROW) AS min_30d
```

**Result:** Captain Hande Sezer peaks at 5,700 min (95.0 h, all flown), 300 min below the limit: AT RISK. The next pilot peaks at 32.7 h; first officer Kerem Doğan reaches 30.4 h, of which 21.2 h are already scheduled, which today's view alone would not show.

### Q2 — On-time performance (operational analysis)

A leg is on time when it left at most 15 min late. LAG() reads the arrival delay of the previous leg in the same captain's duty.

**Result:** 22 route–aircraft class groups across 20 distinct routes. The worst average departure delays are IST–LHR 52 min and IST–DXB 51 min (one flight each) and FRA–IST 48 min (2 flights, 0 % on time). On ESB–IST, two of the three departures were late, and one of those two followed a late inbound IST–ESB leg. That suggests checking the turnaround buffer; the query does not prove the cause.

### Q3 — Workload fairness

Each crew member's duty hours over 28 days are compared with the average of the same base and role; NTILE(4) gives the quartile, and crew without any duty stay in the result through the LEFT JOIN.

**Result:** Hande Sezer has 106.8 duty hours against an IST captain average of 15.5 h (+589 %), while three IST captains have none. One first officer is 76 % above the group average. Long-haul work is concentrated on too few people.

### Q4 — Certificate renewal priority

Each frozen, expired or soon-expiring certificate is compared with every rostered flight of the next 7 days that needs it (a medical: every flight; a type rating or simulator check: flights on its aircraft type). It blocks a flight when it is expired or frozen, or expires before that flight lands, and the holder has no equivalent certificate (same type and aircraft) that is unfrozen, issued by the flight's departure date and valid until its arrival date, the same test as sp\_assign\_crew. A certificate that blocks no flight and has an equivalent usable today is listed last.

**Result:** 9 certificates. Four block future rostering (expired A320neo type rating, expired A321neo simulator check, expired medical, frozen A321neo type rating), but none blocks a flight already rostered. Two expire within 30 days and remain valid for the 2 flights each holder is rostered on; three more expire within 45 days.

### Q5 — Sickness response time

A release counts as a sick call only when the person's latest status change before it was to SICK. Per flight and role, the audit trail gives releases (RELEASE rows) and arrivals (INSERT rows, or an UPDATE that re-activates a released assignment; a confirmation UPDATE is not an arrival). Arrivals are matched to earlier releases first-in, first-out with a running MIN() OVER, so a replacement never precedes its release, release A, insert B, release B, insert C gives A → B and B → C, and a replacement released later stays in the history.

**Result:** In the past case, the release came 30 min after the sick call and the replacement 45 min later. Today's first officer was replaced 50 min after the release. Gamze Polat's two legs are still open and inside the 72 h window of BR-08 (hours left depend on when the query runs).

### Q6 — Free standby capacity

The recursive CTE builds the calendar (today + 6 days) and stops when day\_no reaches 6. Free standby crew = status STANDBY, a standby window that overlaps the day, and no flight of their own that day. Who may actually replace whom is checked by sp\_assign\_crew.

```sql
WITH RECURSIVE calendar (day_no, day_start) AS (
  SELECT 0, CAST(UTC_DATE() AS DATETIME)
  UNION ALL
  SELECT day_no + 1, day_start + INTERVAL 1 DAY FROM calendar WHERE day_no < 6)
```

**Result:** IST has free standby crew on each of its departure days from day +1 to day +4. SAW on day +5 and IST on day +6 have departures and no free standby crew (NO STANDBY COVER): the standby roster has to be published further ahead.

## 3. Concurrency & Race Condition Control (04\_concurrency\_control.sql)

sp\_assign\_crew stops two schedulers from rostering the same person on overlapping flights or filling the same last seat twice. It locks the crew member's Users row and the flight's row with SELECT … FOR UPDATE, checks the rules on the latest committed data, and writes the duty period, the assignment and the audit row in one transaction.

**The race.** Two schedulers assign captain Mustafa Koç at the same moment, one to CL2140 (05:30–06:35) and one to CL2310 (06:00–07:10) on day +6. Without a lock both read "no conflict" and both INSERT. UNIQUE (user\_id, flight\_id) does not stop it because the flights differ, and the DD's trigger trg\_ca\_bi does not check overlaps.

**The transaction, step by step**

1. SET TRANSACTION ISOLATION LEVEL READ COMMITTED; START TRANSACTION.
2. Lock the crew member (SELECT … FROM Users … FOR UPDATE), then the flight (SELECT … FROM Flights … FOR UPDATE). A second scheduler on the same person, or on the same flight, waits here.
3. Check, with plain SELECT … INTO reads: BR-08 status; BR-03 every certificate the role needs, issued before departure and valid until landing; BR-01/02 the flight still needs this role; no overlap; BR-04 10 h and BR-11 24 h rest against the previous duty and against the next duty already rostered, also when this flight starts a new duty; BR-06 continuity (an approved positioning on either side is the exception); BR-05 every 30-day window containing the flight, including windows that end at later legs, at most 6,000 min; BR-13 a duty over 14 h needs an aircraft with a rest area.
4. Reuse a planned duty that covers the flight, extend the duty of a round trip (forward after the outbound, or backward when the return leg was rostered first), or create a new duty. Insert the assignment, or re-activate the person's RELEASED row for the same flight (UNIQUE user + flight), and write the audit row. COMMIT.
5. Any error, our own SIGNAL or a trigger's: the EXIT HANDLER runs ROLLBACK and RESIGNAL, so nothing is half-written.

```sql
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
START TRANSACTION;
SELECT app_role, crew_role, crew_status, home_base_code
  INTO v_app_role, v_crew_role, v_status, v_base
  FROM Users WHERE user_id = p_user_id FOR UPDATE;          -- one scheduler per crew member
SELECT f.departure_utc, f.arrival_utc, f.departure_airport_code, f.arrival_airport_code,
       f.aircraft_type_id, f.flight_status, a.relief_rest_area
  INTO v_dep, v_arr, v_dep_ap, v_arr_ap, v_ac_id, v_flight_status, v_relief
  FROM Flights f JOIN AircraftTypes a ON a.aircraft_type_id = f.aircraft_type_id
 WHERE f.flight_id = p_flight_id FOR UPDATE OF f;           -- one scheduler per flight
```

**Isolation and deadlocks.** The two row locks serialise every writer for the same person and flight, so the checks only need the latest committed rows: READ COMMITTED gives that without gap locks. Taking the Users and Flights locks in the same order everywhere reduces the risk of circular waits, but does not make deadlocks impossible. In testing, one deadlock (1 in 400 calls) came from a SET v = (SELECT … JOIN Flights …) subquery that took shared locks on other flights; those subqueries were replaced by plain SELECT … INTO, and no deadlock occurred in the final 1,200 concurrent calls. If error 1213 ever occurs, InnoDB rolls the transaction back and the application retries the CALL.

**sp\_release\_crew** locks the crew member's Users row first (the same order as sp\_assign\_crew), re-reads the assignment under the lock, sets it RELEASED, cancels its duty only when no active leg is left, and writes the RELEASE audit row. It changes no other assignment and approves no positioning; when the remaining legs no longer connect (BR-06), its follow\_up column names the leg the scheduler must deal with.

**Acceptance tests (tests/acceptance\_tests.py, 31 of 31 passed)**

| Test | Expected | Actual |
| --- | --- | --- |
| BR-05: ten 594-min legs (5,940 min), then + 61 min | 6,001 min rejected | "a 30-day window reaches 100 h 01 min" |
| BR-05: + 60 min instead | 6,000 min accepted | accepted |
| BR-05: 2 h leg inserted before an existing later 4 h leg (captain at 95 h) | rejected; the window ending at the new flight alone is 97.0 h | "a 30-day window reaches 101 h 00 min" |
| BR-04 previous duty: rest 599 / 600 min | rejected / accepted | "only 9 h 59 min rest since the previous duty" / accepted |
| BR-04 next duty: later duty rostered first, new earlier duty ends 599 / 600 min before it | rejected / accepted as a separate duty | "only 9 h 59 min rest before the next rostered duty" / accepted, 2 duties (the earlier version accepted 599 min) |
| Round trip, return leg rostered first / outbound first | both legs in one duty, no rest check inside it | one duty 08:00–13:30 in both orders |
| BR-01: block 600 / 601 min | 1 / 2 first officers | TQ600: 1 FO; TQ601: 2 FO |
| BR-03: medical issued after the flight date | rejected | "no usable MEDICAL certificate"; accepted after the date is restored |
| CL002 first officers (10 h 10 min) | flown legs 2 of 2; day +5 1 of 2 | as expected |
| Same captain, overlapping flights, two schedulers | A OK; B waits, then rejected | A OK; B waited 4.0 s, "Overlapping assignment" |
| Two first officers for the last seat of CL001 | one OK, one rejected | one OK, one "already has enough crew"; seat 2 of 2 |
| Rollback: audit row fails at the last step (empty reason) | error 3819, nothing written | duties/assignments/audit rows 275/378/422 before and after; no audit\_no gap |
| Release of one leg of a round trip | other leg unchanged, no positioning, duty planned, warning | as expected; follow\_up "Check BR-06: the next leg CL2141 departs from ESB" |
| Same person re-assigned after a release | accepted, no error 1062 | RELEASED row re-activated, audit action UPDATE |
| Two releases in one duty at the same moment | both released; duty cancelled | B waited 3.0 s; RELEASED, RELEASED; duty CANCELLED |
| Q1 at 6,000 / 6,001 min | AT RISK / VIOLATION | 6000 min = 100.0 h → AT RISK; 6001 min = 100.0 h → VIOLATION |
| Q4: old medical expires before CL001 lands; new medical issued on CL002's date / today | blocks 1 of 2 flights / superseded, 0 of 2 | as expected |
| Q5: assign A, release A, assign B, release B, assign C on one leg | A → B, B → C; B kept although released | as expected; re-activation counted, seeded confirmations not |

**Stress test (tools/stress\_test.py).** Three runs of 400 requests from 12 concurrent workers (about 85 % assignments, 15 % releases), Safe Updates on: 72 assignments and 135 releases succeeded, 993 requests were rejected by a business rule, and 0 technical errors occurred (no deadlock, no lock-wait timeout, no connection error). After each run, the validation queries found 0 overlapping legs, 0 over-crewed flights, 0 rest failures, 0 continuity breaks not explained by a release, 0 windows over 100 h, 0 audit\_no gaps, 0 assignments or releases without an audit row and 0 duties left planned or empty. The only non-zero count is continuity gaps left by random releases (8, 15 and 17), which the scheduler must resolve as follow\_up says. A stress test shows that this workload produced no violation; it does not prove that a race is impossible.

**Limits.** BR-11 uses CONVERT\_TZ, which needs MySQL's time-zone tables; without them (the Windows default) only the 10 h rule is checked. For BR-13 the procedure ensures that a duty over 14 h is on an aircraft with a rest area; the larger augmented crew comes from BR-01 (first officers by block time) and is visible in v\_flight\_crew\_coverage until the flight is complete. A return leg rostered before its outbound leg needs a positioning approved by the scheduler (BR-06); the procedures never approve one.

## 4. AI Final System Audit (Pros & Cons)

The LLM found 7 architectural strengths and 8 weaknesses in the final schema. Each weakness was reproduced by a statement in tests/ai\_audit\_repro.sql; C6 is a design observation, measured under load by the stress test. The two most serious were that a direct INSERT bypassed the roster rules and that two DD procedures failed in Workbench's default Safe Updates mode, one of them half-way. The DD has fixed C1, C2 and C3 in the final 01\_schema\_ddl.sql and 01b\_roles\_grants.sql; the same script now shows the fixed behaviour for C1–C3 and still reproduces C4–C8 (output in tests/output/06\_ai\_audit\_repro.txt and 05\_dd\_fixes\_check.txt).

**Method.** Model: Claude Opus 5.5 (Anthropic), used in a Claude session. Input: the complete 01\_schema\_ddl.sql (817 lines) and 01b\_roles\_grants.sql (100 lines), uploaded unchanged. The model read both files whole, ran them on MySQL 8.0.46 with the seed data, and tested each suspected weakness with a statement that should fail if the schema were safe.

### Architectural strengths (Pros)

| # | Strength | Evidence in the schema |
| --- | --- | --- |
| P1 | Integrity declared in the schema | 31 CHECKs, 22 FKs (20 RESTRICT, 2 CASCADE on dependent data), ON UPDATE RESTRICT; the composite FK (duty\_id, user\_id) keeps an assignment's user\_id consistent with the owner of its duty period (error 1452 otherwise) |
| P2 | No stored derived values (Steve Conger) | expires\_on removed; block hours, crew shortage, 30-day hours, rest gaps and KPIs computed by 11 views |
| P3 | Tamper-evident audit trail | Append-only triggers on both audit tables (error 1644); gapless audit\_no from a counter row locked FOR UPDATE and rolled back with the transaction; v\_audit\_sequence\_check lists gaps |
| P4 | Role segregation inside the database | trg\_aal\_bi requires a SCHEDULER, trg\_cal\_bi an OFFICER; operational roles get column-level access to Users, while the admin role keeps table-level access for account management |
| P5 | Privacy by design | v\_users\_masked, status values instead of diagnoses, deactivated\_at, sp\_anonymize\_user and sp\_anonymize\_deactivated (KVKK Art. 7) |
| P6 | Correct time model | Every time column is UTC; planned times in Flights, actual times in the 1:1 weak entity FlightActuals; rest measured from the actual block-in |
| P7 | Operable script | Re-creates the database, parents before children, switches the event scheduler on and reports it, indexes on the hot paths |

### Weaknesses and bottlenecks (Cons)

| # | Weakness | Reproduced (ai\_audit\_repro.sql) | Severity | Fix and status |
| --- | --- | --- | --- | --- |
| C1 | Overlap, rest, 100 h, certificate and continuity checks live only in sp\_assign\_crew; a direct INSERT bypasses them | Before the fix: two overlapping legs of one captain accepted; crewline\_scheduler held INSERT and UPDATE on CrewAssignments | High | Fixed in 01b: the scheduler has no INSERT/UPDATE on the roster tables, only EXECUTE on the procedures. Tested: direct INSERT → error 1142, CALL works |
| C2 | sp\_freeze\_expired\_certificates and sp\_anonymize\_deactivated fail under Safe Updates; the freeze job has no transaction, so it stops half-way | Before the fix: error 1175 for both; the freeze job froze 3 certificates but left the crew member with an expired medical ACTIVE | High (demo) | Fixed in 01: both procedures turn Safe Updates off inside and restore the caller's setting. Tested with Safe Updates on: 3 certificates frozen, the crew member UNAVAILABLE, setting still 1. The freeze job is still two statements without a transaction of its own |
| C3 | Audit rows can be back-dated | Before the fix: row with changed\_at\_utc = 2020-01-01 accepted (audit\_no 401) | Medium | Fixed in 01: the triggers set changed\_at\_utc = UTC\_TIMESTAMP() except for the seed loader (@seed\_load). Tested: the attempt is stored with the real time; the seeded history is kept |
| C4 | A renewal silently lifts a manual freeze | FREEZE by an officer, then a new issue date → UNFREEZE | Medium | Store the freeze reason (EXPIRED or MANUAL); auto-unfreeze only EXPIRED. Proposed to DD |
| C5 | No plausibility checks on duties and actual times | 2-year augmented duty for an office user and actual times in 2099 accepted | Medium | Bound augmented duty length; duty owner must be CREW; actual times within ±48 h of the plan. Proposed to DD |
| C6 | One counter row serialises every audit insert | Design: one DocumentSequences row per series, locked until COMMIT | Low at this scale | sp\_assign\_crew writes the audit row last; 1,200 concurrent calls, 0 lock-wait timeouts. At airline scale one series per base or year |
| C7 | BR-11 needs MySQL's time-zone tables | CONVERT\_TZ returns NULL without them | Low | Load the tables; 05\_live\_demo.sql checks this at the start |
| C8 | Status history starts only at the first change | 60 of 72 crew have no CrewStatusHistory row | Low | AFTER INSERT trigger on Users writing the first row. Proposed to DD |

**AID assessment of the audit.** The AI's strengths are accurate and visible in the DDL. Its weaknesses share one pattern: the schema guards single rows very well, but rules that span rows or depend on who may write (C1, C3, C4, C5) are only as strong as the code path used. Locking down the write path (C1) was the most valuable change, and the DD made it in the final 01b\_roles\_grants.sql; C4, C5 and C8 remain proposals for a later version.

## 5. Individual Member Reflections on the AI Audit

Each member evaluates the AI audit of Section 4 from the lens of their own role. Each paragraph is the member's own.

**Aras Ali Aydın — AI Developer (analytics).** The AI was strongest where its claims could be tested: I accepted a weakness only after reproducing it with a statement or a test (tests/ai\_audit\_repro.sql), and C6 only as a design observation that I measured under load. From the analytics side, the audit still under-weighs time. Most views compare against UTC\_TIMESTAMP(), so the same query gives different answers on different days; I had to make the seed relative to the load day to keep the demo stable. The audit also did not notice that v\_pilot\_hours\_30d counts only flights already flown, so it cannot warn about a planned roster that will break BR-05; my Q1 and sp\_assign\_crew close that gap. I would not trust an AI audit that I had not run against data, because its most useful finding (C1) appeared only when a direct INSERT succeeded.

**Deniz Yüce — Business Owner (business logic).** As Business Owner, I used AI for ideas, drafting and verification; it missed several points, and my checks corrected its suggestions. C3 showed that audit rows can be back-dated: a gapless audit\_no proves no row was deleted, not that changed\_at\_utc is honest. The AI saw only the technical gap; I interpreted its effect on BR-09's "when". Keeping every matrix claim demonstrable live, I limited the traceability claim in Section 4.5 and asked the DD to force the timestamp in the audit trigger.

C1 showed that a direct INSERT bypasses the checks in sp\_assign\_crew, which confirmed that BR-04, 05, 06 and 11 must be labelled "App"; my BR-10 row holds only if the scheduler loses INSERT rights and gets EXECUTE on the procedures.

The AI's first Lab 2 mapping assumed 14 rules, but our submitted Assignment 1 has 13; comparing with the document, I rebuilt the table. It also confirmed all my rule labels at first, but my follow-up questions showed we were both wrong, and we corrected one. In Lab 3, I found that the DD's certificate validities (medical 12 months) contradicted BR-03 (6 months), which the DD and the AI had missed. Overall, AI was a good guide but sometimes gave incomplete or wrong ideas.

**Madiyar Orakbay — Database Designer (schema).** My key requirements for the design were confirmed by the audit – checks and keys remain unaltered, no calculated data is stored and audit is append only. I agree with comments C1 to C5 and C8 – each was re-created using just 1 statement. Whilst C1 is the most critical comment, I believe that I had made an error in my grants (01b) rather than in the schema. In the final 01b, the scheduler can no longer INSERT/UPDATE data in CrewAssignments, DutyPeriods and AssignmentAuditLogs; instead it has EXECUTE permissions on the procedures. I then corrected C3 within the audit triggers, which now always store the real time. For C2, both of my procedures now switch Safe Updates off internally and restore the caller's setting. C4 (a new column for storing the reason for freezing), C5 (plausibility checks in the triggers) and C8 (a Users trigger for the first status row) are planned for the next version. Neither C6 nor C7 represent schema errors. Interestingly, the AI failed to recognise that C1 and C3 relate to each other. Only the scheduler role has had permissions revoked so C3 still required correction via its trigger.

**Mohammed Sinani Ally — Client & Endpoint Developer (UX).** From the client and UX side, I agree with C1 that rostering changes must go through sp\_assign\_crew and sp\_release\_crew instead of direct INSERT or UPDATE statements, because keeping rule validation and transactional side effects in the database avoids split logic and pairs naturally with reading v\_users\_masked in user views. What the audit overlooks is how database responses play out for a scheduler in the UI—raw SIGNAL messages, 1142 permission blocks, 1062 duplicates, and 1451/1452 foreign-key errors need plain-language guidance, and row-lock waits or rare 1213 deadlocks need smooth loading and retry states. I also disagree with framing C2 as a client-side safe-update toggle, since the DD fixed safe-updates handling inside the procedures. Accordingly, I updated the app to call the stored procedures, surface clear error alerts, and leave safe-update toggles out of the client.
