"""Generate sql/02_data_seed.sql for CrewLine (Squad 24, Lab 3).

The seed is built here, checked against the business rules in Python (rest, duty length,
30-day hours, certificates, leave, airport continuity, crew composition), and written as plain
SQL INSERT/UPDATE statements.  All times are relative to the day the script is run
(@d0 = UTC_DATE()), so the "next 72 h", "last 30 days" and "expiring in 30 days" views always
show meaningful rows, whatever day the seed is loaded.

Run:  python3 tools/generate_seed.py  ->  sql/02_data_seed.sql
"""
import math
import os
import random
from collections import Counter
from pathlib import Path

import bcrypt

random.seed(24)
OUT = Path(os.environ.get("CREWLINE_SEED_OUT") or Path(__file__).resolve().parent.parent / "sql" / "02_data_seed.sql")
# Block time of the New York return leg CL002 (10 h 10 min = 2 first officers).  Only a test overrides it
# (tests/generator_check.sh uses 600 min = 1 first officer, to check per-leg crew requirements).
CL002_BLOCK = int(os.environ.get("CREWLINE_CL002_BLOCK", "610"))
DEMO_PASSWORD = b"CrewLine2026!"
DAY = 1440

# ---------------------------------------------------------------------------------------------
# Reference data
# ---------------------------------------------------------------------------------------------
AIRPORTS = [  # code, name, city, IANA zone, UTC offset in December (hours)
    ("IST", "Istanbul Airport", "Istanbul", "Europe/Istanbul", 3),
    ("SAW", "Sabiha Gokcen International Airport", "Istanbul", "Europe/Istanbul", 3),
    ("ESB", "Ankara Esenboga Airport", "Ankara", "Europe/Istanbul", 3),
    ("ADB", "Izmir Adnan Menderes Airport", "Izmir", "Europe/Istanbul", 3),
    ("AYT", "Antalya Airport", "Antalya", "Europe/Istanbul", 3),
    ("LHR", "London Heathrow Airport", "London", "Europe/London", 0),
    ("FRA", "Frankfurt Airport", "Frankfurt", "Europe/Berlin", 1),
    ("DXB", "Dubai International Airport", "Dubai", "Asia/Dubai", 4),
    ("JFK", "John F. Kennedy International Airport", "New York", "America/New_York", -5),
    ("NRT", "Narita International Airport", "Tokyo", "Asia/Tokyo", 9),
]
TZ = {a[0]: a[4] for a in AIRPORTS}

AIRCRAFT = [  # id, model, class, seats, relief rest area
    (1, "Airbus A320neo", "NARROW_BODY", 180, False),
    (2, "Airbus A321neo", "NARROW_BODY", 220, False),
    (3, "Boeing 737-800", "NARROW_BODY", 189, False),
    (4, "Airbus A330-300", "WIDE_BODY", 289, True),
    (5, "Boeing 777-300ER", "WIDE_BODY", 349, True),
    (6, "Boeing 777F", "CARGO", 0, True),
]
AC = {a[0]: a for a in AIRCRAFT}
A320, A321, B738, A333, B77W, B77F = 1, 2, 3, 4, 5, 6

# ---------------------------------------------------------------------------------------------
# People
# ---------------------------------------------------------------------------------------------
FIRST = ["Ahmet", "Mehmet", "Mustafa", "Emre", "Burak", "Kerem", "Onur", "Serkan", "Tolga", "Hakan",
         "Cem", "Baris", "Okan", "Umut", "Volkan", "Deniz", "Arda", "Efe", "Kaan", "Mert", "Yusuf",
         "Ozan", "Sinan", "Levent", "Alper", "Ayse", "Fatma", "Zeynep", "Elif", "Merve", "Ece",
         "Gizem", "Selin", "Derya", "Esra", "Seda", "Buse", "Irem", "Ceren", "Pinar", "Nazli",
         "Tugba", "Ebru", "Asli", "Sevgi", "Melis", "Dilara", "Yasemin", "Busra", "Hande", "Ilknur",
         "Gamze", "Songul", "Canan", "Damla", "Ozge", "Sibel", "Nihan", "Berk", "Tuna", "Eren",
         "Can", "Ugur", "Goksel", "Taylan", "Erdem", "Sarp", "Batu", "Koray", "Nevin", "Lale"]
LAST = ["Yilmaz", "Kaya", "Demir", "Sahin", "Celik", "Yildiz", "Yildirim", "Ozturk", "Aydin",
        "Ozdemir", "Arslan", "Dogan", "Kilic", "Aslan", "Cetin", "Kara", "Koc", "Kurt", "Ozkan",
        "Simsek", "Polat", "Korkmaz", "Erdogan", "Aksoy", "Tekin", "Gunes", "Bulut", "Keskin",
        "Ucar", "Acar", "Tas", "Altun", "Erdem", "Kalkan", "Bozkurt", "Ates", "Karaca", "Sezer",
        "Tuncer", "Uysal", "Yaman", "Avci", "Oral", "Cakir", "Gul", "Tan", "Duman", "Ekinci"]
# Turkish display spelling for a few common letters (names are stored in UTF-8)
TR = {"Ayse": "Ayşe", "Ozturk": "Öztürk", "Ozdemir": "Özdemir", "Sahin": "Şahin", "Celik": "Çelik",
      "Yildiz": "Yıldız", "Yildirim": "Yıldırım", "Aydin": "Aydın", "Dogan": "Doğan", "Kilic": "Kılıç",
      "Cetin": "Çetin", "Koc": "Koç", "Ozkan": "Özkan", "Simsek": "Şimşek", "Erdogan": "Erdoğan",
      "Gunes": "Güneş", "Ucar": "Uçar", "Tas": "Taş", "Ates": "Ateş", "Cakir": "Çakır", "Gul": "Gül",
      "Baris": "Barış", "Ozan": "Ozan", "Irem": "İrem", "Pinar": "Pınar", "Nazli": "Nazlı",
      "Tugba": "Tuğba", "Asli": "Aslı", "Busra": "Büşra", "Ilknur": "İlknur", "Songul": "Songül",
      "Ozge": "Özge", "Ugur": "Uğur", "Goksel": "Göksel", "Umut": "Umut", "Ece": "Ece"}

used_names, used_ids = set(), set()


def tr(s):
    return TR.get(s, s)


def new_name():
    while True:
        f, l = random.choice(FIRST), random.choice(LAST)
        if (f, l) not in used_names:
            used_names.add((f, l))
            return f, l


def tckn():
    """A random, checksum-valid Turkish national id (TCKN)."""
    while True:
        d = [random.randint(1, 9)] + [random.randint(0, 9) for _ in range(8)]
        d10 = ((d[0] + d[2] + d[4] + d[6] + d[8]) * 7 - (d[1] + d[3] + d[5] + d[7])) % 10
        d11 = (sum(d) + d10) % 10
        s = "".join(map(str, d + [d10, d11]))
        if s not in used_ids:
            used_ids.add(s)
            return s


class User:
    def __init__(self, uid, first, last, app_role, crew_role=None, base=None, status=None,
                 ratings=(), national=True):
        self.id, self.first, self.last = uid, first, last
        self.app_role, self.crew_role, self.base, self.status = app_role, crew_role, base, status
        self.ratings = set(ratings)
        self.national_id = tckn() if national else None
        self.email = f"{first.lower()}.{last.lower()}@crewline.example"
        self.seniority = None
        self.deactivated_days_ago = None
        self.duties = []          # (start, end_eff, last_arrival_airport, long_haul_tz)
        self.legs = []            # (dep, minutes) for 30-day hours (actual if known)
        self.last_airport = base
        self.blocked = []         # (from_min, to_min) not available (sick, leave, ...)
        self.no_future = False    # keep free of future rosters (demo candidates)
        self.allow_positioning = False
        self.stranded = False     # skipped the last leg(s) of a trip: positioned to the next trip
        self.certs = []           # Cert objects

    @property
    def name(self):
        return f"{tr(self.first)} {tr(self.last)}"

    @property
    def is_pilot(self):
        return self.crew_role in ("CAPTAIN", "FIRST_OFFICER")


