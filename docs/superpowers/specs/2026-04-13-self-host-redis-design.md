# Self-Host Redis — Design

A single shared Redis 7 instance for self-hosted apps, mirroring the `shared-postgres` project's pattern. Deployed as a Dokploy compose project on `dokploy-network`.

## Architecture

```
[self-host-redis]
  redis:7-alpine (alias: shared-redis-db on dokploy-network)
       |
       +--- dokploy-network ---+--- ...
       |                       |
[plunk]                  [adagedo]    [praytify] ...
  prefix: plunk:           prefix: adagedo:   prefix: praytify:
```

- No host port exposure — accessible only via Docker network.
- Each instance gets a **Redis ACL user** scoped to a key prefix (`<name>:*`) and matching pubsub channels.
- All instances share logical DB 0. Isolation is by ACL, not by DB number (avoids the 16-DB cap).

## Files

| File | Purpose |
|---|---|
| `docker-compose.yml` | Redis service on `dokploy-network` with `shared-redis-db` alias + healthcheck |
| `.env.example` | Admin credentials + per-instance env var template |
| `config/redis.conf` | `aclfile`, AOF, RDB, `maxmemory`, `noeviction`, auto-rewrite |
| `init-scripts/01-create-users.sh` | Pre-boot entrypoint: regenerates `users.acl` from env each boot |
| `scripts/add-instance.sh` | Runtime add via `docker exec` (uses redis-cli + `ACL SAVE` + verify) |
| `README.md` | Setup, secret handling, BullMQ/ioredis client config |

## Redis configuration (`config/redis.conf`)

```conf
aclfile /data/users.acl
appendonly yes
appendfsync everysec
auto-aof-rewrite-percentage 100
auto-aof-rewrite-min-size 64mb
save 900 1
save 300 10
save 60 10000
maxmemory 1gb
maxmemory-policy noeviction
protected-mode yes
```

