#!/bin/bash

if [ -f "./local.env" ]
then
    source ./local.env
fi

echo "Setting up database..."
docker compose up -d db
sleep 10

docker compose -f docker-compose.build.yml run --rm builder ./bin/clone.sh ${OSCAR_REPO:-""} ${OSCAR_TREEISH:-""}

# Drop the existing oscar database so bootstrap can start fresh
echo "Dropping existing oscar database (if any)..."
docker compose exec db mysql --user=root --password="${MYSQL_ROOT_PASSWORD:-liyi}" -e "DROP DATABASE IF EXISTS oscar;"
docker compose exec db mysql --user=root --password="${MYSQL_ROOT_PASSWORD:-liyi}" -e "DROP DATABASE IF EXISTS drugref2;"

docker compose exec db ./bin/populate-db.sh ${LOCATION:-""}

# Grant the oscar user access to the oscar database
echo "Granting database permissions..."
docker compose exec db mysql --user=root --password="${MYSQL_ROOT_PASSWORD:-liyi}" -e "GRANT ALL PRIVILEGES ON oscar.* TO 'oscar'@'%'; GRANT ALL PRIVILEGES ON drugref2.* TO 'oscar'@'%'; FLUSH PRIVILEGES;"

# Add TOTP columns if missing (the Open-O DockerHub image expects these but the
# upstream SQL scripts don't create them — schema drift between code and migrations)
echo "Ensuring security table has all required columns..."
docker compose exec db mysql --user=root --password="${MYSQL_ROOT_PASSWORD:-liyi}" oscar -e "
ALTER TABLE security
  ADD COLUMN IF NOT EXISTS totp_enabled tinyint(1) DEFAULT 0,
  ADD COLUMN IF NOT EXISTS totp_secret varchar(255) DEFAULT NULL,
  ADD COLUMN IF NOT EXISTS totp_digits int DEFAULT NULL,
  ADD COLUMN IF NOT EXISTS totp_algorithm varchar(50) DEFAULT NULL,
  ADD COLUMN IF NOT EXISTS totp_period int DEFAULT NULL;
"

# Pre-create the OSCAR program and provider mapping to avoid a first-startup NPE
# in ContextStartupListener.createOscarProgramIfNecessary (Program.getId() returns null
# after saveProgram because Hibernate doesn't flush the auto-generated ID)
echo "Ensuring OSCAR program exists and fixing nullable boolean fields..."
docker compose exec db mysql --user=root --password="${MYSQL_ROOT_PASSWORD:-liyi}" oscar -e "
UPDATE program SET
  holdingTank = IFNULL(holdingTank, 0),
  allowBatchAdmission = IFNULL(allowBatchAdmission, 0),
  allowBatchDischarge = IFNULL(allowBatchDischarge, 0),
  hic = IFNULL(hic, 0),
  enableOCAN = IFNULL(enableOCAN, 0),
  enableEncounterTime = IFNULL(enableEncounterTime, 0),
  enableEncounterTransportationTime = IFNULL(enableEncounterTransportationTime, 0)
WHERE holdingTank IS NULL OR allowBatchAdmission IS NULL OR allowBatchDischarge IS NULL
   OR hic IS NULL OR enableOCAN IS NULL OR enableEncounterTime IS NULL
   OR enableEncounterTransportationTime IS NULL;
INSERT IGNORE INTO program (facilityId, name, maxAllowed, type, programStatus, holdingTank, allowBatchAdmission, allowBatchDischarge, hic, transgender, firstNation, alcohol, physicalHealth, mentalHealth, housing, enableOCAN, enableEncounterTime, enableEncounterTransportationTime, userDefined)
VALUES (1, 'OSCAR', 99999, 'Service', 'active', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1);
INSERT IGNORE INTO program_provider (program_id, provider_no, role_id)
SELECT p.id, '999998', r.role_no
FROM program p, secRole r
WHERE p.name='OSCAR' AND r.role_name='doctor'
AND NOT EXISTS (SELECT 1 FROM program_provider pp WHERE pp.program_id=p.id AND pp.provider_no='999998');
"

