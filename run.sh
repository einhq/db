#!/bin/bash
# Builds the database image and (re)starts EiN's PostgreSQL container, then waits until it answers
# and prints the connection string. EiN creates and updates the extensions it uses itself.
#
# The server is on the host's network and listens on its loopback alone: only this machine reaches
# it. The role's password is POSTGRES_PASSWORD, or one made at the first run and kept beside the data
# directory (<PGDATA_HOST_PATH>.password), and the role takes it at every start, whatever password it
# was made with.
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

POSTGRES_USER="${POSTGRES_USER:-ein}"
POSTGRES_DB="${POSTGRES_DB:-ein}"
# Under --network=host the port is all that separates two servers on one host, and a second one
# on a taken port does not fail visibly: change the name and the port together.
CONTAINER_NAME="${PG_CONTAINER_NAME:-postgres}"
PGPORT="${PGPORT:-5432}"
# An absolute path; put it on a device with room, embeddings grow with the archive.
PGDATA_HOST_PATH="${PGDATA_HOST_PATH:-$HOME/services/postgres}"
PGDATA_HOST_PATH="${PGDATA_HOST_PATH%/}"
PASSWORD_FILE="$PGDATA_HOST_PATH.password"

if [ -z "${POSTGRES_PASSWORD:-}" ]; then
  if [ ! -s "$PASSWORD_FILE" ]; then
    (umask 077 && head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n' >"$PASSWORD_FILE")
    echo "made a password for $POSTGRES_USER, kept in $PASSWORD_FILE"
  fi
  POSTGRES_PASSWORD=$(<"$PASSWORD_FILE")
elif [ "$POSTGRES_PASSWORD" = ein ]; then
  echo "warning: the password is ein, which anyone who has read EiN's source knows: anything on this machine can sign in as $POSTGRES_USER" >&2
fi

# PostgreSQL and its extensions come at the newest release their apt repositories have, and a build
# from cache would keep the ones fetched first, so each run builds afresh. Offline, it starts the
# image built before.
if ! podman build --no-cache -t postgres-timescale-pgvector .; then
  podman image exists postgres-timescale-pgvector || exit 1
  echo "warning: could not build the image, starting the one built before" >&2
fi

# The mount is the image's PGDATA: any other path leaves the data in the container's own layer,
# gone at the next --replace. `:U` gives the directory to the container's postgres user under
# rootless podman, which needs it to exist. listen_addresses keeps the server to the host's loopback,
# which --network=host would otherwise open it beyond. --shm-size: parallel queries exchange rows through
# shared memory, and podman's 64 MB default makes them fail under load. TimescaleDB must be
# preloaded; pg_stat_statements is, so that a profiling session can create it; pg_prewarm is, so
# that a restart reads back what was in the cache before it (ein/core#1077).
mkdir -p "$PGDATA_HOST_PATH"
podman run --replace -d \
  --name "$CONTAINER_NAME" \
  --shm-size=1g \
  -e POSTGRES_USER="$POSTGRES_USER" \
  -e POSTGRES_PASSWORD="$POSTGRES_PASSWORD" \
  -e POSTGRES_DB="$POSTGRES_DB" \
  -v "$PGDATA_HOST_PATH":/home/postgres/pgdata/data:U \
  --network=host \
  postgres-timescale-pgvector \
  -c ssl=off -c port="$PGPORT" -c listen_addresses=localhost \
  -c shared_preload_libraries=timescaledb,pg_stat_statements,pg_prewarm

# Ready is a query that succeeds, not the first sign of life. The password goes to psql on its
# input, not on a command line anyone on the host can list.
for _ in $(seq 120); do
  podman exec "$CONTAINER_NAME" psql -X -U "$POSTGRES_USER" -d "$POSTGRES_DB" -p "$PGPORT" -c 'SELECT 1' >/dev/null 2>&1 && {
    q="'" qq='"'
    printf "ALTER ROLE \"%s\" PASSWORD '%s';\n" "${POSTGRES_USER//$qq/$qq$qq}" "${POSTGRES_PASSWORD//$q/$q$q}" |
      podman exec -i "$CONTAINER_NAME" psql -X -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -p "$PGPORT" >/dev/null
    echo "postgres://$POSTGRES_USER:$POSTGRES_PASSWORD@localhost:$PGPORT/$POSTGRES_DB"
    exit 0
  }
  sleep 1
done
echo "$CONTAINER_NAME did not answer on port $PGPORT; podman logs $CONTAINER_NAME" >&2
exit 1
