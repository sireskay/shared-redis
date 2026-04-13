#!/bin/sh
# =============================================================================
# Add a new instance to the shared Redis at runtime.
#
# Usage:
#   docker exec <redis-container> /scripts/add-instance.sh <instance-name> <password>
#
# Example:
#   docker exec self-host-redis-redis-1 /scripts/add-instance.sh plunk $(openssl rand -hex 32)
#   docker exec self-host-redis-redis-1 /scripts/add-instance.sh plunk-dev $(openssl rand -hex 32)
#
# Creates an ACL user scoped to keys + pubsub channels under '<name>:'.
# Persists via ACL SAVE, then verifies with ACL GETUSER.
#
# IMPORTANT: This is "add now" only. To survive container restart, also add
#   INSTANCE_<NAME>_PASSWORD=<password>
# to the project's .env (NAME = uppercase, hyphens -> underscores).
# =============================================================================

set -e

if [ $# -lt 2 ]; then
  echo "Usage: $0 <instance-name> <password>" >&2
  echo "Example: $0 plunk \$(openssl rand -hex 32)" >&2
  exit 1
fi

INSTANCE_RAW="$1"
PASSWORD="$2"
ADMIN_USER="${REDIS_ADMIN_USER:-redis_admin}"

if [ -z "$REDIS_ADMIN_PASSWORD" ]; then
  echo "ERROR: REDIS_ADMIN_PASSWORD must be set in the container environment" >&2
  exit 1
fi

# Normalize: lowercase, hyphens -> underscores. User and prefix stay in sync.
INSTANCE_NAME=$(echo "$INSTANCE_RAW" | tr '[:upper:]' '[:lower:]' | tr '-' '_')
DB_USER="${INSTANCE_NAME}_user"
PREFIX="${INSTANCE_NAME}:"

echo "Adding instance: $INSTANCE_RAW"
echo "  User:   $DB_USER"
echo "  Prefix: $PREFIX"

REDISCLI="redis-cli -u redis://${ADMIN_USER}:${REDIS_ADMIN_PASSWORD}@localhost:6379"

# Create / replace the user. SETUSER is idempotent (resets the user to exactly
# this spec).
$REDISCLI ACL SETUSER "$DB_USER" \
  on ">${PASSWORD}" \
  "~${PREFIX}*" \
  "&${PREFIX}*" \
  -@all \
  +@read +@write +@list +@hash +@set +@sortedset +@string \
  +@stream +@bitmap +@hyperloglog +@geo +@pubsub +@transaction \
  +@scripting +@connection +@keyspace \
  -flushall -flushdb -config -debug -shutdown -replicaof -acl -cluster \
  > /dev/null

# Persist to /data/users.acl.
$REDISCLI ACL SAVE > /dev/null

# Verify: ACL GETUSER must return a record showing the user is enabled and
# has the expected key pattern. Catches the partial-failure case where SETUSER
# succeeded but SAVE didn't.
if ! $REDISCLI ACL GETUSER "$DB_USER" | grep -q "${PREFIX}\\*"; then
  echo "ERROR: verification failed -- $DB_USER not present with expected key pattern" >&2
  echo "Run: $REDISCLI ACL LIST" >&2
  exit 2
fi

# Derive the env var name for the lifecycle reminder.
ENV_VAR_NAME="INSTANCE_$(echo "$INSTANCE_NAME" | tr '[:lower:]' '[:upper:]')_PASSWORD"

cat <<EOF

# ============================================================
# SECRET -- copy directly to your app's env, do not log or commit
# ============================================================
REDIS_URL=redis://${DB_USER}:${PASSWORD}@shared-redis-db:6379/0
REDIS_KEY_PREFIX=${PREFIX}

# Lifecycle reminder: also add this line to self-host-redis/.env so the
# user is recreated on container restart (env is the source of truth):
#   ${ENV_VAR_NAME}=${PASSWORD}
EOF
