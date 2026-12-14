-- =============================================================================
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
--      types, 7 office users and 70 crew members, 2 former employees.
--    * 62 flights over the last 28 days and the next 7 days, with actual block times for every
--      flight already flown, 255 duty periods, 356 crew assignments and an audit row for every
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
--    * Hande Sezer (captain, IST) has about 95 flight hours in the last 30 days: one more long-haul flight breaks BR-05.
--    * Nevin Uçar (FO, SAW) reports sick now: released from CL3120/3121 tomorrow and replaced by standby Ozan Arslan.
--    * Gamze Polat (cabin crew, IST) reports sick now: released from CL2310/2311 on day +2, not yet replaced (v_unreplaced_released).
--    * Nihan Yıldız was sick on days -12..-10: released from the London trip and replaced the same morning.
--    * Batu Bulut: A320neo type rating expired 5 days ago, not yet frozen (CALL sp_freeze_expired_certificates()).
--    * Levent Duman: medical expired 3 days ago -> the freeze job also makes her/him UNAVAILABLE.
--    * Okan Tuncer: A321neo type rating frozen today by an officer; Tolga Kılıç: medical renewed today.
--    * Kerem Doğan: medical expires in about 12 days; Ozan Tuncer: CRM expires in about 20 days.
--    * Nazlı Uçar: A321neo simulator check expired 2 days ago -> may fly the A320neo, not the A321neo (BR-03).
--    * Volkan Avci ends a duty on day +3 at 12:50: CL2150 (23:49) gives 9 h 59 min rest -> rejected, CL2350 (23:50) gives 10 h 00 min -> accepted (BR-04).
--    * Yasemin Polat (captain) has APPROVED leave on days +3..+7 -> assigning her/him is rejected by the trigger.
--    * Uğur Uysal (SAW) flew one IST trip with positioning_approved = TRUE (BR-06 exception).
--    * CL001/CL002 to New York on day +3 still needs a captain and a first officer; CL3240 (day +5) and CL2140/CL2310 (day +6) have no crew yet: open slots for the live assignment demo.
--    * CL2420/2421 on day +2 is CANCELLED.  Two former employees were deactivated 1300 and 200 days ago (CALL sp_anonymize_deactivated(1095) anonymises only the first).
-- =============================================================================

SET NAMES utf8mb4;
USE crewline;

SET @d0 = UTC_DATE();   -- every time below is relative to today (UTC)
SET @seed_load = 1;     -- seed loader flag: history rows below keep their own past changed_at_utc
                        -- (agreed with the DD for the C3 fix of trg_aal_bi / trg_cal_bi); reset at the end

-- -----------------------------------------------------------------------------
-- 1. Airports (10) and aircraft types (6)
-- -----------------------------------------------------------------------------
INSERT INTO Airports (airport_code, airport_name, city, time_zone) VALUES
  ('IST', 'Istanbul Airport', 'Istanbul', 'Europe/Istanbul'),
  ('SAW', 'Sabiha Gokcen International Airport', 'Istanbul', 'Europe/Istanbul'),
  ('ESB', 'Ankara Esenboga Airport', 'Ankara', 'Europe/Istanbul'),
  ('ADB', 'Izmir Adnan Menderes Airport', 'Izmir', 'Europe/Istanbul'),
  ('AYT', 'Antalya Airport', 'Antalya', 'Europe/Istanbul'),
  ('LHR', 'London Heathrow Airport', 'London', 'Europe/London'),
  ('FRA', 'Frankfurt Airport', 'Frankfurt', 'Europe/Berlin'),
  ('DXB', 'Dubai International Airport', 'Dubai', 'Asia/Dubai'),
  ('JFK', 'John F. Kennedy International Airport', 'New York', 'America/New_York'),
  ('NRT', 'Narita International Airport', 'Tokyo', 'Asia/Tokyo');

INSERT INTO AircraftTypes (aircraft_type_id, model_name, aircraft_class, seat_capacity, relief_rest_area) VALUES
  (1, 'Airbus A320neo', 'NARROW_BODY', 180, FALSE),
  (2, 'Airbus A321neo', 'NARROW_BODY', 220, FALSE),
  (3, 'Boeing 737-800', 'NARROW_BODY', 189, FALSE),
  (4, 'Airbus A330-300', 'WIDE_BODY', 289, TRUE),
  (5, 'Boeing 777-300ER', 'WIDE_BODY', 349, TRUE),
  (6, 'Boeing 777F', 'CARGO', 0, TRUE);

-- -----------------------------------------------------------------------------
-- 2. Users: 7 office users, the crew of bases IST and SAW, 2 former employees
--    national_id = checksum-valid TCKN (crew only); password = bcrypt('CrewLine2026!')
-- -----------------------------------------------------------------------------
INSERT INTO Users (user_id, full_name, email, password_hash, national_id, app_role, crew_role,
                   crew_status, seniority_rank, home_base_code, deactivated_at) VALUES
  (1, 'Elif Yıldız', 'elif.yildiz@crewline.example', '$2b$10$SBDomgV0D8Reb6NQbXX1K.EaFf/idB6Ew6Dss/2hfKg7R/mgM6RWS', NULL, 'SCHEDULER', NULL, NULL, NULL, NULL, NULL),
  (2, 'Burak Şahin', 'burak.sahin@crewline.example', '$2b$10$S1ri67Fgwv6hdiV3n4ImGunSBJVVaN7lWZlKXVU7Ydao8MJNfzMO6', NULL, 'SCHEDULER', NULL, NULL, NULL, NULL, NULL),
  (3, 'Selin Arslan', 'selin.arslan@crewline.example', '$2b$10$gNvN5MVlA1M18EhwGUfzDu3eqpBcDZyLm0DPl6q6ofgdTEdgsJdMK', NULL, 'OFFICER', NULL, NULL, NULL, NULL, NULL),
  (4, 'Murat Koç', 'murat.koc@crewline.example', '$2b$10$ClzxDyL3PQUsB5ydALRrvumFm9j/Cd0OAecKgEqA5UGi7v6wjphQu', NULL, 'OFFICER', NULL, NULL, NULL, NULL, NULL),
  (5, 'Zeynep Demir', 'zeynep.demir@crewline.example', '$2b$10$MgrEEPI7MQfXMVpMj2JGE.grrOaSeSSM3hqJzR8trm4uRm.JiqrZm', NULL, 'AUDITOR', NULL, NULL, NULL, NULL, NULL),
  (6, 'Can Öztürk', 'can.ozturk@crewline.example', '$2b$10$H3ZNZHmo.MrpBo6KgU1db.Tscr3deBlkZohRQQRqn74Px3GHZ6pvy', NULL, 'ADMIN', NULL, NULL, NULL, NULL, NULL),
  (7, 'Ahmet Kaya', 'ahmet.kaya@crewline.example', '$2b$10$n35vokhGQb9jkMzhayKUx.OY3b8FUG9G.PJladzfVFax0ghoFIz0C', NULL, 'OPERATIONS', NULL, NULL, NULL, NULL, NULL),
  (8, 'Hande Sezer', 'hande.sezer@crewline.example', '$2b$10$8rEyrrLjybT2aNUxgTbnIu3X5eK.hoHDDhk4PDZLdrjAUZ27pocQa', '33232124022', 'CREW', 'CAPTAIN', 'ACTIVE', 1, 'IST', NULL),
  (9, 'Sibel Acar', 'sibel.acar@crewline.example', '$2b$10$.TxnXzNZDCAy2B/JVbARwebMNmnJrnifrIJA5QjZ14zDrhKTFh4I2', '20827747186', 'CREW', 'CAPTAIN', 'ACTIVE', 2, 'IST', NULL),
  (10, 'Selin Uysal', 'selin.uysal@crewline.example', '$2b$10$w5V3DEwUVmvYj9XOo8b7SOqrZj0IlFXr7tgLmNm0JDf6kuQE0anKi', '35418503560', 'CREW', 'CAPTAIN', 'STANDBY', 3, 'IST', NULL),
  (11, 'Aslı Ekinci', 'asli.ekinci@crewline.example', '$2b$10$5JzdEyBBBLTVy66Oge9pvuZbIFn3jWZlyKc4WCVXLDBDipoQizZSi', '24139274484', 'CREW', 'CAPTAIN', 'ACTIVE', 4, 'IST', NULL),
  (12, 'Seda Kılıç', 'seda.kilic@crewline.example', '$2b$10$3dK8WAR4j.K6jqI7G4Mio.AEY2SmXXZD2YB6VsO25DeUJIv6QnXVu', '29722573906', 'CREW', 'CAPTAIN', 'ACTIVE', 5, 'IST', NULL),
  (13, 'Arda Taş', 'arda.tas@crewline.example', '$2b$10$sn2PnpvWicENePMpg8YGXOU9ggVXWxfjbIZrdsi9O2vtSiPxd9m7i', '94838312480', 'CREW', 'CAPTAIN', 'ACTIVE', 6, 'IST', NULL),
  (14, 'Nazlı Avci', 'nazli.avci@crewline.example', '$2b$10$ySwyEe.3dOlsDVe2aJabROFRm8AOtxO2S2DqqqBtlASME7q3stDxG', '93634617560', 'CREW', 'CAPTAIN', 'ACTIVE', 7, 'IST', NULL),
  (15, 'Tuğba Koç', 'tugba.koc@crewline.example', '$2b$10$4j1WN1/UVqySgH8ZivqTX.heo1DyRqhecufzRVi.7G/MTP8ZRhIve', '39653500742', 'CREW', 'CAPTAIN', 'ACTIVE', 8, 'IST', NULL),
  (16, 'Nazlı Uçar', 'nazli.ucar@crewline.example', '$2b$10$bfbFzn7x2cry6zqKFXoJtOxVlf6H6kAqcsoIoY./eIfUTJdD1hIsW', '81015668768', 'CREW', 'CAPTAIN', 'ACTIVE', 9, 'IST', NULL),
  (17, 'Batu Bulut', 'batu.bulut@crewline.example', '$2b$10$TGz4T14e3MS8EPvbgIkSouWFAfmHmnO6PQ5pDFxYz33XV4VceXwVC', '73445425172', 'CREW', 'CAPTAIN', 'ACTIVE', 10, 'IST', NULL),
  (18, 'Mustafa Koç', 'mustafa.koc@crewline.example', '$2b$10$7KoXulVwAeJbdxTlXqYeIOb877esezbpfV4VGNHpA245z.QGHhHN6', '90666447608', 'CREW', 'CAPTAIN', 'ACTIVE', 11, 'IST', NULL),
  (19, 'Yasemin Polat', 'yasemin.polat@crewline.example', '$2b$10$3Noc.IOEYak65fYcgR3CkuIgtJLdDkokSZPzGWKDONAnvkgFqn.Tm', '16077123276', 'CREW', 'CAPTAIN', 'ACTIVE', 12, 'IST', NULL),
  (20, 'Batu Avci', 'batu.avci@crewline.example', '$2b$10$76WOZqyybZ9oxIibPa/7..IboL8ABR9RYKeLeiaNv2ypvR1qvsR3S', '47220110300', 'CREW', 'FIRST_OFFICER', 'ACTIVE', 1, 'IST', NULL),
  (21, 'Emre Ateş', 'emre.ates@crewline.example', '$2b$10$E387PS1L2QnzkUiQzGzsK.meUpSDcf6/rBE8SNZPJVOM5Isj1ygd.', '80254121294', 'CREW', 'FIRST_OFFICER', 'ACTIVE', 2, 'IST', NULL),
  (22, 'Taylan Yıldız', 'taylan.yildiz@crewline.example', '$2b$10$Jm8sP7jZ2PrfY2wcwj/34uOFqHaVqzlfeHcH4nJbZVib.DQDimHhK', '97844776642', 'CREW', 'FIRST_OFFICER', 'ACTIVE', 3, 'IST', NULL),
  (23, 'Mert Korkmaz', 'mert.korkmaz@crewline.example', '$2b$10$tI0R1XThmBYnioMyE13LA.5jyFzGwBi/RvjZ86Ol2zCtZF5qQuKXG', '23822275494', 'CREW', 'FIRST_OFFICER', 'ACTIVE', 4, 'IST', NULL),
  (24, 'Merve Avci', 'merve.avci@crewline.example', '$2b$10$0C23mdTkZs6dLAW1DkfvHe8TRtCPbdG7R8tmAJXFAqOg7.BGIt7AG', '33149934714', 'CREW', 'FIRST_OFFICER', 'ACTIVE', 5, 'IST', NULL),
  (25, 'Tolga Kılıç', 'tolga.kilic@crewline.example', '$2b$10$ANCnL8nJMmdKnfoG/sdl.OEPwrs/oJ1TOgZhIvr9mmemK59AV81tq', '46997957286', 'CREW', 'FIRST_OFFICER', 'ACTIVE', 6, 'IST', NULL),
  (26, 'Kerem Doğan', 'kerem.dogan@crewline.example', '$2b$10$Xijcag2j9ddTM62Cg/2lIuNUdN4H1Q/d.eWRjmOaSaL88ZbBA8ma6', '33303447906', 'CREW', 'FIRST_OFFICER', 'ACTIVE', 7, 'IST', NULL),
  (27, 'Ece Korkmaz', 'ece.korkmaz@crewline.example', '$2b$10$xqmAmXPvyA07EWHO/QAzQeDXO7o6QFcSH2540sqxTcw34PcL1FQNK', '53478403576', 'CREW', 'FIRST_OFFICER', 'ACTIVE', 8, 'IST', NULL),
  (28, 'İrem Çetin', 'irem.cetin@crewline.example', '$2b$10$jNaWCK/sYdJiQVeVhUJqJeyszG/4qdRy9cJuJRvAzV/DHcJNmd6QS', '63865115746', 'CREW', 'FIRST_OFFICER', 'ACTIVE', 9, 'IST', NULL),
  (29, 'Nihan Erdoğan', 'nihan.erdogan@crewline.example', '$2b$10$Lp7rl7Ovr9kXMIy/u60iteP2q3QRs/zpleP4XEKysTSHfmxejbeQu', '87963012882', 'CREW', 'FIRST_OFFICER', 'ACTIVE', 10, 'IST', NULL),
  (30, 'Emre Şimşek', 'emre.simsek@crewline.example', '$2b$10$WhUZ352pFgex/JDQRwSfVeri0aBiYsaJvcNSpQPNhMN9tF1nZoOfa', '91953935228', 'CREW', 'FIRST_OFFICER', 'ACTIVE', 11, 'IST', NULL),
  (31, 'Volkan Avci', 'volkan.avci@crewline.example', '$2b$10$YFCJAKZAQP9ZAY6k8Tx4z.ofZFSBT4RT42ELgkJpnXWWYRuBpHV1i', '93849524868', 'CREW', 'FIRST_OFFICER', 'ACTIVE', 12, 'IST', NULL),
  (32, 'Nihan Özkan', 'nihan.ozkan@crewline.example', '$2b$10$QpHBxuAqc8cTxjaNij/YQ.rarxU0oP8Y1MDLCR2TXfEWiJw7tvJDS', '34926901318', 'CREW', 'FIRST_OFFICER', 'ACTIVE', 13, 'IST', NULL),
  (33, 'Can Yilmaz', 'can.yilmaz@crewline.example', '$2b$10$yW.dDRhc7g7/YwlAd8WFXuAu.LTNfShIr54S3uIYl/GWG7Z7YBtkW', '48772839558', 'CREW', 'FIRST_OFFICER', 'STANDBY', 14, 'IST', NULL),
  (34, 'Okan Tuncer', 'okan.tuncer@crewline.example', '$2b$10$k1iaJeHnD6X.g/0NYF06IOX72beq5fE3Sqz/7EiucZor1fvj4dsb.', '25293935266', 'CREW', 'FIRST_OFFICER', 'ACTIVE', 15, 'IST', NULL),
  (35, 'Canan Çetin', 'canan.cetin@crewline.example', '$2b$10$mijtXx1BsPGzT.GZL88YoOKaZAMBcntoq/4xf0ZwWT5MA7QM6hYnS', '57680785444', 'CREW', 'HEAD_CABIN_CHIEF', 'ACTIVE', 1, 'IST', NULL),
  (36, 'Ayşe Taş', 'ayse.tas@crewline.example', '$2b$10$ar8zj2yBaaPNSxsg72qlB.HTdTFTa0Wq.aEnrIT6emN9xlOBTbr4C', '42804281896', 'CREW', 'HEAD_CABIN_CHIEF', 'ACTIVE', 2, 'IST', NULL),
  (37, 'Batu Kalkan', 'batu.kalkan@crewline.example', '$2b$10$lgBKqU43/6dpRhRES.M4XeLuXButfkh3/GYoiZlqgOkxyUcyr3P6m', '47593205948', 'CREW', 'HEAD_CABIN_CHIEF', 'ACTIVE', 3, 'IST', NULL),
  (38, 'Eren Uysal', 'eren.uysal@crewline.example', '$2b$10$CVojORjLd/ihm0TEjpJ0kep/YSQDbEdtgfzoQ/sr2kpR74xDtNv6y', '12254631374', 'CREW', 'CABIN_CHIEF', 'ACTIVE', 1, 'IST', NULL),
  (39, 'Özge Uysal', 'ozge.uysal@crewline.example', '$2b$10$GW2msSLPnC8LT1pwjooAduS8L9590kkUcnDeuPxdgcNHg63..fsoy', '53733462812', 'CREW', 'CABIN_CHIEF', 'ACTIVE', 2, 'IST', NULL),
  (40, 'Merve Duman', 'merve.duman@crewline.example', '$2b$10$rJLLka73RcDSijf3MYonP.UM.AYDkFASSua2bIlgeRsANdRwEGIyy', '91410259652', 'CREW', 'CABIN_CHIEF', 'ACTIVE', 3, 'IST', NULL),
  (41, 'Kaan Kalkan', 'kaan.kalkan@crewline.example', '$2b$10$LSm8SBnmekiNHcAgMrZX5uVdtHGesaO4j84X.pE5/p6jeBCxWwNIu', '15268424192', 'CREW', 'CABIN_CHIEF', 'ACTIVE', 4, 'IST', NULL),
  (42, 'Fatma Yıldırım', 'fatma.yildirim@crewline.example', '$2b$10$tl6wP412phionbw9Lz26lOPcooJ3Od3YjyH33Er9HcZOK05wSS6uu', '74295136300', 'CREW', 'SENIOR_CABIN', 'ACTIVE', 1, 'IST', NULL),
  (43, 'Yusuf Uysal', 'yusuf.uysal@crewline.example', '$2b$10$AQajuyrO9JDTOSEFYf5s6uVSiDArEdw2X3TzKWomxntiTrKpCet4K', '81019466858', 'CREW', 'SENIOR_CABIN', 'ACTIVE', 2, 'IST', NULL),
  (44, 'Eren Yıldırım', 'eren.yildirim@crewline.example', '$2b$10$zIlEm/Cq4oE24gq4HKGnzeUh7wxylISjfEJw6xVHifIS8O4pVSWi6', '55996662244', 'CREW', 'SENIOR_CABIN', 'ACTIVE', 3, 'IST', NULL),
  (45, 'Ceren Yıldırım', 'ceren.yildirim@crewline.example', '$2b$10$ItlJlYtSoT5Ioz/hx5tRre59dKuk2R38SfRyb.LO6gkd0oMajrS/S', '80209704190', 'CREW', 'SENIOR_CABIN', 'ACTIVE', 4, 'IST', NULL),
  (46, 'Levent Tuncer', 'levent.tuncer@crewline.example', '$2b$10$mC4H8oVXzMzn4L0GiI5DVevtlQmQsa4PqM0rTZMhphiHxYizHrpzG', '56251994124', 'CREW', 'SENIOR_CABIN', 'ACTIVE', 5, 'IST', NULL),
  (47, 'Melis Ekinci', 'melis.ekinci@crewline.example', '$2b$10$gq5jm94CH.qhc.7heteBoOJUcJBnko25/N5oxJvx/2ebgAzwNmskO', '95498552872', 'CREW', 'SENIOR_CABIN', 'ACTIVE', 6, 'IST', NULL),
  (48, 'Ece Aydın', 'ece.aydin@crewline.example', '$2b$10$7523oAGxQkEOhYcJOMk1Gu3EwWYYyScA5Jmam2uNkGvk/RaOxM6H.', '33666916460', 'CREW', 'SENIOR_CABIN', 'ACTIVE', 7, 'IST', NULL),
  (49, 'Gamze Şahin', 'gamze.sahin@crewline.example', '$2b$10$njimpG3ogSKDJaUdygjCEefqMGXUcbaN4x.s3tfElRC70n9D8XADm', '56361423774', 'CREW', 'SENIOR_CABIN', 'STANDBY', 8, 'IST', NULL),
  (50, 'Tuğba Arslan', 'tugba.arslan@crewline.example', '$2b$10$b/e0hu7C/CHN0R/d82zzTe84Kk3ts7u2/W5GwdehLVUK21gJ./Ilu', '13295121824', 'CREW', 'CABIN_CREW', 'ACTIVE', 1, 'IST', NULL),
  (51, 'Lale Sezer', 'lale.sezer@crewline.example', '$2b$10$a8T85AmVl/FQ6uwiojhPzuOGtkHFXdt9BPmkiYe/.zsVoyOvgiKOi', '43358973732', 'CREW', 'CABIN_CREW', 'ACTIVE', 2, 'IST', NULL),
  (52, 'Ece Taş', 'ece.tas@crewline.example', '$2b$10$LxcWdXNI38OZlsQ0yTSWnOnQ6TgbKf.hm5W9M8qEBOcFijOMZh3/e', '59386005208', 'CREW', 'CABIN_CREW', 'ACTIVE', 3, 'IST', NULL),
  (53, 'Arda Kılıç', 'arda.kilic@crewline.example', '$2b$10$xs6vxxZ/reSuo50NqxcuKOtwJvu4.hoWGU3ooOFSFXEv3xs1qxMRy', '72341457430', 'CREW', 'CABIN_CREW', 'ACTIVE', 4, 'IST', NULL),
  (54, 'Nazlı Yıldız', 'nazli.yildiz@crewline.example', '$2b$10$HaV.9xVKMgjZVl6XNVegMumpwU5MkFUGwH08JICtbls/xsnWgEDl6', '35067867518', 'CREW', 'CABIN_CREW', 'ACTIVE', 5, 'IST', NULL),
  (55, 'Efe Ateş', 'efe.ates@crewline.example', '$2b$10$gr68QN.LBg2DKTLRsmrf9ORTjn5xxysGXHP1sED4G0HRX.Yz4wdiK', '34061666158', 'CREW', 'CABIN_CREW', 'ACTIVE', 6, 'IST', NULL),
  (56, 'Yusuf Kara', 'yusuf.kara@crewline.example', '$2b$10$tHEs63STAUOhFcij3s2Z/OGC3IIithcDSaSWfY/ZzxJK1tpWdPQnO', '14421212478', 'CREW', 'CABIN_CREW', 'ACTIVE', 7, 'IST', NULL),
  (57, 'Mustafa Kılıç', 'mustafa.kilic@crewline.example', '$2b$10$EYC2bY3eUBdVdfs6OgXs4e2FUW9ynoZQwi8Lsti7w.mw73YHRKq/G', '27913624666', 'CREW', 'CABIN_CREW', 'ACTIVE', 8, 'IST', NULL),
  (58, 'Seda Aksoy', 'seda.aksoy@crewline.example', '$2b$10$YgnIKRsqx8Qp6BHjkO18cOKdVgN89BoEIX6Y2wm9y8S.cG3dxDPaa', '21025427788', 'CREW', 'CABIN_CREW', 'STANDBY', 9, 'IST', NULL),
  (59, 'Kaan Yaman', 'kaan.yaman@crewline.example', '$2b$10$x0ftxTqX1k9A4q5dcAVuLukuj9gTVCsWy/isRJVpvj5yRienlPFPS', '25405245726', 'CREW', 'CABIN_CREW', 'STANDBY', 10, 'IST', NULL),
  (60, 'Ozan Tuncer', 'ozan.tuncer@crewline.example', '$2b$10$z8Yu5Ew06j/2oHVedmXeZ.MaMETyWoFv6Mvkrj3Gk/p5CGJCEOBai', '86140041790', 'CREW', 'CABIN_CREW', 'ACTIVE', 11, 'IST', NULL),
  (61, 'Levent Duman', 'levent.duman@crewline.example', '$2b$10$DIy0SbZwLQQLX50rGNtiSekdd3/ypgZKJNv9oUMV6Dgh3ApajKoHy', '41392029088', 'CREW', 'CABIN_CREW', 'ACTIVE', 12, 'IST', NULL),
  (62, 'Nihan Yıldız', 'nihan.yildiz@crewline.example', '$2b$10$Ggu0DCbkybKJVBs1ZE/XZu/dHkKGYMXLoSztroxCiLDeVVOyt6/Ym', '69032101956', 'CREW', 'CABIN_CREW', 'ACTIVE', 13, 'IST', NULL),
  (63, 'Gamze Polat', 'gamze.polat@crewline.example', '$2b$10$WW6D9qB4yqE5ed4BqhSZuevEAiMroimCdMWOo13VysxaAZ/5RKoBS', '61526013622', 'CREW', 'CABIN_CREW', 'ACTIVE', 14, 'IST', NULL),
  (64, 'Mehmet Şahin', 'mehmet.sahin@crewline.example', '$2b$10$Sp7PLsWx838YY3qP89LS6ensGEVNKWHkj5cm9ELWRvksYHphakp.K', '55958212692', 'CREW', 'CAPTAIN', 'ACTIVE', 1, 'SAW', NULL),
  (65, 'Alper Kılıç', 'alper.kilic@crewline.example', '$2b$10$ttmtB2BkWo2EUGJGKuOcmejgQ3P2U6ZkBQv1PUPQIXTaUFskE9HSW', '44640636946', 'CREW', 'CAPTAIN', 'ACTIVE', 2, 'SAW', NULL),
  (66, 'Büşra Kalkan', 'busra.kalkan@crewline.example', '$2b$10$FBRBJ9/up7WCKW9.b4rSUOfj2fOQ/ORSTOCADYLcmHbtT5LfeBmdS', '86254792496', 'CREW', 'CAPTAIN', 'ACTIVE', 3, 'SAW', NULL),
  (67, 'Ozan Arslan', 'ozan.arslan@crewline.example', '$2b$10$WWnyY14m6Jl8nGaxhGKZ4eaMLsTVF.Hbu.0.zgIFt7uP5N3WMKN4K', '79189945136', 'CREW', 'FIRST_OFFICER', 'STANDBY', 1, 'SAW', NULL),
  (68, 'Nevin Uçar', 'nevin.ucar@crewline.example', '$2b$10$xENVgNXt.3ob3GtUqFnBfuhkCef29ArrQjG0nA1HwmcsVVHhKywKi', '62719615142', 'CREW', 'FIRST_OFFICER', 'ACTIVE', 2, 'SAW', NULL),
  (69, 'Uğur Uysal', 'ugur.uysal@crewline.example', '$2b$10$.3UodzVyJpuWLstBBVspV.A97adIZzHoNhKfIva0tywfXdd9/SvFe', '77251648404', 'CREW', 'FIRST_OFFICER', 'ACTIVE', 3, 'SAW', NULL),
  (70, 'Yasemin Çelik', 'yasemin.celik@crewline.example', '$2b$10$xYEKxvMQ/K85fYYuUJTqmubH6KrMZDMn809eWYUDp4nzE2EwIvwhK', '59882096670', 'CREW', 'CABIN_CHIEF', 'ACTIVE', 1, 'SAW', NULL),
  (71, 'Kerem Duman', 'kerem.duman@crewline.example', '$2b$10$ZIns/6ENvtWTXhqptJxgee8zIcEn1p2XpNpr55bG6v16SHJ2HPe8K', '23455993246', 'CREW', 'CABIN_CHIEF', 'ACTIVE', 2, 'SAW', NULL),
  (72, 'Kerem Koç', 'kerem.koc@crewline.example', '$2b$10$YT/lWsQ7l7ZDWbBTg/mLC./vf9dGtwj18Of6LFJe4cYjMNp19SEQu', '25847209546', 'CREW', 'CABIN_CREW', 'ACTIVE', 1, 'SAW', NULL),
  (73, 'Ahmet Çakır', 'ahmet.cakir@crewline.example', '$2b$10$kaP4D.DvLlBYYuC.4aWAoOYIjHdGTaxyWIRzqDIcyXnJL8tAAgu12', '38484276406', 'CREW', 'CABIN_CREW', 'ACTIVE', 2, 'SAW', NULL),
  (74, 'Cem Avci', 'cem.avci@crewline.example', '$2b$10$rUihT0BDBlN1SAtLPQaUBuRRwtTDWTfeOH.k/qiT0swYuYFmzvFW6', '83345989414', 'CREW', 'CABIN_CREW', 'ACTIVE', 3, 'SAW', NULL),
  (75, 'Okan Keskin', 'okan.keskin@crewline.example', '$2b$10$MvSjqHU4BbsC9nqwHdDCMePWFnY4Yt5fhfvhPAXELGhBba14H4npK', '45621139180', 'CREW', 'CABIN_CREW', 'ACTIVE', 4, 'SAW', NULL),
  (76, 'İlknur Karaca', 'ilknur.karaca@crewline.example', '$2b$10$E6o17Ve9R8qfmy9nybCqwe5XRSkB/iW8gKPE7tEAfpo7djzWlaoRm', '53320348222', 'CREW', 'CABIN_CREW', 'ACTIVE', 5, 'SAW', NULL),
  (77, 'Mehmet Aydın', 'mehmet.aydin@crewline.example', '$2b$10$5iWhwXllhtWzmddL5Gc.nuk5Q3CRoTUrNjmsxMeovP5FrJVddTwDC', '76596157848', 'CREW', 'CABIN_CREW', 'STANDBY', 6, 'SAW', NULL),
  (78, 'Nihan Kurt', 'nihan.kurt@crewline.example', '$2b$10$rg9jHPwPXZXuOuILYVIiZO1ai7IBpBAr2NHXscoUVNT/nfpQLC61q', '29417143438', 'CREW', 'CABIN_CREW', 'UNAVAILABLE', 15, 'IST', TIMESTAMP(@d0 - INTERVAL 1300 DAY, '17:00')),
  (79, 'Hande Avci', 'hande.avci@crewline.example', '$2b$10$arti81ooCDiyv5IpOpoZCuD6WtbcfSdYqJDCvvLceiwW5shmbgAKG', '58954904790', 'CREW', 'FIRST_OFFICER', 'UNAVAILABLE', 16, 'IST', TIMESTAMP(@d0 - INTERVAL 200 DAY, '17:00'));

