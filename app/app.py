import os
import time
import pandas as pd
import streamlit as st
import mysql.connector
from mysql.connector import Error

st.set_page_config(
    page_title="CrewLine — Operations & Rostering Portal",
    page_icon="✈️",
    layout="wide",
)


# ---------------------------------------------------------------------------
# 1. LIVE MYSQL CONNECTION & EXCEPTION TRANSLATOR
# ---------------------------------------------------------------------------
def get_connection():
    return mysql.connector.connect(
        host=os.getenv("DB_HOST", "127.0.0.1"),
        port=int(os.getenv("DB_PORT", "3306")),
        user=os.getenv("DB_USER", "root"),
        password=os.getenv("DB_PASSWORD", ""),
        database=os.getenv("DB_NAME", "crewline"),
        autocommit=False,
    )


def format_mysql_error(err: Error) -> str:
    errno = getattr(err, "errno", None)
    msg = getattr(err, "msg", str(err))

    if errno == 1062:
        return (
            "Duplicate Entry (MySQL 1062): A record with this unique key already "
            f"exists. Please check existing records before retrying. ({msg})"
        )
    if errno == 1451:
        return (
            "Delete / Update Blocked (MySQL 1451): This parent record is referenced "
            "by active flights, duties, assignments, or audit entries (ON DELETE RESTRICT)."
        )
    if errno == 1452:
        return (
            "Invalid Foreign Key Reference (MySQL 1452): One or more referenced IDs "
            "(flight, crew member, aircraft type, airport, or duty owner) do not match."
        )
    if errno == 1142:
        return (
            "Privilege Denied (MySQL 1142): Direct writes on this table are blocked for "
            "this role; use the authorized stored procedure instead."
        )
    if errno == 1644:
        return f"Business Rule / Audit Guard Blocked Action (SQLSTATE 45000): {msg}"
    if errno == 3819:
        return f"Data Rule Violated (MySQL 3819): a CHECK constraint rejected the value. ({msg})"
    if errno == 1318:
        return f"Procedure Call Error (MySQL 1318): {msg}"
    if errno == 1213:
        return (
            "Deadlock Detected (MySQL 1213): Two schedulers updated conflicting rows at "
            "the same moment. The transaction rolled back safely—please retry."
        )
    return f"MySQL Error ({errno}): {msg}"


def fetch_df(query: str, params=None) -> pd.DataFrame:
    conn = None
    try:
        conn = get_connection()
        cur = conn.cursor(dictionary=True)
        cur.execute(query, params or ())
        rows = cur.fetchall()
        cur.close()
        return pd.DataFrame(rows)
    except Error as err:
        st.error(format_mysql_error(err))
        return pd.DataFrame()
    finally:
        if conn and conn.is_connected():
            conn.close()


def execute_write(query: str, params=None, app_user_id: int | None = None):
    conn = None
    try:
        conn = get_connection()
        cur = conn.cursor()
        if app_user_id is not None:
            cur.execute("SET @app_user_id = %s;", (app_user_id,))
        cur.execute(query, params or ())
        conn.commit()
        cur.close()
        return True, "Change committed to live MySQL database."
    except Error as err:
        if conn:
            conn.rollback()
        return False, format_mysql_error(err)
    finally:
        if conn and conn.is_connected():
            conn.close()


def call_procedure_with_retry(proc_name: str, args: list, app_user_id: int, max_retries: int = 2):
    for attempt in range(max_retries + 1):
        conn = None
        try:
            conn = get_connection()
            cur = conn.cursor(dictionary=True)
            cur.execute("SET @app_user_id = %s;", (app_user_id,))
            cur.callproc(proc_name, args)

            result_rows = []
            for res in cur.stored_results():
                result_rows.extend(res.fetchall())

            conn.commit()
            cur.close()
            return True, result_rows, f"{proc_name} completed and committed."
        except Error as err:
            if conn:
                conn.rollback()
            if getattr(err, "errno", None) == 1213 and attempt < max_retries:
                time.sleep(0.15 * (attempt + 1))
                continue
            return False, [], format_mysql_error(err)
        finally:
            if conn and conn.is_connected():
                conn.close()
    return False, [], "Operation failed after deadlock retry."