- **Durability:** AOF (`everysec`) + RDB snapshots as a second layer. `everysec` means up to 1s loss on hard crash — acceptable for an internal shared instance, but the blast radius is multi-tenant (a crash drops 1s for *every* app). Operators wanting stronger guarantees can switch to `appendfsync always` (perf cost ~10x on writes).
- **AOF compaction:** auto-rewrite when AOF doubles past 64 MB.
- **Memory:** `maxmemory 1gb` default — operators must size this for their host. Paired with `noeviction` because BullMQ (Plunk's queue layer) and similar queue workloads break under LRU eviction. Cache-only workloads can override to `allkeys-lru`.
- **No `requirepass`** — conflicts with `aclfile`. All auth flows through ACL users.

## Admin user

Created by `init-scripts/01-create-users.sh` before `redis-server` starts:
- User: `${REDIS_ADMIN_USER:-redis_admin}`
- Password: `${REDIS_ADMIN_PASSWORD}` (required, container exits if unset)
- Privileges: `on ~* &* +@all`

The default user (`default`) is set to `off nopass ~* +@all` so unauthenticated connections are refused (Redis still requires the line to exist; setting `off` disables it).

## Per-instance ACL shape

For instance `plunk` with password `PW`:

```
user plunk_user on >PW ~plunk:* &plunk:* -@all +@read +@write +@list +@hash \
  +@set +@sortedset +@string +@stream +@bitmap +@hyperloglog +@geo \
  +@pubsub +@transaction +@scripting +@connection +@keyspace \
  -flushall -flushdb -config -debug -shutdown -replicaof -acl -cluster
```

- `~plunk:*` — keys scoped to `plunk:*` prefix.
- `&plunk:*` — pubsub channels scoped to `plunk:*`.
- Command set covers normal app workloads; admin/destructive commands explicitly denied.

## Init flow (every boot, idempotent via full regeneration)

`init-scripts/01-create-users.sh` is the container entrypoint and runs **before** `redis-server`. Strategy: **full rewrite of `/data/users.acl` from env every boot.** Simpler and safer than diff-and-patch — env is the source of truth; restart is the way to apply changes.

Steps:
1. Verify `REDIS_ADMIN_PASSWORD` is set; exit 1 if not.
2. Truncate `/data/users.acl`.
3. Write `user default off nopass ~* +@all` (disables anonymous access).
4. Write the admin `user` line.
5. For each `INSTANCE_<NAME>_PASSWORD` env var, write a per-instance `user` line. (See env var spec below.)
6. `exec redis-server /etc/redis/redis.conf`.

This means: any user added at runtime via `add-instance.sh` and persisted to `users.acl` via `ACL SAVE` will be **overwritten on next restart unless the operator also adds an `INSTANCE_<NAME>_PASSWORD` env var**. README must call this out as the lifecycle contract: env vars are the source of truth; `add-instance.sh` is a convenience for "add now, persist via env later."

### Env var naming spec (exact)

- Format: `INSTANCE_<NAME>_PASSWORD=<password>`
- `<NAME>` MUST be uppercase ASCII letters, digits, and underscores.
- Hyphens are NOT permitted in env var names (POSIX). Operators with a hyphenated instance name like `plunk-dev` use `INSTANCE_PLUNK_DEV_PASSWORD`. The script lowercases `<NAME>` to derive the user/prefix: `plunk_dev_user`, prefix `plunk_dev:`.
- The init script iterates `env | grep '^INSTANCE_.*_PASSWORD='` and is case-sensitive on the prefix `INSTANCE_` and suffix `_PASSWORD`. Lowercase variants are ignored.

## Healthcheck

```yaml
healthcheck:
  test: ["CMD-SHELL", "redis-cli -u redis://${REDIS_ADMIN_USER:-redis_admin}:${REDIS_ADMIN_PASSWORD}@localhost:6379 ping | grep -q PONG"]
  interval: 10s
  timeout: 5s
  retries: 5
  start_period: 10s
```

Required so that `depends_on: redis: condition: service_healthy` works for consumers like Plunk.

## Runtime add (`scripts/add-instance.sh`)

Invoked as:

```bash
docker exec self-host-redis-redis-1 /scripts/add-instance.sh plunk $(openssl rand -hex 32)
```

Steps:
1. Validate args.
2. Normalize: `name = lowercase(input) | tr '-' '_'`. User: `${name}_user`. Prefix: `${name}:`.
3. Run `redis-cli -u redis://$REDIS_ADMIN_USER:$REDIS_ADMIN_PASSWORD@localhost:6379 ACL SETUSER ...`.
4. Run `ACL SAVE` to persist into `/data/users.acl`.
5. Run `ACL GETUSER <user>` to verify the user exists and has the expected key pattern; exit non-zero if verification fails (catches the partial-failure case where SETUSER succeeded but SAVE didn't).
6. Print connection info to stdout, with a `# SECRET — do not log` banner.

Output:
```
# ============================================================
# SECRET — copy directly to your app's env, do not log or commit
# ============================================================
REDIS_URL=redis://plunk_user:PASSWORD@shared-redis-db:6379/0
REDIS_KEY_PREFIX=plunk:

# Reminder: also add INSTANCE_PLUNK_PASSWORD=PASSWORD to this
# project's .env so the user survives container restart.
```

## Connection model for apps

Apps connect with:
```
REDIS_URL=redis://<name>_user:<password>@shared-redis-db:6379/0
REDIS_KEY_PREFIX=<name>:
```

**Apps must prefix all keys with `REDIS_KEY_PREFIX`.** ACL violations return `NOPERM` at runtime (loud failure, not silent). Client-specific configuration:

- **ioredis:** `new Redis(REDIS_URL, { keyPrefix: process.env.REDIS_KEY_PREFIX })`
- **node-redis v4:** `createClient({ url: REDIS_URL })` does *not* support `keyPrefix` natively — wrap or prefix manually.
- **BullMQ (Plunk's queue layer):** pass `{ prefix: process.env.REDIS_KEY_PREFIX.slice(0, -1) }` (BullMQ adds its own `:`) to `Queue`/`Worker`/`QueueEvents` constructors. Without this, BullMQ writes to `bull:*` keys and gets `NOPERM`.
- **go-redis:** no built-in prefix; wrap commands or namespace at the application layer.

README documents these explicitly.

## Out of scope

- TLS (Dokploy network is internal).
- Sentinel / Cluster / replication.
- Per-instance memory quotas (Redis ACLs don't support this).
- Backup automation — README documents `redis-cli --rdb` and volume snapshots.

## Risks (acknowledged)

- **Multi-tenant blast radius:** an OOM, crash, or admin error affects all instances simultaneously. Mitigated by `maxmemory` + `noeviction` + RDB/AOF dual durability.
- **Key-prefix discipline:** misconfigured clients fail with `NOPERM` (loud, deploy-time-ish).
- **AOF growth:** auto-rewrite handles this in steady state.
- **Admin password rotation:** requires container restart so the entrypoint rewrites the admin ACL line.
- **Runtime-added users lost on restart unless backed by env var:** documented contract, not a bug.