-- -----------------------------------------------------------------------------
-- 3. Certificates.  The actor is a Certificate Officer, so trg_crewcert_ai writes one
--    CertificateAuditLogs row per certificate (trg_cal_bi checks the role and numbers it).
--    expires_on is not stored: v_certificate_status derives it from CertificateTypes.
-- -----------------------------------------------------------------------------
SET @app_user_id = 3;   -- Selin Arslan, OFFICER

INSERT INTO CrewCertificates (certificate_id, user_id, certificate_type, aircraft_type_id, issued_on, is_frozen) VALUES
  (1, 8, 'MEDICAL', NULL, @d0 - INTERVAL 136 DAY, FALSE),
  (2, 8, 'TYPE_RATING', 4, @d0 - INTERVAL 32 DAY, FALSE),
  (3, 8, 'TYPE_RATING', 5, @d0 - INTERVAL 46 DAY, FALSE),
  (4, 8, 'SIMULATOR', 4, @d0 - INTERVAL 64 DAY, FALSE),
  (5, 8, 'SIMULATOR', 5, @d0 - INTERVAL 81 DAY, FALSE),
  (6, 8, 'INSTRUMENT', NULL, @d0 - INTERVAL 104 DAY, FALSE),
  (7, 8, 'LANGUAGE', NULL, @d0 - INTERVAL 979 DAY, FALSE),
  (8, 8, 'MCC', NULL, @d0 - INTERVAL 1666 DAY, FALSE),
  (9, 9, 'MEDICAL', NULL, @d0 - INTERVAL 36 DAY, FALSE),
  (10, 9, 'TYPE_RATING', 4, @d0 - INTERVAL 114 DAY, FALSE),
  (11, 9, 'TYPE_RATING', 5, @d0 - INTERVAL 137 DAY, FALSE),
  (12, 9, 'SIMULATOR', 4, @d0 - INTERVAL 53 DAY, FALSE),
  (13, 9, 'SIMULATOR', 5, @d0 - INTERVAL 78 DAY, FALSE),
  (14, 9, 'INSTRUMENT', NULL, @d0 - INTERVAL 180 DAY, FALSE),
  (15, 9, 'LANGUAGE', NULL, @d0 - INTERVAL 1004 DAY, FALSE),
  (16, 9, 'MCC', NULL, @d0 - INTERVAL 2090 DAY, FALSE),
  (17, 10, 'MEDICAL', NULL, @d0 - INTERVAL 48 DAY, FALSE),
  (18, 10, 'TYPE_RATING', 4, @d0 - INTERVAL 128 DAY, FALSE),
  (19, 10, 'TYPE_RATING', 5, @d0 - INTERVAL 80 DAY, FALSE),
  (20, 10, 'SIMULATOR', 4, @d0 - INTERVAL 105 DAY, FALSE),
  (21, 10, 'SIMULATOR', 5, @d0 - INTERVAL 55 DAY, FALSE),
  (22, 10, 'INSTRUMENT', NULL, @d0 - INTERVAL 44 DAY, FALSE),
  (23, 10, 'LANGUAGE', NULL, @d0 - INTERVAL 199 DAY, FALSE),
  (24, 10, 'MCC', NULL, @d0 - INTERVAL 3294 DAY, FALSE),
  (25, 11, 'MEDICAL', NULL, @d0 - INTERVAL 93 DAY, FALSE),
  (26, 11, 'TYPE_RATING', 4, @d0 - INTERVAL 106 DAY, FALSE),
  (27, 11, 'TYPE_RATING', 5, @d0 - INTERVAL 108 DAY, FALSE),
  (28, 11, 'SIMULATOR', 4, @d0 - INTERVAL 124 DAY, FALSE),
  (29, 11, 'SIMULATOR', 5, @d0 - INTERVAL 106 DAY, FALSE),
  (30, 11, 'INSTRUMENT', NULL, @d0 - INTERVAL 273 DAY, FALSE),
  (31, 11, 'LANGUAGE', NULL, @d0 - INTERVAL 741 DAY, FALSE),
  (32, 11, 'MCC', NULL, @d0 - INTERVAL 2066 DAY, FALSE),
  (33, 12, 'MEDICAL', NULL, @d0 - INTERVAL 41 DAY, FALSE),
  (34, 12, 'TYPE_RATING', 5, @d0 - INTERVAL 85 DAY, FALSE),
  (35, 12, 'TYPE_RATING', 6, @d0 - INTERVAL 36 DAY, FALSE),
  (36, 12, 'SIMULATOR', 5, @d0 - INTERVAL 44 DAY, FALSE),
  (37, 12, 'SIMULATOR', 6, @d0 - INTERVAL 52 DAY, FALSE),
  (38, 12, 'INSTRUMENT', NULL, @d0 - INTERVAL 215 DAY, FALSE),
  (39, 12, 'LANGUAGE', NULL, @d0 - INTERVAL 936 DAY, FALSE),
  (40, 12, 'MCC', NULL, @d0 - INTERVAL 3092 DAY, FALSE),
  (41, 13, 'MEDICAL', NULL, @d0 - INTERVAL 80 DAY, FALSE),
  (42, 13, 'TYPE_RATING', 5, @d0 - INTERVAL 49 DAY, FALSE),
  (43, 13, 'TYPE_RATING', 6, @d0 - INTERVAL 94 DAY, FALSE),
  (44, 13, 'SIMULATOR', 5, @d0 - INTERVAL 93 DAY, FALSE),
  (45, 13, 'SIMULATOR', 6, @d0 - INTERVAL 59 DAY, FALSE),
  (46, 13, 'INSTRUMENT', NULL, @d0 - INTERVAL 96 DAY, FALSE),
  (47, 13, 'LANGUAGE', NULL, @d0 - INTERVAL 1489 DAY, FALSE),
  (48, 13, 'MCC', NULL, @d0 - INTERVAL 1581 DAY, FALSE),
  (49, 14, 'MEDICAL', NULL, @d0 - INTERVAL 137 DAY, FALSE),
  (50, 14, 'TYPE_RATING', 1, @d0 - INTERVAL 44 DAY, FALSE),
  (51, 14, 'TYPE_RATING', 2, @d0 - INTERVAL 139 DAY, FALSE),
  (52, 14, 'SIMULATOR', 1, @d0 - INTERVAL 43 DAY, FALSE),
  (53, 14, 'SIMULATOR', 2, @d0 - INTERVAL 61 DAY, FALSE),
  (54, 14, 'INSTRUMENT', NULL, @d0 - INTERVAL 283 DAY, FALSE),
  (55, 14, 'LANGUAGE', NULL, @d0 - INTERVAL 799 DAY, FALSE),
  (56, 14, 'MCC', NULL, @d0 - INTERVAL 2527 DAY, FALSE),
  (57, 15, 'MEDICAL', NULL, @d0 - INTERVAL 118 DAY, FALSE),
  (58, 15, 'TYPE_RATING', 1, @d0 - INTERVAL 63 DAY, FALSE),
  (59, 15, 'TYPE_RATING', 2, @d0 - INTERVAL 126 DAY, FALSE),
  (60, 15, 'SIMULATOR', 1, @d0 - INTERVAL 45 DAY, FALSE),
  (61, 15, 'SIMULATOR', 2, @d0 - INTERVAL 47 DAY, FALSE),
  (62, 15, 'INSTRUMENT', NULL, @d0 - INTERVAL 127 DAY, FALSE),
  (63, 15, 'LANGUAGE', NULL, @d0 - INTERVAL 334 DAY, FALSE),
  (64, 15, 'MCC', NULL, @d0 - INTERVAL 2702 DAY, FALSE),
  (65, 16, 'MEDICAL', NULL, @d0 - INTERVAL 53 DAY, FALSE),
  (66, 16, 'TYPE_RATING', 1, @d0 - INTERVAL 32 DAY, FALSE),
  (67, 16, 'TYPE_RATING', 2, @d0 - INTERVAL 70 DAY, FALSE),
  (68, 16, 'SIMULATOR', 1, @d0 - INTERVAL 84 DAY, FALSE),
  (69, 16, 'SIMULATOR', 2, @d0 - INTERVAL 6 MONTH - INTERVAL 2 DAY, FALSE),
  (70, 16, 'INSTRUMENT', NULL, @d0 - INTERVAL 193 DAY, FALSE),
  (71, 16, 'LANGUAGE', NULL, @d0 - INTERVAL 1412 DAY, FALSE),
  (72, 16, 'MCC', NULL, @d0 - INTERVAL 3698 DAY, FALSE),
  (73, 17, 'MEDICAL', NULL, @d0 - INTERVAL 36 DAY, FALSE),
  (74, 17, 'TYPE_RATING', 1, @d0 - INTERVAL 6 MONTH - INTERVAL 5 DAY, FALSE),
  (75, 17, 'TYPE_RATING', 2, @d0 - INTERVAL 48 DAY, FALSE),
  (76, 17, 'SIMULATOR', 1, @d0 - INTERVAL 93 DAY, FALSE),
  (77, 17, 'SIMULATOR', 2, @d0 - INTERVAL 127 DAY, FALSE),
  (78, 17, 'INSTRUMENT', NULL, @d0 - INTERVAL 264 DAY, FALSE),
  (79, 17, 'LANGUAGE', NULL, @d0 - INTERVAL 729 DAY, FALSE),
  (80, 17, 'MCC', NULL, @d0 - INTERVAL 3949 DAY, FALSE),
  (81, 18, 'MEDICAL', NULL, @d0 - INTERVAL 51 DAY, FALSE),
  (82, 18, 'TYPE_RATING', 1, @d0 - INTERVAL 33 DAY, FALSE),
  (83, 18, 'TYPE_RATING', 2, @d0 - INTERVAL 32 DAY, FALSE),
  (84, 18, 'SIMULATOR', 1, @d0 - INTERVAL 77 DAY, FALSE),
  (85, 18, 'SIMULATOR', 2, @d0 - INTERVAL 41 DAY, FALSE),
  (86, 18, 'INSTRUMENT', NULL, @d0 - INTERVAL 286 DAY, FALSE),
  (87, 18, 'LANGUAGE', NULL, @d0 - INTERVAL 630 DAY, FALSE),
  (88, 18, 'MCC', NULL, @d0 - INTERVAL 2708 DAY, FALSE),
  (89, 19, 'MEDICAL', NULL, @d0 - INTERVAL 110 DAY, FALSE),
  (90, 19, 'TYPE_RATING', 1, @d0 - INTERVAL 62 DAY, FALSE),
  (91, 19, 'TYPE_RATING', 2, @d0 - INTERVAL 107 DAY, FALSE),
  (92, 19, 'SIMULATOR', 1, @d0 - INTERVAL 86 DAY, FALSE),
  (93, 19, 'SIMULATOR', 2, @d0 - INTERVAL 62 DAY, FALSE),
  (94, 19, 'INSTRUMENT', NULL, @d0 - INTERVAL 175 DAY, FALSE),
  (95, 19, 'LANGUAGE', NULL, @d0 - INTERVAL 283 DAY, FALSE),
  (96, 19, 'MCC', NULL, @d0 - INTERVAL 3510 DAY, FALSE),
  (97, 20, 'MEDICAL', NULL, @d0 - INTERVAL 101 DAY, FALSE),
  (98, 20, 'TYPE_RATING', 4, @d0 - INTERVAL 68 DAY, FALSE),
  (99, 20, 'TYPE_RATING', 5, @d0 - INTERVAL 130 DAY, FALSE),
  (100, 20, 'SIMULATOR', 4, @d0 - INTERVAL 129 DAY, FALSE),
  (101, 20, 'SIMULATOR', 5, @d0 - INTERVAL 123 DAY, FALSE),
  (102, 20, 'INSTRUMENT', NULL, @d0 - INTERVAL 279 DAY, FALSE),
  (103, 20, 'LANGUAGE', NULL, @d0 - INTERVAL 472 DAY, FALSE),
  (104, 20, 'MCC', NULL, @d0 - INTERVAL 3206 DAY, FALSE),
  (105, 21, 'MEDICAL', NULL, @d0 - INTERVAL 80 DAY, FALSE),
  (106, 21, 'TYPE_RATING', 4, @d0 - INTERVAL 82 DAY, FALSE),
  (107, 21, 'TYPE_RATING', 5, @d0 - INTERVAL 45 DAY, FALSE),
  (108, 21, 'SIMULATOR', 4, @d0 - INTERVAL 92 DAY, FALSE),
  (109, 21, 'SIMULATOR', 5, @d0 - INTERVAL 79 DAY, FALSE),
  (110, 21, 'INSTRUMENT', NULL, @d0 - INTERVAL 131 DAY, FALSE),
  (111, 21, 'LANGUAGE', NULL, @d0 - INTERVAL 1172 DAY, FALSE),
  (112, 21, 'MCC', NULL, @d0 - INTERVAL 1654 DAY, FALSE),
  (113, 22, 'MEDICAL', NULL, @d0 - INTERVAL 131 DAY, FALSE),
  (114, 22, 'TYPE_RATING', 4, @d0 - INTERVAL 38 DAY, FALSE),
  (115, 22, 'TYPE_RATING', 5, @d0 - INTERVAL 70 DAY, FALSE),
  (116, 22, 'SIMULATOR', 4, @d0 - INTERVAL 122 DAY, FALSE),
  (117, 22, 'SIMULATOR', 5, @d0 - INTERVAL 97 DAY, FALSE),
  (118, 22, 'INSTRUMENT', NULL, @d0 - INTERVAL 167 DAY, FALSE),
  (119, 22, 'LANGUAGE', NULL, @d0 - INTERVAL 1128 DAY, FALSE),
  (120, 22, 'MCC', NULL, @d0 - INTERVAL 3125 DAY, FALSE),
  (121, 23, 'MEDICAL', NULL, @d0 - INTERVAL 92 DAY, FALSE),
  (122, 23, 'TYPE_RATING', 4, @d0 - INTERVAL 116 DAY, FALSE),
  (123, 23, 'TYPE_RATING', 5, @d0 - INTERVAL 62 DAY, FALSE),
  (124, 23, 'SIMULATOR', 4, @d0 - INTERVAL 98 DAY, FALSE),
  (125, 23, 'SIMULATOR', 5, @d0 - INTERVAL 117 DAY, FALSE),
  (126, 23, 'INSTRUMENT', NULL, @d0 - INTERVAL 215 DAY, FALSE),
  (127, 23, 'LANGUAGE', NULL, @d0 - INTERVAL 1104 DAY, FALSE),
  (128, 23, 'MCC', NULL, @d0 - INTERVAL 2397 DAY, FALSE),
  (129, 24, 'MEDICAL', NULL, @d0 - INTERVAL 54 DAY, FALSE),
  (130, 24, 'TYPE_RATING', 4, @d0 - INTERVAL 107 DAY, FALSE),
  (131, 24, 'TYPE_RATING', 5, @d0 - INTERVAL 64 DAY, FALSE),
  (132, 24, 'SIMULATOR', 4, @d0 - INTERVAL 63 DAY, FALSE),
  (133, 24, 'SIMULATOR', 5, @d0 - INTERVAL 119 DAY, FALSE),
  (134, 24, 'INSTRUMENT', NULL, @d0 - INTERVAL 286 DAY, FALSE),
  (135, 24, 'LANGUAGE', NULL, @d0 - INTERVAL 972 DAY, FALSE),
  (136, 24, 'MCC', NULL, @d0 - INTERVAL 2477 DAY, FALSE),
  (137, 25, 'MEDICAL', NULL, @d0 - INTERVAL 150 DAY, FALSE),
  (138, 25, 'TYPE_RATING', 4, @d0 - INTERVAL 91 DAY, FALSE),
  (139, 25, 'TYPE_RATING', 5, @d0 - INTERVAL 85 DAY, FALSE),
  (140, 25, 'SIMULATOR', 4, @d0 - INTERVAL 77 DAY, FALSE),
  (141, 25, 'SIMULATOR', 5, @d0 - INTERVAL 98 DAY, FALSE),
  (142, 25, 'INSTRUMENT', NULL, @d0 - INTERVAL 134 DAY, FALSE),
  (143, 25, 'LANGUAGE', NULL, @d0 - INTERVAL 289 DAY, FALSE),
  (144, 25, 'MCC', NULL, @d0 - INTERVAL 2124 DAY, FALSE),
  (145, 26, 'MEDICAL', NULL, @d0 - INTERVAL 6 MONTH + INTERVAL 12 DAY, FALSE),
  (146, 26, 'TYPE_RATING', 4, @d0 - INTERVAL 85 DAY, FALSE),
  (147, 26, 'TYPE_RATING', 5, @d0 - INTERVAL 130 DAY, FALSE),
  (148, 26, 'SIMULATOR', 4, @d0 - INTERVAL 92 DAY, FALSE),
  (149, 26, 'SIMULATOR', 5, @d0 - INTERVAL 41 DAY, FALSE),
  (150, 26, 'INSTRUMENT', NULL, @d0 - INTERVAL 115 DAY, FALSE),
  (151, 26, 'LANGUAGE', NULL, @d0 - INTERVAL 187 DAY, FALSE),
  (152, 26, 'MCC', NULL, @d0 - INTERVAL 3775 DAY, FALSE),
  (153, 27, 'MEDICAL', NULL, @d0 - INTERVAL 127 DAY, FALSE),
  (154, 27, 'TYPE_RATING', 5, @d0 - INTERVAL 81 DAY, FALSE),
  (155, 27, 'TYPE_RATING', 6, @d0 - INTERVAL 64 DAY, FALSE),
  (156, 27, 'SIMULATOR', 5, @d0 - INTERVAL 114 DAY, FALSE),
  (157, 27, 'SIMULATOR', 6, @d0 - INTERVAL 109 DAY, FALSE),
  (158, 27, 'INSTRUMENT', NULL, @d0 - INTERVAL 179 DAY, FALSE),
  (159, 27, 'LANGUAGE', NULL, @d0 - INTERVAL 817 DAY, FALSE),
  (160, 27, 'MCC', NULL, @d0 - INTERVAL 3043 DAY, FALSE),
  (161, 28, 'MEDICAL', NULL, @d0 - INTERVAL 95 DAY, FALSE),
  (162, 28, 'TYPE_RATING', 5, @d0 - INTERVAL 139 DAY, FALSE),
  (163, 28, 'TYPE_RATING', 6, @d0 - INTERVAL 132 DAY, FALSE),
  (164, 28, 'SIMULATOR', 5, @d0 - INTERVAL 32 DAY, FALSE),
  (165, 28, 'SIMULATOR', 6, @d0 - INTERVAL 92 DAY, FALSE),
  (166, 28, 'INSTRUMENT', NULL, @d0 - INTERVAL 174 DAY, FALSE),
  (167, 28, 'LANGUAGE', NULL, @d0 - INTERVAL 791 DAY, FALSE),
  (168, 28, 'MCC', NULL, @d0 - INTERVAL 3751 DAY, FALSE),
  (169, 29, 'MEDICAL', NULL, @d0 - INTERVAL 123 DAY, FALSE),
  (170, 29, 'TYPE_RATING', 1, @d0 - INTERVAL 101 DAY, FALSE),
  (171, 29, 'TYPE_RATING', 2, @d0 - INTERVAL 44 DAY, FALSE),
  (172, 29, 'SIMULATOR', 1, @d0 - INTERVAL 121 DAY, FALSE),
  (173, 29, 'SIMULATOR', 2, @d0 - INTERVAL 55 DAY, FALSE),
  (174, 29, 'INSTRUMENT', NULL, @d0 - INTERVAL 34 DAY, FALSE),
  (175, 29, 'LANGUAGE', NULL, @d0 - INTERVAL 801 DAY, FALSE),
  (176, 29, 'MCC', NULL, @d0 - INTERVAL 1702 DAY, FALSE),
  (177, 30, 'MEDICAL', NULL, @d0 - INTERVAL 133 DAY, FALSE),
  (178, 30, 'TYPE_RATING', 1, @d0 - INTERVAL 35 DAY, FALSE),
  (179, 30, 'TYPE_RATING', 2, @d0 - INTERVAL 35 DAY, FALSE),
  (180, 30, 'SIMULATOR', 1, @d0 - INTERVAL 124 DAY, FALSE),
  (181, 30, 'SIMULATOR', 2, @d0 - INTERVAL 83 DAY, FALSE),
  (182, 30, 'INSTRUMENT', NULL, @d0 - INTERVAL 278 DAY, FALSE),
  (183, 30, 'LANGUAGE', NULL, @d0 - INTERVAL 643 DAY, FALSE),
  (184, 30, 'MCC', NULL, @d0 - INTERVAL 2924 DAY, FALSE),
  (185, 31, 'MEDICAL', NULL, @d0 - INTERVAL 132 DAY, FALSE),
  (186, 31, 'TYPE_RATING', 1, @d0 - INTERVAL 109 DAY, FALSE),
  (187, 31, 'TYPE_RATING', 2, @d0 - INTERVAL 119 DAY, FALSE),
  (188, 31, 'SIMULATOR', 1, @d0 - INTERVAL 87 DAY, FALSE),
  (189, 31, 'SIMULATOR', 2, @d0 - INTERVAL 122 DAY, FALSE),
  (190, 31, 'INSTRUMENT', NULL, @d0 - INTERVAL 68 DAY, FALSE),
  (191, 31, 'LANGUAGE', NULL, @d0 - INTERVAL 583 DAY, FALSE),
  (192, 31, 'MCC', NULL, @d0 - INTERVAL 3396 DAY, FALSE),
  (193, 32, 'MEDICAL', NULL, @d0 - INTERVAL 63 DAY, FALSE),
  (194, 32, 'TYPE_RATING', 1, @d0 - INTERVAL 59 DAY, FALSE),
  (195, 32, 'TYPE_RATING', 2, @d0 - INTERVAL 57 DAY, FALSE),
  (196, 32, 'SIMULATOR', 1, @d0 - INTERVAL 39 DAY, FALSE),
  (197, 32, 'SIMULATOR', 2, @d0 - INTERVAL 108 DAY, FALSE),
  (198, 32, 'INSTRUMENT', NULL, @d0 - INTERVAL 273 DAY, FALSE),
  (199, 32, 'LANGUAGE', NULL, @d0 - INTERVAL 1025 DAY, FALSE),
  (200, 32, 'MCC', NULL, @d0 - INTERVAL 1842 DAY, FALSE),
  (201, 33, 'MEDICAL', NULL, @d0 - INTERVAL 59 DAY, FALSE),
  (202, 33, 'TYPE_RATING', 1, @d0 - INTERVAL 35 DAY, FALSE),
  (203, 33, 'TYPE_RATING', 2, @d0 - INTERVAL 89 DAY, FALSE),
  (204, 33, 'SIMULATOR', 1, @d0 - INTERVAL 52 DAY, FALSE),
  (205, 33, 'SIMULATOR', 2, @d0 - INTERVAL 105 DAY, FALSE),
  (206, 33, 'INSTRUMENT', NULL, @d0 - INTERVAL 66 DAY, FALSE),
  (207, 33, 'LANGUAGE', NULL, @d0 - INTERVAL 1078 DAY, FALSE),
  (208, 33, 'MCC', NULL, @d0 - INTERVAL 2629 DAY, FALSE),
  (209, 34, 'MEDICAL', NULL, @d0 - INTERVAL 88 DAY, FALSE),
  (210, 34, 'TYPE_RATING', 1, @d0 - INTERVAL 77 DAY, FALSE),
  (211, 34, 'TYPE_RATING', 2, @d0 - INTERVAL 40 DAY, FALSE),
  (212, 34, 'SIMULATOR', 1, @d0 - INTERVAL 32 DAY, FALSE),
  (213, 34, 'SIMULATOR', 2, @d0 - INTERVAL 57 DAY, FALSE),
  (214, 34, 'INSTRUMENT', NULL, @d0 - INTERVAL 124 DAY, FALSE),
  (215, 34, 'LANGUAGE', NULL, @d0 - INTERVAL 713 DAY, FALSE),
  (216, 34, 'MCC', NULL, @d0 - INTERVAL 3049 DAY, FALSE),
  (217, 35, 'MEDICAL', NULL, @d0 - INTERVAL 57 DAY, FALSE),
  (218, 35, 'CRM', NULL, @d0 - INTERVAL 283 DAY, FALSE),
  (219, 35, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 398 DAY, FALSE),
  (220, 36, 'MEDICAL', NULL, @d0 - INTERVAL 105 DAY, FALSE),
  (221, 36, 'CRM', NULL, @d0 - INTERVAL 83 DAY, FALSE),
  (222, 36, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 223 DAY, FALSE),
  (223, 37, 'MEDICAL', NULL, @d0 - INTERVAL 54 DAY, FALSE),
  (224, 37, 'CRM', NULL, @d0 - INTERVAL 38 DAY, FALSE),
  (225, 37, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 597 DAY, FALSE),
  (226, 38, 'MEDICAL', NULL, @d0 - INTERVAL 121 DAY, FALSE),
  (227, 38, 'CRM', NULL, @d0 - INTERVAL 185 DAY, FALSE),
  (228, 38, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 280 DAY, FALSE),
  (229, 39, 'MEDICAL', NULL, @d0 - INTERVAL 58 DAY, FALSE),
  (230, 39, 'CRM', NULL, @d0 - INTERVAL 267 DAY, FALSE),
  (231, 39, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 191 DAY, FALSE),
  (232, 40, 'MEDICAL', NULL, @d0 - INTERVAL 92 DAY, FALSE),
  (233, 40, 'CRM', NULL, @d0 - INTERVAL 39 DAY, FALSE),
  (234, 40, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 566 DAY, FALSE),
  (235, 41, 'MEDICAL', NULL, @d0 - INTERVAL 75 DAY, FALSE),
  (236, 41, 'CRM', NULL, @d0 - INTERVAL 235 DAY, FALSE),
  (237, 41, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 555 DAY, FALSE),
  (238, 42, 'MEDICAL', NULL, @d0 - INTERVAL 50 DAY, FALSE),
  (239, 42, 'CRM', NULL, @d0 - INTERVAL 224 DAY, FALSE),
  (240, 42, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 440 DAY, FALSE),
  (241, 43, 'MEDICAL', NULL, @d0 - INTERVAL 89 DAY, FALSE),
  (242, 43, 'CRM', NULL, @d0 - INTERVAL 72 DAY, FALSE),
  (243, 43, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 312 DAY, FALSE),
  (244, 44, 'MEDICAL', NULL, @d0 - INTERVAL 89 DAY, FALSE),
  (245, 44, 'CRM', NULL, @d0 - INTERVAL 166 DAY, FALSE),
  (246, 44, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 383 DAY, FALSE),
  (247, 45, 'MEDICAL', NULL, @d0 - INTERVAL 48 DAY, FALSE),
  (248, 45, 'CRM', NULL, @d0 - INTERVAL 283 DAY, FALSE),
  (249, 45, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 509 DAY, FALSE),
  (250, 46, 'MEDICAL', NULL, @d0 - INTERVAL 65 DAY, FALSE),
  (251, 46, 'CRM', NULL, @d0 - INTERVAL 199 DAY, FALSE),
  (252, 46, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 362 DAY, FALSE),
  (253, 47, 'MEDICAL', NULL, @d0 - INTERVAL 88 DAY, FALSE),
  (254, 47, 'CRM', NULL, @d0 - INTERVAL 57 DAY, FALSE),
  (255, 47, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 299 DAY, FALSE),
  (256, 48, 'MEDICAL', NULL, @d0 - INTERVAL 94 DAY, FALSE),
  (257, 48, 'CRM', NULL, @d0 - INTERVAL 180 DAY, FALSE),
  (258, 48, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 436 DAY, FALSE),
  (259, 49, 'MEDICAL', NULL, @d0 - INTERVAL 105 DAY, FALSE),
  (260, 49, 'CRM', NULL, @d0 - INTERVAL 31 DAY, FALSE),
  (261, 49, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 545 DAY, FALSE),
  (262, 50, 'MEDICAL', NULL, @d0 - INTERVAL 102 DAY, FALSE),
  (263, 50, 'CRM', NULL, @d0 - INTERVAL 297 DAY, FALSE),
  (264, 50, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 299 DAY, FALSE),
  (265, 51, 'MEDICAL', NULL, @d0 - INTERVAL 126 DAY, FALSE),
  (266, 51, 'CRM', NULL, @d0 - INTERVAL 91 DAY, FALSE),
  (267, 51, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 451 DAY, FALSE),
  (268, 52, 'MEDICAL', NULL, @d0 - INTERVAL 82 DAY, FALSE),
  (269, 52, 'CRM', NULL, @d0 - INTERVAL 251 DAY, FALSE),
  (270, 52, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 110 DAY, FALSE),
  (271, 53, 'MEDICAL', NULL, @d0 - INTERVAL 44 DAY, FALSE),
  (272, 53, 'CRM', NULL, @d0 - INTERVAL 166 DAY, FALSE),
  (273, 53, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 326 DAY, FALSE),
  (274, 54, 'MEDICAL', NULL, @d0 - INTERVAL 45 DAY, FALSE),
  (275, 54, 'CRM', NULL, @d0 - INTERVAL 73 DAY, FALSE),
  (276, 54, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 169 DAY, FALSE),
  (277, 55, 'MEDICAL', NULL, @d0 - INTERVAL 85 DAY, FALSE),
  (278, 55, 'CRM', NULL, @d0 - INTERVAL 44 DAY, FALSE),
  (279, 55, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 566 DAY, FALSE),
  (280, 56, 'MEDICAL', NULL, @d0 - INTERVAL 76 DAY, FALSE),
  (281, 56, 'CRM', NULL, @d0 - INTERVAL 219 DAY, FALSE),
  (282, 56, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 258 DAY, FALSE),
  (283, 57, 'MEDICAL', NULL, @d0 - INTERVAL 62 DAY, FALSE),
  (284, 57, 'CRM', NULL, @d0 - INTERVAL 116 DAY, FALSE),
  (285, 57, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 497 DAY, FALSE),
  (286, 58, 'MEDICAL', NULL, @d0 - INTERVAL 109 DAY, FALSE),
  (287, 58, 'CRM', NULL, @d0 - INTERVAL 287 DAY, FALSE),
  (288, 58, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 177 DAY, FALSE),
  (289, 59, 'MEDICAL', NULL, @d0 - INTERVAL 83 DAY, FALSE),
  (290, 59, 'CRM', NULL, @d0 - INTERVAL 258 DAY, FALSE),
  (291, 59, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 522 DAY, FALSE),
  (292, 60, 'MEDICAL', NULL, @d0 - INTERVAL 112 DAY, FALSE),
  (293, 60, 'CRM', NULL, @d0 - INTERVAL 12 MONTH + INTERVAL 20 DAY, FALSE),
  (294, 60, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 345 DAY, FALSE),
  (295, 61, 'MEDICAL', NULL, @d0 - INTERVAL 6 MONTH - INTERVAL 3 DAY, FALSE),
  (296, 61, 'CRM', NULL, @d0 - INTERVAL 118 DAY, FALSE),
  (297, 61, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 254 DAY, FALSE),
  (298, 62, 'MEDICAL', NULL, @d0 - INTERVAL 114 DAY, FALSE),
  (299, 62, 'CRM', NULL, @d0 - INTERVAL 173 DAY, FALSE),
  (300, 62, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 42 DAY, FALSE),
  (301, 63, 'MEDICAL', NULL, @d0 - INTERVAL 118 DAY, FALSE),
  (302, 63, 'CRM', NULL, @d0 - INTERVAL 179 DAY, FALSE),
  (303, 63, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 458 DAY, FALSE),
  (304, 64, 'MEDICAL', NULL, @d0 - INTERVAL 100 DAY, FALSE),
  (305, 64, 'TYPE_RATING', 3, @d0 - INTERVAL 65 DAY, FALSE),
  (306, 64, 'SIMULATOR', 3, @d0 - INTERVAL 86 DAY, FALSE),
  (307, 64, 'INSTRUMENT', NULL, @d0 - INTERVAL 40 DAY, FALSE),
  (308, 64, 'LANGUAGE', NULL, @d0 - INTERVAL 512 DAY, FALSE),
  (309, 64, 'MCC', NULL, @d0 - INTERVAL 3844 DAY, FALSE),
  (310, 65, 'MEDICAL', NULL, @d0 - INTERVAL 107 DAY, FALSE),
  (311, 65, 'TYPE_RATING', 3, @d0 - INTERVAL 125 DAY, FALSE),
  (312, 65, 'SIMULATOR', 3, @d0 - INTERVAL 118 DAY, FALSE),
  (313, 65, 'INSTRUMENT', NULL, @d0 - INTERVAL 35 DAY, FALSE),
  (314, 65, 'LANGUAGE', NULL, @d0 - INTERVAL 261 DAY, FALSE),
  (315, 65, 'MCC', NULL, @d0 - INTERVAL 3652 DAY, FALSE),
  (316, 66, 'MEDICAL', NULL, @d0 - INTERVAL 109 DAY, FALSE),
  (317, 66, 'TYPE_RATING', 3, @d0 - INTERVAL 51 DAY, FALSE),
  (318, 66, 'SIMULATOR', 3, @d0 - INTERVAL 74 DAY, FALSE),
  (319, 66, 'INSTRUMENT', NULL, @d0 - INTERVAL 198 DAY, FALSE),
  (320, 66, 'LANGUAGE', NULL, @d0 - INTERVAL 157 DAY, FALSE),
  (321, 66, 'MCC', NULL, @d0 - INTERVAL 2739 DAY, FALSE),
  (322, 67, 'MEDICAL', NULL, @d0 - INTERVAL 128 DAY, FALSE),
  (323, 67, 'TYPE_RATING', 3, @d0 - INTERVAL 106 DAY, FALSE),
  (324, 67, 'SIMULATOR', 3, @d0 - INTERVAL 115 DAY, FALSE),
  (325, 67, 'INSTRUMENT', NULL, @d0 - INTERVAL 191 DAY, FALSE),
  (326, 67, 'LANGUAGE', NULL, @d0 - INTERVAL 1124 DAY, FALSE),
  (327, 67, 'MCC', NULL, @d0 - INTERVAL 2932 DAY, FALSE),
  (328, 68, 'MEDICAL', NULL, @d0 - INTERVAL 71 DAY, FALSE),
  (329, 68, 'TYPE_RATING', 3, @d0 - INTERVAL 86 DAY, FALSE),
  (330, 68, 'SIMULATOR', 3, @d0 - INTERVAL 117 DAY, FALSE),
  (331, 68, 'INSTRUMENT', NULL, @d0 - INTERVAL 137 DAY, FALSE),
  (332, 68, 'LANGUAGE', NULL, @d0 - INTERVAL 116 DAY, FALSE),
  (333, 68, 'MCC', NULL, @d0 - INTERVAL 2538 DAY, FALSE),
  (334, 69, 'MEDICAL', NULL, @d0 - INTERVAL 109 DAY, FALSE),
  (335, 69, 'TYPE_RATING', 2, @d0 - INTERVAL 102 DAY, FALSE),
  (336, 69, 'TYPE_RATING', 3, @d0 - INTERVAL 57 DAY, FALSE),
  (337, 69, 'SIMULATOR', 2, @d0 - INTERVAL 139 DAY, FALSE),
  (338, 69, 'SIMULATOR', 3, @d0 - INTERVAL 131 DAY, FALSE),
  (339, 69, 'INSTRUMENT', NULL, @d0 - INTERVAL 282 DAY, FALSE),
  (340, 69, 'LANGUAGE', NULL, @d0 - INTERVAL 601 DAY, FALSE),
  (341, 69, 'MCC', NULL, @d0 - INTERVAL 1956 DAY, FALSE),
  (342, 70, 'MEDICAL', NULL, @d0 - INTERVAL 83 DAY, FALSE),
  (343, 70, 'CRM', NULL, @d0 - INTERVAL 276 DAY, FALSE),
  (344, 70, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 170 DAY, FALSE),
  (345, 71, 'MEDICAL', NULL, @d0 - INTERVAL 112 DAY, FALSE),
  (346, 71, 'CRM', NULL, @d0 - INTERVAL 240 DAY, FALSE),
  (347, 71, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 288 DAY, FALSE),
  (348, 72, 'MEDICAL', NULL, @d0 - INTERVAL 75 DAY, FALSE),
  (349, 72, 'CRM', NULL, @d0 - INTERVAL 160 DAY, FALSE),
  (350, 72, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 470 DAY, FALSE),
  (351, 73, 'MEDICAL', NULL, @d0 - INTERVAL 54 DAY, FALSE),
  (352, 73, 'CRM', NULL, @d0 - INTERVAL 56 DAY, FALSE),
  (353, 73, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 282 DAY, FALSE),
  (354, 74, 'MEDICAL', NULL, @d0 - INTERVAL 78 DAY, FALSE),
  (355, 74, 'CRM', NULL, @d0 - INTERVAL 82 DAY, FALSE),
  (356, 74, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 35 DAY, FALSE),
  (357, 75, 'MEDICAL', NULL, @d0 - INTERVAL 107 DAY, FALSE),
  (358, 75, 'CRM', NULL, @d0 - INTERVAL 119 DAY, FALSE),
  (359, 75, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 421 DAY, FALSE),
  (360, 76, 'MEDICAL', NULL, @d0 - INTERVAL 110 DAY, FALSE),
  (361, 76, 'CRM', NULL, @d0 - INTERVAL 256 DAY, FALSE),
  (362, 76, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 372 DAY, FALSE),
  (363, 77, 'MEDICAL', NULL, @d0 - INTERVAL 36 DAY, FALSE),
  (364, 77, 'CRM', NULL, @d0 - INTERVAL 56 DAY, FALSE),
  (365, 77, 'DANGEROUS_GOODS', NULL, @d0 - INTERVAL 478 DAY, FALSE);

