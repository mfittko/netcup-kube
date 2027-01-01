# g-way recipe

Installs `g-way` (formerly `llm-proxy`) using the official OCI Helm chart from GitHub Container Registry (ghcr.io).
`netcup-kube install llm-proxy` is an alias. The release, the Secret and the `LLM_PROXY_*` variables keep the old name.

## Quick start

### Secrets

By default, the recipe expects a Kubernetes Secret in the target namespace:

- Name: `<release>-secrets` (default: `llm-proxy-secrets`)
- Keys: `MANAGEMENT_TOKEN` and `ENCRYPTION_KEY` (required), and the database URL (required, except with `--db-driver sqlite`). [Database](#database) names its key. For your own Secret, `DATABASE_URL` works with each driver.

`MANAGEMENT_TOKEN` needs at least 16 characters. Otherwise g-way does not start.

For the server of the recipe `postgres`, let the recipe create the Secret with `--create-secret`. See [Install](#install).

For another database, you can create the Secret in advance:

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
  DATABASE_URL: "postgres://..."
EOF
```

### Install

Install the PostgreSQL server, then g-way. The recipe creates the Secret and uses this server:

```bash
netcup-kube install postgres
netcup-kube install g-way --create-secret
```

With a Secret that exists, run the recipe without `--create-secret`:

```bash
netcup-kube install g-way
```

`--create-secret` is non-interactive. Explicit credentials win; otherwise existing nonempty
values are reused and missing `MANAGEMENT_TOKEN` / `ENCRYPTION_KEY` values are
generated. Unrelated Secret data is preserved. Read failures refuse replacement.
Without `--create-secret` (or with `--create-secret=false`), both required fields
are validated and the Secret is never written. Supplied credentials require
`--create-secret`.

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

### Metrics

Let `kube-prometheus-stack` collect the metrics. This adds a ServiceMonitor when the Prometheus Operator is present:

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

Omit the ServiceMonitor (default). The metrics page and the scrape annotations of the service stay on, because [values.yaml](values.yaml) sets them:

```bash
CONFIRM=true \
LLM_PROXY_ENABLE_METRICS=false \
netcup-kube install g-way
```

## Database

The recipe installs no database. `--db-driver` selects the kind of the database:

| Driver | Database |
|---|---|
| `postgres` (default) | the server of the recipe [`postgres`](../postgres/README.md) in the namespace `platform`, or an external server with `LLM_PROXY_DATABASE_URL` |
| `mysql` | only an external server with `LLM_PROXY_DATABASE_URL`, for example `user:pass@tcp(host:3306)/db?parseTime=true` |
| `sqlite` | a file in the pod of g-way |

The Secret of g-way has one key for each of the two server drivers, and each run passes the key of its driver to Helm:

| Driver | Key | Without this key |
|---|---|---|
| `postgres` | `DATABASE_URL_POSTGRES` | a run without `--create-secret` uses `DATABASE_URL` |
| `mysql` | `DATABASE_URL` | the recipe refuses |

With `--create-secret`, the recipe writes the URL into the key of the driver and does not change the other key. It uses `LLM_PROXY_DATABASE_URL` if you set it. Otherwise, it reads the Service and the Secret `postgres` in the namespace `platform` and builds the URL. For an external server, set the URL in every run with `--create-secret`:

```bash
export LLM_PROXY_DATABASE_URL="postgres://user:pass@host:5432/db?sslmode=require"
netcup-kube install g-way --create-secret
```

Without `--create-secret`, g-way uses the stored URL.

Before the first change, the recipe checks the database settings. It refuses in these cases:

| Case | Next step |
|---|---|
| The namespace `platform` has no server of the recipe `postgres` | Run `netcup-kube install postgres`, or set `LLM_PROXY_DATABASE_URL` |
| The server of the recipe `postgres` is not ready | See [When the server is not ready](../postgres/README.md#when-the-server-is-not-ready), then run the recipe again |
| The URL is missing | Pass `--create-secret`. For `mysql` and for an external server, also set `LLM_PROXY_DATABASE_URL`. |
| The URL belongs to another driver | g-way still uses the other database. Pass its driver with `--db-driver` to keep it. To change from MySQL to PostgreSQL, see [Move from MySQL to PostgreSQL](#move-from-mysql-to-postgresql). |
| `LLM_PROXY_DATABASE_URL` or `--database-url` is set without `--create-secret`, for each driver | Pass `--create-secret` to store this URL, or unset it to use the stored URL |
| The cluster does not answer | Restore the access, then run the recipe again |

While the PostgreSQL server restarts, g-way answers 401 or 503 for some seconds.

If the password of the PostgreSQL server changes, run the recipe again with `--create-secret`. `--uninstall` does not change the PostgreSQL server.

## Move from MySQL to PostgreSQL

Earlier versions of the recipe installed a dedicated MySQL server with the Bitnami chart, as the release `llm-proxy-mysql`. The recipe no longer installs or updates it. It keeps running until you remove it. Its pod starts only on a node that already has the image, because the image `8.4.5-debian-12-r0` no longer exists in the registry. Until the move, pass `--db-driver mysql` in every run of the recipe. In a run with `--create-secret`, also set `LLM_PROXY_DATABASE_URL`. Step 9 of [Update](#update) shows how to read the stored URL.

The move copies no data. You set up the projects and the tokens again, and the old tokens stop working in step 3. The commands use the default names. For other names, see [Update](#update).

If g-way runs an older version than 0.3.0, do the [Update](#update) first. Have the API key of the provider for each project ready, because g-way does not show a stored key in full.

If `redis.external.addr` in the output of step 1 of [Update](#update) contains `-redis-events-master`, g-way still uses the dedicated Redis from the Bitnami chart. Step 3 with `--enable-redis` then also moves g-way to new Redis servers. Read [Move the dedicated Redis from the Bitnami chart](#move-the-dedicated-redis-from-the-bitnami-chart) before step 3, and do its check of the events first.

1. Write a backup of the old MySQL server as in step 4 of [Update](#update). Note the name of each project and the settings of each token on the admin page.

2. Install the PostgreSQL server:

   ```bash
   netcup-kube install postgres
   ```

3. Run the recipe with `--create-secret` and all other options of your installation. Step 1 of [Update](#update) shows how to read them. Leave out `--db-driver`. `LLM_PROXY_DB_DRIVER`, `LLM_PROXY_DATABASE_URL`, `LLM_PROXY_ENCRYPTION_KEY` and `LLM_PROXY_MANAGEMENT_TOKEN` must not be set, also in the file of `--env-file`. The last two would replace the stored key and the stored token.

   ```bash
   netcup-kube install g-way --create-secret --host g-way.example.com --admin-host g-way-admin.example.com --enable-redis
   ```

   g-way creates its tables in the empty database. The management token and the encryption key stay the same.

   If the Helm step fails, the old pods keep running with MySQL, also after a restart, because `DATABASE_URL` still holds their URL. Correct the cause and repeat this step to complete the move.

4. Create the projects and the tokens again on the admin page, or with the management API through a [port-forward](#public-paths). Give the new tokens to the clients.

5. Check the driver, a request with a new token, and the encryption. The driver must be `postgres`, the request must answer 200, and the status must report no plaintext.

   ```bash
   helm -n platform get values llm-proxy | grep DB_DRIVER
   read -rs GWAY_TOKEN
   printf 'header = "Authorization: Bearer %s"\n' "$GWAY_TOKEN" | curl -sS -o /dev/null -w '%{http_code}\n' -K - https://g-way.example.com/v1/models
   unset GWAY_TOKEN
   kubectl -n platform exec deploy/llm-proxy -c llm-proxy -- /app/bin/llm-proxy migrate encrypt-status
   ```

   After `read`, paste the token and press Enter. The input is not shown.

6. Remove the old MySQL server when g-way works. This deletes the old data, and the way back below ends.

   ```bash
   helm -n platform uninstall llm-proxy-mysql
   kubectl -n platform delete pvc data-llm-proxy-mysql-0
   kubectl -n platform delete secret llm-proxy-mysql-auth
   ```

   Delete the backup when you no longer need it. The old URL stays in the key `DATABASE_URL` without use.

### Way back to MySQL

This way works as long as the old MySQL server exists, because `DATABASE_URL` still holds its URL. Run the recipe with `--db-driver mysql`, without `--create-secret`, and with all other options of your installation:

```bash
netcup-kube install g-way --db-driver mysql --host g-way.example.com --admin-host g-way-admin.example.com --enable-redis
```

The old projects and tokens work again. Those in PostgreSQL stay there, and the PostgreSQL server keeps running without use. Pass `--db-driver mysql` in every later run. A run without it moves g-way to PostgreSQL again, because the Secret still has the key `DATABASE_URL_POSTGRES`.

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

## Update

`CHART_VERSION_LLM_PROXY` in [recipes.conf](../recipes.conf) pins one g-way version for the chart and the image. A run of the recipe updates the installation to this version. These steps describe the update from 0.1.4 or 0.2.0 to 0.3.0. There is no new database migration since 0.1.4.

The image moved to `ghcr.io/mfittko/gway` with 0.3.0. The versions 0.1.4 and 0.2.0 exist only at `ghcr.io/mfittko/g-way`, and the registry has no redirect.

The `kubectl` and `helm` commands use the current context of your shell. Make sure that it is the cluster that `netcup-kube install` selects. The commands use the default names.

For other names, pass `--namespace` and `--release` in every recipe run: steps 7 and 9 and the way back. In the `kubectl` and `helm` commands, replace the namespace `platform` and the release `llm-proxy`, also in `llm-proxy-mysql-0`, `llm-proxy-redis-events-0` and `llm-proxy-secrets`. The pod `postgres-0` of the recipe `postgres` keeps its name, and its namespace is `platform`, also when g-way has another namespace. The container of g-way is always `llm-proxy`. The stream `llm-proxy-events` and the group `llm-proxy-dispatchers` keep their names. The deployment has the release name if that name contains `llm-proxy`. Otherwise it is `<release>-llm-proxy`.

Read [Changes for clients](#changes-for-clients) first.

If `redis.external.addr` in the output of step 1 contains `-redis-events-master`, g-way still uses the dedicated Redis from the Bitnami chart. The first run of the recipe with `--enable-redis` then also moves the gateway to new Redis servers. Read [Move the dedicated Redis from the Bitnami chart](#move-the-dedicated-redis-from-the-bitnami-chart) before that run, and do its check of the events first.

1. Read the active settings. Each run sets the complete state, so a setting that you do not pass returns to its default.

   ```bash
   helm -n platform list --filter '^llm-proxy$'
   helm -n platform get values llm-proxy
   ```

   | Active value | Option for the run |
   |---|---|
   | `ingress.hosts` | `--host` with all names |
   | `admin.ingress.hosts` | `--admin-host` with all names |
   | `env.DB_DRIVER` | `--db-driver` with this value. If the value is missing, use `sqlite`. |
   | `env.LLM_PROXY_EVENT_BUS: redis-streams` | `--enable-redis`. If `redis.external.addr` starts with `redis-master.`, use `--use-platform-redis`. |
   | `metrics.serviceMonitor.enabled: true` | `--enable-metrics` |
   | `metrics.redisDashboard.enabled: true` | `--enable-redis-dashboard` |
   | `dispatcher.enabled: true` | `--enable-dispatcher` |
   | `secrets.managementToken.existingSecret.name`, if it is not `<release>-secrets` | `--secret-name` |
   | `image.repository`, if it is neither `ghcr.io/mfittko/g-way` nor `ghcr.io/mfittko/gway` | `--image-repo` and `--image-tag` |
   | `resources`, if they differ from [values.yaml](values.yaml) | the variables in [Resource sizing](#resource-sizing-persistent--configurable) |
   | the `resources` of the containers `redis` and `metrics` in `kubectl -n platform get statefulset llm-proxy-redis-events-master -o yaml` (after the move of the dedicated Redis: `llm-proxy-redis-events`), if they differ from the defaults in [Resource sizing](#resource-sizing-persistent--configurable) | the `LLM_PROXY_REDIS_*` variables in [Resource sizing](#resource-sizing-persistent--configurable) |

   Both image addresses are defaults of the recipe, the old one up to 0.2.0. Do not pass the old address in the update, because it has no image 0.3.0.

   A run without `--create-secret` keeps the stored database URL. In step 9, which uses `--create-secret`, every database except the server of the recipe `postgres` and `sqlite` also needs `LLM_PROXY_DATABASE_URL`. This includes the old dedicated MySQL server.

2. Count the log lines that can contain a key or a token. Do this before the update, because the update deletes the logs of the old pods.

   ```bash
   kubectl -n platform logs -l app.kubernetes.io/instance=llm-proxy --all-containers --tail=-1 --max-log-requests=10 | grep -cE 'Validation error|Usage:'
   ```

   The count is valid only if `kubectl` prints no error. With the count 0, `grep` exits with 1. If the count is not 0, run the command with `grep -E` on your computer and read the lines. Replace each key or token that appears there. This check does not cover rotated log files on the node.

3. Check that a copy of the encryption key exists outside the cluster. Since 0.2.0, g-way with encrypted data does not start without the correct key. Run this line, then paste the copy and press Enter. The input is not shown.

   ```bash
   read -rs KEY_COPY
   ```

   The two checksums must be equal:

   ```bash
   printf '%s' "$KEY_COPY" | cksum
   kubectl -n platform get secret llm-proxy-secrets -o jsonpath='{.data.ENCRYPTION_KEY}' | base64 -d | cksum
   unset KEY_COPY
   ```

4. Write a backup of the database to a new file that only you can read. For an external database, use the backup tool of that database.

   For the server of the recipe `postgres`, which is the pod `postgres-0`:

   ```bash
   GWAY_BACKUP="$HOME/g-way-backup.sql"
   (umask 077; set -C; kubectl -n platform exec postgres-0 -c postgres -- pg_dump -U postgres app > "$GWAY_BACKUP") &&
     grep -F 'PostgreSQL database dump complete' "$GWAY_BACKUP"
   ```

   For the old dedicated MySQL server, which is the pod `llm-proxy-mysql-0`. The pod reads the password itself.

   ```bash
   GWAY_BACKUP="$HOME/g-way-backup.sql"
   (umask 077; set -C; kubectl -n platform exec llm-proxy-mysql-0 -c mysql -- bash -c 'MYSQL_PWD="$(cat "$MYSQL_ROOT_PASSWORD_FILE")" exec /opt/bitnami/mysql/bin/mysqldump -uroot --single-transaction --no-tablespaces --set-gtid-purged=OFF llmproxy' > "$GWAY_BACKUP") &&
     tail -n 1 "$GWAY_BACKUP"
   ```

   The backup is complete only if the command prints the line `-- PostgreSQL database dump complete` for PostgreSQL, or a line that starts with `-- Dump completed` for MySQL. If the file already exists, the command refuses and keeps it. Then use another file name. After any other failure, delete the new file and repeat this step.

5. Check the management token. Version 0.3.0 does not start if the token has fewer than 16 characters or is the example value of upstream. The command prints `1` for a good token and `0` for a weak one. It never prints the token.

   ```bash
   kubectl -n platform get secret llm-proxy-secrets -o jsonpath='{.data.MANAGEMENT_TOKEN}' | base64 -d | grep -vxF replace_with_secure_random_token | grep -cE '.{16,}'
   ```

   The result is valid only if `kubectl` prints no error. If the result is `0`, replace the token before the update: do step 9 now, and add these options to its recipe run. They keep the version that runs today. `<version>` is the value of `image.tag` from step 1.

   ```text
   --chart-version <version> --image-repo ghcr.io/mfittko/g-way --image-tag <version>
   ```

   An installation with its own image keeps `--image-repo` and `--image-tag` with the active values from step 1. It adds only `--chart-version` with the version of the installed chart, which the column `CHART` of `helm list` in step 1 shows after `llm-proxy-`.

   Then run the check of this step again. Continue with step 6 only if it prints `1`. Step 9 stays necessary after the update, because the admin cookies of 0.1.4 contain the token.

6. Only for an installation with the dispatcher and the platform Redis: check that Redis has version 7.0 or newer. If it is older, upgrade it before step 7. With `--enable-redis`, the recipe installs a version that is new enough. The namespace is `platform`, also when the release has another namespace.

   ```bash
   kubectl -n platform exec redis-master-0 -c redis -- redis-cli INFO server | grep redis_version
   ```

7. Run the recipe with all options from step 1. The examples here and below are for PostgreSQL. With the old dedicated MySQL server, add `--db-driver mysql`. For example:

   ```bash
   netcup-kube install g-way --host g-way.example.com --admin-host g-way-admin.example.com --enable-redis
   ```

   The log names the chart version and the image tag. Then check that each deployment is ready and uses the new image:

   ```bash
   kubectl -n platform get deployments -l app.kubernetes.io/instance=llm-proxy -o wide
   ```

8. Read the encryption status. Use the deployment `llm-proxy`, because the admin deployment has no access to the database.

   ```bash
   kubectl -n platform exec deploy/llm-proxy -c llm-proxy -- /app/bin/llm-proxy migrate encrypt-status
   ```

   If it reports plaintext, stop here and plan the encryption as its own step. `migrate encrypt` needs a stopped server.

9. Replace the management token. Old admin cookies contain the old token. First read which key of the Secret holds the database URL of g-way, and write down the checksum of this URL and the encryption key:

   ```bash
   GWAY_URL_KEY="$(kubectl -n platform get deployment llm-proxy -o jsonpath='{.spec.template.spec.containers[*].env[?(@.name=="DATABASE_URL")].valueFrom.secretKeyRef.key}')"
   kubectl -n platform get secret llm-proxy-secrets -o jsonpath="{.data.${GWAY_URL_KEY:-DATABASE_URL}} {.data.ENCRYPTION_KEY}" | cksum
   ```

   Create a random token with at least 16 characters in your password manager. Run this line, then paste the token and press Enter:

   ```bash
   read -rs LLM_PROXY_MANAGEMENT_TOKEN
   ```

   For an external database and for the old dedicated MySQL server, also pass the stored database URL again. These lines use `GWAY_URL_KEY` from above:

   ```bash
   LLM_PROXY_DATABASE_URL="$(kubectl -n platform get secret llm-proxy-secrets -o jsonpath="{.data.${GWAY_URL_KEY:-DATABASE_URL}}" | base64 -d)"
   if [ -n "$LLM_PROXY_DATABASE_URL" ]; then
     export LLM_PROXY_DATABASE_URL
     echo "The database URL is set."
   else
     unset LLM_PROXY_DATABASE_URL
     echo "Stop: could not read the database URL. Restore the cluster access, then run these lines again." >&2
   fi
   ```

   Continue only after the output `The database URL is set.` Without the URL, the recipe can move g-way to the PostgreSQL server in the cluster.

   Run the recipe with `--create-secret` and all options from step 1. `LLM_PROXY_ENCRYPTION_KEY` must not be set, because it would replace the key. The pods restart.

   ```bash
   export LLM_PROXY_MANAGEMENT_TOKEN
   netcup-kube install g-way --create-secret --host g-way.example.com --admin-host g-way-admin.example.com --enable-redis
   unset LLM_PROXY_MANAGEMENT_TOKEN LLM_PROXY_DATABASE_URL
   ```

   Run both commands for the checksum again, because the key can change in this run. The checksum must be the same as before.

   Run the check of step 5 again too. The recipe keeps the old token when the pasted value is empty, and it accepts a token that is too short. If the check prints `0`, repeat this step with another token. If it prints `1`, all admins sign in again with the new token. If g-way refuses the new token, the old one is still active. Then repeat this step.

Delete the backup when you no longer need it.

### Changes for clients

Version 0.3.0 changes this answer:

- The answers of chat completions, completions, embeddings and responses arrive uncompressed. An ingress can compress them again.

Version 0.2.0 changed these answers. They also apply to 0.3.0, and they are new for clients of 0.1.4:

- A request body above 10 MB gets 413.
- A request of an inactive project gets 403. If g-way cannot read the project state, the answer is 503 with the code `service_unavailable`. Version 0.1.4 did not check the state.
- The paths `/v1/completions`, `/v1/edits`, `/v1/fine-tunes`, `/v1/files`, `/v1/images/generations` and `/v1/audio/transcriptions`, and all paths below them, get 404.
- A path below an allowed path, for example `/v1/models/gpt-4o`, gets 404. The allowed exact paths are `/v1/chat/completions`, `/v1/embeddings`, `/v1/models` and `/v1/moderations`.
- A POST request with a body that is not a JSON object gets 400 with the code `invalid_request_body`. Version 0.1.4 sent such a body to the provider.
- A POST request for a model outside this list gets 400 with the code `param_not_allowed`: `gpt-4o`, `gpt-4o-*`, `gpt-4.1`, `gpt-4.1-*`, `gpt-5`, `gpt-5-*`, `o4-mini`, `omni-moderation-*` and `text-embedding-3-small`. For example, `gpt-5.1` and `text-embedding-3-large` are not in the list. Version 0.1.4 accepted every model.
- A DELETE request gets 405.
- A streamed chat completion ends with one more chunk, which has empty `choices`.

The allowed paths and the model list are the defaults of 0.2.0 and 0.3.0. The recipe has no option to change them.

Two settings need care up to 0.2.0, that is before the update and after a way back. Version 0.3.0 fixes both.

- Clearing "Active" on the edit page of a token has no effect. Use "Revoke" in the token list.
- Keep `HTTP_CACHE_STREAM_RESPONSES` off. The cache can store a stream that was cut and serve it again.

### Changes of the metrics

The totals `llm_proxy_requests_total` and `llm_proxy_errors_total` rise with 0.3.0. They now also count streams, cache hits, denied requests and failed connections. Check alerts with fixed limits.

The metrics page inside the cluster now shows requests, durations and tokens by project ID and model name. The recipe always turns this on, because [values.yaml](values.yaml) sets `metrics.enabled`. `LLM_PROXY_ENABLE_METRICS=false` only omits the ServiceMonitor. The page has no login. The public names do not serve it, because the recipe publishes only `/v1` and `/health`.

### If the update fails

| State | Recovery |
|---|---|
| The new pods do not start | The old pods keep running. Read the log of a new pod. Check the encryption key, the management token and the image address first, then use the [way back](#way-back). |
| The recipe stops before the Helm step of g-way | g-way still runs the old version with the old Redis address. The Secret or the Redis servers can already be changed. After a refusal with "Nothing was changed", see [Database](#database). Correct the cause and run the recipe again. If a new Redis pod never became ready, delete it first. The recipe prints the command. |
| Helm was interrupted, and the release is in `pending-upgrade` | Find the last revision with the status `deployed` in `helm -n platform history llm-proxy`. Run `helm -n platform rollback llm-proxy <revision>`, then run the recipe again. |
| An app gets 400, 403, 404, 405, 413 or 503 after the update | Compare the request with [Changes for clients](#changes-for-clients). |
| The new management token is lost before it is saved | Repeat step 9 with another token. Before the update, add the options from step 5 again. |

### Way back

If the dispatcher runs, first wait until no event is pending. The first line of the output must be `0`. For the platform Redis, use the pod `redis-master-0` in the namespace `platform`, also when the release has another namespace.

```bash
kubectl -n platform exec llm-proxy-redis-events-0 -c redis -- redis-cli XPENDING llm-proxy-events llm-proxy-dispatchers
```

If the update also moved the dedicated Redis, open events can still be in the old server `llm-proxy-redis-events-master-0`, and the new server answers `NOGROUP` when no dispatcher started there. In this case, do the check in step 1 of [the move](#move-the-dedicated-redis-from-the-bitnami-chart) on the old server before and after this way back. Step 4 there says how to deliver an open event.

This way back changes only the version of g-way. With `--enable-redis`, g-way uses the new Redis servers, also after a move. To return to the old servers, use the [way back to the Bitnami releases](#way-back-to-the-bitnami-releases).

Run the recipe with the old version, the old image address and all options from step 1:

```bash
netcup-kube install g-way --chart-version 0.1.4 --image-repo ghcr.io/mfittko/g-way --image-tag 0.1.4 --host g-way.example.com --admin-host g-way-admin.example.com --enable-redis
```

Pass all three version and image options, because the old versions have another image address. For 0.2.0, replace the version in both places. An installation with its own image passes `--chart-version` with the old chart version, `--image-repo` with its own image address and `--image-tag` with its own old image tag.

If the dispatcher runs, run the `XPENDING` command again after the way back. An event that was in delivery when the dispatcher of 0.3.0 stopped can stay pending. The old version claims such an event only when no new event arrives. If the count does not return to `0`, pause the traffic until it does.

The database needs no restore, because the stored formats did not change. A local test ran 0.1.4 on a MySQL database that 0.3.0 had used. The same way back on PostgreSQL is not tested. Admins sign in again. The faults of the old version return. The images up to 0.2.0 have only the command `llm-proxy`, so change scripts that call `gway`. A later run without the three options updates the installation again.

## Move the dedicated Redis from the Bitnami chart

Earlier versions of the recipe installed the dedicated Redis with the Bitnami chart, as the releases `llm-proxy-redis-events` and `llm-proxy-redis-cache`. The recipe now applies its own [manifests](redis.yaml) with the official image. The first run with `--enable-redis` starts new servers next to the old ones, waits until they are ready, and then changes the addresses of g-way. It does not change or delete the old releases.

The new servers start empty, and the recipe copies no events. An event that the dispatcher has not handled before the move stays in the old server. The cache fills again with the next requests.

The commands below use the default names. For other names, replace the namespace and the release name as described in [Update](#update).

1. Only for an installation with the dispatcher: pause the traffic, then check the old server.

   ```bash
   kubectl -n platform exec llm-proxy-redis-events-master-0 -c redis -- redis-cli XINFO GROUPS llm-proxy-events | grep -xEA1 'pending|lag'
   ```

   `pending` counts the events in delivery, and `lag` counts the unread events. The line below each name is its value. Repeat the command until both are `0`. If the value of `lag` is empty, Redis does not know the number. Then compare the `last-delivered-id` in the complete output with the ID that this command prints. They must be equal:

   ```bash
   kubectl -n platform exec llm-proxy-redis-events-master-0 -c redis -- redis-cli XREVRANGE llm-proxy-events + - COUNT 1
   ```

2. Run the recipe with `--enable-redis` and all other options of your installation. Step 1 of [Update](#update) shows how to read them. If you changed the sizes of the old Redis servers, pass them again with the `LLM_PROXY_REDIS_*` variables. Otherwise the new servers start with the defaults.

3. Check that g-way uses the new servers. The addresses must contain `llm-proxy-redis-events.` and `llm-proxy-redis-cache.` without `-master`.

   ```bash
   helm -n platform get values llm-proxy | grep -E ' addr:|REDIS_CACHE_URL'
   kubectl -n platform exec llm-proxy-redis-events-0 -c redis -- redis-cli INFO server | grep redis_version
   ```

4. Repeat the check of step 1 on the old server. If a value is not `0`, an event arrived during the move. To deliver it, use the way back below and start again with step 1. Then let the traffic continue.

Until the old releases are removed, the Redis dashboard shows the old and the new server under the same job name.

### Way back to the Bitnami releases

This way works as long as the old releases exist. If the dispatcher runs, pause the traffic and do the check of step 1 with the pod `llm-proxy-redis-events-0`.

If g-way uses PostgreSQL, the old version of the recipe needs more settings, because it does not know the server of the recipe `postgres` and installs MySQL by default. Before its run, set `GWAY_URL_KEY` and export `LLM_PROXY_DATABASE_URL` with the stored URL as in step 9 of [Update](#update), and continue only after the output that the URL is set. Add `--create-secret --db-driver postgres` to the run, and unset the variable after it. That version writes the URL into `DATABASE_URL` and replaces the old URL of MySQL there, so the [way back to MySQL](#way-back-to-mysql) ends.

Then run the recipe from the last version of this repository that uses the Bitnami chart, with `--enable-redis` and all other options of your installation:

```bash
git worktree add ../netcup-kube-old "$(git log --diff-filter=A --format=%H -- scripts/recipes/llm-proxy/redis.yaml)^"
cd ../netcup-kube-old
sed -i.bak 's|podAnnotations\..*/restartedAt|podAnnotations.netcup-kube/restartedAt|' scripts/recipes/llm-proxy/install.sh
make build-go
# If g-way uses PostgreSQL, add: --create-secret --db-driver postgres
./bin/netcup-kube install g-way --env-file <deployment.env> --enable-redis
```

The `sed` command replaces the annotation key `kubectl.kubernetes.io/restartedAt` in that version. After a restart with `kubectl rollout restart` or `--restart`, `kubectl` owns this key, and the Helm step fails without the `sed` command.

That version finds the old releases and keeps them. It changes only the addresses of g-way. The new servers keep running without use.

### Remove the old releases

Do this when g-way works with the new servers. It deletes the old events, and the way back above ends.

```bash
helm -n platform uninstall llm-proxy-redis-events llm-proxy-redis-cache
kubectl -n platform delete pvc redis-data-llm-proxy-redis-events-master-0
```

The claim of the new events server has the name `data-llm-proxy-redis-events-0`. Keep it.

## Operate the dedicated Redis

### Restart for a patch

`IMAGE_REDIS` in [recipes.conf](../recipes.conf) names only the minor version of Redis. Each start of a pod loads the newest patch of it. A run of the recipe does not restart the servers when nothing changed. To load a patch, restart both servers:

```bash
kubectl -n platform rollout restart statefulset/llm-proxy-redis-events statefulset/llm-proxy-redis-cache
kubectl -n platform rollout status statefulset/llm-proxy-redis-events
kubectl -n platform rollout status statefulset/llm-proxy-redis-cache
```

The events survive the restart, and the cache starts empty. During the restart, g-way behaves as described in the next section.

A start needs the registry `docker.io`, also when the node already has the image. If the registry does not answer, the pod waits and tries again. For a longer outage, let the pod use the image of the node:

```bash
kubectl -n platform patch statefulset llm-proxy-redis-events --type=json -p '[{"op":"replace","path":"/spec/template/spec/containers/0/imagePullPolicy","value":"IfNotPresent"}]'
kubectl -n platform delete pod llm-proxy-redis-events-0
```

Do the same with `llm-proxy-redis-cache` if needed. The next run of the recipe sets the policy `Always` again and restarts the pod.

### When Redis does not answer

A local test with 0.3.0 and stopped Redis servers showed this behavior:

- Without the cache, running pods of g-way answer all requests. They send each request to the provider.
- Without the events server, running pods still answer. A request can take about 5 seconds longer. The events of this time are lost, and the log has the line `Failed to publish event to stream`.
- Without the events server, a new pod of g-way does not start. It ends with `Failed to ping Redis` and tries again until the server answers. Do not restart or update g-way in this state.

### Volume of the events

The events server has a volume of `DEFAULT_STORAGE_REDIS` from [recipes.conf](../recipes.conf). The size applies only to the first installation. Kubernetes refuses a later change, and the recipe then stops before it changes g-way. `--uninstall` removes both servers and keeps the claim `data-llm-proxy-redis-events-0`. A new installation with the same names uses it again.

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

For each dedicated Redis server, use `LLM_PROXY_REDIS_CPU_REQUEST` (default `250m`), `LLM_PROXY_REDIS_CPU_LIMIT` (`1000m`), `LLM_PROXY_REDIS_MEMORY_REQUEST` (`256Mi`) and `LLM_PROXY_REDIS_MEMORY_LIMIT` (`1Gi`). For its metrics exporter, use the same names with `LLM_PROXY_REDIS_EXPORTER_` (`50m`, `150m`, `64Mi` and `192Mi`). A run without them returns to the defaults. A changed value restarts the servers.

## Dependencies

### Redis (default)

By default, this recipe does **not** install or configure Redis.

This means:
- `env.LLM_PROXY_EVENT_BUS=in-memory`
- No Redis-backed HTTP cache

To use Redis, either:
- Enable platform Redis usage via `LLM_PROXY_USE_PLATFORM_REDIS=true` (only works when it does **not** require AUTH), or
- Install two dedicated Redis servers with AUTH disabled (insecure) via `--enable-redis` or `LLM_PROXY_ALLOW_INSECURE_REDIS_NO_AUTH=true`.

The dedicated servers use the official image `redis` with a metrics exporter. `<release>-redis-events` writes each event to an append-only file on a volume. `<release>-redis-cache` writes nothing to disk. Every pod of the cluster can reach both servers. With `--enable-redis`, the release name must be a lowercase DNS label of at most 39 characters that starts with a letter.

This enables:
- `env.LLM_PROXY_EVENT_BUS=redis-streams`
- `env.REDIS_ADDR=<release>-redis-events.<namespace>.svc.cluster.local:6379`
- Redis-backed HTTP cache (`env.HTTP_CACHE_BACKEND=redis`)
- `env.REDIS_CACHE_URL=redis://<release>-redis-cache.<namespace>.svc.cluster.local:6379/0`

An installation from an earlier version of the recipe: [Move the dedicated Redis from the Bitnami chart](#move-the-dedicated-redis-from-the-bitnami-chart).

### Platform dependencies

This recipe can use dependencies that other recipes installed in the namespace `platform`:

- **PostgreSQL** (default): see [Database](#database).
- **Redis** (only when `LLM_PROXY_USE_PLATFORM_REDIS=true`): If `svc/redis-master` exists and Redis does **not** require AUTH, the recipe configures:

  - `env.LLM_PROXY_EVENT_BUS=redis-streams`
  - `env.REDIS_ADDR=redis-master.platform.svc.cluster.local:6379`
  - Redis-backed HTTP cache (`env.HTTP_CACHE_BACKEND=redis`)
- **Prometheus**: The recipe always enables these parts, because [values.yaml](values.yaml) sets them:

  - Prometheus metrics at `/metrics/prometheus` on the service inside the cluster
  - Service annotations for vanilla Prometheus scraping

  `LLM_PROXY_ENABLE_METRICS=true` adds a ServiceMonitor for automatic scraping when the Prometheus Operator is present, for example from `kube-prometheus-stack`. The value `false` only omits the ServiceMonitor.

If Redis appears to require AUTH (Bitnami Redis `secret/redis` exists), the recipe keeps `env.LLM_PROXY_EVENT_BUS=in-memory` because llm-proxy currently cannot authenticate to Redis for the event bus.

Control platform auto-usage:

```bash
# Disable auto-usage of platform dependencies (and rely on defaults).
# LLM_PROXY_ENABLE_METRICS=false only omits the ServiceMonitor. The metrics page stays on.
LLM_PROXY_USE_PLATFORM_REDIS=false \
LLM_PROXY_ENABLE_METRICS=false \
netcup-kube install g-way
```

## Chart source

By default, the recipe uses the **published OCI Helm chart** from GitHub Container Registry:

```
oci://ghcr.io/mfittko/charts/llm-proxy
```

`CHART_VERSION_LLM_PROXY` in [recipes.conf](../recipes.conf) pins the version of the chart and the image tag. You can override both together with `--chart-version` or `LLM_PROXY_CHART_VERSION` and one version of the form `X.Y.Z`. An empty value gives the pin.

A version up to 0.2.0 also needs the old image address. No environment variable sets the address, so use the options:

```bash
CONFIRM=true \
netcup-kube install g-way --chart-version 0.1.4 --image-repo ghcr.io/mfittko/g-way --image-tag 0.1.4
```

`--image-tag` changes only the image. A fork with `--image-repo` also needs `--image-tag`.

### Testing a specific llm-proxy branch (e.g. a PR)

For development/testing, you can use a local chart directory or clone from a specific Git ref. The image tag is still the pinned version. In this case, `--chart-version` changes only the image tag.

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