# ---------------------------------------------------------------------------
# 2. SIDEBAR: OPERATOR CONTEXT
# ---------------------------------------------------------------------------
st.sidebar.title("✈️ CrewLine CED Portal")
st.sidebar.caption("Live MySQL 8.0 Connection")

operators_df = fetch_df(
    """
    SELECT user_id, full_name, app_role
    FROM Users
    WHERE app_role IN ('SCHEDULER', 'ADMIN', 'OPERATIONS', 'OFFICER')
    ORDER BY user_id;
    """
)

if not operators_df.empty:
    op_map = {
        f"{r['full_name']} ({r['app_role']} #{r['user_id']})": int(r["user_id"])
        for _, r in operators_df.iterrows()
    }
    selected_op = st.sidebar.selectbox("Session Operator (@app_user_id)", list(op_map.keys()))
    active_user_id = op_map[selected_op]
else:
    active_user_id = st.sidebar.number_input("Session @app_user_id", min_value=1, value=1, step=1)

st.sidebar.divider()
st.sidebar.markdown(
    """
    - **Assignments/Releases:** `sp_assign_crew` & `sp_release_crew`
    - **Operator / crew pickers:** `Users` (columns granted to the scheduler role)
    - **User Directory:** `v_users_masked` (PII masked)
    - **Audit Trail:** Append-only (`error 1644` on tamper)
    """
)

# ---------------------------------------------------------------------------
# 3. TABS
# ---------------------------------------------------------------------------
tab_dash, tab_roster, tab_crud, tab_audit, tab_err = st.tabs(
    [
        "📊 Live Dashboard",
        "🧑‍✈️ Crew Roster Procedures",
        "🗂️ Flights CRUD",
        "🛡️ Masked Users & Audit",
        "🧪 Exception Demo (1062 / 1451 / 1452)",
    ]
)

with tab_dash:
    st.subheader("Live Operational KPIs & Views")
    if st.button("🔄 Refresh Metrics"):
        st.rerun()

    c1, c2, c3, c4 = st.columns(4)
    flights_cnt = fetch_df("SELECT COUNT(*) AS cnt FROM Flights;")
    open_legs_df = fetch_df(
        """
        SELECT COUNT(*) AS cnt FROM v_flight_crew_coverage
        WHERE is_fully_crewed = 0 AND flight_status IN ('PLANNED', 'CONFIRMED')
          AND departure_utc >= UTC_TIMESTAMP();
        """
    )
    unreplaced_df = fetch_df("SELECT COUNT(*) AS cnt FROM v_unreplaced_released;")
    gaps_df = fetch_df("SELECT COUNT(*) AS cnt FROM v_audit_sequence_check;")

    c1.metric("Flights", int(flights_cnt["cnt"].iloc[0]) if not flights_cnt.empty else 0)
    c2.metric("Under-Crewed Upcoming Flights", int(open_legs_df["cnt"].iloc[0]) if not open_legs_df.empty else "Check View")
    c3.metric("Unreplaced Releases (BR-08)", int(unreplaced_df["cnt"].iloc[0]) if not unreplaced_df.empty else 0)
    c4.metric("Audit Sequence Gaps", int(gaps_df["cnt"].iloc[0]) if not gaps_df.empty else 0)

    left_col, right_col = st.columns(2)
    with left_col:
        st.markdown("#### Pilot Flight Hours, Last 30 Days Flown (BR-05, 6,000 min Cap)")
        hours_df = fetch_df(
            """
            SELECT user_id, full_name, home_base_code, min_30d,
                   ROUND(min_30d / 60.0, 1) AS hours_30d,
                   CASE WHEN min_30d > 6000 THEN 'VIOLATION'
                        WHEN min_30d >= 5100 THEN 'AT RISK'
                        ELSE 'OK' END AS status_30d
            FROM (
                SELECT u.user_id, u.full_name, u.home_base_code,
                       SUM(TIMESTAMPDIFF(MINUTE, COALESCE(fa.actual_block_out_utc, f.departure_utc),
                                                 COALESCE(fa.actual_block_in_utc,  f.arrival_utc))) AS min_30d
                FROM CrewAssignments ca
                JOIN Users u ON u.user_id = ca.user_id
                JOIN Flights f ON f.flight_id = ca.flight_id
                LEFT JOIN FlightActuals fa ON fa.flight_id = f.flight_id
                WHERE ca.assignment_status IN ('ASSIGNED', 'CONFIRMED')
                  AND u.crew_role IN ('CAPTAIN', 'FIRST_OFFICER')
                  AND f.departure_utc >= UTC_TIMESTAMP() - INTERVAL 30 DAY
                  AND f.departure_utc <= UTC_TIMESTAMP()
                GROUP BY u.user_id, u.full_name, u.home_base_code
            ) x
            ORDER BY min_30d DESC
            LIMIT 10;
            """
        )
        if not hours_df.empty:
            st.dataframe(hours_df, use_container_width=True, hide_index=True)
            st.bar_chart(hours_df.set_index("full_name")["hours_30d"])

    with right_col:
        st.markdown("#### Flight Crew Coverage (`v_flight_crew_coverage`)")
        cov_df = fetch_df("SELECT * FROM v_flight_crew_coverage LIMIT 15;")
        if not cov_df.empty:
            st.dataframe(cov_df, use_container_width=True, hide_index=True)

    st.markdown("#### Rest & Continuity Gaps (`v_crew_rest_gaps`)")
    rest_df = fetch_df("SELECT * FROM v_crew_rest_gaps LIMIT 15;")
    if not rest_df.empty:
        st.dataframe(rest_df, use_container_width=True, hide_index=True)