-- an officer freezes a type rating pending a line check (audit action FREEZE)
SET @app_user_id = 4;   -- Murat Koç, OFFICER
UPDATE CrewCertificates SET is_frozen = TRUE WHERE certificate_id = 211;   -- Okan Tuncer, A321neo

-- a medical is renewed (new issue date; audit action UPDATE)
UPDATE CrewCertificates SET issued_on = @d0 - INTERVAL 1 DAY WHERE certificate_id = 137;   -- Tolga Kılıç

-- -----------------------------------------------------------------------------
-- 4. Flights (CL = fictional CrewLine carrier) and actual block times of flown legs
-- -----------------------------------------------------------------------------
INSERT INTO Flights (flight_id, flight_number, aircraft_type_id, departure_airport_code, arrival_airport_code,
                     departure_utc, arrival_utc, flight_status) VALUES
  (1, 'CL001', 5, 'IST', 'JFK', TIMESTAMP(@d0 - INTERVAL 26 DAY, '10:00'), TIMESTAMP(@d0 - INTERVAL 26 DAY, '21:00'), 'COMPLETED'),
  (2, 'CL002', 5, 'JFK', 'IST', TIMESTAMP(@d0 - INTERVAL 24 DAY, '00:30'), TIMESTAMP(@d0 - INTERVAL 24 DAY, '10:40'), 'COMPLETED'),
  (3, 'CL2140', 1, 'IST', 'ESB', TIMESTAMP(@d0 - INTERVAL 21 DAY, '05:30'), TIMESTAMP(@d0 - INTERVAL 21 DAY, '06:35'), 'COMPLETED'),
  (4, 'CL2141', 1, 'ESB', 'IST', TIMESTAMP(@d0 - INTERVAL 21 DAY, '07:30'), TIMESTAMP(@d0 - INTERVAL 21 DAY, '08:40'), 'COMPLETED'),
  (5, 'CL052', 5, 'IST', 'NRT', TIMESTAMP(@d0 - INTERVAL 20 DAY, '11:00'), TIMESTAMP(@d0 - INTERVAL 20 DAY, '23:45'), 'COMPLETED'),
  (6, 'CL053', 5, 'NRT', 'IST', TIMESTAMP(@d0 - INTERVAL 17 DAY, '02:00'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '15:30'), 'COMPLETED'),
  (7, 'CL2310', 2, 'IST', 'ADB', TIMESTAMP(@d0 - INTERVAL 18 DAY, '06:00'), TIMESTAMP(@d0 - INTERVAL 18 DAY, '07:10'), 'COMPLETED'),
  (8, 'CL2311', 2, 'ADB', 'IST', TIMESTAMP(@d0 - INTERVAL 18 DAY, '08:05'), TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:20'), 'COMPLETED'),
  (9, 'CL3120', 3, 'SAW', 'ADB', TIMESTAMP(@d0 - INTERVAL 17 DAY, '06:00'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '07:05'), 'COMPLETED'),
  (10, 'CL3121', 3, 'ADB', 'SAW', TIMESTAMP(@d0 - INTERVAL 17 DAY, '08:00'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:10'), 'COMPLETED'),
  (11, 'CL2420', 1, 'IST', 'AYT', TIMESTAMP(@d0 - INTERVAL 16 DAY, '07:00'), TIMESTAMP(@d0 - INTERVAL 16 DAY, '08:20'), 'COMPLETED'),
  (12, 'CL2421', 1, 'AYT', 'IST', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:15'), TIMESTAMP(@d0 - INTERVAL 16 DAY, '10:40'), 'COMPLETED'),
  (13, 'CL760', 4, 'IST', 'DXB', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00'), TIMESTAMP(@d0 - INTERVAL 15 DAY, '13:30'), 'COMPLETED'),
  (14, 'CL761', 4, 'DXB', 'IST', TIMESTAMP(@d0 - INTERVAL 14 DAY, '14:00'), TIMESTAMP(@d0 - INTERVAL 14 DAY, '18:45'), 'COMPLETED'),
  (15, 'CL1520', 2, 'IST', 'FRA', TIMESTAMP(@d0 - INTERVAL 13 DAY, '05:00'), TIMESTAMP(@d0 - INTERVAL 13 DAY, '08:15'), 'COMPLETED'),
  (16, 'CL1521', 2, 'FRA', 'IST', TIMESTAMP(@d0 - INTERVAL 13 DAY, '09:15'), TIMESTAMP(@d0 - INTERVAL 13 DAY, '12:20'), 'COMPLETED'),
  (17, 'CL001', 5, 'IST', 'JFK', TIMESTAMP(@d0 - INTERVAL 12 DAY, '10:00'), TIMESTAMP(@d0 - INTERVAL 12 DAY, '21:00'), 'COMPLETED'),
  (18, 'CL002', 5, 'JFK', 'IST', TIMESTAMP(@d0 - INTERVAL 10 DAY, '00:30'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '10:40'), 'COMPLETED'),
  (19, 'CL8810', 6, 'IST', 'FRA', TIMESTAMP(@d0 - INTERVAL 11 DAY, '22:00'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '01:15'), 'COMPLETED'),
  (20, 'CL8811', 6, 'FRA', 'IST', TIMESTAMP(@d0 - INTERVAL 10 DAY, '02:30'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '05:40'), 'COMPLETED'),
  (21, 'CL1980', 1, 'IST', 'LHR', TIMESTAMP(@d0 - INTERVAL 10 DAY, '06:30'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '10:30'), 'COMPLETED'),
  (22, 'CL1981', 1, 'LHR', 'IST', TIMESTAMP(@d0 - INTERVAL 9 DAY, '08:00'), TIMESTAMP(@d0 - INTERVAL 9 DAY, '11:45'), 'COMPLETED'),
  (23, 'CL2140', 1, 'IST', 'ESB', TIMESTAMP(@d0 - INTERVAL 9 DAY, '05:30'), TIMESTAMP(@d0 - INTERVAL 9 DAY, '06:35'), 'COMPLETED'),
  (24, 'CL2141', 1, 'ESB', 'IST', TIMESTAMP(@d0 - INTERVAL 9 DAY, '07:30'), TIMESTAMP(@d0 - INTERVAL 9 DAY, '08:40'), 'COMPLETED'),
  (25, 'CL3240', 3, 'SAW', 'AYT', TIMESTAMP(@d0 - INTERVAL 8 DAY, '07:30'), TIMESTAMP(@d0 - INTERVAL 8 DAY, '08:50'), 'COMPLETED'),
  (26, 'CL3241', 3, 'AYT', 'SAW', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:45'), TIMESTAMP(@d0 - INTERVAL 8 DAY, '11:05'), 'COMPLETED'),
  (27, 'CL052', 5, 'IST', 'NRT', TIMESTAMP(@d0 - INTERVAL 6 DAY, '11:00'), TIMESTAMP(@d0 - INTERVAL 6 DAY, '23:45'), 'COMPLETED'),
  (28, 'CL053', 5, 'NRT', 'IST', TIMESTAMP(@d0 - INTERVAL 3 DAY, '02:00'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '15:30'), 'COMPLETED'),
  (29, 'CL2310', 2, 'IST', 'ADB', TIMESTAMP(@d0 - INTERVAL 4 DAY, '15:00'), TIMESTAMP(@d0 - INTERVAL 4 DAY, '16:10'), 'COMPLETED'),
  (30, 'CL2311', 2, 'ADB', 'IST', TIMESTAMP(@d0 - INTERVAL 4 DAY, '17:05'), TIMESTAMP(@d0 - INTERVAL 4 DAY, '18:20'), 'COMPLETED'),
  (31, 'CL2140', 1, 'IST', 'ESB', TIMESTAMP(@d0 - INTERVAL 3 DAY, '13:00'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '14:05'), 'COMPLETED'),
  (32, 'CL2141', 1, 'ESB', 'IST', TIMESTAMP(@d0 - INTERVAL 3 DAY, '15:00'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '16:10'), 'COMPLETED'),
  (33, 'CL1520', 2, 'IST', 'FRA', TIMESTAMP(@d0 - INTERVAL 2 DAY, '05:00'), TIMESTAMP(@d0 - INTERVAL 2 DAY, '08:15'), 'COMPLETED'),
  (34, 'CL1521', 2, 'FRA', 'IST', TIMESTAMP(@d0 - INTERVAL 2 DAY, '09:15'), TIMESTAMP(@d0 - INTERVAL 2 DAY, '12:20'), 'COMPLETED'),
  (35, 'CL3120', 3, 'SAW', 'ADB', TIMESTAMP(@d0 - INTERVAL 1 DAY, '12:00'), TIMESTAMP(@d0 - INTERVAL 1 DAY, '13:05'), 'COMPLETED'),
  (36, 'CL3121', 3, 'ADB', 'SAW', TIMESTAMP(@d0 - INTERVAL 1 DAY, '14:00'), TIMESTAMP(@d0 - INTERVAL 1 DAY, '15:10'), 'COMPLETED'),
  (37, 'CL2140', 1, 'IST', 'ESB', TIMESTAMP(@d0 + INTERVAL 1 DAY, '05:30'), TIMESTAMP(@d0 + INTERVAL 1 DAY, '06:35'), 'CONFIRMED'),
  (38, 'CL2141', 1, 'ESB', 'IST', TIMESTAMP(@d0 + INTERVAL 1 DAY, '07:30'), TIMESTAMP(@d0 + INTERVAL 1 DAY, '08:40'), 'CONFIRMED'),
  (39, 'CL3120', 3, 'SAW', 'ADB', TIMESTAMP(@d0 + INTERVAL 1 DAY, '06:00'), TIMESTAMP(@d0 + INTERVAL 1 DAY, '07:05'), 'CONFIRMED'),
  (40, 'CL3121', 3, 'ADB', 'SAW', TIMESTAMP(@d0 + INTERVAL 1 DAY, '08:00'), TIMESTAMP(@d0 + INTERVAL 1 DAY, '09:10'), 'CONFIRMED'),
  (41, 'CL2310', 2, 'IST', 'ADB', TIMESTAMP(@d0 + INTERVAL 2 DAY, '06:00'), TIMESTAMP(@d0 + INTERVAL 2 DAY, '07:10'), 'CONFIRMED'),
  (42, 'CL2311', 2, 'ADB', 'IST', TIMESTAMP(@d0 + INTERVAL 2 DAY, '08:05'), TIMESTAMP(@d0 + INTERVAL 2 DAY, '09:20'), 'CONFIRMED'),
  (43, 'CL8810', 6, 'IST', 'FRA', TIMESTAMP(@d0 + INTERVAL 2 DAY, '22:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '01:15'), 'CONFIRMED'),
  (44, 'CL8811', 6, 'FRA', 'IST', TIMESTAMP(@d0 + INTERVAL 3 DAY, '02:30'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '05:40'), 'CONFIRMED'),
  (45, 'CL2420', 1, 'IST', 'AYT', TIMESTAMP(@d0 + INTERVAL 2 DAY, '07:00'), TIMESTAMP(@d0 + INTERVAL 2 DAY, '08:20'), 'CANCELLED'),
  (46, 'CL2421', 1, 'AYT', 'IST', TIMESTAMP(@d0 + INTERVAL 2 DAY, '09:15'), TIMESTAMP(@d0 + INTERVAL 2 DAY, '10:40'), 'CANCELLED'),
  (47, 'CL1520', 2, 'IST', 'FRA', TIMESTAMP(@d0 + INTERVAL 3 DAY, '05:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '08:15'), 'PLANNED'),
  (48, 'CL1521', 2, 'FRA', 'IST', TIMESTAMP(@d0 + INTERVAL 3 DAY, '09:15'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '12:20'), 'PLANNED'),
  (49, 'CL001', 5, 'IST', 'JFK', TIMESTAMP(@d0 + INTERVAL 3 DAY, '10:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '21:00'), 'PLANNED'),
  (50, 'CL002', 5, 'JFK', 'IST', TIMESTAMP(@d0 + INTERVAL 5 DAY, '00:30'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '10:40'), 'PLANNED'),
  (51, 'CL1980', 1, 'IST', 'LHR', TIMESTAMP(@d0 + INTERVAL 4 DAY, '06:30'), TIMESTAMP(@d0 + INTERVAL 4 DAY, '10:30'), 'PLANNED'),
  (52, 'CL1981', 1, 'LHR', 'IST', TIMESTAMP(@d0 + INTERVAL 5 DAY, '08:00'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '11:45'), 'PLANNED'),
  (53, 'CL760', 4, 'IST', 'DXB', TIMESTAMP(@d0 + INTERVAL 4 DAY, '09:00'), TIMESTAMP(@d0 + INTERVAL 4 DAY, '13:30'), 'PLANNED'),
  (54, 'CL761', 4, 'DXB', 'IST', TIMESTAMP(@d0 + INTERVAL 5 DAY, '14:00'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '18:45'), 'PLANNED'),
  (55, 'CL3240', 3, 'SAW', 'AYT', TIMESTAMP(@d0 + INTERVAL 5 DAY, '07:30'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '08:50'), 'PLANNED'),
  (56, 'CL3241', 3, 'AYT', 'SAW', TIMESTAMP(@d0 + INTERVAL 5 DAY, '09:45'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '11:05'), 'PLANNED'),
  (57, 'CL2140', 1, 'IST', 'ESB', TIMESTAMP(@d0 + INTERVAL 6 DAY, '05:30'), TIMESTAMP(@d0 + INTERVAL 6 DAY, '06:35'), 'PLANNED'),
  (58, 'CL2141', 1, 'ESB', 'IST', TIMESTAMP(@d0 + INTERVAL 6 DAY, '07:30'), TIMESTAMP(@d0 + INTERVAL 6 DAY, '08:40'), 'PLANNED'),
  (59, 'CL2310', 2, 'IST', 'ADB', TIMESTAMP(@d0 + INTERVAL 6 DAY, '06:00'), TIMESTAMP(@d0 + INTERVAL 6 DAY, '07:10'), 'PLANNED'),
  (60, 'CL2311', 2, 'ADB', 'IST', TIMESTAMP(@d0 + INTERVAL 6 DAY, '08:05'), TIMESTAMP(@d0 + INTERVAL 6 DAY, '09:20'), 'PLANNED'),
  (61, 'CL2150', 1, 'IST', 'ESB', TIMESTAMP(@d0 + INTERVAL 3 DAY, '23:49'), TIMESTAMP(@d0 + INTERVAL 4 DAY, '00:54'), 'PLANNED'),
  (62, 'CL2350', 2, 'IST', 'ADB', TIMESTAMP(@d0 + INTERVAL 3 DAY, '23:50'), TIMESTAMP(@d0 + INTERVAL 4 DAY, '01:00'), 'PLANNED');

INSERT INTO FlightActuals (flight_id, actual_block_out_utc, actual_block_in_utc, recorded_at_utc) VALUES
  (1, TIMESTAMP(@d0 - INTERVAL 26 DAY, '10:20'), TIMESTAMP(@d0 - INTERVAL 26 DAY, '21:26'), TIMESTAMP(@d0 - INTERVAL 26 DAY, '21:46')),
  (2, TIMESTAMP(@d0 - INTERVAL 24 DAY, '00:42'), TIMESTAMP(@d0 - INTERVAL 24 DAY, '10:50'), TIMESTAMP(@d0 - INTERVAL 24 DAY, '11:10')),
  (3, TIMESTAMP(@d0 - INTERVAL 21 DAY, '05:44'), TIMESTAMP(@d0 - INTERVAL 21 DAY, '06:48'), TIMESTAMP(@d0 - INTERVAL 21 DAY, '07:08')),
  (4, TIMESTAMP(@d0 - INTERVAL 21 DAY, '07:30'), TIMESTAMP(@d0 - INTERVAL 21 DAY, '08:37'), TIMESTAMP(@d0 - INTERVAL 21 DAY, '08:57')),
  (5, TIMESTAMP(@d0 - INTERVAL 20 DAY, '11:14'), TIMESTAMP(@d0 - INTERVAL 19 DAY, '00:03'), TIMESTAMP(@d0 - INTERVAL 19 DAY, '00:23')),
  (6, TIMESTAMP(@d0 - INTERVAL 17 DAY, '02:06'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '15:31'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '15:51')),
  (7, TIMESTAMP(@d0 - INTERVAL 18 DAY, '06:05'), TIMESTAMP(@d0 - INTERVAL 18 DAY, '07:24'), TIMESTAMP(@d0 - INTERVAL 18 DAY, '07:44')),
  (8, TIMESTAMP(@d0 - INTERVAL 18 DAY, '08:20'), TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:34'), TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:54')),
  (9, TIMESTAMP(@d0 - INTERVAL 17 DAY, '06:00'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '07:09'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '07:29')),
  (10, TIMESTAMP(@d0 - INTERVAL 17 DAY, '08:32'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:43'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '10:03')),
  (11, TIMESTAMP(@d0 - INTERVAL 16 DAY, '07:00'), TIMESTAMP(@d0 - INTERVAL 16 DAY, '08:29'), TIMESTAMP(@d0 - INTERVAL 16 DAY, '08:49')),
  (12, TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:17'), TIMESTAMP(@d0 - INTERVAL 16 DAY, '10:42'), TIMESTAMP(@d0 - INTERVAL 16 DAY, '11:02')),
  (13, TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:51'), TIMESTAMP(@d0 - INTERVAL 15 DAY, '14:28'), TIMESTAMP(@d0 - INTERVAL 15 DAY, '14:48')),
  (14, TIMESTAMP(@d0 - INTERVAL 14 DAY, '14:00'), TIMESTAMP(@d0 - INTERVAL 14 DAY, '18:38'), TIMESTAMP(@d0 - INTERVAL 14 DAY, '18:58')),
  (15, TIMESTAMP(@d0 - INTERVAL 13 DAY, '05:00'), TIMESTAMP(@d0 - INTERVAL 13 DAY, '08:21'), TIMESTAMP(@d0 - INTERVAL 13 DAY, '08:41')),
  (16, TIMESTAMP(@d0 - INTERVAL 13 DAY, '10:29'), TIMESTAMP(@d0 - INTERVAL 13 DAY, '13:31'), TIMESTAMP(@d0 - INTERVAL 13 DAY, '13:51')),
  (17, TIMESTAMP(@d0 - INTERVAL 12 DAY, '10:07'), TIMESTAMP(@d0 - INTERVAL 12 DAY, '21:08'), TIMESTAMP(@d0 - INTERVAL 12 DAY, '21:28')),
  (18, TIMESTAMP(@d0 - INTERVAL 10 DAY, '00:30'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '10:41'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '11:01')),
  (19, TIMESTAMP(@d0 - INTERVAL 11 DAY, '22:14'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '01:30'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '01:50')),
  (20, TIMESTAMP(@d0 - INTERVAL 10 DAY, '02:58'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '06:11'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '06:31')),
  (21, TIMESTAMP(@d0 - INTERVAL 10 DAY, '07:22'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '11:28'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '11:48')),
  (22, TIMESTAMP(@d0 - INTERVAL 9 DAY, '08:12'), TIMESTAMP(@d0 - INTERVAL 9 DAY, '11:57'), TIMESTAMP(@d0 - INTERVAL 9 DAY, '12:17')),
  (23, TIMESTAMP(@d0 - INTERVAL 9 DAY, '05:36'), TIMESTAMP(@d0 - INTERVAL 9 DAY, '06:38'), TIMESTAMP(@d0 - INTERVAL 9 DAY, '06:58')),
  (24, TIMESTAMP(@d0 - INTERVAL 9 DAY, '07:47'), TIMESTAMP(@d0 - INTERVAL 9 DAY, '08:57'), TIMESTAMP(@d0 - INTERVAL 9 DAY, '09:17')),
  (25, TIMESTAMP(@d0 - INTERVAL 8 DAY, '07:39'), TIMESTAMP(@d0 - INTERVAL 8 DAY, '08:58'), TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:18')),
  (26, TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:47'), TIMESTAMP(@d0 - INTERVAL 8 DAY, '10:59'), TIMESTAMP(@d0 - INTERVAL 8 DAY, '11:19')),
  (27, TIMESTAMP(@d0 - INTERVAL 6 DAY, '11:00'), TIMESTAMP(@d0 - INTERVAL 6 DAY, '23:42'), TIMESTAMP(@d0 - INTERVAL 5 DAY, '00:02')),
  (28, TIMESTAMP(@d0 - INTERVAL 3 DAY, '02:00'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '15:38'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '15:58')),
  (29, TIMESTAMP(@d0 - INTERVAL 4 DAY, '15:00'), TIMESTAMP(@d0 - INTERVAL 4 DAY, '16:16'), TIMESTAMP(@d0 - INTERVAL 4 DAY, '16:36')),
  (30, TIMESTAMP(@d0 - INTERVAL 4 DAY, '17:31'), TIMESTAMP(@d0 - INTERVAL 4 DAY, '18:40'), TIMESTAMP(@d0 - INTERVAL 4 DAY, '19:00')),
  (31, TIMESTAMP(@d0 - INTERVAL 3 DAY, '14:08'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '15:18'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '15:38')),
  (32, TIMESTAMP(@d0 - INTERVAL 3 DAY, '15:53'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '17:12'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '17:32')),
  (33, TIMESTAMP(@d0 - INTERVAL 2 DAY, '05:12'), TIMESTAMP(@d0 - INTERVAL 2 DAY, '08:21'), TIMESTAMP(@d0 - INTERVAL 2 DAY, '08:41')),
  (34, TIMESTAMP(@d0 - INTERVAL 2 DAY, '09:37'), TIMESTAMP(@d0 - INTERVAL 2 DAY, '12:48'), TIMESTAMP(@d0 - INTERVAL 2 DAY, '13:08')),
  (35, TIMESTAMP(@d0 - INTERVAL 1 DAY, '12:00'), TIMESTAMP(@d0 - INTERVAL 1 DAY, '13:14'), TIMESTAMP(@d0 - INTERVAL 1 DAY, '13:34')),
  (36, TIMESTAMP(@d0 - INTERVAL 1 DAY, '14:02'), TIMESTAMP(@d0 - INTERVAL 1 DAY, '15:13'), TIMESTAMP(@d0 - INTERVAL 1 DAY, '15:33'));

-- -----------------------------------------------------------------------------
-- 5. Duty periods: one per crew member and duty (a round trip IST-ESB-IST is one duty).
--    start = first departure - 60 min, end = last arrival + 30 min; over 14 h only when
--    augmented on an aircraft with a crew rest area (Tokyo flights, BR-13).
-- -----------------------------------------------------------------------------
INSERT INTO DutyPeriods (duty_id, user_id, duty_start_utc, duty_end_utc, duty_status, is_augmented) VALUES
  (1, 8, TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), TIMESTAMP(@d0 - INTERVAL 26 DAY, '21:30'), 'COMPLETED', FALSE),
  (2, 8, TIMESTAMP(@d0 - INTERVAL 25 DAY, '23:30'), TIMESTAMP(@d0 - INTERVAL 24 DAY, '11:10'), 'COMPLETED', FALSE),
  (3, 27, TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), TIMESTAMP(@d0 - INTERVAL 26 DAY, '21:30'), 'COMPLETED', FALSE),
  (4, 27, TIMESTAMP(@d0 - INTERVAL 25 DAY, '23:30'), TIMESTAMP(@d0 - INTERVAL 24 DAY, '11:10'), 'COMPLETED', FALSE),
  (5, 20, TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), TIMESTAMP(@d0 - INTERVAL 26 DAY, '21:30'), 'COMPLETED', FALSE),
  (6, 20, TIMESTAMP(@d0 - INTERVAL 25 DAY, '23:30'), TIMESTAMP(@d0 - INTERVAL 24 DAY, '11:10'), 'COMPLETED', FALSE),
  (7, 36, TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), TIMESTAMP(@d0 - INTERVAL 26 DAY, '21:30'), 'COMPLETED', FALSE),
  (8, 36, TIMESTAMP(@d0 - INTERVAL 25 DAY, '23:30'), TIMESTAMP(@d0 - INTERVAL 24 DAY, '11:10'), 'COMPLETED', FALSE),
  (9, 45, TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), TIMESTAMP(@d0 - INTERVAL 26 DAY, '21:30'), 'COMPLETED', FALSE),
  (10, 45, TIMESTAMP(@d0 - INTERVAL 25 DAY, '23:30'), TIMESTAMP(@d0 - INTERVAL 24 DAY, '11:10'), 'COMPLETED', FALSE),
  (11, 46, TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), TIMESTAMP(@d0 - INTERVAL 26 DAY, '21:30'), 'COMPLETED', FALSE),
  (12, 46, TIMESTAMP(@d0 - INTERVAL 25 DAY, '23:30'), TIMESTAMP(@d0 - INTERVAL 24 DAY, '11:10'), 'COMPLETED', FALSE),
  (13, 48, TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), TIMESTAMP(@d0 - INTERVAL 26 DAY, '21:30'), 'COMPLETED', FALSE),
  (14, 48, TIMESTAMP(@d0 - INTERVAL 25 DAY, '23:30'), TIMESTAMP(@d0 - INTERVAL 24 DAY, '11:10'), 'COMPLETED', FALSE),
  (15, 52, TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), TIMESTAMP(@d0 - INTERVAL 26 DAY, '21:30'), 'COMPLETED', FALSE),
  (16, 52, TIMESTAMP(@d0 - INTERVAL 25 DAY, '23:30'), TIMESTAMP(@d0 - INTERVAL 24 DAY, '11:10'), 'COMPLETED', FALSE),
  (17, 56, TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), TIMESTAMP(@d0 - INTERVAL 26 DAY, '21:30'), 'COMPLETED', FALSE),
  (18, 56, TIMESTAMP(@d0 - INTERVAL 25 DAY, '23:30'), TIMESTAMP(@d0 - INTERVAL 24 DAY, '11:10'), 'COMPLETED', FALSE),
  (19, 59, TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), TIMESTAMP(@d0 - INTERVAL 26 DAY, '21:30'), 'COMPLETED', FALSE),
  (20, 59, TIMESTAMP(@d0 - INTERVAL 25 DAY, '23:30'), TIMESTAMP(@d0 - INTERVAL 24 DAY, '11:10'), 'COMPLETED', FALSE),
  (21, 16, TIMESTAMP(@d0 - INTERVAL 21 DAY, '04:30'), TIMESTAMP(@d0 - INTERVAL 21 DAY, '09:10'), 'COMPLETED', FALSE),
  (22, 32, TIMESTAMP(@d0 - INTERVAL 21 DAY, '04:30'), TIMESTAMP(@d0 - INTERVAL 21 DAY, '09:10'), 'COMPLETED', FALSE),
  (23, 41, TIMESTAMP(@d0 - INTERVAL 21 DAY, '04:30'), TIMESTAMP(@d0 - INTERVAL 21 DAY, '09:10'), 'COMPLETED', FALSE),
  (24, 53, TIMESTAMP(@d0 - INTERVAL 21 DAY, '04:30'), TIMESTAMP(@d0 - INTERVAL 21 DAY, '09:10'), 'COMPLETED', FALSE),
  (25, 60, TIMESTAMP(@d0 - INTERVAL 21 DAY, '04:30'), TIMESTAMP(@d0 - INTERVAL 21 DAY, '09:10'), 'COMPLETED', FALSE),
  (26, 62, TIMESTAMP(@d0 - INTERVAL 21 DAY, '04:30'), TIMESTAMP(@d0 - INTERVAL 21 DAY, '09:10'), 'COMPLETED', FALSE),
  (27, 8, TIMESTAMP(@d0 - INTERVAL 20 DAY, '10:00'), TIMESTAMP(@d0 - INTERVAL 19 DAY, '00:15'), 'COMPLETED', TRUE),
  (28, 8, TIMESTAMP(@d0 - INTERVAL 17 DAY, '01:00'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '16:00'), 'COMPLETED', TRUE),
  (29, 23, TIMESTAMP(@d0 - INTERVAL 20 DAY, '10:00'), TIMESTAMP(@d0 - INTERVAL 19 DAY, '00:15'), 'COMPLETED', TRUE),
  (30, 23, TIMESTAMP(@d0 - INTERVAL 17 DAY, '01:00'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '16:00'), 'COMPLETED', TRUE),
  (31, 28, TIMESTAMP(@d0 - INTERVAL 20 DAY, '10:00'), TIMESTAMP(@d0 - INTERVAL 19 DAY, '00:15'), 'COMPLETED', TRUE),
  (32, 28, TIMESTAMP(@d0 - INTERVAL 17 DAY, '01:00'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '16:00'), 'COMPLETED', TRUE),
  (33, 35, TIMESTAMP(@d0 - INTERVAL 20 DAY, '10:00'), TIMESTAMP(@d0 - INTERVAL 19 DAY, '00:15'), 'COMPLETED', TRUE),
  (34, 35, TIMESTAMP(@d0 - INTERVAL 17 DAY, '01:00'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '16:00'), 'COMPLETED', TRUE),
  (35, 44, TIMESTAMP(@d0 - INTERVAL 20 DAY, '10:00'), TIMESTAMP(@d0 - INTERVAL 19 DAY, '00:15'), 'COMPLETED', TRUE),
  (36, 44, TIMESTAMP(@d0 - INTERVAL 17 DAY, '01:00'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '16:00'), 'COMPLETED', TRUE),
  (37, 43, TIMESTAMP(@d0 - INTERVAL 20 DAY, '10:00'), TIMESTAMP(@d0 - INTERVAL 19 DAY, '00:15'), 'COMPLETED', TRUE),
  (38, 43, TIMESTAMP(@d0 - INTERVAL 17 DAY, '01:00'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '16:00'), 'COMPLETED', TRUE),
  (39, 47, TIMESTAMP(@d0 - INTERVAL 20 DAY, '10:00'), TIMESTAMP(@d0 - INTERVAL 19 DAY, '00:15'), 'COMPLETED', TRUE),
  (40, 47, TIMESTAMP(@d0 - INTERVAL 17 DAY, '01:00'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '16:00'), 'COMPLETED', TRUE),
  (41, 54, TIMESTAMP(@d0 - INTERVAL 20 DAY, '10:00'), TIMESTAMP(@d0 - INTERVAL 19 DAY, '00:15'), 'COMPLETED', TRUE),
  (42, 54, TIMESTAMP(@d0 - INTERVAL 17 DAY, '01:00'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '16:00'), 'COMPLETED', TRUE),
  (43, 57, TIMESTAMP(@d0 - INTERVAL 20 DAY, '10:00'), TIMESTAMP(@d0 - INTERVAL 19 DAY, '00:15'), 'COMPLETED', TRUE),
  (44, 57, TIMESTAMP(@d0 - INTERVAL 17 DAY, '01:00'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '16:00'), 'COMPLETED', TRUE),
  (45, 50, TIMESTAMP(@d0 - INTERVAL 20 DAY, '10:00'), TIMESTAMP(@d0 - INTERVAL 19 DAY, '00:15'), 'COMPLETED', TRUE),
  (46, 50, TIMESTAMP(@d0 - INTERVAL 17 DAY, '01:00'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '16:00'), 'COMPLETED', TRUE),
  (47, 18, TIMESTAMP(@d0 - INTERVAL 18 DAY, '05:00'), TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:50'), 'COMPLETED', FALSE),
  (48, 33, TIMESTAMP(@d0 - INTERVAL 18 DAY, '05:00'), TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:50'), 'COMPLETED', FALSE),
  (49, 40, TIMESTAMP(@d0 - INTERVAL 18 DAY, '05:00'), TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:50'), 'COMPLETED', FALSE),
  (50, 61, TIMESTAMP(@d0 - INTERVAL 18 DAY, '05:00'), TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:50'), 'COMPLETED', FALSE),
  (51, 63, TIMESTAMP(@d0 - INTERVAL 18 DAY, '05:00'), TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:50'), 'COMPLETED', FALSE),
  (52, 51, TIMESTAMP(@d0 - INTERVAL 18 DAY, '05:00'), TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:50'), 'COMPLETED', FALSE),
  (53, 55, TIMESTAMP(@d0 - INTERVAL 18 DAY, '05:00'), TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:50'), 'COMPLETED', FALSE),
  (54, 66, TIMESTAMP(@d0 - INTERVAL 17 DAY, '05:00'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:40'), 'COMPLETED', FALSE),
  (55, 68, TIMESTAMP(@d0 - INTERVAL 17 DAY, '05:00'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:40'), 'COMPLETED', FALSE),
  (56, 70, TIMESTAMP(@d0 - INTERVAL 17 DAY, '05:00'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:40'), 'COMPLETED', FALSE),
  (57, 72, TIMESTAMP(@d0 - INTERVAL 17 DAY, '05:00'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:40'), 'COMPLETED', FALSE),
  (58, 73, TIMESTAMP(@d0 - INTERVAL 17 DAY, '05:00'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:40'), 'COMPLETED', FALSE),
  (59, 74, TIMESTAMP(@d0 - INTERVAL 17 DAY, '05:00'), TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:40'), 'COMPLETED', FALSE),
  (60, 17, TIMESTAMP(@d0 - INTERVAL 16 DAY, '06:00'), TIMESTAMP(@d0 - INTERVAL 16 DAY, '11:10'), 'COMPLETED', FALSE),
  (61, 34, TIMESTAMP(@d0 - INTERVAL 16 DAY, '06:00'), TIMESTAMP(@d0 - INTERVAL 16 DAY, '11:10'), 'COMPLETED', FALSE),
  (62, 38, TIMESTAMP(@d0 - INTERVAL 16 DAY, '06:00'), TIMESTAMP(@d0 - INTERVAL 16 DAY, '11:10'), 'COMPLETED', FALSE),
  (63, 58, TIMESTAMP(@d0 - INTERVAL 16 DAY, '06:00'), TIMESTAMP(@d0 - INTERVAL 16 DAY, '11:10'), 'COMPLETED', FALSE),
  (64, 62, TIMESTAMP(@d0 - INTERVAL 16 DAY, '06:00'), TIMESTAMP(@d0 - INTERVAL 16 DAY, '11:10'), 'COMPLETED', FALSE),
  (65, 53, TIMESTAMP(@d0 - INTERVAL 16 DAY, '06:00'), TIMESTAMP(@d0 - INTERVAL 16 DAY, '11:10'), 'COMPLETED', FALSE),
  (66, 11, TIMESTAMP(@d0 - INTERVAL 15 DAY, '08:00'), TIMESTAMP(@d0 - INTERVAL 15 DAY, '14:00'), 'COMPLETED', FALSE),
  (67, 11, TIMESTAMP(@d0 - INTERVAL 14 DAY, '13:00'), TIMESTAMP(@d0 - INTERVAL 14 DAY, '19:15'), 'COMPLETED', FALSE),
  (68, 26, TIMESTAMP(@d0 - INTERVAL 15 DAY, '08:00'), TIMESTAMP(@d0 - INTERVAL 15 DAY, '14:00'), 'COMPLETED', FALSE),
  (69, 26, TIMESTAMP(@d0 - INTERVAL 14 DAY, '13:00'), TIMESTAMP(@d0 - INTERVAL 14 DAY, '19:15'), 'COMPLETED', FALSE),
  (70, 37, TIMESTAMP(@d0 - INTERVAL 15 DAY, '08:00'), TIMESTAMP(@d0 - INTERVAL 15 DAY, '14:00'), 'COMPLETED', FALSE),
  (71, 37, TIMESTAMP(@d0 - INTERVAL 14 DAY, '13:00'), TIMESTAMP(@d0 - INTERVAL 14 DAY, '19:15'), 'COMPLETED', FALSE),
  (72, 42, TIMESTAMP(@d0 - INTERVAL 15 DAY, '08:00'), TIMESTAMP(@d0 - INTERVAL 15 DAY, '14:00'), 'COMPLETED', FALSE),
  (73, 42, TIMESTAMP(@d0 - INTERVAL 14 DAY, '13:00'), TIMESTAMP(@d0 - INTERVAL 14 DAY, '19:15'), 'COMPLETED', FALSE),
  (74, 49, TIMESTAMP(@d0 - INTERVAL 15 DAY, '08:00'), TIMESTAMP(@d0 - INTERVAL 15 DAY, '14:00'), 'COMPLETED', FALSE),
  (75, 49, TIMESTAMP(@d0 - INTERVAL 14 DAY, '13:00'), TIMESTAMP(@d0 - INTERVAL 14 DAY, '19:15'), 'COMPLETED', FALSE),
  (76, 46, TIMESTAMP(@d0 - INTERVAL 15 DAY, '08:00'), TIMESTAMP(@d0 - INTERVAL 15 DAY, '14:00'), 'COMPLETED', FALSE),
  (77, 46, TIMESTAMP(@d0 - INTERVAL 14 DAY, '13:00'), TIMESTAMP(@d0 - INTERVAL 14 DAY, '19:15'), 'COMPLETED', FALSE),
  (78, 60, TIMESTAMP(@d0 - INTERVAL 15 DAY, '08:00'), TIMESTAMP(@d0 - INTERVAL 15 DAY, '14:00'), 'COMPLETED', FALSE),
  (79, 60, TIMESTAMP(@d0 - INTERVAL 14 DAY, '13:00'), TIMESTAMP(@d0 - INTERVAL 14 DAY, '19:15'), 'COMPLETED', FALSE),
  (80, 63, TIMESTAMP(@d0 - INTERVAL 15 DAY, '08:00'), TIMESTAMP(@d0 - INTERVAL 15 DAY, '14:00'), 'COMPLETED', FALSE),
  (81, 63, TIMESTAMP(@d0 - INTERVAL 14 DAY, '13:00'), TIMESTAMP(@d0 - INTERVAL 14 DAY, '19:15'), 'COMPLETED', FALSE),
  (82, 69, TIMESTAMP(@d0 - INTERVAL 13 DAY, '04:00'), TIMESTAMP(@d0 - INTERVAL 13 DAY, '12:50'), 'COMPLETED', FALSE),
  (83, 15, TIMESTAMP(@d0 - INTERVAL 13 DAY, '04:00'), TIMESTAMP(@d0 - INTERVAL 13 DAY, '12:50'), 'COMPLETED', FALSE),
  (84, 39, TIMESTAMP(@d0 - INTERVAL 13 DAY, '04:00'), TIMESTAMP(@d0 - INTERVAL 13 DAY, '12:50'), 'COMPLETED', FALSE),
  (85, 61, TIMESTAMP(@d0 - INTERVAL 13 DAY, '04:00'), TIMESTAMP(@d0 - INTERVAL 13 DAY, '12:50'), 'COMPLETED', FALSE),
  (86, 55, TIMESTAMP(@d0 - INTERVAL 13 DAY, '04:00'), TIMESTAMP(@d0 - INTERVAL 13 DAY, '12:50'), 'COMPLETED', FALSE),
  (87, 51, TIMESTAMP(@d0 - INTERVAL 13 DAY, '04:00'), TIMESTAMP(@d0 - INTERVAL 13 DAY, '12:50'), 'COMPLETED', FALSE),
  (88, 58, TIMESTAMP(@d0 - INTERVAL 13 DAY, '04:00'), TIMESTAMP(@d0 - INTERVAL 13 DAY, '12:50'), 'COMPLETED', FALSE),
  (89, 8, TIMESTAMP(@d0 - INTERVAL 12 DAY, '09:00'), TIMESTAMP(@d0 - INTERVAL 12 DAY, '21:30'), 'COMPLETED', FALSE),
  (90, 8, TIMESTAMP(@d0 - INTERVAL 11 DAY, '23:30'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '11:10'), 'COMPLETED', FALSE),
  (91, 21, TIMESTAMP(@d0 - INTERVAL 12 DAY, '09:00'), TIMESTAMP(@d0 - INTERVAL 12 DAY, '21:30'), 'COMPLETED', FALSE),
  (92, 21, TIMESTAMP(@d0 - INTERVAL 11 DAY, '23:30'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '11:10'), 'COMPLETED', FALSE),
  (93, 25, TIMESTAMP(@d0 - INTERVAL 12 DAY, '09:00'), TIMESTAMP(@d0 - INTERVAL 12 DAY, '21:30'), 'COMPLETED', FALSE),
  (94, 25, TIMESTAMP(@d0 - INTERVAL 11 DAY, '23:30'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '11:10'), 'COMPLETED', FALSE),
  (95, 37, TIMESTAMP(@d0 - INTERVAL 12 DAY, '09:00'), TIMESTAMP(@d0 - INTERVAL 12 DAY, '21:30'), 'COMPLETED', FALSE),
  (96, 37, TIMESTAMP(@d0 - INTERVAL 11 DAY, '23:30'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '11:10'), 'COMPLETED', FALSE),
  (97, 49, TIMESTAMP(@d0 - INTERVAL 12 DAY, '09:00'), TIMESTAMP(@d0 - INTERVAL 12 DAY, '21:30'), 'COMPLETED', FALSE),
  (98, 49, TIMESTAMP(@d0 - INTERVAL 11 DAY, '23:30'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '11:10'), 'COMPLETED', FALSE),
  (99, 42, TIMESTAMP(@d0 - INTERVAL 12 DAY, '09:00'), TIMESTAMP(@d0 - INTERVAL 12 DAY, '21:30'), 'COMPLETED', FALSE),
  (100, 42, TIMESTAMP(@d0 - INTERVAL 11 DAY, '23:30'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '11:10'), 'COMPLETED', FALSE),
  (101, 45, TIMESTAMP(@d0 - INTERVAL 12 DAY, '09:00'), TIMESTAMP(@d0 - INTERVAL 12 DAY, '21:30'), 'COMPLETED', FALSE),
  (102, 45, TIMESTAMP(@d0 - INTERVAL 11 DAY, '23:30'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '11:10'), 'COMPLETED', FALSE),
  (103, 53, TIMESTAMP(@d0 - INTERVAL 12 DAY, '09:00'), TIMESTAMP(@d0 - INTERVAL 12 DAY, '21:30'), 'COMPLETED', FALSE),
  (104, 53, TIMESTAMP(@d0 - INTERVAL 11 DAY, '23:30'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '11:10'), 'COMPLETED', FALSE),
  (105, 51, TIMESTAMP(@d0 - INTERVAL 12 DAY, '09:00'), TIMESTAMP(@d0 - INTERVAL 12 DAY, '21:30'), 'COMPLETED', FALSE),
  (106, 51, TIMESTAMP(@d0 - INTERVAL 11 DAY, '23:30'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '11:10'), 'COMPLETED', FALSE),
  (107, 55, TIMESTAMP(@d0 - INTERVAL 12 DAY, '09:00'), TIMESTAMP(@d0 - INTERVAL 12 DAY, '21:30'), 'COMPLETED', FALSE),
  (108, 55, TIMESTAMP(@d0 - INTERVAL 11 DAY, '23:30'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '11:10'), 'COMPLETED', FALSE),
  (109, 13, TIMESTAMP(@d0 - INTERVAL 11 DAY, '21:00'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '06:10'), 'COMPLETED', FALSE),
  (110, 27, TIMESTAMP(@d0 - INTERVAL 11 DAY, '21:00'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '06:10'), 'COMPLETED', FALSE),
  (111, 14, TIMESTAMP(@d0 - INTERVAL 10 DAY, '05:30'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '11:00'), 'COMPLETED', FALSE),
  (112, 14, TIMESTAMP(@d0 - INTERVAL 9 DAY, '07:00'), TIMESTAMP(@d0 - INTERVAL 9 DAY, '12:15'), 'COMPLETED', FALSE),
  (113, 30, TIMESTAMP(@d0 - INTERVAL 10 DAY, '05:30'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '11:00'), 'COMPLETED', FALSE),
  (114, 30, TIMESTAMP(@d0 - INTERVAL 9 DAY, '07:00'), TIMESTAMP(@d0 - INTERVAL 9 DAY, '12:15'), 'COMPLETED', FALSE),
  (115, 41, TIMESTAMP(@d0 - INTERVAL 10 DAY, '05:30'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '11:00'), 'COMPLETED', FALSE),
  (116, 41, TIMESTAMP(@d0 - INTERVAL 9 DAY, '07:00'), TIMESTAMP(@d0 - INTERVAL 9 DAY, '12:15'), 'COMPLETED', FALSE),
  (117, 61, TIMESTAMP(@d0 - INTERVAL 10 DAY, '05:30'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '11:00'), 'COMPLETED', FALSE),
  (118, 61, TIMESTAMP(@d0 - INTERVAL 9 DAY, '07:00'), TIMESTAMP(@d0 - INTERVAL 9 DAY, '12:15'), 'COMPLETED', FALSE),
  (119, 58, TIMESTAMP(@d0 - INTERVAL 10 DAY, '05:30'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '11:00'), 'COMPLETED', FALSE),
  (120, 58, TIMESTAMP(@d0 - INTERVAL 9 DAY, '07:00'), TIMESTAMP(@d0 - INTERVAL 9 DAY, '12:15'), 'COMPLETED', FALSE),
  (121, 60, TIMESTAMP(@d0 - INTERVAL 10 DAY, '05:30'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '11:00'), 'COMPLETED', FALSE),
  (122, 60, TIMESTAMP(@d0 - INTERVAL 9 DAY, '07:00'), TIMESTAMP(@d0 - INTERVAL 9 DAY, '12:15'), 'COMPLETED', FALSE),
  (123, 62, TIMESTAMP(@d0 - INTERVAL 10 DAY, '05:30'), TIMESTAMP(@d0 - INTERVAL 10 DAY, '11:00'), 'COMPLETED', FALSE),
  (124, 62, TIMESTAMP(@d0 - INTERVAL 9 DAY, '07:00'), TIMESTAMP(@d0 - INTERVAL 9 DAY, '12:15'), 'COMPLETED', FALSE),
  (125, 19, TIMESTAMP(@d0 - INTERVAL 9 DAY, '04:30'), TIMESTAMP(@d0 - INTERVAL 9 DAY, '09:10'), 'COMPLETED', FALSE),
  (126, 29, TIMESTAMP(@d0 - INTERVAL 9 DAY, '04:30'), TIMESTAMP(@d0 - INTERVAL 9 DAY, '09:10'), 'COMPLETED', FALSE),
  (127, 40, TIMESTAMP(@d0 - INTERVAL 9 DAY, '04:30'), TIMESTAMP(@d0 - INTERVAL 9 DAY, '09:10'), 'COMPLETED', FALSE),
  (128, 62, TIMESTAMP(@d0 - INTERVAL 9 DAY, '04:30'), TIMESTAMP(@d0 - INTERVAL 9 DAY, '09:10'), 'COMPLETED', FALSE),
  (129, 63, TIMESTAMP(@d0 - INTERVAL 9 DAY, '04:30'), TIMESTAMP(@d0 - INTERVAL 9 DAY, '09:10'), 'COMPLETED', FALSE),
  (130, 56, TIMESTAMP(@d0 - INTERVAL 9 DAY, '04:30'), TIMESTAMP(@d0 - INTERVAL 9 DAY, '09:10'), 'COMPLETED', FALSE),
  (131, 64, TIMESTAMP(@d0 - INTERVAL 8 DAY, '06:30'), TIMESTAMP(@d0 - INTERVAL 8 DAY, '11:35'), 'COMPLETED', FALSE),
  (132, 67, TIMESTAMP(@d0 - INTERVAL 8 DAY, '06:30'), TIMESTAMP(@d0 - INTERVAL 8 DAY, '11:35'), 'COMPLETED', FALSE),
  (133, 71, TIMESTAMP(@d0 - INTERVAL 8 DAY, '06:30'), TIMESTAMP(@d0 - INTERVAL 8 DAY, '11:35'), 'COMPLETED', FALSE),
  (134, 75, TIMESTAMP(@d0 - INTERVAL 8 DAY, '06:30'), TIMESTAMP(@d0 - INTERVAL 8 DAY, '11:35'), 'COMPLETED', FALSE),
  (135, 76, TIMESTAMP(@d0 - INTERVAL 8 DAY, '06:30'), TIMESTAMP(@d0 - INTERVAL 8 DAY, '11:35'), 'COMPLETED', FALSE),
  (136, 77, TIMESTAMP(@d0 - INTERVAL 8 DAY, '06:30'), TIMESTAMP(@d0 - INTERVAL 8 DAY, '11:35'), 'COMPLETED', FALSE),
  (137, 8, TIMESTAMP(@d0 - INTERVAL 6 DAY, '10:00'), TIMESTAMP(@d0 - INTERVAL 5 DAY, '00:15'), 'COMPLETED', TRUE),
  (138, 8, TIMESTAMP(@d0 - INTERVAL 3 DAY, '01:00'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '16:00'), 'COMPLETED', TRUE),
  (139, 24, TIMESTAMP(@d0 - INTERVAL 6 DAY, '10:00'), TIMESTAMP(@d0 - INTERVAL 5 DAY, '00:15'), 'COMPLETED', TRUE),
  (140, 24, TIMESTAMP(@d0 - INTERVAL 3 DAY, '01:00'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '16:00'), 'COMPLETED', TRUE),
  (141, 22, TIMESTAMP(@d0 - INTERVAL 6 DAY, '10:00'), TIMESTAMP(@d0 - INTERVAL 5 DAY, '00:15'), 'COMPLETED', TRUE),
  (142, 22, TIMESTAMP(@d0 - INTERVAL 3 DAY, '01:00'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '16:00'), 'COMPLETED', TRUE),
  (143, 36, TIMESTAMP(@d0 - INTERVAL 6 DAY, '10:00'), TIMESTAMP(@d0 - INTERVAL 5 DAY, '00:15'), 'COMPLETED', TRUE),
  (144, 36, TIMESTAMP(@d0 - INTERVAL 3 DAY, '01:00'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '16:00'), 'COMPLETED', TRUE),
  (145, 48, TIMESTAMP(@d0 - INTERVAL 6 DAY, '10:00'), TIMESTAMP(@d0 - INTERVAL 5 DAY, '00:15'), 'COMPLETED', TRUE),
  (146, 48, TIMESTAMP(@d0 - INTERVAL 3 DAY, '01:00'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '16:00'), 'COMPLETED', TRUE),
  (147, 44, TIMESTAMP(@d0 - INTERVAL 6 DAY, '10:00'), TIMESTAMP(@d0 - INTERVAL 5 DAY, '00:15'), 'COMPLETED', TRUE),
  (148, 44, TIMESTAMP(@d0 - INTERVAL 3 DAY, '01:00'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '16:00'), 'COMPLETED', TRUE),
  (149, 47, TIMESTAMP(@d0 - INTERVAL 6 DAY, '10:00'), TIMESTAMP(@d0 - INTERVAL 5 DAY, '00:15'), 'COMPLETED', TRUE),
  (150, 47, TIMESTAMP(@d0 - INTERVAL 3 DAY, '01:00'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '16:00'), 'COMPLETED', TRUE),
  (151, 62, TIMESTAMP(@d0 - INTERVAL 6 DAY, '10:00'), TIMESTAMP(@d0 - INTERVAL 5 DAY, '00:15'), 'COMPLETED', TRUE),
  (152, 62, TIMESTAMP(@d0 - INTERVAL 3 DAY, '01:00'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '16:00'), 'COMPLETED', TRUE),
  (153, 63, TIMESTAMP(@d0 - INTERVAL 6 DAY, '10:00'), TIMESTAMP(@d0 - INTERVAL 5 DAY, '00:15'), 'COMPLETED', TRUE),
  (154, 63, TIMESTAMP(@d0 - INTERVAL 3 DAY, '01:00'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '16:00'), 'COMPLETED', TRUE),
  (155, 58, TIMESTAMP(@d0 - INTERVAL 6 DAY, '10:00'), TIMESTAMP(@d0 - INTERVAL 5 DAY, '00:15'), 'COMPLETED', TRUE),
  (156, 58, TIMESTAMP(@d0 - INTERVAL 3 DAY, '01:00'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '16:00'), 'COMPLETED', TRUE),
  (157, 16, TIMESTAMP(@d0 - INTERVAL 4 DAY, '14:00'), TIMESTAMP(@d0 - INTERVAL 4 DAY, '18:50'), 'COMPLETED', FALSE),
  (158, 31, TIMESTAMP(@d0 - INTERVAL 4 DAY, '14:00'), TIMESTAMP(@d0 - INTERVAL 4 DAY, '18:50'), 'COMPLETED', FALSE),
  (159, 38, TIMESTAMP(@d0 - INTERVAL 4 DAY, '14:00'), TIMESTAMP(@d0 - INTERVAL 4 DAY, '18:50'), 'COMPLETED', FALSE),
  (160, 61, TIMESTAMP(@d0 - INTERVAL 4 DAY, '14:00'), TIMESTAMP(@d0 - INTERVAL 4 DAY, '18:50'), 'COMPLETED', FALSE),
  (161, 60, TIMESTAMP(@d0 - INTERVAL 4 DAY, '14:00'), TIMESTAMP(@d0 - INTERVAL 4 DAY, '18:50'), 'COMPLETED', FALSE),
  (162, 52, TIMESTAMP(@d0 - INTERVAL 4 DAY, '14:00'), TIMESTAMP(@d0 - INTERVAL 4 DAY, '18:50'), 'COMPLETED', FALSE),
  (163, 59, TIMESTAMP(@d0 - INTERVAL 4 DAY, '14:00'), TIMESTAMP(@d0 - INTERVAL 4 DAY, '18:50'), 'COMPLETED', FALSE),
  (164, 19, TIMESTAMP(@d0 - INTERVAL 3 DAY, '12:00'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '16:40'), 'COMPLETED', FALSE),
  (165, 32, TIMESTAMP(@d0 - INTERVAL 3 DAY, '12:00'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '16:40'), 'COMPLETED', FALSE),
  (166, 40, TIMESTAMP(@d0 - INTERVAL 3 DAY, '12:00'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '16:40'), 'COMPLETED', FALSE),
  (167, 60, TIMESTAMP(@d0 - INTERVAL 3 DAY, '12:00'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '16:40'), 'COMPLETED', FALSE),
  (168, 56, TIMESTAMP(@d0 - INTERVAL 3 DAY, '12:00'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '16:40'), 'COMPLETED', FALSE),
  (169, 52, TIMESTAMP(@d0 - INTERVAL 3 DAY, '12:00'), TIMESTAMP(@d0 - INTERVAL 3 DAY, '16:40'), 'COMPLETED', FALSE),
  (170, 18, TIMESTAMP(@d0 - INTERVAL 2 DAY, '04:00'), TIMESTAMP(@d0 - INTERVAL 2 DAY, '12:50'), 'COMPLETED', FALSE),
  (171, 29, TIMESTAMP(@d0 - INTERVAL 2 DAY, '04:00'), TIMESTAMP(@d0 - INTERVAL 2 DAY, '12:50'), 'COMPLETED', FALSE),
  (172, 38, TIMESTAMP(@d0 - INTERVAL 2 DAY, '04:00'), TIMESTAMP(@d0 - INTERVAL 2 DAY, '12:50'), 'COMPLETED', FALSE),
  (173, 59, TIMESTAMP(@d0 - INTERVAL 2 DAY, '04:00'), TIMESTAMP(@d0 - INTERVAL 2 DAY, '12:50'), 'COMPLETED', FALSE),
  (174, 60, TIMESTAMP(@d0 - INTERVAL 2 DAY, '04:00'), TIMESTAMP(@d0 - INTERVAL 2 DAY, '12:50'), 'COMPLETED', FALSE),
  (175, 56, TIMESTAMP(@d0 - INTERVAL 2 DAY, '04:00'), TIMESTAMP(@d0 - INTERVAL 2 DAY, '12:50'), 'COMPLETED', FALSE),
  (176, 52, TIMESTAMP(@d0 - INTERVAL 2 DAY, '04:00'), TIMESTAMP(@d0 - INTERVAL 2 DAY, '12:50'), 'COMPLETED', FALSE),
  (177, 65, TIMESTAMP(@d0 - INTERVAL 1 DAY, '11:00'), TIMESTAMP(@d0 - INTERVAL 1 DAY, '15:40'), 'COMPLETED', FALSE),
  (178, 68, TIMESTAMP(@d0 - INTERVAL 1 DAY, '11:00'), TIMESTAMP(@d0 - INTERVAL 1 DAY, '15:40'), 'COMPLETED', FALSE),
  (179, 70, TIMESTAMP(@d0 - INTERVAL 1 DAY, '11:00'), TIMESTAMP(@d0 - INTERVAL 1 DAY, '15:40'), 'COMPLETED', FALSE),
  (180, 72, TIMESTAMP(@d0 - INTERVAL 1 DAY, '11:00'), TIMESTAMP(@d0 - INTERVAL 1 DAY, '15:40'), 'COMPLETED', FALSE),
  (181, 73, TIMESTAMP(@d0 - INTERVAL 1 DAY, '11:00'), TIMESTAMP(@d0 - INTERVAL 1 DAY, '15:40'), 'COMPLETED', FALSE),
  (182, 74, TIMESTAMP(@d0 - INTERVAL 1 DAY, '11:00'), TIMESTAMP(@d0 - INTERVAL 1 DAY, '15:40'), 'COMPLETED', FALSE),
  (183, 16, TIMESTAMP(@d0 + INTERVAL 1 DAY, '04:30'), TIMESTAMP(@d0 + INTERVAL 1 DAY, '09:10'), 'PLANNED', FALSE),
  (184, 31, TIMESTAMP(@d0 + INTERVAL 1 DAY, '04:30'), TIMESTAMP(@d0 + INTERVAL 1 DAY, '09:10'), 'PLANNED', FALSE),
  (185, 39, TIMESTAMP(@d0 + INTERVAL 1 DAY, '04:30'), TIMESTAMP(@d0 + INTERVAL 1 DAY, '09:10'), 'PLANNED', FALSE),
  (186, 50, TIMESTAMP(@d0 + INTERVAL 1 DAY, '04:30'), TIMESTAMP(@d0 + INTERVAL 1 DAY, '09:10'), 'PLANNED', FALSE),
  (187, 54, TIMESTAMP(@d0 + INTERVAL 1 DAY, '04:30'), TIMESTAMP(@d0 + INTERVAL 1 DAY, '09:10'), 'PLANNED', FALSE),
  (188, 57, TIMESTAMP(@d0 + INTERVAL 1 DAY, '04:30'), TIMESTAMP(@d0 + INTERVAL 1 DAY, '09:10'), 'PLANNED', FALSE),
  (189, 66, TIMESTAMP(@d0 + INTERVAL 1 DAY, '05:00'), TIMESTAMP(@d0 + INTERVAL 1 DAY, '09:40'), 'PLANNED', FALSE),
  (190, 71, TIMESTAMP(@d0 + INTERVAL 1 DAY, '05:00'), TIMESTAMP(@d0 + INTERVAL 1 DAY, '09:40'), 'PLANNED', FALSE),
  (191, 75, TIMESTAMP(@d0 + INTERVAL 1 DAY, '05:00'), TIMESTAMP(@d0 + INTERVAL 1 DAY, '09:40'), 'PLANNED', FALSE),
  (192, 76, TIMESTAMP(@d0 + INTERVAL 1 DAY, '05:00'), TIMESTAMP(@d0 + INTERVAL 1 DAY, '09:40'), 'PLANNED', FALSE),
  (193, 73, TIMESTAMP(@d0 + INTERVAL 1 DAY, '05:00'), TIMESTAMP(@d0 + INTERVAL 1 DAY, '09:40'), 'PLANNED', FALSE),
  (194, 67, TIMESTAMP(@d0 + INTERVAL 1 DAY, '05:00'), TIMESTAMP(@d0 + INTERVAL 1 DAY, '09:40'), 'PLANNED', FALSE),
  (195, 68, TIMESTAMP(@d0 + INTERVAL 1 DAY, '05:00'), TIMESTAMP(@d0 + INTERVAL 1 DAY, '09:40'), 'PLANNED', FALSE),
  (196, 17, TIMESTAMP(@d0 + INTERVAL 2 DAY, '05:00'), TIMESTAMP(@d0 + INTERVAL 2 DAY, '09:50'), 'PLANNED', FALSE),
  (197, 32, TIMESTAMP(@d0 + INTERVAL 2 DAY, '05:00'), TIMESTAMP(@d0 + INTERVAL 2 DAY, '09:50'), 'PLANNED', FALSE),
  (198, 40, TIMESTAMP(@d0 + INTERVAL 2 DAY, '05:00'), TIMESTAMP(@d0 + INTERVAL 2 DAY, '09:50'), 'PLANNED', FALSE),
  (199, 53, TIMESTAMP(@d0 + INTERVAL 2 DAY, '05:00'), TIMESTAMP(@d0 + INTERVAL 2 DAY, '09:50'), 'PLANNED', FALSE),
  (200, 50, TIMESTAMP(@d0 + INTERVAL 2 DAY, '05:00'), TIMESTAMP(@d0 + INTERVAL 2 DAY, '09:50'), 'PLANNED', FALSE),
  (201, 54, TIMESTAMP(@d0 + INTERVAL 2 DAY, '05:00'), TIMESTAMP(@d0 + INTERVAL 2 DAY, '09:50'), 'PLANNED', FALSE),
  (202, 63, TIMESTAMP(@d0 + INTERVAL 2 DAY, '05:00'), TIMESTAMP(@d0 + INTERVAL 2 DAY, '09:50'), 'PLANNED', FALSE),
  (203, 12, TIMESTAMP(@d0 + INTERVAL 2 DAY, '21:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '06:10'), 'PLANNED', FALSE),
  (204, 28, TIMESTAMP(@d0 + INTERVAL 2 DAY, '21:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '06:10'), 'PLANNED', FALSE),
  (205, 31, TIMESTAMP(@d0 + INTERVAL 3 DAY, '04:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '12:50'), 'PLANNED', FALSE),
  (206, 17, TIMESTAMP(@d0 + INTERVAL 3 DAY, '04:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '12:50'), 'PLANNED', FALSE),
  (207, 39, TIMESTAMP(@d0 + INTERVAL 3 DAY, '04:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '12:50'), 'PLANNED', FALSE),
  (208, 57, TIMESTAMP(@d0 + INTERVAL 3 DAY, '04:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '12:50'), 'PLANNED', FALSE),
  (209, 53, TIMESTAMP(@d0 + INTERVAL 3 DAY, '04:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '12:50'), 'PLANNED', FALSE),
  (210, 51, TIMESTAMP(@d0 + INTERVAL 3 DAY, '04:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '12:50'), 'PLANNED', FALSE),
  (211, 55, TIMESTAMP(@d0 + INTERVAL 3 DAY, '04:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '12:50'), 'PLANNED', FALSE),
  (212, 26, TIMESTAMP(@d0 + INTERVAL 3 DAY, '09:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '21:30'), 'PLANNED', FALSE),
  (213, 26, TIMESTAMP(@d0 + INTERVAL 4 DAY, '23:30'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '11:10'), 'PLANNED', FALSE),
  (214, 35, TIMESTAMP(@d0 + INTERVAL 3 DAY, '09:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '21:30'), 'PLANNED', FALSE),
  (215, 35, TIMESTAMP(@d0 + INTERVAL 4 DAY, '23:30'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '11:10'), 'PLANNED', FALSE),
  (216, 43, TIMESTAMP(@d0 + INTERVAL 3 DAY, '09:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '21:30'), 'PLANNED', FALSE),
  (217, 43, TIMESTAMP(@d0 + INTERVAL 4 DAY, '23:30'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '11:10'), 'PLANNED', FALSE),
  (218, 42, TIMESTAMP(@d0 + INTERVAL 3 DAY, '09:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '21:30'), 'PLANNED', FALSE),
  (219, 42, TIMESTAMP(@d0 + INTERVAL 4 DAY, '23:30'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '11:10'), 'PLANNED', FALSE),
  (220, 46, TIMESTAMP(@d0 + INTERVAL 3 DAY, '09:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '21:30'), 'PLANNED', FALSE),
  (221, 46, TIMESTAMP(@d0 + INTERVAL 4 DAY, '23:30'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '11:10'), 'PLANNED', FALSE),
  (222, 60, TIMESTAMP(@d0 + INTERVAL 3 DAY, '09:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '21:30'), 'PLANNED', FALSE),
  (223, 60, TIMESTAMP(@d0 + INTERVAL 4 DAY, '23:30'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '11:10'), 'PLANNED', FALSE),
  (224, 54, TIMESTAMP(@d0 + INTERVAL 3 DAY, '09:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '21:30'), 'PLANNED', FALSE),
  (225, 54, TIMESTAMP(@d0 + INTERVAL 4 DAY, '23:30'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '11:10'), 'PLANNED', FALSE),
  (226, 50, TIMESTAMP(@d0 + INTERVAL 3 DAY, '09:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '21:30'), 'PLANNED', FALSE),
  (227, 50, TIMESTAMP(@d0 + INTERVAL 4 DAY, '23:30'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '11:10'), 'PLANNED', FALSE),
  (228, 15, TIMESTAMP(@d0 + INTERVAL 4 DAY, '05:30'), TIMESTAMP(@d0 + INTERVAL 4 DAY, '11:00'), 'PLANNED', FALSE),
  (229, 15, TIMESTAMP(@d0 + INTERVAL 5 DAY, '07:00'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '12:15'), 'PLANNED', FALSE),
  (230, 34, TIMESTAMP(@d0 + INTERVAL 4 DAY, '05:30'), TIMESTAMP(@d0 + INTERVAL 4 DAY, '11:00'), 'PLANNED', FALSE),
  (231, 34, TIMESTAMP(@d0 + INTERVAL 5 DAY, '07:00'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '12:15'), 'PLANNED', FALSE),
  (232, 40, TIMESTAMP(@d0 + INTERVAL 4 DAY, '05:30'), TIMESTAMP(@d0 + INTERVAL 4 DAY, '11:00'), 'PLANNED', FALSE),
  (233, 40, TIMESTAMP(@d0 + INTERVAL 5 DAY, '07:00'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '12:15'), 'PLANNED', FALSE),
  (234, 56, TIMESTAMP(@d0 + INTERVAL 4 DAY, '05:30'), TIMESTAMP(@d0 + INTERVAL 4 DAY, '11:00'), 'PLANNED', FALSE),
  (235, 56, TIMESTAMP(@d0 + INTERVAL 5 DAY, '07:00'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '12:15'), 'PLANNED', FALSE),
  (236, 52, TIMESTAMP(@d0 + INTERVAL 4 DAY, '05:30'), TIMESTAMP(@d0 + INTERVAL 4 DAY, '11:00'), 'PLANNED', FALSE),
  (237, 52, TIMESTAMP(@d0 + INTERVAL 5 DAY, '07:00'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '12:15'), 'PLANNED', FALSE),
  (238, 62, TIMESTAMP(@d0 + INTERVAL 4 DAY, '05:30'), TIMESTAMP(@d0 + INTERVAL 4 DAY, '11:00'), 'PLANNED', FALSE),
  (239, 62, TIMESTAMP(@d0 + INTERVAL 5 DAY, '07:00'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '12:15'), 'PLANNED', FALSE),
  (240, 9, TIMESTAMP(@d0 + INTERVAL 4 DAY, '08:00'), TIMESTAMP(@d0 + INTERVAL 4 DAY, '14:00'), 'PLANNED', FALSE),
  (241, 9, TIMESTAMP(@d0 + INTERVAL 5 DAY, '13:00'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '19:15'), 'PLANNED', FALSE),
  (242, 25, TIMESTAMP(@d0 + INTERVAL 4 DAY, '08:00'), TIMESTAMP(@d0 + INTERVAL 4 DAY, '14:00'), 'PLANNED', FALSE),
  (243, 25, TIMESTAMP(@d0 + INTERVAL 5 DAY, '13:00'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '19:15'), 'PLANNED', FALSE),
  (244, 37, TIMESTAMP(@d0 + INTERVAL 4 DAY, '08:00'), TIMESTAMP(@d0 + INTERVAL 4 DAY, '14:00'), 'PLANNED', FALSE),
  (245, 37, TIMESTAMP(@d0 + INTERVAL 5 DAY, '13:00'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '19:15'), 'PLANNED', FALSE),
  (246, 45, TIMESTAMP(@d0 + INTERVAL 4 DAY, '08:00'), TIMESTAMP(@d0 + INTERVAL 4 DAY, '14:00'), 'PLANNED', FALSE),
  (247, 45, TIMESTAMP(@d0 + INTERVAL 5 DAY, '13:00'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '19:15'), 'PLANNED', FALSE),
  (248, 48, TIMESTAMP(@d0 + INTERVAL 4 DAY, '08:00'), TIMESTAMP(@d0 + INTERVAL 4 DAY, '14:00'), 'PLANNED', FALSE),
  (249, 48, TIMESTAMP(@d0 + INTERVAL 5 DAY, '13:00'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '19:15'), 'PLANNED', FALSE),
  (250, 47, TIMESTAMP(@d0 + INTERVAL 4 DAY, '08:00'), TIMESTAMP(@d0 + INTERVAL 4 DAY, '14:00'), 'PLANNED', FALSE),
  (251, 47, TIMESTAMP(@d0 + INTERVAL 5 DAY, '13:00'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '19:15'), 'PLANNED', FALSE),
  (252, 57, TIMESTAMP(@d0 + INTERVAL 4 DAY, '08:00'), TIMESTAMP(@d0 + INTERVAL 4 DAY, '14:00'), 'PLANNED', FALSE),
  (253, 57, TIMESTAMP(@d0 + INTERVAL 5 DAY, '13:00'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '19:15'), 'PLANNED', FALSE),
  (254, 53, TIMESTAMP(@d0 + INTERVAL 4 DAY, '08:00'), TIMESTAMP(@d0 + INTERVAL 4 DAY, '14:00'), 'PLANNED', FALSE),
  (255, 53, TIMESTAMP(@d0 + INTERVAL 5 DAY, '13:00'), TIMESTAMP(@d0 + INTERVAL 5 DAY, '19:15'), 'PLANNED', FALSE);

-- -----------------------------------------------------------------------------
-- 6. Crew assignments with their audit rows, in time order.  Each assignment and its
--    audit row form one transaction (BR-09); trg_ca_bi checks role, status, duty cover and
--    leave; trg_aal_bi checks that the actor is a SCHEDULER and gives the gapless audit_no.
-- -----------------------------------------------------------------------------
SET @app_user_id = 1;   -- Elif Yıldız, SCHEDULER
START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (1, 8, 1, 1, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00'), FALSE),
  (2, 8, 2, 2, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00'), FALSE),
  (3, 27, 1, 3, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00'), FALSE),
  (4, 27, 2, 4, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00'), FALSE),
  (5, 20, 1, 5, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00'), FALSE),
  (6, 20, 2, 6, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00'), FALSE),
  (7, 36, 1, 7, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00'), FALSE),
  (8, 36, 2, 8, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00'), FALSE),
  (9, 45, 1, 9, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00'), FALSE),
  (10, 45, 2, 10, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00'), FALSE),
  (11, 46, 1, 11, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00'), FALSE),
  (12, 46, 2, 12, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00'), FALSE),
  (13, 48, 1, 13, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00'), FALSE),
  (14, 48, 2, 14, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00'), FALSE),
  (15, 52, 1, 15, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00'), FALSE),
  (16, 52, 2, 16, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00'), FALSE),
  (17, 56, 1, 17, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00'), FALSE),
  (18, 56, 2, 18, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00'), FALSE),
  (19, 59, 1, 19, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00'), FALSE),
  (20, 59, 2, 20, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (1, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00')),
  (2, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00')),
  (3, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00')),
  (4, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00')),
  (5, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00')),
  (6, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00')),
  (7, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00')),
  (8, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00')),
  (9, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00')),
  (10, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00')),
  (11, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00')),
  (12, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00')),
  (13, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00')),
  (14, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00')),
  (15, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00')),
  (16, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00')),
  (17, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00')),
  (18, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00')),
  (19, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00')),
  (20, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 40 DAY, '09:00'));
COMMIT;

START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (21, 16, 3, 21, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00'), FALSE),
  (22, 16, 4, 21, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00'), FALSE),
  (23, 32, 3, 22, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00'), FALSE),
  (24, 32, 4, 22, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00'), FALSE),
  (25, 41, 3, 23, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00'), FALSE),
  (26, 41, 4, 23, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00'), FALSE),
  (27, 53, 3, 24, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00'), FALSE),
  (28, 53, 4, 24, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00'), FALSE),
  (29, 60, 3, 25, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00'), FALSE),
  (30, 60, 4, 25, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00'), FALSE),
  (31, 62, 3, 26, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00'), FALSE),
  (32, 62, 4, 26, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (21, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00')),
  (22, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00')),
  (23, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00')),
  (24, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00')),
  (25, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00')),
  (26, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00')),
  (27, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00')),
  (28, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00')),
  (29, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00')),
  (30, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00')),
  (31, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00')),
  (32, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 35 DAY, '09:00'));
COMMIT;

START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (33, 8, 5, 27, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00'), FALSE),
  (34, 8, 6, 28, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00'), FALSE),
  (35, 23, 5, 29, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00'), FALSE),
  (36, 23, 6, 30, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00'), FALSE),
  (37, 28, 5, 31, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00'), FALSE),
  (38, 28, 6, 32, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00'), FALSE),
  (39, 35, 5, 33, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00'), FALSE),
  (40, 35, 6, 34, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00'), FALSE),
  (41, 44, 5, 35, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00'), FALSE),
  (42, 44, 6, 36, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00'), FALSE),
  (43, 43, 5, 37, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00'), FALSE),
  (44, 43, 6, 38, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00'), FALSE),
  (45, 47, 5, 39, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00'), FALSE),
  (46, 47, 6, 40, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00'), FALSE),
  (47, 54, 5, 41, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00'), FALSE),
  (48, 54, 6, 42, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00'), FALSE),
  (49, 57, 5, 43, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00'), FALSE),
  (50, 57, 6, 44, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00'), FALSE),
  (51, 50, 5, 45, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00'), FALSE),
  (52, 50, 6, 46, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (33, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00')),
  (34, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00')),
  (35, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00')),
  (36, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00')),
  (37, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00')),
  (38, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00')),
  (39, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00')),
  (40, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00')),
  (41, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00')),
  (42, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00')),
  (43, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00')),
  (44, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00')),
  (45, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00')),
  (46, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00')),
  (47, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00')),
  (48, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00')),
  (49, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00')),
  (50, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00')),
  (51, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00')),
  (52, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 34 DAY, '09:00'));
COMMIT;

START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (53, 18, 7, 47, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00'), FALSE),
  (54, 18, 8, 47, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00'), FALSE),
  (55, 33, 7, 48, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00'), FALSE),
  (56, 33, 8, 48, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00'), FALSE),
  (57, 40, 7, 49, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00'), FALSE),
  (58, 40, 8, 49, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00'), FALSE),
  (59, 61, 7, 50, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00'), FALSE),
  (60, 61, 8, 50, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00'), FALSE),
  (61, 63, 7, 51, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00'), FALSE),
  (62, 63, 8, 51, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00'), FALSE),
  (63, 51, 7, 52, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00'), FALSE),
  (64, 51, 8, 52, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00'), FALSE),
  (65, 55, 7, 53, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00'), FALSE),
  (66, 55, 8, 53, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (53, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00')),
  (54, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00')),
  (55, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00')),
  (56, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00')),
  (57, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00')),
  (58, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00')),
  (59, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00')),
  (60, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00')),
  (61, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00')),
  (62, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00')),
  (63, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00')),
  (64, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00')),
  (65, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00')),
  (66, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 32 DAY, '09:00'));
COMMIT;

SET @app_user_id = 2;   -- Burak Şahin, SCHEDULER
START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (67, 66, 9, 54, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00'), FALSE),
  (68, 66, 10, 54, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00'), FALSE),
  (69, 68, 9, 55, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00'), FALSE),
  (70, 68, 10, 55, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00'), FALSE),
  (71, 70, 9, 56, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00'), FALSE),
  (72, 70, 10, 56, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00'), FALSE),
  (73, 72, 9, 57, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00'), FALSE),
  (74, 72, 10, 57, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00'), FALSE),
  (75, 73, 9, 58, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00'), FALSE),
  (76, 73, 10, 58, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00'), FALSE),
  (77, 74, 9, 59, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00'), FALSE),
  (78, 74, 10, 59, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (67, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00')),
  (68, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00')),
  (69, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00')),
  (70, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00')),
  (71, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00')),
  (72, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00')),
  (73, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00')),
  (74, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00')),
  (75, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00')),
  (76, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00')),
  (77, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00')),
  (78, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 31 DAY, '09:00'));
COMMIT;

SET @app_user_id = 1;   -- Elif Yıldız, SCHEDULER
START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (79, 17, 11, 60, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00'), FALSE),
  (80, 17, 12, 60, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00'), FALSE),
  (81, 34, 11, 61, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00'), FALSE),
  (82, 34, 12, 61, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00'), FALSE),
  (83, 38, 11, 62, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00'), FALSE),
  (84, 38, 12, 62, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00'), FALSE),
  (85, 58, 11, 63, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00'), FALSE),
  (86, 58, 12, 63, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00'), FALSE),
  (87, 62, 11, 64, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00'), FALSE),
  (88, 62, 12, 64, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00'), FALSE),
  (89, 53, 11, 65, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00'), FALSE),
  (90, 53, 12, 65, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (79, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00')),
  (80, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00')),
  (81, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00')),
  (82, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00')),
  (83, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00')),
  (84, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00')),
  (85, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00')),
  (86, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00')),
  (87, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00')),
  (88, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00')),
  (89, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00')),
  (90, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 30 DAY, '09:00'));
COMMIT;

START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (91, 11, 13, 66, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00'), FALSE),
  (92, 11, 14, 67, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00'), FALSE),
  (93, 26, 13, 68, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00'), FALSE),
  (94, 26, 14, 69, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00'), FALSE),
  (95, 37, 13, 70, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00'), FALSE),
  (96, 37, 14, 71, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00'), FALSE),
  (97, 42, 13, 72, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00'), FALSE),
  (98, 42, 14, 73, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00'), FALSE),
  (99, 49, 13, 74, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00'), FALSE),
  (100, 49, 14, 75, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00'), FALSE),
  (101, 46, 13, 76, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00'), FALSE),
  (102, 46, 14, 77, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00'), FALSE),
  (103, 60, 13, 78, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00'), FALSE),
  (104, 60, 14, 79, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00'), FALSE),
  (105, 63, 13, 80, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00'), FALSE),
  (106, 63, 14, 81, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (91, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00')),
  (92, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00')),
  (93, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00')),
  (94, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00')),
  (95, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00')),
  (96, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00')),
  (97, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00')),
  (98, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00')),
  (99, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00')),
  (100, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00')),
  (101, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00')),
  (102, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00')),
  (103, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00')),
  (104, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00')),
  (105, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00')),
  (106, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 29 DAY, '09:00'));
COMMIT;

START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (107, 69, 15, 82, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00'), TRUE),
  (108, 69, 16, 82, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00'), FALSE),
  (109, 15, 15, 83, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00'), FALSE),
  (110, 15, 16, 83, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00'), FALSE),
  (111, 39, 15, 84, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00'), FALSE),
  (112, 39, 16, 84, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00'), FALSE),
  (113, 61, 15, 85, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00'), FALSE),
  (114, 61, 16, 85, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00'), FALSE),
  (115, 55, 15, 86, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00'), FALSE),
  (116, 55, 16, 86, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00'), FALSE),
  (117, 51, 15, 87, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00'), FALSE),
  (118, 51, 16, 87, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00'), FALSE),
  (119, 58, 15, 88, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00'), FALSE),
  (120, 58, 16, 88, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (107, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00')),
  (108, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00')),
  (109, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00')),
  (110, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00')),
  (111, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00')),
  (112, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00')),
  (113, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00')),
  (114, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00')),
  (115, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00')),
  (116, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00')),
  (117, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00')),
  (118, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00')),
  (119, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00')),
  (120, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 27 DAY, '09:00'));
COMMIT;

START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (121, 8, 17, 89, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), FALSE),
  (122, 8, 18, 90, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), FALSE),
  (123, 21, 17, 91, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), FALSE),
  (124, 21, 18, 92, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), FALSE),
  (125, 25, 17, 93, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), FALSE),
  (126, 25, 18, 94, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), FALSE),
  (127, 37, 17, 95, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), FALSE),
  (128, 37, 18, 96, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), FALSE),
  (129, 49, 17, 97, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), FALSE),
  (130, 49, 18, 98, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), FALSE),
  (131, 42, 17, 99, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), FALSE),
  (132, 42, 18, 100, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), FALSE),
  (133, 45, 17, 101, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), FALSE),
  (134, 45, 18, 102, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), FALSE),
  (135, 53, 17, 103, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), FALSE),
  (136, 53, 18, 104, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), FALSE),
  (137, 51, 17, 105, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), FALSE),
  (138, 51, 18, 106, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), FALSE),
  (139, 55, 17, 107, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), FALSE),
  (140, 55, 18, 108, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (121, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00')),
  (122, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00')),
  (123, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00')),
  (124, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00')),
  (125, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00')),
  (126, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00')),
  (127, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00')),
  (128, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00')),
  (129, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00')),
  (130, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00')),
  (131, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00')),
  (132, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00')),
  (133, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00')),
  (134, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00')),
  (135, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00')),
  (136, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00')),
  (137, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00')),
  (138, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00')),
  (139, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00')),
  (140, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 26 DAY, '09:00'));
COMMIT;

START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (141, 13, 19, 109, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 25 DAY, '09:00'), FALSE),
  (142, 13, 20, 109, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 25 DAY, '09:00'), FALSE),
  (143, 27, 19, 110, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 25 DAY, '09:00'), FALSE),
  (144, 27, 20, 110, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 25 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (141, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 25 DAY, '09:00')),
  (142, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 25 DAY, '09:00')),
  (143, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 25 DAY, '09:00')),
  (144, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 25 DAY, '09:00'));
COMMIT;

START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (145, 14, 21, 111, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00'), FALSE),
  (146, 14, 22, 112, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00'), FALSE),
  (147, 30, 21, 113, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00'), FALSE),
  (148, 30, 22, 114, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00'), FALSE),
  (149, 41, 21, 115, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00'), FALSE),
  (150, 41, 22, 116, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00'), FALSE),
  (151, 61, 21, 117, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00'), FALSE),
  (152, 61, 22, 118, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00'), FALSE),
  (153, 58, 21, 119, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00'), FALSE),
  (154, 58, 22, 120, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00'), FALSE),
  (157, 62, 21, 123, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00'), FALSE),
  (158, 62, 22, 124, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (145, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00')),
  (146, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00')),
  (147, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00')),
  (148, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00')),
  (149, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00')),
  (150, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00')),
  (151, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00')),
  (152, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00')),
  (153, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00')),
  (154, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00')),
  (157, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00')),
  (158, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 24 DAY, '09:00'));
COMMIT;

START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (159, 19, 23, 125, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00'), FALSE),
  (160, 19, 24, 125, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00'), FALSE),
  (161, 29, 23, 126, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00'), FALSE),
  (162, 29, 24, 126, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00'), FALSE),
  (163, 40, 23, 127, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00'), FALSE),
  (164, 40, 24, 127, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00'), FALSE),
  (165, 62, 23, 128, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00'), FALSE),
  (166, 62, 24, 128, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00'), FALSE),
  (167, 63, 23, 129, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00'), FALSE),
  (168, 63, 24, 129, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00'), FALSE),
  (169, 56, 23, 130, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00'), FALSE),
  (170, 56, 24, 130, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (159, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00')),
  (160, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00')),
  (161, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00')),
  (162, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00')),
  (163, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00')),
  (164, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00')),
  (165, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00')),
  (166, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00')),
  (167, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00')),
  (168, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00')),
  (169, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00')),
  (170, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 23 DAY, '09:00'));
COMMIT;

SET @app_user_id = 2;   -- Burak Şahin, SCHEDULER
START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (171, 64, 25, 131, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00'), FALSE),
  (172, 64, 26, 131, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00'), FALSE),
  (173, 67, 25, 132, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00'), FALSE),
  (174, 67, 26, 132, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00'), FALSE),
  (175, 71, 25, 133, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00'), FALSE),
  (176, 71, 26, 133, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00'), FALSE),
  (177, 75, 25, 134, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00'), FALSE),
  (178, 75, 26, 134, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00'), FALSE),
  (179, 76, 25, 135, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00'), FALSE),
  (180, 76, 26, 135, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00'), FALSE),
  (181, 77, 25, 136, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00'), FALSE),
  (182, 77, 26, 136, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (171, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00')),
  (172, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00')),
  (173, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00')),
  (174, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00')),
  (175, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00')),
  (176, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00')),
  (177, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00')),
  (178, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00')),
  (179, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00')),
  (180, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00')),
  (181, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00')),
  (182, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 22 DAY, '09:00'));
COMMIT;

SET @app_user_id = 1;   -- Elif Yıldız, SCHEDULER
START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (183, 8, 27, 137, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00'), FALSE),
  (184, 8, 28, 138, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00'), FALSE),
  (185, 24, 27, 139, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00'), FALSE),
  (186, 24, 28, 140, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00'), FALSE),
  (187, 22, 27, 141, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00'), FALSE),
  (188, 22, 28, 142, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00'), FALSE),
  (189, 36, 27, 143, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00'), FALSE),
  (190, 36, 28, 144, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00'), FALSE),
  (191, 48, 27, 145, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00'), FALSE),
  (192, 48, 28, 146, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00'), FALSE),
  (193, 44, 27, 147, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00'), FALSE),
  (194, 44, 28, 148, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00'), FALSE),
  (195, 47, 27, 149, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00'), FALSE),
  (196, 47, 28, 150, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00'), FALSE),
  (197, 62, 27, 151, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00'), FALSE),
  (198, 62, 28, 152, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00'), FALSE),
  (199, 63, 27, 153, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00'), FALSE),
  (200, 63, 28, 154, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00'), FALSE),
  (201, 58, 27, 155, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00'), FALSE),
  (202, 58, 28, 156, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (183, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00')),
  (184, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00')),
  (185, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00')),
  (186, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00')),
  (187, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00')),
  (188, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00')),
  (189, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00')),
  (190, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00')),
  (191, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00')),
  (192, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00')),
  (193, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00')),
  (194, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00')),
  (195, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00')),
  (196, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00')),
  (197, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00')),
  (198, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00')),
  (199, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00')),
  (200, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00')),
  (201, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00')),
  (202, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 20 DAY, '09:00'));
COMMIT;

START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (203, 16, 29, 157, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00'), FALSE),
  (204, 16, 30, 157, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00'), FALSE),
  (205, 31, 29, 158, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00'), FALSE),
  (206, 31, 30, 158, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00'), FALSE),
  (207, 38, 29, 159, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00'), FALSE),
  (208, 38, 30, 159, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00'), FALSE),
  (209, 61, 29, 160, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00'), FALSE),
  (210, 61, 30, 160, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00'), FALSE),
  (211, 60, 29, 161, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00'), FALSE),
  (212, 60, 30, 161, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00'), FALSE),
  (213, 52, 29, 162, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00'), FALSE),
  (214, 52, 30, 162, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00'), FALSE),
  (215, 59, 29, 163, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00'), FALSE),
  (216, 59, 30, 163, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (203, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00')),
  (204, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00')),
  (205, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00')),
  (206, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00')),
  (207, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00')),
  (208, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00')),
  (209, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00')),
  (210, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00')),
  (211, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00')),
  (212, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00')),
  (213, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00')),
  (214, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00')),
  (215, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00')),
  (216, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 18 DAY, '09:00'));
COMMIT;

START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (217, 19, 31, 164, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00'), FALSE),
  (218, 19, 32, 164, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00'), FALSE),
  (219, 32, 31, 165, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00'), FALSE),
  (220, 32, 32, 165, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00'), FALSE),
  (221, 40, 31, 166, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00'), FALSE),
  (222, 40, 32, 166, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00'), FALSE),
  (223, 60, 31, 167, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00'), FALSE),
  (224, 60, 32, 167, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00'), FALSE),
  (225, 56, 31, 168, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00'), FALSE),
  (226, 56, 32, 168, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00'), FALSE),
  (227, 52, 31, 169, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00'), FALSE),
  (228, 52, 32, 169, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (217, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00')),
  (218, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00')),
  (219, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00')),
  (220, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00')),
  (221, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00')),
  (222, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00')),
  (223, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00')),
  (224, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00')),
  (225, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00')),
  (226, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00')),
  (227, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00')),
  (228, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 17 DAY, '09:00'));
COMMIT;

START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (229, 18, 33, 170, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00'), FALSE),
  (230, 18, 34, 170, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00'), FALSE),
  (231, 29, 33, 171, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00'), FALSE),
  (232, 29, 34, 171, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00'), FALSE),
  (233, 38, 33, 172, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00'), FALSE),
  (234, 38, 34, 172, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00'), FALSE),
  (235, 59, 33, 173, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00'), FALSE),
  (236, 59, 34, 173, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00'), FALSE),
  (237, 60, 33, 174, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00'), FALSE),
  (238, 60, 34, 174, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00'), FALSE),
  (239, 56, 33, 175, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00'), FALSE),
  (240, 56, 34, 175, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00'), FALSE),
  (241, 52, 33, 176, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00'), FALSE),
  (242, 52, 34, 176, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (229, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00')),
  (230, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00')),
  (231, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00')),
  (232, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00')),
  (233, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00')),
  (234, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00')),
  (235, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00')),
  (236, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00')),
  (237, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00')),
  (238, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00')),
  (239, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00')),
  (240, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00')),
  (241, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00')),
  (242, 1, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 16 DAY, '09:00'));
COMMIT;

SET @app_user_id = 2;   -- Burak Şahin, SCHEDULER
START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (243, 65, 35, 177, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00'), FALSE),
  (244, 65, 36, 177, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00'), FALSE),
  (245, 68, 35, 178, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00'), FALSE),
  (246, 68, 36, 178, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00'), FALSE),
  (247, 70, 35, 179, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00'), FALSE),
  (248, 70, 36, 179, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00'), FALSE),
  (249, 72, 35, 180, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00'), FALSE),
  (250, 72, 36, 180, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00'), FALSE),
  (251, 73, 35, 181, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00'), FALSE),
  (252, 73, 36, 181, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00'), FALSE),
  (253, 74, 35, 182, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00'), FALSE),
  (254, 74, 36, 182, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (243, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00')),
  (244, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00')),
  (245, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00')),
  (246, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00')),
  (247, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00')),
  (248, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00')),
  (249, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00')),
  (250, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00')),
  (251, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00')),
  (252, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00')),
  (253, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00')),
  (254, 2, 'INSERT', 'Monthly roster publication', TIMESTAMP(@d0 - INTERVAL 15 DAY, '09:00'));
COMMIT;

SET @app_user_id = 1;   -- Elif Yıldız, SCHEDULER
-- Nihan Yıldız reported sick: release CL1980 (row stays for the audit trail)
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'RELEASED' WHERE assignment_id = 157;
UPDATE DutyPeriods SET duty_status = 'CANCELLED' WHERE duty_id = 123;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (157, 1, 'RELEASE', 'Crew member unavailable', TIMESTAMP(@d0 - INTERVAL 12 DAY, '06:40'));
COMMIT;
-- Nihan Yıldız reported sick: release CL1981 (row stays for the audit trail)
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'RELEASED' WHERE assignment_id = 158;
UPDATE DutyPeriods SET duty_status = 'CANCELLED' WHERE duty_id = 124;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (158, 1, 'RELEASE', 'Crew member unavailable', TIMESTAMP(@d0 - INTERVAL 12 DAY, '06:40'));
COMMIT;
START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (155, 60, 21, 121, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 12 DAY, '07:25'), FALSE),
  (156, 60, 22, 122, 'CONFIRMED', TIMESTAMP(@d0 - INTERVAL 12 DAY, '07:25'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (155, 1, 'INSERT', 'Replacement for unavailable crew member', TIMESTAMP(@d0 - INTERVAL 12 DAY, '07:25')),
  (156, 1, 'INSERT', 'Replacement for unavailable crew member', TIMESTAMP(@d0 - INTERVAL 12 DAY, '07:25'));
COMMIT;

START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (255, 16, 37, 183, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE),
  (256, 16, 38, 183, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE),
  (257, 31, 37, 184, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE),
  (258, 31, 38, 184, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE),
  (259, 39, 37, 185, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE),
  (260, 39, 38, 185, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE),
  (261, 50, 37, 186, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE),
  (262, 50, 38, 186, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE),
  (263, 54, 37, 187, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE),
  (264, 54, 38, 187, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE),
  (265, 57, 37, 188, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE),
  (266, 57, 38, 188, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (255, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00')),
  (256, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00')),
  (257, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00')),
  (258, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00')),
  (259, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00')),
  (260, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00')),
  (261, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00')),
  (262, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00')),
  (263, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00')),
  (264, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00')),
  (265, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00')),
  (266, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'));
COMMIT;

SET @app_user_id = 2;   -- Burak Şahin, SCHEDULER
START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (267, 66, 39, 189, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE),
  (268, 66, 40, 189, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE),
  (269, 71, 39, 190, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE),
  (270, 71, 40, 190, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE),
  (271, 75, 39, 191, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE),
  (272, 75, 40, 191, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE),
  (273, 76, 39, 192, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE),
  (274, 76, 40, 192, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE),
  (275, 73, 39, 193, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE),
  (276, 73, 40, 193, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE),
  (279, 68, 39, 195, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE),
  (280, 68, 40, 195, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (267, 2, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00')),
  (268, 2, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00')),
  (269, 2, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00')),
  (270, 2, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00')),
  (271, 2, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00')),
  (272, 2, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00')),
  (273, 2, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00')),
  (274, 2, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00')),
  (275, 2, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00')),
  (276, 2, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00')),
  (279, 2, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00')),
  (280, 2, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 8 DAY, '09:00'));
COMMIT;

SET @app_user_id = 1;   -- Elif Yıldız, SCHEDULER
START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (281, 17, 41, 196, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00'), FALSE),
  (282, 17, 42, 196, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00'), FALSE),
  (283, 32, 41, 197, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00'), FALSE),
  (284, 32, 42, 197, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00'), FALSE),
  (285, 40, 41, 198, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00'), FALSE),
  (286, 40, 42, 198, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00'), FALSE),
  (287, 53, 41, 199, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00'), FALSE),
  (288, 53, 42, 199, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00'), FALSE),
  (289, 50, 41, 200, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00'), FALSE),
  (290, 50, 42, 200, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00'), FALSE),
  (291, 54, 41, 201, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00'), FALSE),
  (292, 54, 42, 201, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00'), FALSE),
  (293, 63, 41, 202, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00'), FALSE),
  (294, 63, 42, 202, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (281, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00')),
  (282, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00')),
  (283, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00')),
  (284, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00')),
  (285, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00')),
  (286, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00')),
  (287, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00')),
  (288, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00')),
  (289, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00')),
  (290, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00')),
  (291, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00')),
  (292, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00')),
  (293, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00')),
  (294, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00'));
COMMIT;

START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (295, 12, 43, 203, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00'), FALSE),
  (296, 12, 44, 203, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00'), FALSE),
  (297, 28, 43, 204, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00'), FALSE),
  (298, 28, 44, 204, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (295, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00')),
  (296, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00')),
  (297, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00')),
  (298, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 7 DAY, '09:00'));
COMMIT;

START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (299, 31, 47, 205, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (300, 31, 48, 205, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (301, 17, 47, 206, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (302, 17, 48, 206, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (303, 39, 47, 207, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (304, 39, 48, 207, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (305, 57, 47, 208, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (306, 57, 48, 208, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (307, 53, 47, 209, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (308, 53, 48, 209, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (309, 51, 47, 210, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (310, 51, 48, 210, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (311, 55, 47, 211, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (312, 55, 48, 211, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (299, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (300, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (301, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (302, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (303, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (304, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (305, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (306, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (307, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (308, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (309, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (310, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (311, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (312, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'));
COMMIT;

START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (313, 26, 49, 212, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (314, 26, 50, 213, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (315, 35, 49, 214, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (316, 35, 50, 215, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (317, 43, 49, 216, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (318, 43, 50, 217, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (319, 42, 49, 218, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (320, 42, 50, 219, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (321, 46, 49, 220, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (322, 46, 50, 221, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (323, 60, 49, 222, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (324, 60, 50, 223, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (325, 54, 49, 224, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (326, 54, 50, 225, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (327, 50, 49, 226, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE),
  (328, 50, 50, 227, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (313, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (314, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (315, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (316, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (317, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (318, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (319, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (320, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (321, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (322, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (323, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (324, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (325, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (326, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (327, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00')),
  (328, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 6 DAY, '09:00'));
COMMIT;

START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (329, 15, 51, 228, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (330, 15, 52, 229, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (331, 34, 51, 230, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (332, 34, 52, 231, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (333, 40, 51, 232, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (334, 40, 52, 233, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (335, 56, 51, 234, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (336, 56, 52, 235, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (337, 52, 51, 236, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (338, 52, 52, 237, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (339, 62, 51, 238, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (340, 62, 52, 239, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (329, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (330, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (331, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (332, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (333, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (334, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (335, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (336, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (337, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (338, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (339, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (340, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'));
COMMIT;

START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status,
                             assignment_time_utc, positioning_approved) VALUES
  (341, 9, 53, 240, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (342, 9, 54, 241, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (343, 25, 53, 242, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (344, 25, 54, 243, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (345, 37, 53, 244, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (346, 37, 54, 245, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (347, 45, 53, 246, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (348, 45, 54, 247, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (349, 48, 53, 248, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (350, 48, 54, 249, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (351, 47, 53, 250, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (352, 47, 54, 251, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (353, 57, 53, 252, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (354, 57, 54, 253, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (355, 53, 53, 254, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE),
  (356, 53, 54, 255, 'ASSIGNED', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'), FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc) VALUES
  (341, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (342, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (343, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (344, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (345, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (346, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (347, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (348, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (349, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (350, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (351, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (352, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (353, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (354, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (355, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00')),
  (356, 1, 'INSERT', 'Weekly roster publication', TIMESTAMP(@d0 - INTERVAL 5 DAY, '09:00'));
COMMIT;

START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 255;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (255, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 256;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (256, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 257;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (257, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 258;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (258, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 259;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (259, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 260;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (260, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 261;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (261, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 262;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (262, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 263;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (263, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 264;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (264, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 265;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (265, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 266;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (266, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
SET @app_user_id = 2;   -- Burak Şahin, SCHEDULER
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 267;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (267, 2, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 268;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (268, 2, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 269;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (269, 2, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 270;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (270, 2, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 271;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (271, 2, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 272;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (272, 2, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 273;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (273, 2, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 274;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (274, 2, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 275;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (275, 2, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 276;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (276, 2, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
SET @app_user_id = 1;   -- Elif Yıldız, SCHEDULER
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 281;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (281, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 282;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (282, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 283;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (283, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 284;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (284, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 285;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (285, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 286;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (286, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 287;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (287, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 288;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (288, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 289;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (289, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 290;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (290, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 291;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (291, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 292;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (292, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 295;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (295, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 296;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (296, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 297;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (297, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'CONFIRMED' WHERE assignment_id = 298;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason, changed_at_utc)
  VALUES (298, 1, 'UPDATE', 'Roster confirmed by scheduler', TIMESTAMP(@d0 - INTERVAL 1 DAY, '16:00'));
COMMIT;
-- -----------------------------------------------------------------------------
-- 7. Crew status: history of earlier changes, then today's events through the trigger
-- -----------------------------------------------------------------------------
-- earlier changes (before today) are inserted as history rows; the newest row of each person
-- equals Users.crew_status (DD report, section 3.6)
INSERT INTO CrewStatusHistory (user_id, old_status, new_status, changed_at_utc, reported_by_user_id) VALUES
  (62, 'ACTIVE', 'SICK', TIMESTAMP(@d0 - INTERVAL 12 DAY, '06:10'), 7),
  (62, 'SICK', 'ACTIVE', TIMESTAMP(@d0 - INTERVAL 10 DAY, '09:00'), 7),
  (10, 'ACTIVE', 'STANDBY', TIMESTAMP(@d0 - INTERVAL 1 DAY, '18:00'), 1),
  (33, 'ACTIVE', 'STANDBY', TIMESTAMP(@d0 - INTERVAL 1 DAY, '18:00'), 1),
  (49, 'ACTIVE', 'STANDBY', TIMESTAMP(@d0 - INTERVAL 1 DAY, '18:00'), 1),
  (59, 'ACTIVE', 'STANDBY', TIMESTAMP(@d0 - INTERVAL 1 DAY, '18:00'), 1),
  (58, 'ACTIVE', 'STANDBY', TIMESTAMP(@d0 - INTERVAL 1 DAY, '18:00'), 1),
  (67, 'ACTIVE', 'STANDBY', TIMESTAMP(@d0 - INTERVAL 1 DAY, '18:00'), 2),
  (77, 'ACTIVE', 'STANDBY', TIMESTAMP(@d0 - INTERVAL 1 DAY, '18:00'), 2),
  (78, 'ACTIVE', 'UNAVAILABLE', TIMESTAMP(@d0 - INTERVAL 1300 DAY, '17:00'), 6),
  (79, 'ACTIVE', 'UNAVAILABLE', TIMESTAMP(@d0 - INTERVAL 200 DAY, '17:00'), 6);

-- Today's events happened a few hours before the seed is loaded.  SET TIMESTAMP moves this
-- session's clock back, so UTC_TIMESTAMP() and the DEFAULT (UTC_TIMESTAMP()) columns written by the
-- triggers get those times; SET TIMESTAMP = DEFAULT restores the real clock afterwards.
SET @real_now = UNIX_TIMESTAMP();

SET TIMESTAMP = @real_now - 3 * 3600;   -- 3 h ago: two crew members report sick (trg_users_au writes the history)
SET @app_user_id = 7;   -- Ahmet Kaya, OPERATIONS
UPDATE Users SET crew_status = 'SICK' WHERE user_id IN (68, 63);   -- Nevin Uçar, Gamze Polat

-- the scheduler releases their duties of the next 72 h (BR-08) and replaces the first officer
-- from the SAW standby pool; the cabin crew member is not replaced yet (see v_unreplaced_released)
SET TIMESTAMP = @real_now - 150 * 60;   -- 2.5 h ago: the duties are released
SET @app_user_id = 2;   -- Burak Şahin, SCHEDULER
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'RELEASED' WHERE assignment_id = 279;
UPDATE DutyPeriods SET duty_status = 'CANCELLED' WHERE duty_id = 195;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason)
  VALUES (279, 2, 'RELEASE', 'Crew member unavailable');
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'RELEASED' WHERE assignment_id = 280;
UPDATE DutyPeriods SET duty_status = 'CANCELLED' WHERE duty_id = 195;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason)
  VALUES (280, 2, 'RELEASE', 'Crew member unavailable');
COMMIT;
SET @app_user_id = 1;   -- Elif Yıldız, SCHEDULER
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'RELEASED' WHERE assignment_id = 293;
UPDATE DutyPeriods SET duty_status = 'CANCELLED' WHERE duty_id = 202;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason)
  VALUES (293, 1, 'RELEASE', 'Crew member unavailable');
COMMIT;
START TRANSACTION;
UPDATE CrewAssignments SET assignment_status = 'RELEASED' WHERE assignment_id = 294;
UPDATE DutyPeriods SET duty_status = 'CANCELLED' WHERE duty_id = 202;
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason)
  VALUES (294, 1, 'RELEASE', 'Crew member unavailable');
COMMIT;
SET TIMESTAMP = @real_now - 100 * 60;   -- 1 h 40 min ago: the standby first officer is assigned
SET @app_user_id = 2;   -- Burak Şahin, SCHEDULER
-- Ozan Arslan leaves the standby pool for this duty (status change is logged by trg_users_au)
UPDATE Users SET crew_status = 'ACTIVE' WHERE user_id = 67;
START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status, positioning_approved)
  VALUES (277, 67, 39, 194, 'CONFIRMED', FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason)
  VALUES (277, 2, 'INSERT', 'Replacement for unavailable crew member');
COMMIT;
-- Ozan Arslan leaves the standby pool for this duty (status change is logged by trg_users_au)
UPDATE Users SET crew_status = 'ACTIVE' WHERE user_id = 67;
START TRANSACTION;
INSERT INTO CrewAssignments (assignment_id, user_id, flight_id, duty_id, assignment_status, positioning_approved)
  VALUES (278, 67, 40, 194, 'CONFIRMED', FALSE);
INSERT INTO AssignmentAuditLogs (assignment_id, changed_by_user_id, action, reason)
  VALUES (278, 2, 'INSERT', 'Replacement for unavailable crew member');
COMMIT;
SET TIMESTAMP = DEFAULT;   -- back to the real clock

-- -----------------------------------------------------------------------------
-- 8. Standby windows (BR-12) and leave requests
-- -----------------------------------------------------------------------------
INSERT INTO StandbyWindows (user_id, airport_code, window_start_utc, window_end_utc) VALUES
  (10, 'IST', TIMESTAMP(@d0, '00:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '00:00')),
  (33, 'IST', TIMESTAMP(@d0, '00:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '00:00')),
  (49, 'IST', TIMESTAMP(@d0, '00:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '00:00')),
  (59, 'IST', TIMESTAMP(@d0, '00:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '00:00')),
  (58, 'IST', TIMESTAMP(@d0, '00:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '00:00')),
  (67, 'SAW', TIMESTAMP(@d0, '00:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '00:00')),
  (77, 'SAW', TIMESTAMP(@d0, '00:00'), TIMESTAMP(@d0 + INTERVAL 3 DAY, '00:00')),
  (33, 'IST', TIMESTAMP(@d0 + INTERVAL 3 DAY, '00:00'), TIMESTAMP(@d0 + INTERVAL 6 DAY, '00:00')),
  (59, 'IST', TIMESTAMP(@d0 + INTERVAL 3 DAY, '00:00'), TIMESTAMP(@d0 + INTERVAL 6 DAY, '00:00')),
  (61, 'IST', TIMESTAMP(@d0 - INTERVAL 20 DAY, '00:00'), TIMESTAMP(@d0 - INTERVAL 19 DAY, '00:00')),
  (20, 'IST', TIMESTAMP(@d0 - INTERVAL 20 DAY, '00:00'), TIMESTAMP(@d0 - INTERVAL 19 DAY, '00:00')),
  (50, 'IST', TIMESTAMP(@d0 - INTERVAL 20 DAY, '00:00'), TIMESTAMP(@d0 - INTERVAL 19 DAY, '00:00')),
  (30, 'IST', TIMESTAMP(@d0 - INTERVAL 20 DAY, '00:00'), TIMESTAMP(@d0 - INTERVAL 19 DAY, '00:00'));

INSERT INTO LeaveRequests (user_id, leave_start_date, leave_end_date, leave_status, requested_at_utc, decided_by_user_id) VALUES
  (19, @d0 + INTERVAL 3 DAY, @d0 + INTERVAL 7 DAY, 'APPROVED', TIMESTAMP(@d0 - INTERVAL 20 DAY, '10:15'), 1),   -- Yasemin Polat
  (30, @d0 + INTERVAL 20 DAY, @d0 + INTERVAL 24 DAY, 'PENDING', TIMESTAMP(@d0 - INTERVAL 2 DAY, '08:40'), NULL),   -- Emre Şimşek
  (53, @d0 + INTERVAL 1 DAY, @d0 + INTERVAL 2 DAY, 'REJECTED', TIMESTAMP(@d0 - INTERVAL 6 DAY, '12:05'), 1),   -- Arda Kılıç
  (44, @d0 + INTERVAL 10 DAY, @d0 + INTERVAL 12 DAY, 'CANCELLED', TIMESTAMP(@d0 - INTERVAL 9 DAY, '19:30'), NULL),   -- Eren Yıldırım
  (42, @d0 - INTERVAL 40 DAY, @d0 - INTERVAL 33 DAY, 'APPROVED', TIMESTAMP(@d0 - INTERVAL 60 DAY, '09:00'), 1);   -- Fatma Yıldırım (already taken)

SET @app_user_id = NULL;
SET @seed_load = NULL;

-- Quick check: row counts per table
SELECT 'Users' AS table_name, COUNT(*) AS row_count FROM Users
UNION ALL SELECT 'Airports', COUNT(*) FROM Airports
UNION ALL SELECT 'AircraftTypes', COUNT(*) FROM AircraftTypes
UNION ALL SELECT 'CrewCertificates', COUNT(*) FROM CrewCertificates
UNION ALL SELECT 'CertificateAuditLogs', COUNT(*) FROM CertificateAuditLogs
UNION ALL SELECT 'Flights', COUNT(*) FROM Flights
UNION ALL SELECT 'FlightActuals', COUNT(*) FROM FlightActuals
UNION ALL SELECT 'DutyPeriods', COUNT(*) FROM DutyPeriods
UNION ALL SELECT 'CrewAssignments', COUNT(*) FROM CrewAssignments
UNION ALL SELECT 'AssignmentAuditLogs', COUNT(*) FROM AssignmentAuditLogs
UNION ALL SELECT 'CrewStatusHistory', COUNT(*) FROM CrewStatusHistory
UNION ALL SELECT 'StandbyWindows', COUNT(*) FROM StandbyWindows
UNION ALL SELECT 'LeaveRequests', COUNT(*) FROM LeaveRequests;
-- ===================================== END ===================================