# Oscar 19: the demographic add form requires a Bed-type program in the "Program Admissions"
# dropdown (validated as "Residential Status"). Without one, adding a new patient fails.
if [ "${JAVA_VERSION}" = "8" ]; then
  echo "Creating Bed program for Oscar 19 demographic intake..."
  docker compose exec db mysql --user=root --password="${MYSQL_ROOT_PASSWORD:-liyi}" oscar -e "
  INSERT IGNORE INTO program (facilityId, name, maxAllowed, type, programStatus, holdingTank, allowBatchAdmission, allowBatchDischarge, hic, transgender, firstNation, alcohol, physicalHealth, mentalHealth, housing, enableOCAN, enableEncounterTime, enableEncounterTransportationTime, userDefined)
  VALUES (1, 'OSCAR Bed', 99999, 'Bed', 'active', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1);
  INSERT IGNORE INTO program_provider (program_id, provider_no, role_id)
  SELECT p.id, '999998', r.role_no
  FROM program p, secRole r
  WHERE p.name='OSCAR Bed' AND r.role_name='doctor'
  AND NOT EXISTS (SELECT 1 FROM program_provider pp WHERE pp.program_id=p.id AND pp.provider_no='999998');
  "
fi

# Set unified credentials for the default user (provider_no 999998)
# Both Oscar 19 and Open-O create different default users, so we normalize to one set:
#   username: oscardoc  |  password: oscar2025  |  pin: 2025
echo "Setting unified default credentials..."
BCRYPT_HASH='{bcrypt}$2b$10$LXpTF.WW1NmGdfxP244iS.p.8PY4IWkF6Ac0YflMSzEGYpPV3CoTi'
docker compose exec db mysql --user=root --password="${MYSQL_ROOT_PASSWORD:-liyi}" oscar -e "
UPDATE security SET
  user_name='oscardoc',
  password='${BCRYPT_HASH}',
  pin='2025',
  forcePasswordReset=0,
  passwordUpdateDate=NOW(),
  date_ExpireDate=DATE_ADD(CURDATE(), INTERVAL 360 MONTH),
  b_ExpireSet=1
WHERE provider_no='999998';
UPDATE provider SET
  last_name='oscardoc',
  first_name='doctor'
WHERE provider_no='999998';
"

# Seed sample patients assigned to the default provider
echo "Seeding sample patient demographics..."
docker compose exec db mysql --user=root --password="${MYSQL_ROOT_PASSWORD:-liyi}" oscar -e "
INSERT INTO demographic (title, last_name, first_name, middleNames, address, city, province, postal, phone, email, year_of_birth, month_of_birth, date_of_birth, sex, hin, hc_type, provider_no, patient_status, date_joined, eff_date)
VALUES
  ('Mr',  'CHEN',     'MARCUS',   '', '45 Granville St',   'Vancouver',  'BC', 'V6C 1T2', '604-555-0101', 'marcus.chen@example.com',   '1988', '03', '22', 'M', '9801234567', 'BC', '999998', 'AC', CURDATE(), CURDATE()),
  ('Ms',  'OKAFOR',   'AMARA',    '', '310 Robson St',     'Vancouver',  'BC', 'V6B 0E7', '604-555-0102', 'amara.okafor@example.com',  '1975', '11', '08', 'F', '9802345678', 'BC', '999998', 'AC', CURDATE(), CURDATE()),
  ('Mr',  'TREMBLAY', 'JEAN-LUC', '', '88 Hastings St W',  'Vancouver',  'BC', 'V6B 1G6', '604-555-0103', 'jeanluc.tremblay@example.com', '1962', '07', '30', 'M', '9803456789', 'BC', '999998', 'AC', CURDATE(), CURDATE()),
  ('Mrs', 'SINGH',    'PRIYA',    '', '1200 Burrard St',   'Vancouver',  'BC', 'V6Z 2C7', '604-555-0104', 'priya.singh@example.com',   '1995', '01', '14', 'F', '9804567890', 'BC', '999998', 'AC', CURDATE(), CURDATE()),
  ('Mr',  'KOWALSKI', 'TOMASZ',   '', '567 Commercial Dr', 'Vancouver',  'BC', 'V5L 3X4', '604-555-0105', 'tomasz.kowalski@example.com','1983', '09', '05', 'M', '9805678901', 'BC', '999998', 'AC', CURDATE(), CURDATE());

