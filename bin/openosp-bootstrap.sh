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
INSERT IGNORE INTO program (facilityId, name, maxAllowed, type, programStatus, holdingTank, allowBatchAdmission, allowBatchDischarge, hic, transgender, firstNation, alcohol, physicalHealth, mentalHealth, housing, enableOCAN, userDefined)
VALUES (1, 'OSCAR', 99999, 'Service', 'active', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1);
INSERT IGNORE INTO program_provider (programId, providerNo, roleId)
SELECT p.id, '999998', r.id
FROM program p, secRole r
WHERE p.name='OSCAR' AND r.name='doctor'
AND NOT EXISTS (SELECT 1 FROM program_provider pp WHERE pp.programId=p.id AND pp.providerNo='999998');
"

# Disable forced password reset and extend expiry for all initial users
# The Security.java model defaults forcePasswordReset to true when the DB value is NULL
echo "Disabling forced password reset for default users..."
docker compose exec db mysql --user=root --password="${MYSQL_ROOT_PASSWORD:-liyi}" oscar -e "UPDATE security SET forcePasswordReset=0, passwordUpdateDate=NOW(), date_ExpireDate=DATE_ADD(CURDATE(), INTERVAL 360 MONTH), b_ExpireSet=1;"

./bin/setup-faxws.sh