users = []


def add_user(*a, **k):
    u = User(len(users) + 1, *a, **k)
    users.append(u)
    return u


# -- office staff (not crew: national id empty, no base) --------------------------------------
sched1 = add_user("Elif", "Yildiz", "SCHEDULER", national=False)
sched2 = add_user("Burak", "Sahin", "SCHEDULER", national=False)
officer1 = add_user("Selin", "Arslan", "OFFICER", national=False)
officer2 = add_user("Murat", "Koc", "OFFICER", national=False)
auditor = add_user("Zeynep", "Demir", "AUDITOR", national=False)
admin = add_user("Can", "Ozturk", "ADMIN", national=False)
ops = add_user("Ahmet", "Kaya", "OPERATIONS", national=False)
for u in users:
    used_names.add((u.first, u.last))


def crew(role, base, ratings=(), n=1, status="ACTIVE"):
    out = []
    for _ in range(n):
        f, l = new_name()
        out.append(add_user(f, l, "CREW", role, base, status, ratings))
    return out


# IST base
wide_caps = crew("CAPTAIN", "IST", {A333, B77W}, 4) + crew("CAPTAIN", "IST", {B77W, B77F}, 2)
narrow_caps = crew("CAPTAIN", "IST", {A320, A321}, 6)
wide_fos = crew("FIRST_OFFICER", "IST", {A333, B77W}, 7) + crew("FIRST_OFFICER", "IST", {B77W, B77F}, 2)
narrow_fos = crew("FIRST_OFFICER", "IST", {A320, A321}, 6)
hccs = crew("HEAD_CABIN_CHIEF", "IST", n=3)
chiefs_ist = crew("CABIN_CHIEF", "IST", n=4)
seniors = crew("SENIOR_CABIN", "IST", n=8)
cc_ist = crew("CABIN_CREW", "IST", n=14)
# SAW base (Boeing 737-800)
saw_caps = crew("CAPTAIN", "SAW", {B738}, 3)
saw_fos = crew("FIRST_OFFICER", "SAW", {B738}, 2) + crew("FIRST_OFFICER", "SAW", {B738, A321}, 1)
chiefs_saw = crew("CABIN_CHIEF", "SAW", n=2)
cc_saw = crew("CABIN_CREW", "SAW", n=6)
# two former employees (KVKK Art. 7 retention demo)
leaver_old = crew("CABIN_CREW", "IST", status="UNAVAILABLE")[0]
leaver_old.deactivated_days_ago = 1300
leaver_new = crew("FIRST_OFFICER", "IST", {A320, A321}, status="UNAVAILABLE")[0]
leaver_new.deactivated_days_ago = 200

# seniority: 1 = most senior, per role and base
for role in ("CAPTAIN", "FIRST_OFFICER", "HEAD_CABIN_CHIEF", "CABIN_CHIEF", "SENIOR_CABIN", "CABIN_CREW"):
    for base in ("IST", "SAW"):
        group = [u for u in users if u.crew_role == role and u.base == base]
        for i, u in enumerate(group, 1):
            u.seniority = i

# ---- named demo roles --------------------------------------------------------------------------
heavy_cap = wide_caps[0]          # ~95 h in the last 30 days -> BR-05 rejection demo
heavy_cap.no_future = True
spare_wide_cap = wide_caps[3]     # free for the live assignment demo on the JFK flight
spare_wide_cap.no_future = True
leave_cap = narrow_caps[5]        # approved leave days +3..+7 -> trigger rejection demo
race_cap = narrow_caps[4]         # free on day +6 -> two-scheduler race demo
race_cap.no_future = True
expired_tr_cap = narrow_caps[3]   # A320neo type rating expired 5 days ago (freeze demo)
frozen_fo = narrow_fos[5]         # A321neo type rating frozen by an officer
expiring_fo = wide_fos[6]         # medical expires in ~12 days (EXPIRING_30D)
renewed_fo = wide_fos[5]          # medical renewed today by an officer
sick_fo = saw_fos[1]              # reports sick now; released from day +1, replaced from standby
sick_cc = cc_ist[13]              # reports sick now; released from day +2, NOT replaced
past_sick_cc = cc_ist[12]         # was sick days -12..-10 (released and replaced then)
expired_med_cc = cc_ist[11]       # medical expired 3 days ago (freeze -> UNAVAILABLE demo)
positioning_fo = saw_fos[2]       # SAW-based, also rated A321neo, positioned to IST once
positioning_fo.allow_positioning = True
crm_expiring_cc = cc_ist[10]
expired_sim_cap = narrow_caps[2]  # A321neo simulator check expired 2 days ago (BR-03 rejection demo)
rest_demo_fo = narrow_fos[2]      # ends a duty on day +3 at 12:50 -> 9 h 59 min vs 10 h 00 min rest demo
rng_sim = random.Random(99)       # separate generator: extra simulator rows do not shift the rest of the seed

standby_ist = [wide_caps[2], narrow_fos[4], seniors[7], cc_ist[9], cc_ist[8]]
standby_saw = [saw_fos[0], cc_saw[5]]
for u in standby_ist + standby_saw:
    u.status = "STANDBY"
replacement_fo = saw_fos[0]       # the standby FO who replaces sick_fo on day +1

# ---------------------------------------------------------------------------------------------
# Certificates
# ---------------------------------------------------------------------------------------------
class Cert:
    def __init__(self, user, ctype, aircraft=None, issued_expr=None, issued_days_ago=None, frozen_now=False):
        self.user, self.ctype, self.aircraft = user, ctype, aircraft
        self.issued_days_ago = issued_days_ago
        self.issued_expr = issued_expr or f"@d0 - INTERVAL {issued_days_ago} DAY"
        self.frozen_now = frozen_now
        self.renew_to_days_ago = None
        user.certs.append(self)


VALIDITY = {"MEDICAL": 6, "TYPE_RATING": 6, "SIMULATOR": 6, "INSTRUMENT": 12, "CRM": 12,
            "DANGEROUS_GOODS": 24, "LANGUAGE": 60, "MCC": None}


def expiry_day(c):
    """Approximate expiry as a day offset from today (None = lifetime)."""
    months = VALIDITY[c.ctype]
    if months is None:
        return None
    if c.issued_days_ago is not None:
        return -c.issued_days_ago + round(months * 30.44)
    return c.exp_day  # set explicitly for special cases


def special(user, ctype, aircraft, months_back, extra_days, exp_day):
    sign = "-" if extra_days >= 0 else "+"
    c = Cert(user, ctype, aircraft,
             issued_expr=f"@d0 - INTERVAL {months_back} MONTH {sign} INTERVAL {abs(extra_days)} DAY")
    c.exp_day = exp_day
    c.issued_day = exp_day - round(VALIDITY[ctype] * 30.44)
    return c


for u in users:
    if u.app_role != "CREW" or u.deactivated_days_ago:
        continue
    if u is expired_med_cc:
        special(u, "MEDICAL", None, 6, 3, -3)
    elif u is expiring_fo:
        special(u, "MEDICAL", None, 6, -12, 12)
    else:
        c = Cert(u, "MEDICAL", issued_days_ago=random.randint(30, 140))
        if u is renewed_fo:
            c.issued_days_ago = 150  # renewed below
            c.issued_expr = "@d0 - INTERVAL 150 DAY"
            c.renew_to_days_ago = 1
    if u.is_pilot:
        for ac in sorted(u.ratings):
            if u is expired_tr_cap and ac == A320:
                special(u, "TYPE_RATING", ac, 6, 5, -5)
            else:
                c = Cert(u, "TYPE_RATING", ac, issued_days_ago=random.randint(30, 140))
                if u is frozen_fo and ac == A321:
                    c.frozen_now = True
        Cert(u, "SIMULATOR", sorted(u.ratings)[0], issued_days_ago=random.randint(30, 140))
        for ac in sorted(u.ratings)[1:]:            # a simulator check for every rated aircraft type
            if u is expired_sim_cap and ac == A321:
                special(u, "SIMULATOR", ac, 6, 2, -2)
            else:
                Cert(u, "SIMULATOR", ac, issued_days_ago=rng_sim.randint(30, 140))
        Cert(u, "INSTRUMENT", issued_days_ago=random.randint(30, 300))
        Cert(u, "LANGUAGE", issued_days_ago=random.randint(100, 1500))
        Cert(u, "MCC", issued_days_ago=random.randint(1500, 4000))
    else:
        if u is crm_expiring_cc:
            special(u, "CRM", None, 12, -20, 20)
        else:
            Cert(u, "CRM", issued_days_ago=random.randint(30, 300))
        Cert(u, "DANGEROUS_GOODS", issued_days_ago=random.randint(30, 600))


