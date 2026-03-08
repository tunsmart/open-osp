#!/bin/bash

set -e

TARGET=$(echo "$1" | tr '[:upper:]' '[:lower:]')

if [ -z "$TARGET" ]; then
    echo "Usage: ./openosp deploy <oscar19|open-o>"
    echo ""
    echo "  oscar19  - Build Oscar 19 from source (Java 8)"
    echo "  open-o   - Build Open-O from source (Java 21)"
    exit 1
fi

if [ ! -f "./local.env" ]; then
    echo "Error: local.env not found. Run './openosp setup' first."
    exit 1
fi

source ./local.env

# --- Configure local.env for the target ---

# Remove any existing deploy-managed lines
sed -i '/^# --- Deploy config/,/^# --- End deploy config/d' ./local.env

case "$TARGET" in
    oscar19)
        echo "Configuring for Oscar 19 (Java 8)..."
        DEPLOY_TREEISH="${OSCAR19_TREEISH:-stable}"
        DEPLOY_REPO="${OSCAR19_REPO:-https://bitbucket.org/oscaremr/oscar.git}"
        cat >> ./local.env <<DEPLOY_BLOCK
# --- Deploy config (managed by ./openosp deploy) ---
JAVA_VERSION=8
OSCAR_JAVA_OPTS="-Dlog4j2.formatMsgNoLookups=true -XX:+UseCMSInitiatingOccupancyOnly -XX:+UseConcMarkSweepGC -Xmx2G -Xms2G -XX:MaxPermSize=1G -XX:CMSInitiatingOccupancyFraction=68 -Xincgc -Dorg.apache.el.parser.COERCE_TO_ZERO=true"
OSCAR_TREEISH="${DEPLOY_TREEISH}"
OSCAR_REPO="${DEPLOY_REPO}"
# --- End deploy config ---
DEPLOY_BLOCK
        ;;
    open-o)
        echo "Configuring for Open-O (Java 21)..."
        DEPLOY_TREEISH="${OPENO_TREEISH:-main}"
        DEPLOY_REPO="${OPENO_REPO:-https://github.com/open-osp/Open-O.git}"
        cat >> ./local.env <<DEPLOY_BLOCK
# --- Deploy config (managed by ./openosp deploy) ---
JAVA_VERSION=21
OSCAR_JAVA_OPTS=""
OSCAR_TREEISH="${DEPLOY_TREEISH}"
OSCAR_REPO="${DEPLOY_REPO}"
# --- End deploy config ---
DEPLOY_BLOCK
        ;;
    *)
        echo "Error: Unknown target '$TARGET'. Use 'oscar19' or 'open-o'."
        exit 1
        ;;
esac

# Re-source with new config
set -a
source ./local.env

# --- Stop running containers ---
echo ""
echo "Stopping running containers..."
dc="docker compose --compatibility"
$dc stop oscar expedius 2>/dev/null || true
$dc rm -f oscar expedius 2>/dev/null || true

# --- Clean up old oscar clone ---
echo "Cleaning up old oscar source..."
if [ -d "docker/oscar/oscar" ]; then
    $dc up -d db
    sleep 5
    $dc exec db rm -rf /code/docker/oscar/oscar
fi

# --- Rebuild builder and oscar images for the correct Java version ---
echo ""
echo "Building from source (Java ${JAVA_VERSION})..."
docker compose -f docker-compose.build.yml build builder
./bin/openosp-build.sh oscar

# --- Bootstrap database ---
echo ""
echo "Bootstrapping database..."
./bin/openosp-bootstrap.sh

# --- Start ---
echo ""
echo "Starting services..."
./bin/openosp-start.sh

# --- Print login info ---
echo ""
echo "============================================"
case "$TARGET" in
    oscar19)
        echo "  Oscar 19 is ready!"
        echo "  URL:      http://localhost:8080/oscar"
        echo "  Username: oscardoc"
        echo "  Password: mac2002"
        echo "  PIN:      1117"
        ;;
    open-o)
        echo "  Open-O is ready!"
        echo "  URL:      http://localhost:8080/oscar"
        echo "  Username: openodoc"
        echo "  Password: openo2025"
        echo "  PIN:      2025"
        ;;
esac
echo "============================================"
echo ""
