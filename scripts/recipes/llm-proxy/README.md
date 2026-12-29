# g-way recipe

Installs `g-way` (formerly `llm-proxy`) using the official OCI Helm chart from GitHub Container Registry (ghcr.io).
`netcup-kube install llm-proxy` is an alias. The release, the Secret and the `LLM_PROXY_*` variables keep the old name.

## Quick start

### Secrets

By default, the recipe expects a Kubernetes Secret in the target namespace:

- Name: `<release>-secrets` (default: `llm-proxy-secrets`)
- Keys: `MANAGEMENT_TOKEN` and `ENCRYPTION_KEY` (required), `DATABASE_URL` (optional)

Create it in advance (recommended):

```bash
kubectl apply -f - << 'EOF'
apiVersion: v1
kind: Secret
metadata:
  name: llm-proxy-secrets
  namespace: platform
type: Opaque
stringData:
  MANAGEMENT_TOKEN: "..."
  ENCRYPTION_KEY: "..."
EOF
```

### Install

Install using the pre-created Secret:

```bash
netcup-kube install g-way
```

If you prefer the recipe to manage the Secret, use `--create-secret`.
This is non-interactive. Explicit credentials win; otherwise existing nonempty
values are reused and missing `MANAGEMENT_TOKEN` / `ENCRYPTION_KEY` values are
generated. Unrelated Secret data is preserved. Read failures refuse replacement.
Without `--create-secret` (or with `--create-secret=false`), both required fields
are validated and the Secret is never written. Supplied credentials require
`--create-secret`.

```bash
netcup-kube install g-way --create-secret
```

The CLI uses its running executable for Secret reconciliation. Before invoking
`scripts/recipes/llm-proxy/install.sh` directly, build `bin/netcup-kube` with
`make build-go`; `NETCUP_KUBE_BIN` can select another executable. Help needs no
binary or cluster. `DRY_RUN=true` still reads and validates the application
Secret, reports intent, and performs no Secret writes or credential generation.

### Ingress hostnames (DNS)

This recipe does not create DNS records. If you want an Ingress, pass hostnames at install time:

```bash
netcup-kube install g-way \
  --namespace platform \
  --release llm-proxy \
  --host llm-proxy.mfittko.com \
  --admin-host llm-proxy-admin.mfittko.com
```

`--host` and `--admin-host` (or `LLM_PROXY_HOST` and `LLM_PROXY_ADMIN_HOST`) accept a comma-separated list of lowercase DNS names without ports or spaces. Every name of a list serves the same service. An empty value creates no Ingress.

