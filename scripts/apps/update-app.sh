#!/bin/bash
# Update a self-built app deployed from a private git repository.
#
#   backup -> pull -> warn about new env vars -> rebuild -> wait for healthy
#
# The working tree on the server is never edited: it is pulled with a
# read-only deploy key, so all changes go through the repository.

set -e
APP_DIR="${APP_DIR:?set APP_DIR}"
CONTAINER="${CONTAINER:?set CONTAINER (the container_name in compose)}"
cd "$APP_DIR"

if [ -x deploy/backup.sh ] || [ -f deploy/backup.sh ]; then
  echo "== Backing up the database first"
  bash deploy/backup.sh
fi

echo "== Pulling"
git pull

# A new release may expect a variable the local .env does not have yet.
if [ -f .env.example ]; then
  missing=$(comm -23 <(grep -oE '^[A-Z_]+=' .env.example | sort) \
                     <(grep -oE '^[A-Z_]+=' .env | sort))
  [ -n "$missing" ] && echo "!! Variables in .env.example missing from .env: $missing"
fi

echo "== Rebuilding"
docker compose up -d --build

echo "== Waiting for the health check"
for _ in $(seq 1 40); do
  s=$(docker inspect -f '{{.State.Health.Status}}' "$CONTAINER" 2>/dev/null)
  [ "$s" = "healthy" ] && echo "OK: $CONTAINER is healthy" && exit 0
  sleep 3
done
echo "FAIL: $CONTAINER did not become healthy. Check: docker compose logs --tail=50"
exit 1