with tab_roster:
    st.subheader("Assign & Release Crew (`sp_assign_crew` / `sp_release_crew`)")
    crew_df = fetch_df(
        """
        SELECT user_id, full_name, crew_role, crew_status, home_base_code
        FROM Users
        WHERE app_role = 'CREW'
        ORDER BY full_name;
        """
    )
    flights_df = fetch_df(
        """
        SELECT flight_id, flight_number, departure_airport_code, arrival_airport_code,
               departure_utc, flight_status
        FROM Flights
        WHERE flight_status IN ('PLANNED', 'CONFIRMED')
        ORDER BY departure_utc ASC;
        """
    )

    a_col, r_col = st.columns(2)
    with a_col:
        st.markdown("#### Assign Crew (`CALL sp_assign_crew`)")
        with st.form("assign_form"):
            if not crew_df.empty and not flights_df.empty:
                c_map = {
                    f"{r['full_name']} ({r['crew_role']}, {r['home_base_code']}, {r['crew_status']}) [#{r['user_id']}]": int(r["user_id"])
                    for _, r in crew_df.iterrows()
                }
                f_map = {
                    f"{r['flight_number']} {r['departure_airport_code']}→{r['arrival_airport_code']} ({r['departure_utc']}) [#{r['flight_id']}]": int(r["flight_id"])
                    for _, r in flights_df.iterrows()
                }
                sel_c = st.selectbox("Crew Member", list(c_map.keys()))
                sel_f = st.selectbox("Flight", list(f_map.keys()))
                reason_a = st.text_input("Reason", value="Roster assignment")
                positioning_a = st.checkbox("Positioning approved (BR-06 exception)", value=False)
                if st.form_submit_button("Assign Crew"):
                    # sp_assign_crew(p_user_id, p_flight_id, p_scheduler_id, p_reason, p_positioning)
                    ok, rows, msg = call_procedure_with_retry(
                        "sp_assign_crew",
                        [c_map[sel_c], f_map[sel_f], active_user_id, reason_a, positioning_a],
                        app_user_id=active_user_id,
                    )
                    st.success(msg) if ok else st.error(msg)
                    if ok and rows:
                        st.dataframe(pd.DataFrame(rows), use_container_width=True)
            else:
                st.info("No crew or upcoming flights available.")
                st.form_submit_button("Assign Crew", disabled=True)

    with r_col:
        st.markdown("#### Release Crew (`CALL sp_release_crew`)")
        asg_df = fetch_df(
            """
            SELECT ca.assignment_id, ca.flight_id, f.flight_number, ca.user_id,
                   u.full_name, ca.assignment_status
            FROM CrewAssignments ca
            JOIN Flights f ON f.flight_id = ca.flight_id
            JOIN Users u ON u.user_id = ca.user_id
            WHERE ca.assignment_status IN ('ASSIGNED', 'CONFIRMED')
            ORDER BY ca.assignment_id DESC;
            """
        )
        with st.form("release_form"):
            if not asg_df.empty:
                asg_map = {
                    f"#{r['assignment_id']}: {r['full_name']} on {r['flight_number']} ({r['assignment_status']})": int(
                        r["assignment_id"]
                    )
                    for _, r in asg_df.iterrows()
                }
                sel_asg = st.selectbox("Active Assignment", list(asg_map.keys()))
                reason_r = st.text_input("Reason", value="Crew release")
                if st.form_submit_button("Release Crew"):
                    # sp_release_crew(p_assignment_id, p_scheduler_id, p_reason)
                    ok, rows, msg = call_procedure_with_retry(
                        "sp_release_crew",
                        [asg_map[sel_asg], active_user_id, reason_r],
                        app_user_id=active_user_id,
                    )
                    st.success(msg) if ok else st.error(msg)
                    if ok and rows:
                        df_out = pd.DataFrame(rows)
                        st.dataframe(df_out, use_container_width=True)
                        if "follow_up" in df_out.columns and df_out["follow_up"].notna().any():
                            st.warning(f"Follow-Up: {df_out['follow_up'].iloc[0]}")
            else:
                st.info("No active assignments to release.")
                st.form_submit_button("Release Crew", disabled=True)