-- Admit all 5 patients to the OSCAR Service program (required for caseload)
INSERT INTO admission (client_id, program_id, provider_no, admission_date, admission_from_transfer, discharge_from_transfer, admission_status, temporary_admission_flag, automatic_discharge, lastUpdateDate)
SELECT d.demographic_no, p.id, '999998', NOW(), 0, 0, 'current', 0, 0, NOW()
FROM demographic d, program p
WHERE d.provider_no = '999998' AND p.name = 'OSCAR' AND p.type = 'Service';
"

# Set up schedule for the default provider (oscardoc)
echo "Setting up provider schedule and sample appointments..."
docker compose exec db mysql --user=root --password="${MYSQL_ROOT_PASSWORD:-liyi}" oscar -e "
-- Add oscardoc to the schedule view group
DELETE FROM mygroup WHERE mygroup_no = 'oscardoc';
INSERT INTO mygroup (mygroup_no, provider_no, last_name, first_name, vieworder)
VALUES ('oscardoc', '999998', 'oscardoc', 'doctor', '0');

-- Create a weekday clinic template: 9AM-5PM in 15-min slots (code '1')
-- 96 slots = 24 hours; slots 36-67 = 9:00AM-4:45PM
INSERT IGNORE INTO scheduletemplate (provider_no, name, summary, timecode)
VALUES ('999998', 'P:DayClinic', 'Weekday Clinic 9-5',
  '____________________________________11111111111111111111111111111111____________________________');

-- Assign the template to today and the next 30 days
INSERT IGNORE INTO scheduledate (sdate, provider_no, available, priority, reason, hour, creator, status)
SELECT DATE_ADD(CURDATE(), INTERVAL seq DAY), '999998', '1', 'a', NULL, 'P:DayClinic', '999998', 'A'
FROM (
  SELECT 0 AS seq UNION SELECT 1 UNION SELECT 2 UNION SELECT 3 UNION SELECT 4
  UNION SELECT 5 UNION SELECT 6 UNION SELECT 7 UNION SELECT 8 UNION SELECT 9
  UNION SELECT 10 UNION SELECT 11 UNION SELECT 12 UNION SELECT 13 UNION SELECT 14
  UNION SELECT 15 UNION SELECT 16 UNION SELECT 17 UNION SELECT 18 UNION SELECT 19
  UNION SELECT 20 UNION SELECT 21 UNION SELECT 22 UNION SELECT 23 UNION SELECT 24
  UNION SELECT 25 UNION SELECT 26 UNION SELECT 27 UNION SELECT 28 UNION SELECT 29
  UNION SELECT 30
) days;

-- Book 2 appointments for today
INSERT INTO appointment (provider_no, appointment_date, start_time, end_time, name, demographic_no, status, reason, notes, type, location, creator, lastupdateuser, program_id, urgency)
SELECT '999998', CURDATE(), '09:00:00', '09:15:00',
  CONCAT(d.last_name, ',', d.first_name), d.demographic_no,
  't', 'Follow-up', '', '', '', '999998', '999998', p.id, ''
FROM demographic d, program p
WHERE d.last_name = 'CHEN' AND d.first_name = 'MARCUS' AND p.name = 'OSCAR' AND p.type = 'Service';

INSERT INTO appointment (provider_no, appointment_date, start_time, end_time, name, demographic_no, status, reason, notes, type, location, creator, lastupdateuser, program_id, urgency)
SELECT '999998', CURDATE(), '09:30:00', '09:45:00',
  CONCAT(d.last_name, ',', d.first_name), d.demographic_no,
  't', 'Annual physical', '', '', '', '999998', '999998', p.id, ''
FROM demographic d, program p
WHERE d.last_name = 'SINGH' AND d.first_name = 'PRIYA' AND p.name = 'OSCAR' AND p.type = 'Service';
"

./bin/setup-faxws.sh