The recipe does not change Caddy for `--host` and `--admin-host`. It prints one command to run next, with all names of the run.
To replace a name, see [Change a name](#change-a-name). For the paths that a name serves, see [Public paths](#public-paths).

Use an external Postgres:

```bash
CONFIRM=true \
LLM_PROXY_DATABASE_URL="postgres://user:pass@host:5432/db?sslmode=require" \
netcup-kube install g-way --create-secret

```

Default database: a dedicated in-cluster MySQL (separate Helm release managed by this recipe). `--db-driver sqlite` or `--db-driver postgres` (with `LLM_PROXY_DATABASE_URL` or platform Postgres) select the others.

This installs Bitnami MySQL (pinned to MySQL 8.4.x) as a separate Helm release in the same namespace.
Note: The Bitnami Helm chart defaults to `docker.io/bitnami/mysql`, but those images may require a Bitnami Secure Images subscription.
This recipe pulls from `public.ecr.aws/bitnami/mysql` instead and sets `global.security.allowInsecureImages=true` to bypass Bitnami's image verification gate when using a non-default registry.

```bash
CONFIRM=true \
LLM_PROXY_CREATE_SECRET=true \
netcup-kube install g-way
```

To force upgrading the dedicated MySQL release:

```bash
CONFIRM=true \
LLM_PROXY_FORCE_MYSQL_UPGRADE=true \
netcup-kube install g-way
```

Platform Postgres auto-detection (Bitnami `svc/postgres-postgresql`, only with `--db-driver postgres`):

- By default, this recipe builds a `DATABASE_URL` using `sslmode=disable`.
- If your in-cluster Postgres is configured for TLS, override with `LLM_PROXY_POSTGRES_SSLMODE=require`.

Reruns without `--create-secret` keep the existing Secret; the MySQL step rebuilds `DATABASE_URL` from `<release>-mysql-auth` and does not need the flag.

Enable Prometheus metrics with kube-prometheus-stack:

```bash
CONFIRM=true \
LLM_PROXY_ENABLE_METRICS=true \
netcup-kube install g-way
```

Enable the Redis metrics Grafana dashboard (chart-provided):

```bash
CONFIRM=true \
LLM_PROXY_ENABLE_REDIS_DASHBOARD=true \
netcup-kube install g-way
```

Disable metrics (if you don’t want Prometheus scraping):

```bash
CONFIRM=true \
LLM_PROXY_ENABLE_METRICS=false \
netcup-kube install g-way
```

## Public paths

Each `--host` name serves only the paths `/v1` and `/health`. Other paths, such as `/manage`, `/metrics`, `/ready` and `/live`, answer 404 there. Each `--admin-host` name serves the admin page at `/`. The admin page is public and accepts the management token.

To call the management API directly, start a port-forward. With another release name, find the service with `kubectl get svc -n <namespace>`.

```bash
kubectl port-forward -n platform svc/llm-proxy 8080:8080
```

Then send the requests to `http://localhost:8080/manage/...` with the management token.

Grafana shows the metrics after a login when `kube-prometheus-stack` was installed before the recipe runs with `--enable-metrics`.

## Change a name

The old name keeps working while the clients move. Each run sets the complete list of names. Pass the other options of your installation in both runs too.

1. Create the DNS record of the new name.
2. Run the recipe with the new and the old name:

   ```bash
   netcup-kube install g-way \
     --host g-way.example.com,llm-proxy.example.com \
     --admin-host g-way-admin.example.com,llm-proxy-admin.example.com
   ```

3. Add the new name to Caddy: read the notes that the recipe prints, then run the printed command. Until then, the new name fails in the TLS handshake.
4. Move the clients to the new name.
5. Run the recipe with the new name only. The old name stays in the host list of Caddy. To remove it, edit `/etc/caddy/Caddyfile` on the server by hand and reload Caddy.

## Resource sizing (persistent + configurable)

The recipe now defaults to a smaller llm-proxy CPU footprint:

- `resources.requests.cpu=50m`
- `resources.limits.cpu=500m`

These defaults live in `scripts/recipes/llm-proxy/values.yaml`, so they persist across future rollouts.

You can override workload resources per rollout with environment variables:

```bash
LLM_PROXY_CPU_REQUEST=100m \
LLM_PROXY_CPU_LIMIT=1000m \
LLM_PROXY_MEMORY_REQUEST=128Mi \
LLM_PROXY_MEMORY_LIMIT=512Mi \
netcup-kube install g-way
```

## Dependencies

### Redis (default)

By default, this recipe does **not** install or configure Redis.

This means:
- `env.LLM_PROXY_EVENT_BUS=in-memory`
- No Redis-backed HTTP cache

To use Redis, either:
- Enable platform Redis usage via `LLM_PROXY_USE_PLATFORM_REDIS=true` (only works when it does **not** require AUTH), or
- Explicitly allow installing dedicated Redis with AUTH disabled (insecure) via `LLM_PROXY_ALLOW_INSECURE_REDIS_NO_AUTH=true`.

This enables:
- `env.LLM_PROXY_EVENT_BUS=redis-streams`
- `env.REDIS_ADDR=<release>-redis-events-master.<namespace>.svc.cluster.local:6379`
- Redis-backed HTTP cache (`env.HTTP_CACHE_BACKEND=redis`)
- `env.REDIS_CACHE_URL=redis://<release>-redis-cache-master.<namespace>.svc.cluster.local:6379/0`

### Platform dependencies (optional)

This recipe can also use cluster-scoped dependencies installed via other recipes in the `platform` namespace (opt-in where applicable):

- **PostgreSQL** (only with `--db-driver postgres`): If `svc/postgres-postgresql` + `secret/postgres-postgresql` exist, the recipe builds a `DATABASE_URL` and stores it in the llm-proxy Secret.

- **Redis** (only when `LLM_PROXY_USE_PLATFORM_REDIS=true`): If `svc/redis-master` exists and Redis does **not** require AUTH, the recipe configures:

  - `env.LLM_PROXY_EVENT_BUS=redis-streams`
  - `env.REDIS_ADDR=redis-master.platform.svc.cluster.local:6379`
  - Redis-backed HTTP cache (`env.HTTP_CACHE_BACKEND=redis`)
- **Prometheus**: If `kube-prometheus-stack` is installed and `LLM_PROXY_ENABLE_METRICS=true`, the recipe enables:

  - Prometheus metrics at `/metrics/prometheus` on the service inside the cluster
  - ServiceMonitor for automatic scraping (when Prometheus Operator is available)
  - Service annotations for vanilla Prometheus scraping

If Redis appears to require AUTH (Bitnami Redis `secret/redis` exists), the recipe keeps `env.LLM_PROXY_EVENT_BUS=in-memory` because llm-proxy currently cannot authenticate to Redis for the event bus.

Control platform auto-usage:

```bash
# Disable auto-usage of platform dependencies (and rely on defaults)
LLM_PROXY_USE_PLATFORM_POSTGRES=false \
LLM_PROXY_USE_PLATFORM_REDIS=false \
LLM_PROXY_ENABLE_METRICS=false \
netcup-kube install g-way
```

## Chart source

By default, the recipe uses the **published OCI Helm chart** from GitHub Container Registry:

```
oci://ghcr.io/mfittko/charts/llm-proxy
```

You can override the chart version:

```bash
CONFIRM=true \
LLM_PROXY_CHART_VERSION="0.1.0" \
netcup-kube install g-way
```

### Testing a specific llm-proxy branch (e.g. a PR)

For development/testing, you can use a local chart directory or clone from a specific Git ref:

```bash
# Clone a specific branch
CONFIRM=true \
LLM_PROXY_USE_OCI=false \
LLM_PROXY_GIT_REF="feature/new-feature" \
netcup-kube install g-way
```

```bash
# Use local checkout
CONFIRM=true \
LLM_PROXY_USE_OCI=false \
LLM_PROXY_CHART_DIR="$HOME/src/llm-proxy/deploy/helm/llm-proxy" \
netcup-kube install g-way
```