with tab_crud:
    st.subheader("Flights — Create, Read, Update, Delete")
    cr_col, up_col = st.columns(2)

    airports_df = fetch_df("SELECT airport_code FROM Airports ORDER BY airport_code;")
    ac_df = fetch_df("SELECT aircraft_type_id, model_name FROM AircraftTypes ORDER BY aircraft_type_id;")

    with cr_col:
        st.markdown("#### Create Flight")
        with st.form("create_flight"):
            f_num = st.text_input("Flight Number", value="CL9901")
            dep = st.selectbox("From", airports_df["airport_code"].tolist() if not airports_df.empty else ["IST"])
            arr = st.selectbox(
                "To",
                airports_df["airport_code"].tolist() if not airports_df.empty else ["ESB"],
                index=1 if len(airports_df) > 1 else 0,
            )
            ac_map = (
                {f"{r['model_name']} (#{r['aircraft_type_id']})": int(r["aircraft_type_id"]) for _, r in ac_df.iterrows()}
                if not ac_df.empty
                else {"A320neo (#1)": 1}
            )
            ac_sel = st.selectbox("Aircraft Type", list(ac_map.keys()))
            dep_dt = st.text_input("Departure UTC", value="2026-12-20 08:00:00")
            arr_dt = st.text_input("Arrival UTC", value="2026-12-20 09:30:00")
            if st.form_submit_button("Create Flight"):
                ok, msg = execute_write(
                    """
                    INSERT INTO Flights (
                        flight_number, aircraft_type_id, departure_airport_code,
                        arrival_airport_code, departure_utc, arrival_utc, flight_status
                    ) VALUES (%s, %s, %s, %s, %s, %s, 'PLANNED');
                    """,
                    (f_num.strip(), ac_map[ac_sel], dep, arr, dep_dt.strip(), arr_dt.strip()),
                    app_user_id=active_user_id,
                )
                st.success(msg) if ok else st.error(msg)

    recent_flights = fetch_df(
        """
        SELECT flight_id, flight_number, departure_airport_code, arrival_airport_code,
               departure_utc, flight_status
        FROM Flights
        ORDER BY flight_id DESC
        LIMIT 25;
        """
    )
    with up_col:
        st.markdown("#### Update or Delete Flight")
        if not recent_flights.empty:
            f_pick_map = {
                f"#{r['flight_id']} {r['flight_number']} ({r['departure_airport_code']}→{r['arrival_airport_code']}) [{r['flight_status']}]": int(r["flight_id"])
                for _, r in recent_flights.iterrows()
            }
            pick_label = st.selectbox("Select Flight", list(f_pick_map.keys()))
            pick_id = f_pick_map[pick_label]
            next_st = st.selectbox("Update Status", ["PLANNED", "CONFIRMED", "CANCELLED"])
            confirm_del = st.checkbox("I confirm deleting the selected flight")
            b_up, b_del = st.columns(2)
            with b_up:
                if st.button("Update Status"):
                    ok, msg = execute_write(
                        "UPDATE Flights SET flight_status = %s WHERE flight_id = %s;",
                        (next_st, pick_id),
                        app_user_id=active_user_id,
                    )
                    st.success(msg) if ok else st.error(msg)
            with b_del:
                if st.button("Delete Flight", disabled=not confirm_del):
                    ok, msg = execute_write(
                        "DELETE FROM Flights WHERE flight_id = %s;",
                        (pick_id,),
                        app_user_id=active_user_id,
                    )
                    st.success(msg) if ok else st.error(msg)

    st.markdown("#### Flights Table (Live Read)")
    st.dataframe(recent_flights, use_container_width=True, hide_index=True)

