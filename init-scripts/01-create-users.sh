#!/bin/sh
# =============================================================================
# Pre-boot entrypoint: regenerates /data/users.acl from environment, then
# execs redis-server.
#
# Strategy: FULL REWRITE every boot. Environment is the source of truth.
# Users added at runtime via add-instance.sh are persisted by ACL SAVE but
# will be overwritten on next restart unless an INSTANCE_<NAME>_PASSWORD env
# var also exists. This is the documented contract.
#
# Env vars:
#   REDIS_ADMIN_USER       (default: redis_admin)
#   REDIS_ADMIN_PASSWORD   (required)
#   INSTANCE_<NAME>_PASSWORD  (any number; <NAME> is uppercase, _-separated)
#
# Naming: INSTANCE_PLUNK_DEV_PASSWORD => user 'plunk_dev_user', prefix 'plunk_dev:'
# =============================================================================

set -e

ADMIN_USER="${REDIS_ADMIN_USER:-redis_admin}"
ACL_FILE="/data/users.acl"

if [ -z "$REDIS_ADMIN_PASSWORD" ]; then
  echo "ERROR: REDIS_ADMIN_PASSWORD is required" >&2
  exit 1
fi

mkdir -p /data
echo "=== self-host-redis: regenerating $ACL_FILE from env ==="

# Per-instance ACL command set. Keep in sync with add-instance.sh.
INSTANCE_ACL='-@all +@read +@write +@list +@hash +@set +@sortedset +@string +@stream +@bitmap +@hyperloglog +@geo +@pubsub +@transaction +@scripting +@connection +@keyspace -flushall -flushdb -config -debug -shutdown -replicaof -acl -cluster'

# Atomic write via temp file.
TMP="${ACL_FILE}.tmp"
{
  # Disable anonymous default user.
  echo "user default off nopass ~* +@all"

  # Admin: full access.
  echo "user ${ADMIN_USER} on >${REDIS_ADMIN_PASSWORD} ~* &* +@all"

  # Per-instance users.
  env | grep '^INSTANCE_.*_PASSWORD=' | while IFS='=' read -r var_name password; do
    raw_name=$(echo "$var_name" | sed 's/^INSTANCE_//;s/_PASSWORD$//')
    # Lowercase the env var name segment to derive instance name.
    instance_name=$(echo "$raw_name" | tr '[:upper:]' '[:lower:]')
    db_user="${instance_name}_user"
    prefix="${instance_name}:"
    echo "  + ${db_user} (prefix ${prefix})" >&2
    echo "user ${db_user} on >${password} ~${prefix}* &${prefix}* ${INSTANCE_ACL}"
  done
} > "$TMP"

mv "$TMP" "$ACL_FILE"
chmod 0600 "$ACL_FILE"

echo "=== self-host-redis: launching redis-server ==="
exec redis-server /etc/redis/redis.conf
