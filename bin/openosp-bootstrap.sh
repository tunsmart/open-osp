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

# Disable forced password reset and extend expiry for all initial users
# The Security.java model defaults forcePasswordReset to true when the DB value is NULL
echo "Disabling forced password reset for default users..."
docker compose exec db mysql --user=root --password="${MYSQL_ROOT_PASSWORD:-liyi}" oscar -e "UPDATE security SET forcePasswordReset=0, passwordUpdateDate=NOW(), date_ExpireDate=DATE_ADD(CURDATE(), INTERVAL 360 MONTH), b_ExpireSet=1;"

./bin/setup-faxws.sh