with tab_audit:
    st.subheader("Masked Crew View (`v_users_masked`) & Audit Logs")
    st.dataframe(fetch_df("SELECT * FROM v_users_masked LIMIT 30;"), use_container_width=True, hide_index=True)
    st.markdown("#### Recent `AssignmentAuditLogs`")
    st.dataframe(
        fetch_df(
            """
            SELECT audit_no, assignment_id, action, changed_by_user_id, changed_at_utc, reason
            FROM AssignmentAuditLogs
            ORDER BY audit_no DESC
            LIMIT 20;
            """
        ),
        use_container_width=True,
        hide_index=True,
    )

with tab_err:
    st.subheader("Live Database Error Handling Verification")
    x1, x2, x3 = st.columns(3)
    with x1:
        if st.button("Trigger Error 1062 (Duplicate)"):
            # UNIQUE (flight_number, departure_utc): re-insert an existing flight's number AND departure time
            ok, msg = execute_write(
                """
                INSERT INTO Flights (
                    flight_number, aircraft_type_id, departure_airport_code,
                    arrival_airport_code, departure_utc, arrival_utc, flight_status
                )
                SELECT flight_number, aircraft_type_id, departure_airport_code,
                       arrival_airport_code, departure_utc, arrival_utc, 'PLANNED'
                FROM Flights ORDER BY flight_id LIMIT 1;
                """
            )
            st.success(msg) if ok else st.error(msg)
    with x2:
        if st.button("Trigger Error 1451 (Parent FK Delete)"):
            sample = fetch_df("SELECT flight_id FROM CrewAssignments LIMIT 1;")
            fid = int(sample["flight_id"].iloc[0]) if not sample.empty else 1
            ok, msg = execute_write("DELETE FROM Flights WHERE flight_id = %s;", (fid,))
            st.success(msg) if ok else st.error(msg)
    with x3:
        if st.button("Trigger Error 1452 (Missing Child FK)"):
            ok, msg = execute_write(
                """
                INSERT INTO Flights (
                    flight_number, aircraft_type_id, departure_airport_code,
                    arrival_airport_code, departure_utc, arrival_utc, flight_status
                ) VALUES ('CL9999', 999999, 'IST', 'ESB', '2026-12-25 12:00:00', '2026-12-25 13:15:00', 'PLANNED');
                """
            )
            st.success(msg) if ok else st.error(msg)