def issued_day(c):
    return -c.issued_days_ago if c.issued_days_ago is not None else c.issued_day


def cert_ok(u, ctype, day, aircraft=None):
    """Valid on that day: issued on or before it, not expired by landing, not frozen (future)."""
    for c in u.certs:
        if c.ctype == ctype and (aircraft is None or c.aircraft == aircraft):
            if c.frozen_now and day >= 0:
                return False
            if issued_day(c) > day:
                return False
            e = expiry_day(c)
            return e is None or e >= day + 1
    return False


REQUIRED = {"pilot": ["MEDICAL", "TYPE_RATING", "SIMULATOR", "INSTRUMENT", "LANGUAGE", "MCC"],
            "cabin": ["MEDICAL", "CRM", "DANGEROUS_GOODS"]}


# ---------------------------------------------------------------------------------------------
# Flights: trips -> duties -> legs.  A trip starts and ends at the crew base.
# ---------------------------------------------------------------------------------------------
def t(day, hhmm):
    h, m = map(int, hhmm.split(":"))
    return day * DAY + h * 60 + m


flights = []   # dicts
trips = []


def leg(no, dep_ap, arr_ap, day, hhmm, block):
    f = dict(id=len(flights) + 1, no=no, dep_ap=dep_ap, arr_ap=arr_ap, dep=t(day, hhmm), block=block)
    f["arr"] = f["dep"] + block
    flights.append(f)
    return f


def trip(base, ac, *duties, fill="all", status=None, label=""):
    tr_ = dict(base=base, ac=ac, duties=[list(d) for d in duties], fill=fill, status=status, label=label,
               crew=[], released=[], legs_of={}, pos=set())
    for d in tr_["duties"]:
        for f in d:
            f["ac"] = ac
            f["trip"] = tr_
    trips.append(tr_)
    return tr_


