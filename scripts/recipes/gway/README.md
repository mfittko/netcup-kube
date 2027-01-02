# gway recipe

Installs `gway` using the official OCI Helm chart from GitHub Container Registry (ghcr.io).
The release, the Secret, the chart and the `LLM_PROXY_*` variables keep the earlier name `llm-proxy`.

## Quick start

### Secrets

By default, the recipe expects a Kubernetes Secret in the target namespace:

- Name: `<release>-secrets` (default: `llm-proxy-secrets`)
- Keys: `MANAGEMENT_TOKEN` and `ENCRYPTION_KEY` (required), and the database URL (required, except with `--db-driver sqlite`). [Database](#database) names its key. For your own Secret, `DATABASE_URL` works with each driver.

`MANAGEMENT_TOKEN` needs at least 16 characters. Otherwise gway does not start.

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

Install the PostgreSQL server, then gway. The recipe creates the Secret and uses this server:

```bash
netcup-kube install postgres
netcup-kube install gway --create-secret
```

With a Secret that exists, run the recipe without `--create-secret`:

```bash
netcup-kube install gway
```

`--create-secret` is non-interactive. Explicit credentials win; otherwise existing nonempty
values are reused and missing `MANAGEMENT_TOKEN` / `ENCRYPTION_KEY` values are
generated. Unrelated Secret data is preserved. Read failures refuse replacement.
Without `--create-secret` (or with `--create-secret=false`), both required fields
are validated and the Secret is never written. Supplied credentials require
`--create-secret`.

The CLI uses its running executable for Secret reconciliation. Before invoking
`scripts/recipes/gway/install.sh` directly, build `bin/netcup-kube` with
`make build-go`; `NETCUP_KUBE_BIN` can select another executable. Help needs no
binary or cluster. `DRY_RUN=true` still reads and validates the application
Secret, reports intent, and performs no Secret writes or credential generation.

### Ingress hostnames (DNS)

This recipe does not create DNS records. If you want an Ingress, pass hostnames at install time:

```bash
netcup-kube install gway \
  --namespace platform \
  --release llm-proxy \
  --host gway.example.com \
  --admin-host gway-admin.example.com
```

`--host` and `--admin-host` (or `LLM_PROXY_HOST` and `LLM_PROXY_ADMIN_HOST`) accept a comma-separated list of lowercase DNS names without ports or spaces. Every name of a list serves the same service. An empty value creates no Ingress.

The recipe does not change Caddy for `--host` and `--admin-host`. It prints one command to run next, with all names of the run.
To replace a name, see [Change a name](#change-a-name). For the paths that a name serves, see [Public paths](#public-paths).

### Metrics

Let `kube-prometheus-stack` collect the metrics. This adds a ServiceMonitor and two alert rules when the Prometheus Operator is present:

```bash
CONFIRM=true \
LLM_PROXY_ENABLE_METRICS=true \
netcup-kube install gway
```

| Alert | Condition |
|---|---|
| `LLMProxyErrors` | For 10 minutes, more than 10 percent of the requests have a 5xx status or end in the middle of the answer, with more than 5 such requests in 5 minutes. |
| `LLMProxyProviderRefusesProject` | The provider answers more than half of the requests of one project with 401, 403 or 429, with more than 5 such requests in 15 minutes. Check the API key, the quota and the rate limit of the project at the provider. |

To get the alerts by email, see [Alert email](../kube-prometheus-stack/README.md#alert-email).

Enable the Redis metrics Grafana dashboard (chart-provided):

```bash
CONFIRM=true \
LLM_PROXY_ENABLE_REDIS_DASHBOARD=true \
netcup-kube install gway
```

Omit the ServiceMonitor and the alert rules (default). The metrics page and the scrape annotations of the service stay on, because [values.yaml](values.yaml) sets them:

```bash
CONFIRM=true \
LLM_PROXY_ENABLE_METRICS=false \
netcup-kube install gway
```

## Database

The recipe installs no database. `--db-driver` selects the kind of the database:

| Driver | Database |
|---|---|
| `postgres` (default) | the server of the recipe [`postgres`](../postgres/README.md) in the namespace `platform`, or an external server with `LLM_PROXY_DATABASE_URL` |
| `mysql` | only an external server with `LLM_PROXY_DATABASE_URL`, for example `user:pass@tcp(host:3306)/db?parseTime=true` |
| `sqlite` | a file in the pod of gway |

The Secret of gway has one key for each of the two server drivers, and each run passes the key of its driver to Helm:

| Driver | Key | Without this key |
|---|---|---|
| `postgres` | `DATABASE_URL_POSTGRES` | a run without `--create-secret` uses `DATABASE_URL` |
| `mysql` | `DATABASE_URL` | the recipe refuses |

With `--create-secret`, the recipe writes the URL into the key of the driver and does not change the other key. It uses `LLM_PROXY_DATABASE_URL` if you set it. Otherwise, it reads the Service and the Secret `postgres` in the namespace `platform` and builds the URL. For an external server, set the URL in every run with `--create-secret`:

```bash
export LLM_PROXY_DATABASE_URL="postgres://user:pass@host:5432/db?sslmode=require"
netcup-kube install gway --create-secret
```

Without `--create-secret`, gway uses the stored URL.

Before the first change, the recipe checks the database settings. It refuses in these cases:

| Case | Next step |
|---|---|
| The namespace `platform` has no server of the recipe `postgres` | Run `netcup-kube install postgres`, or set `LLM_PROXY_DATABASE_URL` |
| The server of the recipe `postgres` is not ready | See [When the server is not ready](../postgres/README.md#when-the-server-is-not-ready), then run the recipe again |
| The URL is missing | Pass `--create-secret`. For `mysql` and for an external server, also set `LLM_PROXY_DATABASE_URL`. |
| The URL belongs to another driver | gway still uses the other database. Pass its driver with `--db-driver` to keep it. To change from MySQL to PostgreSQL, see [Move from MySQL to PostgreSQL](#move-from-mysql-to-postgresql). |
| `LLM_PROXY_DATABASE_URL` or `--database-url` is set without `--create-secret`, for each driver | Pass `--create-secret` to store this URL, or unset it to use the stored URL |
| The cluster does not answer | Restore the access, then run the recipe again |

While the PostgreSQL server restarts, gway answers 503 on `/v1` and 500 on `/manage` and `/enroll` for some seconds.

If the password of the PostgreSQL server changes, run the recipe again with `--create-secret`. `--uninstall` does not change the PostgreSQL server.

### Read the stored database URL

A run with `--create-secret` needs the URL again for an external database and for the old dedicated MySQL server. These lines read it from the Secret without printing it. The commands use the default names. For other names, see [Update](#update).

```bash
GWAY_URL_KEY="$(kubectl -n platform get deployment llm-proxy -o jsonpath='{.spec.template.spec.containers[*].env[?(@.name=="DATABASE_URL")].valueFrom.secretKeyRef.key}')"
LLM_PROXY_DATABASE_URL="$(kubectl -n platform get secret llm-proxy-secrets -o jsonpath="{.data.${GWAY_URL_KEY:-DATABASE_URL}}" | base64 -d)"
if [ -n "$LLM_PROXY_DATABASE_URL" ]; then
  export LLM_PROXY_DATABASE_URL
  echo "The database URL is set."
else
  unset LLM_PROXY_DATABASE_URL
  echo "Stop: could not read the database URL. Restore the cluster access, then run these lines again." >&2
fi
```

Continue only after the output `The database URL is set.` Without the URL, the recipe can move gway to the PostgreSQL server in the cluster. After the run of the recipe, run `unset LLM_PROXY_DATABASE_URL`.

## Move from MySQL to PostgreSQL

gway 0.6.0 is the last version with MySQL. Later versions refuse `DB_DRIVER=mysql`. Do the [Update](#update) to 0.6.0 with `--db-driver mysql` first, and do the move before you install any later version.

Earlier versions of the recipe installed a dedicated MySQL server with the Bitnami chart, as the release `llm-proxy-mysql`. The recipe no longer installs or updates it. It keeps running until you remove it. Its pod starts only on a node that already has the image, because the image `8.4.5-debian-12-r0` no longer exists in the registry. Until the move, pass `--db-driver mysql` in every run of the recipe. In a run with `--create-secret`, also set `LLM_PROXY_DATABASE_URL`, see [Read the stored database URL](#read-the-stored-database-url).

The steps below copy no data. You set up the projects and the tokens again, and the old tokens stop working in step 3. To keep the projects, the tokens and the audit events, see [Move with the data](#move-with-the-data). The commands use the default names. For other names, see [Update](#update).

Have the API key of the provider for each project ready, because gway does not show a stored key in full.

If `redis.external.addr` in the output of step 1 of [Update](#update) contains `-redis-events-master`, gway still uses the dedicated Redis from the Bitnami chart. Step 3 with `--enable-redis` then also moves gway to new Redis servers. Read [Move the dedicated Redis from the Bitnami chart](#move-the-dedicated-redis-from-the-bitnami-chart) before step 3, and do its check of the events first.

1. Write a backup of the old MySQL server as in step 3 of [Update](#update). Note the name of each project and the settings of each token on the admin page.

2. Install the PostgreSQL server:

   ```bash
   netcup-kube install postgres
   ```

3. Run the recipe with `--create-secret` and all other options of your installation. Step 1 of [Update](#update) shows how to read them. Leave out `--db-driver`. `LLM_PROXY_DB_DRIVER`, `LLM_PROXY_DATABASE_URL`, `LLM_PROXY_ENCRYPTION_KEY` and `LLM_PROXY_MANAGEMENT_TOKEN` must not be set, also in the file of `--env-file`. The last two would replace the stored key and the stored token.

   ```bash
   netcup-kube install gway --create-secret --host gway.example.com --admin-host gway-admin.example.com --enable-redis
   ```

   gway creates its tables in the empty database. The management token and the encryption key stay the same.

   If the Helm step fails, the old pods keep running with MySQL, also after a restart, because `DATABASE_URL` still holds their URL. Correct the cause and repeat this step to complete the move.

4. Create the projects and the tokens again on the admin page, or with the management API through a [port-forward](#public-paths). Give the new tokens to the clients.

5. Check the driver, a request with a new token, and the encryption. The driver must be `postgres`, the request must answer 200, and the status must report no plaintext.

   ```bash
   helm -n platform get values llm-proxy | grep DB_DRIVER
   read -rs GWAY_TOKEN
   printf 'header = "Authorization: Bearer %s"\n' "$GWAY_TOKEN" | curl -sS -o /dev/null -w '%{http_code}\n' -K - https://gway.example.com/v1/models
   unset GWAY_TOKEN
   kubectl -n platform exec deploy/llm-proxy -c llm-proxy -- /app/bin/llm-proxy migrate encrypt-status
   ```

   After `read`, paste the token and press Enter. The input is not shown.

6. Remove the old MySQL server when gway works. This deletes the old data, and the way back below ends.

   ```bash
   helm -n platform uninstall llm-proxy-mysql
   kubectl -n platform delete pvc data-llm-proxy-mysql-0
   kubectl -n platform delete secret llm-proxy-mysql-auth
   ```

   Delete the backup when you no longer need it. The old URL stays in the key `DATABASE_URL` without use.

### Move with the data

The guide [Move From MySQL to PostgreSQL](https://github.com/mfittko/gway/blob/v0.6.0/docs/database/mysql-to-postgresql.md) of gway 0.6.0 copies the projects, the tokens and the audit events. Nobody has tested it with this recipe. Clients cannot use gway during the move. Use this order, because a recipe run fails while the deployment is scaled to 0:

1. Make sure that gway 0.6.0 runs with MySQL, and write a backup as in step 3 of [Update](#update). Then do steps 2 and 3 of the [move](#move-from-mysql-to-postgresql) above. Leave out its step 4. gway creates its tables in PostgreSQL and refuses the existing tokens until the import. The old MySQL server stays.

2. Stop gway:

   ```bash
   kubectl -n platform scale deployment/llm-proxy --replicas=0
   kubectl -n platform get pods -l app.kubernetes.io/name=llm-proxy,app.kubernetes.io/instance=llm-proxy
   ```

   Repeat the second command until it shows no pod. For another release name, change only the value of `app.kubernetes.io/instance` in it.

3. Do step 2 (export) and step 4 (import) of the guide. Leave out its steps 1 and 3. These points differ from the guide:

   - The `kubectl` commands need `-n platform`.
   - The old MySQL pod keeps its password in a file. In the function `from_mysql` for the container, use the program `/opt/bitnami/mysql/bin/mysql`, the user `root`, the database `llmproxy` and `MYSQL_PWD="$(cat "$MYSQL_ROOT_PASSWORD_FILE")"`.
   - The PostgreSQL server is the service `postgres`, with the user `app` and the database `app`. Its password is in the key `password` of the Secret `postgres`. With a port-forward to this service, the address for the import is `postgres://app@127.0.0.1:5432/app`.

4. Start gway with 2 instances. Do this also before the [way back to MySQL](#way-back-to-mysql).

   ```bash
   kubectl -n platform scale deployment/llm-proxy --replicas=2
   ```

   The guide shows `--replicas=1`. The recipe sets 2, and with any other value the next recipe run fails with a conflict in Helm.

5. Do the checks in step 5 of the [move](#move-from-mysql-to-postgresql) above, with an existing token. If they succeed, delete the directory `gway-move` of the guide, because it contains secrets.

### Way back to MySQL

This way works as long as the old MySQL server exists, because `DATABASE_URL` still holds its URL. It needs gway 0.6.0 or older. Run the recipe with `--db-driver mysql`, without `--create-secret`, and with all other options of your installation:

```bash
netcup-kube install gway --db-driver mysql --host gway.example.com --admin-host gway-admin.example.com --enable-redis
```

The old projects and tokens work again. Those in PostgreSQL stay there, and the PostgreSQL server keeps running without use. Pass `--db-driver mysql` in every later run. A run without it moves gway to PostgreSQL again, because the Secret still has the key `DATABASE_URL_POSTGRES`.

## Public paths

Each `--host` name serves only the paths `/v1` and `/health`. Other paths, such as `/manage`, `/metrics`, `/ready` and `/live`, answer 404 there. Each `--admin-host` name serves the admin page at `/`. The admin page is public and accepts the management token.

To call the management API directly, start a port-forward. With another release name, find the service with `kubectl get svc -n <namespace>`.

```bash
kubectl port-forward -n platform svc/llm-proxy 8080:8080
```

Then send the requests to `http://localhost:8080/manage/...` with the management token.

Grafana shows the metrics after a login when `kube-prometheus-stack` was installed before the recipe runs with `--enable-metrics`.

## Change the allowed paths and models

gway has built-in lists of the allowed paths and models, see [Allowed paths, models and body size](#allowed-paths-models-and-body-size). A provider file replaces these lists completely. Pass it with `--api-config <file>` or `LLM_PROXY_API_CONFIG`.

The file applies to all projects of the gateway. `/v1/responses` also lets each client use hosted tools of OpenAI, which can cost extra. gway does not check tools, and it accepts a request without `model`. Projects with the same OpenAI key can share stored answers. Give each client its own OpenAI project with a budget. The request limit of a token does not limit the cost.

1. Get the provider file of the pinned version. `CHART_VERSION_LLM_PROXY` in [recipes.conf](../recipes.conf) names the version for the address.

   ```bash
   curl -fsS -o "$HOME/gway-providers.yaml" https://raw.githubusercontent.com/mfittko/gway/v0.6.0/config/api_providers.yaml
   ```

2. Edit the file:

   - Remove `allowed_origins` with its list, because it contains addresses of another project.
   - Remove the provider `anthropic` if you do not use it.
   - Add the paths to `allowed_endpoints` and the models to `param_whitelist`, for example `- /v1/responses` and `- gpt-6.2-sol`.
   - Write no API key into the file. The recipe stores it in a ConfigMap.

3. Set the absolute path in the env file of the deployment, so that each later run uses the file again:

   ```bash
   LLM_PROXY_API_CONFIG=/home/me/gway-providers.yaml
   ```

4. Run the recipe with all options of your installation. Step 1 of [Update](#update) shows how to read them. Then do the three checks below.

The recipe writes the file into the ConfigMap `<release>-api-config` and mounts it. gway reads the file only at its start, so a run with a changed file replaces the pods. A run without the option returns to the built-in lists. `--uninstall` removes the ConfigMap.

The recipe refuses before the first cluster call if it cannot read the file, or if the file has no line `apis:`, `allowed_endpoints:` or `param_whitelist:`. It does not check the values. gway ignores an unknown key without a warning. If the file is invalid YAML or has no provider, gway uses its built-in lists. Check these three points after each run with a new file:

1. The log has no failed load. Wait one minute after the run, because old pods that still terminate can show the line. Then this command must print nothing:

   ```bash
   kubectl -n platform logs -l app.kubernetes.io/name=llm-proxy,app.kubernetes.io/instance=llm-proxy -c llm-proxy --tail=-1 | grep 'Failed to load API config'
   ```

2. An allowed model gets an answer. After `read`, paste a token of gway and press Enter. The input is not shown. The output must end with `200`.

   ```bash
   read -rs GWAY_TOKEN
   gway_try() {
     printf 'header = "Authorization: Bearer %s"\n' "$GWAY_TOKEN" |
       curl -sS -w '\n%{http_code}\n' -K - -H 'Content-Type: application/json' -d "{\"model\":\"$1\",\"input\":\"Say OK.\"}" https://gway.example.com/v1/responses
   }
   gway_try gpt-6.2-sol
   ```

3. A model outside the file is refused. The output must contain the code `param_not_allowed` and end with `400`. Another error comes from the provider. Then the list of the models has no effect.

   ```bash
   gway_try not-in-the-file
   unset GWAY_TOKEN
   ```

Before each update of gway, compare your file with `config/api_providers.yaml` of the new version, and add the changes that you need. Replace `<new-version>`, for example with `0.6.0`. The command does not change your file:

```bash
curl -fsS "https://raw.githubusercontent.com/mfittko/gway/v<new-version>/config/api_providers.yaml" | diff "$HOME/gway-providers.yaml" -
```

Lines with `<` are only in your file, and lines with `>` are only in the new version. Your own changes also appear in the output.

## Change a name

The old name keeps working while the clients move. Each run sets the complete list of names. Pass the other options of your installation in both runs too.

1. Create the DNS record of the new name.
2. Run the recipe with the new and the old name:

   ```bash
   netcup-kube install gway \
     --host gway.example.com,llm-proxy.example.com \
     --admin-host gway-admin.example.com,llm-proxy-admin.example.com
   ```

3. Add the new name to Caddy: read the notes that the recipe prints, then run the printed command. Until then, the new name fails in the TLS handshake.
4. Move the clients to the new name.
5. Run the recipe with the new name only. The old name stays in the host list of Caddy. To remove it, edit `/etc/caddy/Caddyfile` on the server by hand and reload Caddy.

## Update

`CHART_VERSION_LLM_PROXY` in [recipes.conf](../recipes.conf) pins one gway version for the chart and the image. A run of the recipe updates the installation to this version. These steps describe the update from 0.3.0 to 0.6.0. The update ran on one cluster with PostgreSQL. It is not tested with MySQL. PostgreSQL gets no new migration. MySQL gets one, which gway runs at its start.

For an installation before 0.3.0, check out the commit 592f8fe, run `make build-go`, and follow the section Update of its README with `./bin/netcup-kube`. That recipe installs 0.3.0. Then continue here.

The `kubectl` and `helm` commands use the current context of your shell. Make sure that it is the cluster that `netcup-kube install` selects. The commands use the default names.

For other names, pass `--namespace` and `--release` in every recipe run: step 4 and the way back. In the `kubectl` and `helm` commands, replace the namespace `platform` and the release `llm-proxy`, also in `llm-proxy-mysql-0`, `llm-proxy-redis-events-0` and `llm-proxy-secrets`. The pod `postgres-0` of the recipe `postgres` keeps its name, and its namespace is `platform`, also when gway has another namespace. The container of gway is always `llm-proxy`. The stream `llm-proxy-events` and the group `llm-proxy-dispatchers` keep their names. The deployment has the release name if that name contains `llm-proxy`. Otherwise it is `<release>-llm-proxy`.

Read [Changes for clients](#changes-for-clients) first.

If `redis.external.addr` in the output of step 1 contains `-redis-events-master`, gway still uses the dedicated Redis from the Bitnami chart. The first run of the recipe with `--enable-redis` then also moves the gateway to new Redis servers. Read [Move the dedicated Redis from the Bitnami chart](#move-the-dedicated-redis-from-the-bitnami-chart) before that run, and do its check of the events first.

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
   | `env.LLM_PROXY_EVENT_BUS: redis-streams` | `--enable-redis`. If `redis.external.addr` starts with `redis-master.`, the run moves gway to new, empty servers. |
   | `metrics.serviceMonitor.enabled: true` | `--enable-metrics` |
   | `metrics.redisDashboard.enabled: true` | `--enable-redis-dashboard` |
   | `dispatcher.enabled: true` | `--enable-dispatcher` |
   | `secrets.managementToken.existingSecret.name`, if it is not `<release>-secrets` | `--secret-name` |
   | `image.repository`, if it is not `ghcr.io/mfittko/gway` | `--image-repo` with this value, and `--image-tag` with your tag of the new version |
   | `volumes` with the ConfigMap `<release>-api-config` | `--api-config` with your provider file. First [compare it with the new version](#change-the-allowed-paths-and-models). This command prints the active file: `kubectl -n platform get configmap llm-proxy-api-config -o jsonpath='{.data.api_providers\.yaml}'` |
   | `resources`, if they differ from [values.yaml](values.yaml) | the variables in [Resource sizing](#resource-sizing-persistent--configurable) |
   | the `resources` of the containers `redis` and `metrics` in `kubectl -n platform get statefulset llm-proxy-redis-events-master -o yaml` (after the move of the dedicated Redis: `llm-proxy-redis-events`), if they differ from the defaults in [Resource sizing](#resource-sizing-persistent--configurable) | the `LLM_PROXY_REDIS_*` variables in [Resource sizing](#resource-sizing-persistent--configurable) |

   The update needs no `--create-secret`, and a run without it keeps the stored database URL.

2. Check that a copy of the encryption key exists outside the cluster. gway with encrypted data does not start without the correct key, and a backup is of no use without it. Run this line, then paste the copy and press Enter. The input is not shown.

   ```bash
   read -rs KEY_COPY
   ```

   The two checksums must be equal:

   ```bash
   printf '%s' "$KEY_COPY" | cksum
   kubectl -n platform get secret llm-proxy-secrets -o jsonpath='{.data.ENCRYPTION_KEY}' | base64 -d | cksum
   unset KEY_COPY
   ```

3. Write a backup of the database to a new file that only you can read. For an external database, use the backup tool of that database.

   For the server of the recipe `postgres`, which is the pod `postgres-0`:

   ```bash
   GWAY_BACKUP="$HOME/gway-backup.sql"
   (umask 077; set -C; kubectl -n platform exec postgres-0 -c postgres -- pg_dump -U postgres app > "$GWAY_BACKUP") &&
     grep -F 'PostgreSQL database dump complete' "$GWAY_BACKUP"
   ```

   For the old dedicated MySQL server, which is the pod `llm-proxy-mysql-0`. The pod reads the password itself.

   ```bash
   GWAY_BACKUP="$HOME/gway-backup.sql"
   (umask 077; set -C; kubectl -n platform exec llm-proxy-mysql-0 -c mysql -- bash -c 'MYSQL_PWD="$(cat "$MYSQL_ROOT_PASSWORD_FILE")" exec /opt/bitnami/mysql/bin/mysqldump -uroot --single-transaction --no-tablespaces --set-gtid-purged=OFF llmproxy' > "$GWAY_BACKUP") &&
     tail -n 1 "$GWAY_BACKUP"
   ```

   The backup is complete only if the command prints the line `-- PostgreSQL database dump complete` for PostgreSQL, or a line that starts with `-- Dump completed` for MySQL. If the file already exists, the command refuses and keeps it. Then use another file name. After any other failure, delete the new file and repeat this step.

4. Run the recipe with all options from step 1. The examples here and below are for PostgreSQL. With the old dedicated MySQL server, add `--db-driver mysql`. For example:

   ```bash
   netcup-kube install gway --host gway.example.com --admin-host gway-admin.example.com --enable-redis
   ```

   The log names the chart version and the image tag. Then check that each deployment is ready and uses the new image. The answer of `/health` must contain the version `0.6.0`:

   ```bash
   kubectl -n platform get deployments -l app.kubernetes.io/instance=llm-proxy -o wide
   curl -sS https://gway.example.com/health
   ```

5. Read the encryption status. Use the deployment `llm-proxy`, because the admin deployment has no access to the database.

   ```bash
   kubectl -n platform exec deploy/llm-proxy -c llm-proxy -- /app/bin/llm-proxy migrate encrypt-status
   ```

   If it reports plaintext, stop here and plan the encryption as its own step. `migrate encrypt` needs a stopped server.

6. Decide if you replace the tokens of the clients. Tokens from before 0.6.0 stay valid, but they have fewer random bits. Replace them if somebody else could read the database, a backup, a token list or the logs. First wait until the last old pod has ended, because an old pod still creates tokens of the old kind. This command must show only pods that started with the update:

   ```bash
   kubectl -n platform get pods -l app.kubernetes.io/instance=llm-proxy
   ```

   Then create the new tokens, give them to the clients, and revoke the old tokens. The guide of gway describes the risk: [Tokens From Earlier Versions](https://github.com/mfittko/gway/blob/v0.6.0/docs/security/encryption.md#tokens-from-earlier-versions).

Delete the backup when you no longer need it.

### Changes for clients

These answers and requests change between 0.3.0 and 0.6.0. The [changelog of gway](https://github.com/mfittko/gway/blob/v0.6.0/CHANGELOG.md) lists all changes.

- gway checks the token before the path, the method, the parameters and the origin. A request with an invalid token to a denied path gets 401. Until now, it got 404 or 405.
- During a database failure, `/v1` answers 503, and `/manage` and `/enroll` answer 500. Until now, `/v1` could answer 401, and `/manage` and `/enroll` could answer 404.
- A POST request with `model` twice or in another letter case, for example `Model`, gets 400 with the code `param_not_allowed`.
- The provider no longer gets the headers `OpenAI-Organization`, `OpenAI-Project`, `traceparent`, `tracestate` and `baggage` of the client. The provider key of the project alone selects who pays. If clients send the first two headers on purpose, store a key of the intended OpenAI project in gway before the update.
- `GET /manage/tokens` accepts only the filter `projectId`. An empty value or another parameter gets 400.
- `GET /manage/audit` accepts `start_time` and `end_time` only as full RFC 3339 times, for example `2026-01-31T12:00:00Z`. Another value gets 400.

The audit page can show the address of a node or a proxy in place of the client. This happens when Traefik does not see the address of the client. The recipe does not change Traefik.

### Allowed paths, models and body size

These limits are the defaults of gway 0.3.0 and 0.6.0. To change the paths and the models, see [Change the allowed paths and models](#change-the-allowed-paths-and-models). The recipe has no option for the other limits. gway checks the token before all of them except the declared body size.

- A request body above 10 MB gets 413.
- A request of an inactive project gets 403. If gway cannot read the project state, the answer is 503 with the code `service_unavailable`.
- The allowed exact paths are `/v1/chat/completions`, `/v1/embeddings`, `/v1/models` and `/v1/moderations`. Each other path gets 404, also a path below an allowed path, for example `/v1/models/gpt-4o`.
- A POST request with a body that is not a JSON object gets 400 with the code `invalid_request_body`.
- A POST request for a model outside this list gets 400 with the code `param_not_allowed`: `gpt-4o`, `gpt-4o-*`, `gpt-4.1`, `gpt-4.1-*`, `gpt-5`, `gpt-5-*`, `o4-mini`, `omni-moderation-*` and `text-embedding-3-small`. For example, `gpt-5.1` and `text-embedding-3-large` are not in the list.
- A DELETE request gets 405.
- A streamed chat completion ends with one more chunk, which has empty `choices`.

### Changes of the metrics

The metrics page inside the cluster now also shows the name of each project and the estimated cost in US dollars by project and model, as `llm_proxy_estimated_cost_usd_total`. The Grafana dashboard shows the cost.

The recipe always turns on the metrics by project and model, because [values.yaml](values.yaml) sets `metrics.enabled`. `LLM_PROXY_ENABLE_METRICS=false` only omits the ServiceMonitor and the alert rules. The page has no login. The public names do not serve it, because the recipe publishes only `/v1` and `/health`.

### If the update fails

| State | Recovery |
|---|---|
| The new pods do not start | The old pods keep running. Read the log of a new pod. Correct the cause, or use the [way back](#way-back). |
| The recipe stops before the Helm step of gway | gway still runs the old version with the old Redis address. The Secret, the Redis servers or the ConfigMap of the provider file can already be changed. After a refusal with "Nothing was changed", see [Database](#database). Correct the cause and run the recipe again. If a new Redis pod never became ready, delete it first. The recipe prints the command. |
| Helm was interrupted, and the release is in `pending-upgrade` | Find the last revision with the status `deployed` in `helm -n platform history llm-proxy`. Run `helm -n platform rollback llm-proxy <revision>`, then run the recipe again. |
| An app gets 400, 401, 403, 404, 405, 413 or 503 after the update | Compare the request with [Changes for clients](#changes-for-clients) and [Allowed paths, models and body size](#allowed-paths-models-and-body-size). |

### Way back

This way back is not tested in a cluster yet. Run the recipe with the version 0.3.0 and all options from step 1:

```bash
netcup-kube install gway --chart-version 0.3.0 --host gway.example.com --admin-host gway-admin.example.com --enable-redis
```

An installation with its own image also passes `--image-repo` and `--image-tag` with its old image tag.

Then check the image of each deployment. `/health` is no evidence here, because 0.3.0 always reports the version `0.1.0`.

```bash
kubectl -n platform get deployments -l app.kubernetes.io/instance=llm-proxy -o wide
```

With PostgreSQL, the database needs no restore, because 0.6.0 has no new migration. With MySQL, the migration of 0.6.0 stays in the database, so keep the backup until 0.3.0 works. Tokens that 0.6.0 created keep working. Helm removes the alert rules, because the chart 0.3.0 does not have them. The estimated cost and the project names disappear from the metrics page. A later run without `--chart-version` updates the installation again.

This way back changes only the version of gway. With `--enable-redis`, gway uses the new Redis servers, also after a move. To return to the old servers, use the [way back to the Bitnami releases](#way-back-to-the-bitnami-releases).

## Move the dedicated Redis from the Bitnami chart

Earlier versions of the recipe installed the dedicated Redis with the Bitnami chart, as the releases `llm-proxy-redis-events` and `llm-proxy-redis-cache`. The recipe now applies its own [manifests](redis.yaml) with the official image. The first run with `--enable-redis` starts new servers next to the old ones, waits until they are ready, and then changes the addresses of gway. It does not change or delete the old releases.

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

3. Check that gway uses the new servers. The addresses must contain `llm-proxy-redis-events.` and `llm-proxy-redis-cache.` without `-master`.

   ```bash
   helm -n platform get values llm-proxy | grep -E ' addr:|REDIS_CACHE_URL'
   kubectl -n platform exec llm-proxy-redis-events-0 -c redis -- redis-cli INFO server | grep redis_version
   ```

4. Repeat the check of step 1 on the old server. If a value is not `0`, an event arrived during the move. To deliver it, use the way back below and start again with step 1. Then let the traffic continue.

Until the old releases are removed, the Redis dashboard shows the old and the new server under the same job name.

### Way back to the Bitnami releases

This way works as long as the old releases exist. If the dispatcher runs, pause the traffic and do the check of step 1 with the pod `llm-proxy-redis-events-0`.

If gway uses PostgreSQL, the old version of the recipe needs more settings, because it does not know the server of the recipe `postgres` and installs MySQL by default. Before its run, export `LLM_PROXY_DATABASE_URL` as in [Read the stored database URL](#read-the-stored-database-url), and continue only after the output that the URL is set. Add `--create-secret --db-driver postgres` to the run, and unset the variable after it. That version writes the URL into `DATABASE_URL` and replaces the old URL of MySQL there, so the [way back to MySQL](#way-back-to-mysql) ends.

Then run the recipe from the last version of this repository that uses the Bitnami chart, with `--enable-redis` and all other options of your installation except `--api-config`. It pins gway 0.3.0, so `--chart-version 0.6.0` keeps the current version.

That version does not know `--api-config` and ignores `LLM_PROXY_API_CONFIG`. Leave the option out. gway then uses its built-in lists. It refuses the paths and models that you added until the next run of the current recipe with your file.

```bash
git worktree add ../netcup-kube-old "$(git log --diff-filter=A --format=%H -- scripts/recipes/llm-proxy/redis.yaml)^"
cd ../netcup-kube-old
sed -i.bak 's|podAnnotations\..*/restartedAt|podAnnotations.netcup-kube/restartedAt|' scripts/recipes/llm-proxy/install.sh
make build-go
# If g-way uses PostgreSQL, add: --create-secret --db-driver postgres
./bin/netcup-kube install g-way --env-file <deployment.env> --enable-redis --chart-version 0.6.0
```

The `sed` command replaces the annotation key `kubectl.kubernetes.io/restartedAt` in that version. After a restart with `kubectl rollout restart` or `--restart`, `kubectl` owns this key, and the Helm step fails without the `sed` command.

That version finds the old releases and keeps them. It changes the addresses of gway. It does not know the alert rules, so Helm removes them. The new servers keep running without use.

### Remove the old releases

Do this when gway works with the new servers. It deletes the old events, and the way back above ends.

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

The events survive the restart, and the cache starts empty. During the restart, gway behaves as described in the next section.

A start needs the registry `docker.io`, also when the node already has the image. If the registry does not answer, the pod waits and tries again. For a longer outage, let the pod use the image of the node:

```bash
kubectl -n platform patch statefulset llm-proxy-redis-events --type=json -p '[{"op":"replace","path":"/spec/template/spec/containers/0/imagePullPolicy","value":"IfNotPresent"}]'
kubectl -n platform delete pod llm-proxy-redis-events-0
```

Do the same with `llm-proxy-redis-cache` if needed. The next run of the recipe sets the policy `Always` again and restarts the pod.

### When Redis does not answer

A local test with 0.3.0 and stopped Redis servers showed this behavior:

- Without the cache, running pods of gway answer all requests. They send each request to the provider.
- Without the events server, running pods still answer. A request can take about 5 seconds longer. The events of this time are lost, and the log has the line `Failed to publish event to stream`.
- Without the events server, a new pod of gway does not start. It ends with `Failed to ping Redis` and tries again until the server answers. Do not restart or update gway in this state.

### Volume of the events

The events server has a volume of `DEFAULT_STORAGE_REDIS` from [recipes.conf](../recipes.conf). The size applies only to the first installation. Kubernetes refuses a later change, and the recipe then stops before it changes gway. `--uninstall` removes both servers and keeps the claim `data-llm-proxy-redis-events-0`. A new installation with the same names uses it again.

## Resource sizing (persistent + configurable)

The recipe now defaults to a smaller gway CPU footprint:

- `resources.requests.cpu=50m`
- `resources.limits.cpu=500m`

These defaults live in `scripts/recipes/gway/values.yaml`, so they persist across future rollouts.

You can override workload resources per rollout with environment variables:

```bash
LLM_PROXY_CPU_REQUEST=100m \
LLM_PROXY_CPU_LIMIT=1000m \
LLM_PROXY_MEMORY_REQUEST=128Mi \
LLM_PROXY_MEMORY_LIMIT=512Mi \
netcup-kube install gway
```

For each dedicated Redis server, use `LLM_PROXY_REDIS_CPU_REQUEST` (default `250m`), `LLM_PROXY_REDIS_CPU_LIMIT` (`1000m`), `LLM_PROXY_REDIS_MEMORY_REQUEST` (`256Mi`) and `LLM_PROXY_REDIS_MEMORY_LIMIT` (`1Gi`). For its metrics exporter, use the same names with `LLM_PROXY_REDIS_EXPORTER_` (`50m`, `150m`, `64Mi` and `192Mi`). A run without them returns to the defaults. A changed value restarts the servers.

## Dependencies

### Redis (default)

By default, this recipe does **not** install or configure Redis.

This means:
- `env.LLM_PROXY_EVENT_BUS=in-memory`
- No Redis-backed HTTP cache

To use Redis, install two dedicated Redis servers with AUTH disabled (insecure) via `--enable-redis` or `LLM_PROXY_ALLOW_INSECURE_REDIS_NO_AUTH=true`.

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
- **Prometheus**: The recipe always enables these parts, because [values.yaml](values.yaml) sets them:

  - Prometheus metrics at `/metrics/prometheus` on the service inside the cluster
  - Service annotations for vanilla Prometheus scraping

  `LLM_PROXY_ENABLE_METRICS=true` adds a ServiceMonitor for automatic scraping and the alert rules when the Prometheus Operator is present, for example from `kube-prometheus-stack`. The value `false` only omits these two objects.

## Chart source

By default, the recipe uses the **published OCI Helm chart** from GitHub Container Registry:

```
oci://ghcr.io/mfittko/charts/llm-proxy
```

`CHART_VERSION_LLM_PROXY` in [recipes.conf](../recipes.conf) pins the version of the chart and the image tag. You can override both together with `--chart-version` or `LLM_PROXY_CHART_VERSION` and one version of the form `X.Y.Z`. An empty value gives the pin.

A version up to 0.2.0 also needs the old image address. No environment variable sets the address, so use the options:

```bash
CONFIRM=true \
netcup-kube install gway --chart-version 0.1.4 --image-repo ghcr.io/mfittko/g-way --image-tag 0.1.4
```

`--image-tag` changes only the image. A fork with `--image-repo` also needs `--image-tag`.

### Testing a specific gway branch (e.g. a PR)

For development/testing, you can use a local chart directory or clone from a specific Git ref. The image tag is still the pinned version. In this case, `--chart-version` changes only the image tag.

```bash
# Clone a specific branch
CONFIRM=true \
LLM_PROXY_USE_OCI=false \
LLM_PROXY_GIT_REF="feature/new-feature" \
netcup-kube install gway
```

```bash
# Use local checkout
CONFIRM=true \
LLM_PROXY_USE_OCI=false \
LLM_PROXY_CHART_DIR="$HOME/src/gway/deploy/helm/llm-proxy" \
netcup-kube install gway
```
