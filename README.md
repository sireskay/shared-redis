# Shared Redis for Self-Hosted Apps

A single Redis 7 instance shared across multiple self-hosted deployments. Deployed as its own Dokploy compose project, accessible to other services via `dokploy-network`.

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

- No host port exposure — only accessible via the Docker network.
- Each app gets a **Redis ACL user** scoped to a key prefix (`<name>:*`) and pubsub channels under the same prefix.
- All apps share logical DB 0. Isolation is by ACL, not by DB number — no 16-DB cap.
- AOF + RDB dual persistence. `noeviction` policy (queue-safe).

## Setup

```bash
git clone https://github.com/sireskay/shared-redis.git
cd shared-redis
cp .env.example .env

# Generate admin password
echo "REDIS_ADMIN_PASSWORD=$(openssl rand -hex 32)" >> .env

# (Optional) pre-declare instances — they will exist on first boot
echo "INSTANCE_PLUNK_PASSWORD=$(openssl rand -hex 32)" >> .env

docker compose up -d
docker compose ps
```

## Adding instances

Two ways. They serve different purposes — read both.

### 1. At-boot (declarative, persistent)

Add an `INSTANCE_<NAME>_PASSWORD` line to `.env` and restart:

```bash
echo "INSTANCE_ADAGEDO_PASSWORD=$(openssl rand -hex 32)" >> .env
docker compose up -d  # picks up env, regenerates ACL on boot
```

`<NAME>` rules: uppercase ASCII, digits, underscores only. Hyphens in your logical instance name become underscores (instance `plunk-dev` → env var `INSTANCE_PLUNK_DEV_PASSWORD` → ACL user `plunk_dev_user` → key prefix `plunk_dev:`).

### 2. At runtime (immediate, requires env follow-up)

```bash
docker exec self-host-redis-redis-1 \
  /scripts/add-instance.sh plunk $(openssl rand -hex 32)
```

The script:
- Creates the ACL user via `ACL SETUSER`
- Persists with `ACL SAVE` (writes to `/data/users.acl`)
- Verifies with `ACL GETUSER`
- Prints the connection string + a reminder to add the matching env var

**Important lifecycle contract:** the env file is the source of truth. Users created only by `add-instance.sh` *will be wiped on next container restart* unless you also append the corresponding `INSTANCE_<NAME>_PASSWORD` line to `.env`. The script's output reminds you of the exact line to add.

## Connecting from your apps

Each instance gets:

```
REDIS_URL=redis://<name>_user:<password>@shared-redis-db:6379/0
REDIS_KEY_PREFIX=<name>:
```

Apps **must** prefix all keys with `REDIS_KEY_PREFIX`. The ACL rejects un-prefixed commands with `NOPERM` (loud failure, not silent corruption).

### Client setup

**ioredis (Node.js)**
```js
import Redis from "ioredis";
const redis = new Redis(process.env.REDIS_URL, {
  keyPrefix: process.env.REDIS_KEY_PREFIX, // e.g. "plunk:"
});
```

**BullMQ (Node.js — used by Plunk)**
```js
import { Queue } from "bullmq";
const prefix = process.env.REDIS_KEY_PREFIX.replace(/:$/, ""); // BullMQ adds its own ":"
const queue = new Queue("emails", {
  connection: { url: process.env.REDIS_URL },
  prefix,
});
```
Apply the same `prefix` to every `Worker`, `QueueEvents`, and `FlowProducer`. Without it, BullMQ writes to `bull:*` keys and gets `NOPERM`.

**node-redis v4** has no native `keyPrefix` — wrap commands or namespace at the app layer.

**go-redis** has no built-in prefix — wrap commands or namespace at the app layer.

## Operations

### Health check

The compose service has a healthcheck so consumers can use `depends_on: redis: condition: service_healthy`.

```bash
docker compose ps  # STATUS column shows "healthy"
```

### List ACL users

```bash
docker exec self-host-redis-redis-1 \
  redis-cli -u redis://$REDIS_ADMIN_USER:$REDIS_ADMIN_PASSWORD@localhost:6379 ACL LIST
```

### Backups

**RDB snapshot (point-in-time):**
```bash
docker exec self-host-redis-redis-1 \
  redis-cli -u redis://$REDIS_ADMIN_USER:$REDIS_ADMIN_PASSWORD@localhost:6379 \
  --rdb /data/backup-$(date +%F).rdb
docker cp self-host-redis-redis-1:/data/backup-$(date +%F).rdb ./
```

**Volume snapshot:** copy the `redis_data` volume (contains `appendonly.aof`, `dump.rdb`, `users.acl`).

### AOF compaction

Auto-rewrite triggers when AOF doubles past 64 MB (configured in `redis.conf`). To force:
```bash
docker exec self-host-redis-redis-1 \
  redis-cli -u redis://$REDIS_ADMIN_USER:$REDIS_ADMIN_PASSWORD@localhost:6379 BGREWRITEAOF
```

### Memory limit

Default `maxmemory 1gb` in `config/redis.conf`. Increase for production by editing the file or adding a `command:` override in `docker-compose.yml`. Policy is `noeviction` — appropriate for queue workloads (BullMQ). Cache-only workloads can switch to `allkeys-lru`.

### Rotating the admin password

Change `REDIS_ADMIN_PASSWORD` in `.env` and `docker compose up -d` (forces a restart; the entrypoint rewrites the admin ACL line).

## Files

| File | Purpose |
|---|---|
| `docker-compose.yml` | Redis service with `dokploy-network` alias + healthcheck |
| `config/redis.conf` | aclfile, AOF + RDB, maxmemory, noeviction |
| `init-scripts/01-create-users.sh` | Pre-boot entrypoint: regenerates `users.acl` from env |
| `scripts/add-instance.sh` | Runtime add via `docker exec` |
| `.env.example` | Admin + per-instance env var template |

## Risks (acknowledged)

- **Multi-tenant blast radius:** an OOM or crash affects every app simultaneously. Mitigated by `maxmemory` + `noeviction` + dual persistence.
- **AOF `everysec`** = up to 1s of loss on hard crash, applied to *all* tenants. Switch to `appendfsync always` for stricter durability (~10x write cost).
- **Key-prefix discipline:** misconfigured clients fail with `NOPERM` rather than corrupting other tenants.
- **Runtime-added users are not durable across restarts** unless backed by a matching `INSTANCE_<NAME>_PASSWORD` env var.