def rt(no, base, out_ap, day, hhmm, block_out, block_back, turn=55):
    a = leg(f"CL{no}", base, out_ap, day, hhmm, block_out)
    b_dep = a["arr"] + turn
    b = leg(f"CL{no + 1}", out_ap, base, b_dep // DAY, f"{(b_dep % DAY) // 60:02d}:{b_dep % 60:02d}", block_back)
    return [a, b]


# ---- past 28 days ----------------------------------------------------------------------------
T_jfk1 = trip("IST", B77W, [leg("CL001", "IST", "JFK", -26, "10:00", 660)], [leg("CL002", "JFK", "IST", -24, "00:30", CL002_BLOCK)], label="JFK")
trip("IST", A320, rt(2140, "IST", "ESB", -21, "05:30", 65, 70))
T_nrt1 = trip("IST", B77W, [leg("CL052", "IST", "NRT", -20, "11:00", 765)], [leg("CL053", "NRT", "IST", -17, "02:00", 810)], label="NRT")
trip("IST", A321, rt(2310, "IST", "ADB", -18, "06:00", 70, 75))
trip("SAW", B738, rt(3120, "SAW", "ADB", -17, "06:00", 65, 70))
trip("IST", A320, rt(2420, "IST", "AYT", -16, "07:00", 80, 85))
trip("IST", A333, [leg("CL760", "IST", "DXB", -15, "09:00", 270)], [leg("CL761", "DXB", "IST", -14, "14:00", 285)], label="DXB")
T_fra1 = trip("IST", A321, rt(1520, "IST", "FRA", -13, "05:00", 195, 185, turn=60))
T_jfk2 = trip("IST", B77W, [leg("CL001", "IST", "JFK", -12, "10:00", 660)], [leg("CL002", "JFK", "IST", -10, "00:30", CL002_BLOCK)], label="JFK")
trip("IST", B77F, rt(8810, "IST", "FRA", -11, "22:00", 195, 190, turn=75), label="cargo")
T_lhr1 = trip("IST", A320, [leg("CL1980", "IST", "LHR", -10, "06:30", 240)], [leg("CL1981", "LHR", "IST", -9, "08:00", 225)], label="LHR")
trip("IST", A320, rt(2140, "IST", "ESB", -9, "05:30", 65, 70))
trip("SAW", B738, rt(3240, "SAW", "AYT", -8, "07:30", 80, 80))
T_nrt2 = trip("IST", B77W, [leg("CL052", "IST", "NRT", -6, "11:00", 765)], [leg("CL053", "NRT", "IST", -3, "02:00", 810)], label="NRT")
trip("IST", A321, rt(2310, "IST", "ADB", -4, "15:00", 70, 75))
trip("IST", A320, rt(2140, "IST", "ESB", -3, "13:00", 65, 70))
trip("IST", A321, rt(1520, "IST", "FRA", -2, "05:00", 195, 185, turn=60))
trip("SAW", B738, rt(3120, "SAW", "ADB", -1, "12:00", 65, 70))
# ---- next 7 days -----------------------------------------------------------------------------
F_esb1 = trip("IST", A320, rt(2140, "IST", "ESB", 1, "05:30", 65, 70), status="CONFIRMED")
F_saw1 = trip("SAW", B738, rt(3120, "SAW", "ADB", 1, "06:00", 65, 70), status="CONFIRMED")
F_adb2 = trip("IST", A321, rt(2310, "IST", "ADB", 2, "06:00", 70, 75), status="CONFIRMED")
F_cargo = trip("IST", B77F, rt(8810, "IST", "FRA", 2, "22:00", 195, 190, turn=75), status="CONFIRMED", label="cargo")
F_cancel = trip("IST", A320, rt(2420, "IST", "AYT", 2, "07:00", 80, 85), fill="none", status="CANCELLED")
F_fra3 = trip("IST", A321, rt(1520, "IST", "FRA", 3, "05:00", 195, 185, turn=60), status="PLANNED")
F_jfk3 = trip("IST", B77W, [leg("CL001", "IST", "JFK", 3, "10:00", 660)], [leg("CL002", "JFK", "IST", 5, "00:30", CL002_BLOCK)],
              fill="partial", status="PLANNED", label="JFK")
F_lhr4 = trip("IST", A320, [leg("CL1980", "IST", "LHR", 4, "06:30", 240)], [leg("CL1981", "LHR", "IST", 5, "08:00", 225)], status="PLANNED", label="LHR")
F_dxb4 = trip("IST", A333, [leg("CL760", "IST", "DXB", 4, "09:00", 270)], [leg("CL761", "DXB", "IST", 5, "14:00", 285)], status="PLANNED", label="DXB")
F_saw5 = trip("SAW", B738, rt(3240, "SAW", "AYT", 5, "07:30", 80, 80), fill="none", status="PLANNED")
F_esb6 = trip("IST", A320, rt(2140, "IST", "ESB", 6, "05:30", 65, 70), fill="none", status="PLANNED")
F_adb6 = trip("IST", A321, rt(2310, "IST", "ADB", 6, "06:00", 70, 75), fill="none", status="PLANNED")
# two open night flights for the BR-04 boundary demo: the FRA crew of day +3 ends duty at 12:50 UTC
F_rest_fail = trip("IST", A320, [leg("CL2150", "IST", "ESB", 3, "23:49", 65)], fill="none", status="PLANNED")   # duty 22:49 -> 9 h 59 min rest
F_rest_ok = trip("IST", A321, [leg("CL2350", "IST", "ADB", 3, "23:50", 70)], fill="none", status="PLANNED")     # duty 22:50 -> 10 h 00 min rest

trips.sort(key=lambda tr_: tr_["duties"][0][0]["dep"])

# ---- actual block times for past flights (with delay propagation inside a duty) ---------------
for tr_ in trips:
    for d in tr_["duties"]:
        prev_in = None
        for f in d:
            if f["dep"] >= 0:
                f["act_out"] = f["act_in"] = None
                continue
            r = random.random()
            own = 0 if r < .35 else random.randint(1, 14) if r < .8 else random.randint(15, 34) if r < .95 else random.randint(40, 75)
            out = f["dep"] + own
            if prev_in is not None:
                out = max(out, prev_in + 35)          # a late inbound delays the next leg
            f["act_out"] = out
            f["act_in"] = out + f["block"] + random.randint(-8, 9)
            prev_in = f["act_in"]
# a few weather/ATC delays on chosen flights make the delay analysis interesting
for tr_ in trips:
    if tr_["label"] == "LHR" and tr_["duties"][0][0]["dep"] < 0:
        f = tr_["duties"][0][0]
        f["act_out"] = f["dep"] + 52
        f["act_in"] = f["act_out"] + f["block"] + 6


ROLE_ORDER = ["CAPTAIN", "FIRST_OFFICER", "CABIN_CHIEF", "HEAD_CABIN_CHIEF", "SENIOR_CABIN", "CABIN_CREW"]


def req_slots(ac_id, block):
    _, _, cls, seats, _ = AC[ac_id]
    fo = 1 if block <= 600 else 2 if block <= 900 else 3
    slots = ["CAPTAIN"] + ["FIRST_OFFICER"] * fo
    if cls == "CARGO":
        return slots
    total = max(math.ceil(seats / 50), 4 if cls == "WIDE_BODY" else 1)
    if cls == "NARROW_BODY":
        return slots + ["CABIN_CHIEF"] + ["CABIN_CREW"] * (total - 1)
    return slots + ["HEAD_CABIN_CHIEF"] + ["SENIOR_CABIN"] * 3 + ["CABIN_CREW"] * (total - 4)


def duty_window(d):
    start = d[0]["dep"] - 60
    end = d[-1]["arr"] + 30
    eff_end = max(end, max((f["act_in"] or f["arr"]) for f in d))
    long_haul = any(abs(TZ[f["dep_ap"]] - TZ[f["arr_ap"]]) > 4 for f in d)
    return start, end, eff_end, long_haul


def hours_30d(u, dep):
    return sum(m for (d0, m) in u.legs if dep - 30 * DAY <= d0 < dep)


def eligible(u, tr_, role, forced=False):
    first = tr_["duties"][0][0]
    if u.crew_role != role or u.app_role != "CREW" or u.deactivated_days_ago:
        return False
    if getattr(u, "locked", False) and not forced:
        return False
    if u.base != tr_["base"] and not (forced and u.allow_positioning):
        return False
    ac = tr_["ac"]
    if u.is_pilot and ac not in u.ratings:
        return False
    start_day = first["dep"] // DAY
    if start_day >= 0 and (u.no_future or u.status == "STANDBY") and not forced:
        return False
    if u in tr_["crew"]:
        return False
    last = tr_["duties"][-1][-1]
    for (a, b) in ([] if forced else u.blocked):
        if a < last["arr"] + 30 and b > first["dep"] - 60:
            return False
    for f in [f for d in tr_["duties"] for f in d]:
        day = f["dep"] // DAY
        for ctype in REQUIRED["pilot" if u.is_pilot else "cabin"]:
            if not cert_ok(u, ctype, day, ac if ctype in ("TYPE_RATING", "SIMULATOR") else None):
                return False
    # rest (BR-04, 10 h between duties; BR-11, 24 h after a time-zone change over 4 h)
    t_start, _, _, _ = duty_window(tr_["duties"][0])
    for (s, e_eff, last_ap, lh) in u.duties:
        if s < t_start:
            need = 24 * 60 if lh else 10 * 60
            if t_start - e_eff < need:
                return False
        else:
            return False   # rosters are built in time order; anything later would overlap
    # airport continuity (BR-06)
    if u.last_airport not in (None, first["dep_ap"]) and not (forced and u.allow_positioning) and not u.stranded:
        return False
    # 100 h in 30 days (BR-05), with a safety margin except for the heavy captain
    if u.is_pilot:
        earlier = []
        for f in [f for d in tr_["duties"] for f in d]:
            minutes = (f["act_in"] - f["act_out"]) if f.get("act_out") is not None else f["block"]
            limit = 6000 if u is heavy_cap else 5600
            same_trip = sum(m for (d0, m) in earlier if f["dep"] - 30 * DAY <= d0)
            if hours_30d(u, f["dep"]) + same_trip + minutes > limit:
                return False
            earlier.append((f["dep"], minutes))
    return True


def all_legs(tr_):
    return [f for d in tr_["duties"] for f in d]


def legs_for(tr_, u):
    """The legs of a trip that this crew member flies (all of them unless BR-01/02 need fewer on a leg)."""
    return tr_["legs_of"].get(u.id, all_legs(tr_))


def flown_duties(tr_, legs):
    return [[f for f in d if f in legs] for d in tr_["duties"] if any(f in legs for f in d)]


def book(u, tr_, legs=None):
    legs = all_legs(tr_) if legs is None else legs
    if legs != all_legs(tr_):
        tr_["legs_of"][u.id] = legs
    if u.stranded:                         # ended the previous trip away from home: positioned to this one
        tr_["pos"].add(u.id)
        u.stranded = False
    tr_["crew"].append(u)
    for d in flown_duties(tr_, legs):
        s, _, e_eff, lh = duty_window(d)
        u.duties.append((s, e_eff, d[-1]["arr_ap"], lh))
        for f in d:
            minutes = (f["act_in"] - f["act_out"]) if f.get("act_out") is not None else f["block"]
            u.legs.append((f["dep"], minutes))
    u.last_airport = legs[-1]["arr_ap"]
    u.stranded = legs[-1] is not all_legs(tr_)[-1] and u.last_airport != u.base


def unbook(u, tr_):
    legs = legs_for(tr_, u)
    tr_["crew"].remove(u)
    tr_["released"].append(u)
    del u.duties[-len(flown_duties(tr_, legs)):]
    del u.legs[-len(legs):]
    u.last_airport = u.duties[-1][2] if u.duties else u.base
    u.stranded = False


def load(u):
    return sum(m for (_, m) in u.legs) + random.random()


# blocks: sickness in the past, approved leave in the future
past_sick_cc.blocked.append((t(-12, "06:10"), t(-10, "09:00")))
leave_cap.blocked.append((t(3, "00:00"), t(8, "00:00")))

FORCED = {id(T_jfk1): [heavy_cap], id(T_nrt1): [heavy_cap], id(T_jfk2): [heavy_cap], id(T_nrt2): [heavy_cap],
          id(T_fra1): [positioning_fo], id(T_lhr1): [past_sick_cc],
          id(F_saw1): [sick_fo], id(F_adb2): [sick_cc], id(F_fra3): [rest_demo_fo]}
pool = [u for u in users if u.app_role == "CREW"]

for tr_ in trips:
    if tr_["fill"] == "none":
        continue
    # BR-01/02 per leg: the trip needs, per role, the largest number any of its legs needs; the n-th
    # member of a role flies only the legs that need at least n of that role.
    leg_need = {id(f): Counter(req_slots(tr_["ac"], f["block"])) for f in all_legs(tr_)}
    trip_need = Counter()
    for need in leg_need.values():
        trip_need |= need
    slots = [role for role in ROLE_ORDER for _ in range(trip_need[role])]

    def slot_legs(role):
        n = sum(1 for x in tr_["crew"] if x.crew_role == role)      # members of this role already booked
        return [f for f in all_legs(tr_) if leg_need[id(f)][role] > n]
    forced = FORCED.get(id(tr_), [])
    if tr_ is F_jfk3:                      # leave a captain and one first officer open
        slots.remove("CAPTAIN")
        slots.remove("FIRST_OFFICER")
    for u in forced:
        assert eligible(u, tr_, u.crew_role, forced=True), (u.name, tr_["duties"][0][0]["no"])
        slots.remove(u.crew_role)
        book(u, tr_, slot_legs(u.crew_role))
        if u is positioning_fo or u is rest_demo_fo:
            u.locked = True
    for role in slots:
        cands = [u for u in pool if eligible(u, tr_, role)]
        assert cands, f"no {role} for {tr_['duties'][0][0]['no']} day {tr_['duties'][0][0]['dep'] // DAY}"
        book(min(cands, key=load), tr_, slot_legs(role))
    # sickness: release and (maybe) replace inside the time-ordered loop
    if tr_ is T_lhr1:                    # day -12: sick, released and replaced the same morning
        unbook(past_sick_cc, tr_)
        cands = [u for u in pool if eligible(u, tr_, "CABIN_CREW")]
        past_replacement = min(cands, key=load)
        book(past_replacement, tr_, legs_for(tr_, past_sick_cc))
        tr_["replacement"] = (past_replacement, past_sick_cc)
    if tr_ is F_saw1:                    # now: sick FO replaced by the SAW standby FO
        unbook(sick_fo, tr_)
        assert eligible(replacement_fo, tr_, "FIRST_OFFICER", forced=True)
        book(replacement_fo, tr_, legs_for(tr_, sick_fo))
        tr_["replacement"] = (replacement_fo, sick_fo)
    if tr_ is F_adb2:                    # now: sick cabin crew released, not replaced
        unbook(sick_cc, tr_)

# ---------------------------------------------------------------------------------------------
# Build rows
# ---------------------------------------------------------------------------------------------
def ts(m):
    day, rem = divmod(m, DAY)
    hh, mm = divmod(rem, 60)
    if day == 0:
        d = "@d0"
    elif day < 0:
        d = f"@d0 - INTERVAL {-day} DAY"
    else:
        d = f"@d0 + INTERVAL {day} DAY"
    return f"TIMESTAMP({d}, '{hh:02d}:{mm:02d}')"


def q(s):
    return "NULL" if s is None else "'" + str(s).replace("'", "''") + "'"


duties, assignments, events = [], [], []   # events: (time, order, kind, payload)


def flight_status(f, tr_):
    if f["dep"] < 0:
        return "COMPLETED"
    return tr_["status"] or "PLANNED"


for f in flights:
    f["status"] = flight_status(f, f["trip"])

duty_id = assign_id = 0
for tr_ in trips:
    first_day = tr_["duties"][0][0]["dep"] // DAY
    publish = t(min(first_day - 14, -3) if first_day < 0 else first_day - 9, "09:00")
    everyone = tr_["crew"] + tr_["released"]
    rep = tr_.get("replacement")
    for u in everyone:
        is_replacement = rep is not None and u is rep[0]
        my_legs = legs_for(tr_, u)
        for di, d in enumerate(tr_["duties"]):
            d = [f for f in d if f in my_legs]
            if not d:
                continue
            s, e, _, _ = duty_window(d)
            duty_id += 1
            aug = (e - s) > 840
            dstat = "COMPLETED" if d[0]["dep"] < 0 else "PLANNED"
            if tr_["status"] == "CANCELLED":
                dstat = "CANCELLED"
            duties.append(dict(id=duty_id, user=u, start=s, end=e, status=dstat, aug=aug,
                               released=u in tr_["released"]))
            for f in d:
                assign_id += 1
                pos = ((u is positioning_fo and tr_ is T_fra1 and f is d[0] and di == 0)
                       or (u.id in tr_["pos"] and f is my_legs[0]))
                if f["dep"] < 0:
                    status = "CONFIRMED"
                elif f["status"] == "CONFIRMED":
                    status = "CONFIRMED"
                else:
                    status = "ASSIGNED"
                a = dict(id=assign_id, user=u, flight=f, duty=duty_id, status=status, pos=pos)
                assignments.append(a)
                if is_replacement:
                    continue  # inserted by the replacement event below
                when = publish
                a["time"] = when
                ins_status = "CONFIRMED" if f["dep"] < 0 else "ASSIGNED"
                a["ins_status"] = ins_status
                events.append((when, 0, "assign", a, "Monthly roster publication" if f["dep"] < 0
                               else "Weekly roster publication"))
                if f["dep"] >= 0 and status == "CONFIRMED" and u not in tr_["released"]:
                    events.append((t(-1, "16:00"), 1, "confirm", a, "Roster confirmed by scheduler"))

# past release + replacement (day -12) and the release/replacement happening now
for a in assignments:
    tr_ = a["flight"]["trip"]
    rep = tr_.get("replacement")
    if tr_ is T_lhr1 and a["user"] is past_sick_cc:
        events.append((t(-12, "06:40"), 2, "release", a, "Crew member unavailable"))
    if tr_ is T_lhr1 and rep and a["user"] is rep[0]:
        a["time"] = t(-12, "07:25")
        a["ins_status"] = "CONFIRMED"
        events.append((t(-12, "07:25"), 3, "assign", a, "Replacement for unavailable crew member"))
events.sort(key=lambda e: (e[0], e[1], e[3]["id"]))

now_events = []
for a in assignments:
    tr_ = a["flight"]["trip"]
    if tr_ in (F_saw1, F_adb2) and a["user"] in tr_["released"]:
        now_events.append(("release", a, "Crew member unavailable"))
for a in assignments:
    tr_ = a["flight"]["trip"]
    if tr_ is F_saw1 and a["user"] is replacement_fo:
        a["ins_status"] = "CONFIRMED"
        now_events.append(("assign", a, "Replacement for unavailable crew member"))

# ---------------------------------------------------------------------------------------------
# Python-side verification of the rules the database does not check by itself
# ---------------------------------------------------------------------------------------------
def verify():
    by_user = {}
    for a in assignments:
        if a["user"] in a["flight"]["trip"]["released"]:
            continue
        by_user.setdefault(a["user"].id, []).append(a)
    worst_hours = {}
    for uid, rows in by_user.items():
        rows.sort(key=lambda a: a["flight"]["dep"])
        u = rows[0]["user"]
        for p, n in zip(rows, rows[1:]):
            fp, fn = p["flight"], n["flight"]
            assert fn["dep"] >= fp["arr"], ("overlap", u.name)
            assert fp["arr_ap"] == fn["dep_ap"] or n["pos"], ("continuity", u.name, fp["no"], fn["no"])
            if p["duty"] != n["duty"]:
                dp = next(d for d in duties if d["id"] == p["duty"])
                dn = next(d for d in duties if d["id"] == n["duty"])
                prev_end = max(dp["end"], fp["act_in"] or fp["arr"])
                lh = abs(TZ[fp["dep_ap"]] - TZ[fp["arr_ap"]]) > 4
                need = 1440 if lh else 600
                assert dn["start"] - prev_end >= need, ("rest", u.name, fp["no"], fn["no"], dn["start"] - prev_end)
        if u.is_pilot:
            for a in rows:
                f = a["flight"]
                w = sum(((x["flight"]["act_in"] - x["flight"]["act_out"]) if x["flight"].get("act_out") is not None
                         else x["flight"]["block"])
                        for x in rows if f["dep"] - 30 * DAY <= x["flight"]["dep"] <= f["dep"])
                worst_hours[u.name] = max(worst_hours.get(u.name, 0), w / 60)
                assert w <= 6000, ("BR-05", u.name, w / 60)
    # BR-01/02 per leg: never more than required; exactly as required on fully crewed trips
    from collections import Counter
    for f in flights:
        need = Counter(req_slots(f["ac"], f["block"]))
        have = Counter(a["user"].crew_role for a in assignments
                       if a["flight"] is f and a["user"] not in f["trip"]["released"])
        for role in set(need) | set(have):
            assert have[role] <= need[role], ("over-crewed", f["no"], f["dep"] // DAY, role, have[role], need[role])
            unreplaced = f["trip"]["released"] and not f["trip"].get("replacement")   # sick, not yet replaced
            if f["trip"]["fill"] == "all" and f["status"] != "CANCELLED" and not unreplaced:
                assert have[role] == need[role], ("under-crewed", f["no"], role)
    # BR-03: every required certificate issued on or before the flight and valid until it lands
    for a in assignments:
        u, f = a["user"], a["flight"]
        if u in f["trip"]["released"]:
            continue
        for ctype in REQUIRED["pilot" if u.is_pilot else "cabin"]:
            assert cert_ok(u, ctype, f["dep"] // DAY, f["ac"] if ctype in ("TYPE_RATING", "SIMULATOR") else None), \
                ("certificate", u.name, ctype, f["no"])
    for d in duties:
        assert d["end"] > d["start"]
        if d["end"] - d["start"] > 840:
            assert d["aug"]
    return worst_hours


worst = verify()

# ---------------------------------------------------------------------------------------------
# Write SQL
# ---------------------------------------------------------------------------------------------
L = []
w = L.append
w("""-- =============================================================================
--  CrewLine: Enterprise Airline Crew Scheduling & Compliance Management System
--  02_data_seed.sql  -  Seed data (Lab 3 final)          Squad 24 / Database Systems I
--  Author: Aras Ali Aydin (AI Developer)
--
--  RUN ORDER: 01_schema_ddl.sql -> 01b_roles_grants.sql -> 02_data_seed.sql
--             -> 03_business_queries.sql -> 04_concurrency_control.sql
--  Run it on a freshly created database (01_schema_ddl.sql drops and re-creates `crewline`).
--  MySQL Workbench: File > Open SQL Script > Execute all (lightning bolt).
--
--  WHAT IS IN IT
--    * One fictional airline ("CL" flight numbers), bases IST and SAW, 10 airports, 6 aircraft
--      types, 7 office users and %d crew members, 2 former employees.
--    * %d flights over the last 28 days and the next 7 days, with actual block times for every
--      flight already flown, %d duty periods, %d crew assignments and an audit row for every
--      roster change.
--    * Every roster obeys the business rules: crew size per aircraft (BR-01/02), valid medical
--      and type rating (BR-03), 10 h rest between duties and 24 h after a time-zone change
--      over 4 h (BR-04/BR-11), at most 100 flight hours in 30 days (BR-05), airport continuity
--      (BR-06), duty <= 14 h unless augmented on an aircraft with a rest area (BR-13).
--      The rosters were generated and checked by tools/generate_seed.py.
--
--  TIMES ARE RELATIVE TO TODAY.  @d0 = today's date in UTC; "TIMESTAMP(@d0 - INTERVAL 3 DAY,
--  '06:30')" means three days ago at 06:30 UTC.  So the views about "the last 30 days", "the
--  next 72 hours" or "expiring in 30 days" always show data, whichever day the seed is loaded.
--
--  RULES OF THE DDL THAT THE SEED FOLLOWS (see the DD report, section 6)
--    * CertificateTypes and DocumentSequences are filled by the DDL, not here.
--    * @app_user_id names the actor before every write: an OFFICER for certificates
--      (trg_cal_bi), a SCHEDULER for roster changes (trg_aal_bi), Operations for status changes.
--    * The certificate audit trail and the gapless audit numbers are written by the triggers.
--
--  DEMO ACCOUNTS: every user has the password  CrewLine2026!  (stored as a bcrypt hash).
--    Scheduler elif.yildiz@crewline.example     Officer  selin.arslan@crewline.example
--    Auditor   zeynep.demir@crewline.example    Admin    can.ozturk@crewline.example
--    Ops       ahmet.kaya@crewline.example
--
--  EDGE CASES PLACED ON PURPOSE (used by 03_business_queries.sql and the live demo)
%s
-- =============================================================================
""" % (len([u for u in users if u.app_role == 'CREW' and not u.deactivated_days_ago]),
       len(flights), len(duties), len(assignments), "\n".join("--    * " + s for s in [
           f"{heavy_cap.name} (captain, IST) has about {worst.get(heavy_cap.name, 0):.0f} flight hours in the last 30 days:"
           " one more long-haul flight breaks BR-05.",
           f"{sick_fo.name} (FO, SAW) reports sick now: released from CL3120/3121 tomorrow and replaced by standby {replacement_fo.name}.",
           f"{sick_cc.name} (cabin crew, IST) reports sick now: released from CL2310/2311 on day +2, not yet replaced (v_unreplaced_released).",
           f"{past_sick_cc.name} was sick on days -12..-10: released from the London trip and replaced the same morning.",
           f"{expired_tr_cap.name}: A320neo type rating expired 5 days ago, not yet frozen (CALL sp_freeze_expired_certificates()).",
           f"{expired_med_cc.name}: medical expired 3 days ago -> the freeze job also makes her/him UNAVAILABLE.",
           f"{frozen_fo.name}: A321neo type rating frozen today by an officer; {renewed_fo.name}: medical renewed today.",
           f"{expiring_fo.name}: medical expires in about 12 days; {crm_expiring_cc.name}: CRM expires in about 20 days.",
           f"{expired_sim_cap.name}: A321neo simulator check expired 2 days ago -> may fly the A320neo, not the A321neo (BR-03).",
           f"{rest_demo_fo.name} ends a duty on day +3 at 12:50: CL2150 (23:49) gives 9 h 59 min rest -> rejected,"
           " CL2350 (23:50) gives 10 h 00 min -> accepted (BR-04).",
           f"{leave_cap.name} (captain) has APPROVED leave on days +3..+7 -> assigning her/him is rejected by the trigger.",
           f"{positioning_fo.name} (SAW) flew one IST trip with positioning_approved = TRUE (BR-06 exception).",
           "CL001/CL002 to New York on day +3 still needs a captain and a first officer; CL3240 (day +5) and"
           " CL2140/CL2310 (day +6) have no crew yet: open slots for the live assignment demo.",
           "CL2420/2421 on day +2 is CANCELLED.  Two former employees were deactivated 1300 and 200 days ago"
           " (CALL sp_anonymize_deactivated(1095) anonymises only the first)."])))

w("SET NAMES utf8mb4;\nUSE crewline;\n\nSET @d0 = UTC_DATE();   -- every time below is relative to today (UTC)\n"
  "SET @seed_load = 1;     -- seed loader flag: history rows below keep their own past changed_at_utc\n"
  "                        -- (agreed with the DD for the C3 fix of trg_aal_bi / trg_cal_bi); reset at the end\n")

w("-- -----------------------------------------------------------------------------\n-- 1. Airports (10) and aircraft types (6)\n-- -----------------------------------------------------------------------------")
w("INSERT INTO Airports (airport_code, airport_name, city, time_zone) VALUES")
w(",\n".join(f"  ({q(c)}, {q(n)}, {q(ci)}, {q(z)})" for c, n, ci, z, _ in AIRPORTS) + ";\n")
w("INSERT INTO AircraftTypes (aircraft_type_id, model_name, aircraft_class, seat_capacity, relief_rest_area) VALUES")
w(",\n".join(f"  ({i}, {q(m)}, {q(c)}, {s}, {'TRUE' if r else 'FALSE'})" for i, m, c, s, r in AIRCRAFT) + ";\n")

w("-- -----------------------------------------------------------------------------\n-- 2. Users: 7 office users, the crew of bases IST and SAW, 2 former employees\n"
  "--    national_id = checksum-valid TCKN (crew only); password = bcrypt('CrewLine2026!')\n"
  "-- -----------------------------------------------------------------------------")
w("INSERT INTO Users (user_id, full_name, email, password_hash, national_id, app_role, crew_role,\n"
  "                   crew_status, seniority_rank, home_base_code, deactivated_at) VALUES")
rows = []
for u in users:
    h = bcrypt.hashpw(DEMO_PASSWORD, bcrypt.gensalt(rounds=10)).decode()
    deact = "NULL" if not u.deactivated_days_ago else f"TIMESTAMP(@d0 - INTERVAL {u.deactivated_days_ago} DAY, '17:00')"
    status = "ACTIVE" if u in (sick_fo, sick_cc) else u.status   # they report sick in section 7
    rows.append(f"  ({u.id}, {q(u.name)}, {q(u.email)}, {q(h)}, {q(u.national_id)}, {q(u.app_role)}, "
                f"{q(u.crew_role)}, {q(status)}, {u.seniority if u.seniority else 'NULL'}, {q(u.base)}, {deact})")
w(",\n".join(rows) + ";\n")

w("-- -----------------------------------------------------------------------------\n-- 3. Certificates.  The actor is a Certificate Officer, so trg_crewcert_ai writes one\n"
  "--    CertificateAuditLogs row per certificate (trg_cal_bi checks the role and numbers it).\n"
  "--    expires_on is not stored: v_certificate_status derives it from CertificateTypes.\n"
  "-- -----------------------------------------------------------------------------")
w(f"SET @app_user_id = {officer1.id};   -- {officer1.name}, OFFICER\n")
cert_rows, cid = [], 0
for u in users:
    for c in u.certs:
        cid += 1
        c.id = cid
        cert_rows.append(f"  ({cid}, {u.id}, {q(c.ctype)}, {c.aircraft if c.aircraft else 'NULL'}, {c.issued_expr}, FALSE)")
w("INSERT INTO CrewCertificates (certificate_id, user_id, certificate_type, aircraft_type_id, issued_on, is_frozen) VALUES")
w(",\n".join(cert_rows) + ";\n")
fz = next(c for c in frozen_fo.certs if c.frozen_now)
rn = next(c for c in renewed_fo.certs if c.renew_to_days_ago)
w(f"-- an officer freezes a type rating pending a line check (audit action FREEZE)\n"
  f"SET @app_user_id = {officer2.id};   -- {officer2.name}, OFFICER\n"
  f"UPDATE CrewCertificates SET is_frozen = TRUE WHERE certificate_id = {fz.id};   -- {frozen_fo.name}, A321neo\n")
w(f"-- a medical is renewed (new issue date; audit action UPDATE)\n"
  f"UPDATE CrewCertificates SET issued_on = @d0 - INTERVAL {rn.renew_to_days_ago} DAY WHERE certificate_id = {rn.id};   -- {renewed_fo.name}\n")

w("-- -----------------------------------------------------------------------------\n-- 4. Flights (CL = fictional CrewLine carrier) and actual block times of flown legs\n"
  "-- -----------------------------------------------------------------------------")
w("INSERT INTO Flights (flight_id, flight_number, aircraft_type_id, departure_airport_code, arrival_airport_code,\n"
  "                     departure_utc, arrival_utc, flight_status) VALUES")
w(",\n".join(f"  ({f['id']}, {q(f['no'])}, {f['ac']}, {q(f['dep_ap'])}, {q(f['arr_ap'])}, {ts(f['dep'])}, "
             f"{ts(f['arr'])}, {q(f['status'])})" for f in flights) + ";\n")
w("INSERT INTO FlightActuals (flight_id, actual_block_out_utc, actual_block_in_utc, recorded_at_utc) VALUES")
w(",\n".join(f"  ({f['id']}, {ts(f['act_out'])}, {ts(f['act_in'])}, {ts(f['act_in'] + 20)})"
             for f in flights if f.get("act_out") is not None) + ";\n")

w("-- -----------------------------------------------------------------------------\n-- 5. Duty periods: one per crew member and duty (a round trip IST-ESB-IST is one duty).\n"
  "--    start = first departure - 60 min, end = last arrival + 30 min; over 14 h only when\n"
  "--    augmented on an aircraft with a crew rest area (Tokyo flights, BR-13).\n"
  "-- -----------------------------------------------------------------------------")
w("INSERT INTO DutyPeriods (duty_id, user_id, duty_start_utc, duty_end_utc, duty_status, is_augmented) VALUES")
w(",\n".join(f"  ({d['id']}, {d['user'].id}, {ts(d['start'])}, {ts(d['end'])}, {q(d['status'])}, {'TRUE' if d['aug'] else 'FALSE'})"
             for d in duties) + ";\n")

w("-- -----------------------------------------------------------------------------\n-- 6. Crew assignments with their audit rows, in time order.  Each assignment and its\n"
  "--    audit row form one transaction (BR-09); trg_ca_bi checks role, status, duty cover and\n"
  "--    leave; trg_aal_bi checks that the actor is a SCHEDULER and gives the gapless audit_no.\n"
  "-- -----------------------------------------------------------------------------")
cur_actor = None
cur_time = None


def actor_for(a):
    return sched1 if a["flight"]["trip"]["base"] == "IST" else sched2


batch = []


def flush():
    global batch
    if not batch:
        return
    w("START TRANSACTION;")
    w("INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,\n"
      "                             assignment_time_utc, positioning_approved) VALUES")
    w(",\n".join(f"  ({a['id']}, {a['user'].id}, {a['flight']['id']}, {a['duty']}, {q(a['ins_status'])}, "
                 f"{ts(a['time'])}, {'TRUE' if a['pos'] else 'FALSE'})" for a, _ in batch) + ";")
    w("INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES")
    w(",\n".join(f"  ({a['id']}, {actor_for(a).id}, 'INSERT', {q(r)}, {ts(a['time'])})" for a, r in batch) + ";")
    w("COMMIT;\n")
    batch = []


for when, _, kind, a, reason in events:
    if kind == "assign":
        if batch and (batch[0][0]["time"] != when or actor_for(batch[0][0]) is not actor_for(a)
                      or batch[0][0]["flight"]["trip"] is not a["flight"]["trip"]):
            flush()
        if cur_actor is not actor_for(a):
            flush()
            w(f"SET @app_user_id = {actor_for(a).id};   -- {actor_for(a).name}, SCHEDULER")
            cur_actor = actor_for(a)
        batch.append((a, reason))
    else:
        flush()
        if cur_actor is not actor_for(a):
            w(f"SET @app_user_id = {actor_for(a).id};   -- {actor_for(a).name}, SCHEDULER")
            cur_actor = actor_for(a)
        if kind == "confirm":
            w(f"START TRANSACTION;\nUPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = {a['id']};\n"
              f"INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)\n"
              f"  VALUES ({a['id']}, {actor_for(a).id}, 'UPDATE', {q(reason)}, {ts(when)});\nCOMMIT;")
        elif kind == "release":
            w(f"-- {a['user'].name} reported sick: release {a['flight']['no']} (row stays for the audit trail)")
            w(f"START TRANSACTION;\nUPDATE CrewAssignments SET assignment_status = 'RELEASED' WHERE assignment_id = {a['id']};\n"
              f"UPDATE DutyPeriods SET duty_status = 'CANCELLED' WHERE duty_id = {a['duty']};\n"
              f"INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)\n"
              f"  VALUES ({a['id']}, {actor_for(a).id}, 'RELEASE', {q(reason)}, {ts(when)});\nCOMMIT;")
flush()

w("-- -----------------------------------------------------------------------------\n-- 7. Crew status: history of earlier changes, then today's events through the trigger\n"
  "-- -----------------------------------------------------------------------------")
hist = [(past_sick_cc, "ACTIVE", "SICK", t(-12, "06:10"), ops), (past_sick_cc, "SICK", "ACTIVE", t(-10, "09:00"), ops)]
for u in standby_ist + standby_saw:
    hist.append((u, "ACTIVE", "STANDBY", t(-1, "18:00"), sched1 if u.base == "IST" else sched2))
hist.append((leaver_old, "ACTIVE", "UNAVAILABLE", None, admin))
hist.append((leaver_new, "ACTIVE", "UNAVAILABLE", None, admin))
w("-- earlier changes (before today) are inserted as history rows; the newest row of each person\n"
  "-- equals Users.crew_status (DD report, section 3.6)")
w("INSERT INTO CrewStatusHistory (user_id, old_status, new_status, changed_at_utc, reported_by_user_id) VALUES")
hr = []
for u, o, n, when, by in hist:
    when_s = ts(when) if when is not None else f"TIMESTAMP(@d0 - INTERVAL {u.deactivated_days_ago} DAY, '17:00')"
    hr.append(f"  ({u.id}, {q(o)}, {q(n)}, {when_s}, {by.id})")
w(",\n".join(hr) + ";\n")

w("-- Today's events happened a few hours before the seed is loaded.  SET TIMESTAMP moves this\n"
  "-- session's clock back, so UTC_TIMESTAMP() and the DEFAULT (UTC_TIMESTAMP()) columns written by the\n"
  "-- triggers get those times; SET TIMESTAMP = DEFAULT restores the real clock afterwards.\n"
  "SET @real_now = UNIX_TIMESTAMP();\n")
w(f"SET TIMESTAMP = @real_now - 3 * 3600;   -- 3 h ago: two crew members report sick (trg_users_au writes the history)\n"
  f"SET @app_user_id = {ops.id};   -- {ops.name}, OPERATIONS\n"
  f"UPDATE Users SET crew_status = 'SICK' WHERE user_id IN ({sick_fo.id}, {sick_cc.id});   -- {sick_fo.name}, {sick_cc.name}\n")
w("-- the scheduler releases their duties of the next 72 h (BR-08) and replaces the first officer\n"
  "-- from the SAW standby pool; the cabin crew member is not replaced yet (see v_unreplaced_released)")
cur = None
stage = None
for kind, a, reason in now_events:
    actor = actor_for(a)
    if stage != kind:
        stage = kind
        w("SET TIMESTAMP = @real_now - 150 * 60;   -- 2.5 h ago: the duties are released" if kind == "release"
          else "SET TIMESTAMP = @real_now - 100 * 60;   -- 1 h 40 min ago: the standby first officer is assigned")
    if cur is not actor:
        w(f"SET @app_user_id = {actor.id};   -- {actor.name}, SCHEDULER")
        cur = actor
    if kind == "release":
        w(f"START TRANSACTION;\nUPDATE CrewAssignments SET assignment_status = 'RELEASED' WHERE assignment_id = {a['id']};\n"
          f"UPDATE DutyPeriods SET duty_status = 'CANCELLED' WHERE duty_id = {a['duty']};\n"
          f"INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason)\n"
          f"  VALUES ({a['id']}, {actor.id}, 'RELEASE', {q(reason)});\nCOMMIT;")
    else:
        if a["user"] is replacement_fo:
            w(f"-- {replacement_fo.name} leaves the standby pool for this duty (status change is logged by trg_users_au)\n"
              f"UPDATE Users SET crew_status = 'ACTIVE' WHERE user_id = {replacement_fo.id};")
        w(f"START TRANSACTION;\nINSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status, positioning_approved)\n"
          f"  VALUES ({a['id']}, {a['user'].id}, {a['flight']['id']}, {a['duty']}, 'CONFIRMED', FALSE);\n"
          f"INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason)\n"
          f"  VALUES ({a['id']}, {actor.id}, 'INSERT', {q(reason)});\nCOMMIT;")
w("SET TIMESTAMP = DEFAULT;   -- back to the real clock\n")

w("-- -----------------------------------------------------------------------------\n-- 8. Standby windows (BR-12) and leave requests\n"
  "-- -----------------------------------------------------------------------------")
sw = []
for u in standby_ist + standby_saw:
    sw.append(f"  ({u.id}, {q(u.base)}, {ts(t(0, '00:00'))}, {ts(t(3, '00:00'))})")
for u in (standby_ist[1], standby_ist[3]):      # next standby block at IST; none yet at SAW
    sw.append(f"  ({u.id}, {q(u.base)}, {ts(t(3, '00:00'))}, {ts(t(6, '00:00'))})")
for u in random.sample([x for x in pool if x.base == "IST" and x.status == "ACTIVE" and not x.deactivated_days_ago and x.crew_role in ("CABIN_CREW", "FIRST_OFFICER")], 4):
    sw.append(f"  ({u.id}, {q(u.base)}, {ts(t(-20, '00:00'))}, {ts(t(-19, '00:00'))})")
w("INSERT INTO StandbyWindows (user_id, airport_code, window_start_utc, window_end_utc) VALUES")
w(",\n".join(sw) + ";\n")
pending_u = narrow_fos[1]
rejected_u = cc_ist[3]
cancel_u = seniors[2]
w("INSERT INTO LeaveRequests (user_id, leave_start_date, leave_end_date, leave_status, requested_at_utc, decided_by_user_id) VALUES")
leave_rows = [
    (f"  ({leave_cap.id}, @d0 + INTERVAL 3 DAY, @d0 + INTERVAL 7 DAY, 'APPROVED', {ts(t(-20, '10:15'))}, {sched1.id})", leave_cap.name),
    (f"  ({pending_u.id}, @d0 + INTERVAL 20 DAY, @d0 + INTERVAL 24 DAY, 'PENDING', {ts(t(-2, '08:40'))}, NULL)", pending_u.name),
    (f"  ({rejected_u.id}, @d0 + INTERVAL 1 DAY, @d0 + INTERVAL 2 DAY, 'REJECTED', {ts(t(-6, '12:05'))}, {sched1.id})", rejected_u.name),
    (f"  ({cancel_u.id}, @d0 + INTERVAL 10 DAY, @d0 + INTERVAL 12 DAY, 'CANCELLED', {ts(t(-9, '19:30'))}, NULL)", cancel_u.name),
    (f"  ({seniors[0].id}, @d0 - INTERVAL 40 DAY, @d0 - INTERVAL 33 DAY, 'APPROVED', {ts(t(-60, '09:00'))}, {sched1.id})", seniors[0].name + " (already taken)"),
]
w("\n".join(r + ("," if i < len(leave_rows) - 1 else ";") + "   -- " + c for i, (r, c) in enumerate(leave_rows)) + "\n")

w("SET @app_user_id = NULL;\nSET @seed_load = NULL;\n\n-- Quick check: row counts per table\n"
  "SELECT 'Users' AS table_name, COUNT(*) AS row_count FROM Users\n"
  "UNION ALL SELECT 'Airports', COUNT(*) FROM Airports\n"
  "UNION ALL SELECT 'AircraftTypes', COUNT(*) FROM AircraftTypes\n"
  "UNION ALL SELECT 'CrewCertificates', COUNT(*) FROM CrewCertificates\n"
  "UNION ALL SELECT 'CertificateAuditLogs', COUNT(*) FROM CertificateAuditLogs\n"
  "UNION ALL SELECT 'Flights', COUNT(*) FROM Flights\n"
  "UNION ALL SELECT 'FlightActuals', COUNT(*) FROM FlightActuals\n"
  "UNION ALL SELECT 'DutyPeriods', COUNT(*) FROM DutyPeriods\n"
  "UNION ALL SELECT 'CrewAssignments', COUNT(*) FROM CrewAssignments\n"
  "UNION ALL SELECT 'AssignmentAuditLogs', COUNT(*) FROM AssignmentAuditLogs\n"
  "UNION ALL SELECT 'CrewStatusHistory', COUNT(*) FROM CrewStatusHistory\n"
  "UNION ALL SELECT 'StandbyWindows', COUNT(*) FROM StandbyWindows\n"
  "UNION ALL SELECT 'LeaveRequests', COUNT(*) FROM LeaveRequests;\n"
  "-- ===================================== END ===================================")

OUT.write_text("\n".join(L) + "\n", encoding="utf-8")
print("wrote", OUT, "flights", len(flights), "duties", len(duties), "assignments", len(assignments),
      "certs", cid, "users", len(users))
print("max 30-day hours per pilot (top 5):", sorted(worst.items(), key=lambda x: -x[1])[:5])
