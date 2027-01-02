# CLI Contract Specification

This document specifies the current CLI contract for `netcup-kube` to ensure compatibility when migrating to a Go implementation (Phase 1+).

## Table of Contents

1. [Overview](#overview)
2. [CLI Entrypoints](#cli-entrypoints)
3. [Commands and Arguments](#commands-and-arguments)
4. [Environment Variables](#environment-variables)
5. [TTY vs Non-TTY Behavior](#tty-vs-non-tty-behavior)
6. [Confirmation Gates](#confirmation-gates)
7. [Exit Codes](#exit-codes)
8. [Compatibility Matrix](#compatibility-matrix)
9. [Testing Compatibility](#testing-compatibility)
10. [Notes for Go Implementation](#notes-for-go-implementation)
11. [Summary](#summary)

---

## Overview

The `netcup-kube` project provides seven primary CLI entrypoints:

1. **`netcup-kube`** — Main orchestrator for k3s cluster bootstrapping and configuration
2. **`netcup-kube install`** — Recipe dispatcher for installing optional components
3. **`netcup-kube remote`** — Remote bootstrap and command execution
4. **`netcup-kube target`** — Read-only inspection and verification of the selected cluster target
5. **`netcup-kube app`** — Daily operation of an installed recipe
6. **`netcup-kube overview`** — Read-only state of the whole cluster
7. **`netcup-kube ssh`** — SSH shell and tunnel manager for local kubectl access

All scripts follow bash `set -euo pipefail` semantics: they exit on any error, undefined variable access, or pipeline failure.

---

## CLI Entrypoints

### 1. `netcup-kube bootstrap|join|dns|pair|install|tunnel|validate|remote`

**Location:** Go CLI binary: `bin/netcup-kube`

**Purpose:** Unified CLI for all netcup-kube operations.

**Usage:**
```bash
netcup-kube <command> [options]
```

**Commands:**
- `bootstrap` — Install and configure k3s server + Traefik + optional Caddy
- `join` — Join a k3s worker node to an existing cluster
- `dns` — Configure edge TLS via Caddy
- `pair` — Print copy/paste join command for worker nodes
- `install` — Install optional components (recipes) onto the cluster
- `ssh` — Open SSH shell or manage SSH tunnel for kubectl access
- `validate` — Validate configuration
- `remote` — Execute commands on remote hosts
- `target` — Inspect or verify the selected cluster target (read-only)
- `app` — Stop, start, inspect, check or enter an installed recipe, or copy one of its passwords
- `overview` — Show the state of the cluster and the next command for each problem (read-only)
- `help`, `-h`, `--help` — Show usage information

**Requirements:**
- Commands that modify the cluster (`bootstrap`, `join`, `dns`, `pair`) must run as root (via `sudo` or as root user)
- Commands that interact with the cluster (`install`, `app`, `overview`) require `kubectl` on `PATH`, an existing kubeconfig and a reachable API server
- Requires Debian-based system (tested on Debian 13)

---

### 2. `netcup-kube install`

**Purpose:** Install optional components (recipes) onto the k3s cluster.

**Usage:**
```bash
netcup-kube install <recipe> [recipe-options]
```

**Available Recipes:**
- `argo-cd` — Install Argo CD (GitOps continuous delivery tool)
- `postgres` — Install one PostgreSQL server (official image) with a metrics exporter
  - All objects and the Secret have the name `postgres`, and the claim is `data-postgres-0`. The user `app` owns the database `app`.
  - The NetworkPolicy `postgres` opens port 5432 to every pod, and the metrics port 9187 only to the namespace `NAMESPACE_MONITORING` of `recipes.conf`. `--uninstall` removes it.
  - The passwords are generated at the first installation, and a rerun keeps them. There is no option for a password.
  - `--storage` accepts a whole number with `Mi`, `Gi` or `Ti`, and `--namespace` a lowercase DNS label. Any other value refuses before the first cluster call.
  - When the claim exists without the Secret, when the Secret lacks one of its two passwords, or when a read fails, the recipe refuses before the first change.
  - The run waits up to 5 minutes for the server. When it is not ready, the run fails and prints the recovery. The printed recipe commands contain the `--env-file` of the run.
  - Then the run tests a login as the user `app` with the password in the Secret. When the login fails, the run fails.
  - `--uninstall` keeps the claim and the Secret.
  - Access, minor releases and recovery: [scripts/recipes/postgres/README.md](../scripts/recipes/postgres/README.md).
- `gway` — Install gway (Helm chart; Secret-backed config)
  - Application Secret reconciliation runs inside the current CLI executable.
    Direct scripts require `bin/netcup-kube` (or `NETCUP_KUBE_BIN`); help remains binary-free.
  - `--create-secret` reuses stored nonempty credentials, generates missing values,
    and preserves unrelated Secret data; supplied values take precedence.
    `--create-secret=false` validates required `MANAGEMENT_TOKEN` and `ENCRYPTION_KEY`
    without writes. Read errors refuse credential replacement.
  - Dry-run still reads the application Secret, with no credential generation or Secret writes.
  - `--db-driver` is `postgres` (default), `mysql` or `sqlite`. The recipe installs no database.
    With `postgres`, `--create-secret` and no `LLM_PROXY_DATABASE_URL`, it uses the server of the recipe `postgres` in the namespace `platform`.
    `mysql` with `--create-secret` needs `LLM_PROXY_DATABASE_URL`. Without `--create-secret`, the stored URL is used.
    The Secret holds the URL of `postgres` in the key `DATABASE_URL_POSTGRES` and the URL of `mysql` in the key `DATABASE_URL`. Each run passes the key of its driver to Helm. A run with `--create-secret` and `postgres` does not change `DATABASE_URL`.
    Without `--create-secret` and without `DATABASE_URL_POSTGRES`, `postgres` uses `DATABASE_URL`.
    A missing server, a server that is not ready, a missing URL, a URL of another driver, a given URL without `--create-secret` and a failed read refuse before the first change.
    Guide: [scripts/recipes/gway/README.md](../scripts/recipes/gway/README.md#database).
  - `--enable-redis` applies two Redis servers with the official image: `<release>-redis-events` with a volume and `<release>-redis-cache` without one.
    The run waits up to 5 minutes for each server and stops before it changes the gateway when one is not ready.
    It never changes a Redis release that an earlier version installed with the Bitnami chart. The new servers start empty.
    With this option, the release name must be a lowercase DNS label of at most 39 characters that starts with a letter, and the namespace must be a lowercase DNS label.
    Each `LLM_PROXY_REDIS_*` value must be a number with an optional Kubernetes suffix, for example `0.5`, `250m` or `256Mi`. Any other value refuses before the first cluster call.
  - `--api-config <file>` or `LLM_PROXY_API_CONFIG` names a complete provider file of gway, which replaces the built-in lists of the allowed paths and models for all projects.
    The run writes the exact file into the ConfigMap `<release>-api-config` before the Helm step and mounts it. A changed file replaces the pods. An empty value or a run without the option returns to the built-in lists. `--uninstall` removes the ConfigMap.
    A file that is not readable or has no line `apis:`, `allowed_endpoints:` or `param_whitelist:` refuses before the first cluster call. The recipe does not check the values and never prints the content.
    A relative path starts at the working directory, also in an env file.
    Guide: [scripts/recipes/gway/README.md](../scripts/recipes/gway/README.md#change-the-allowed-paths-and-models).
  - `--force-redis-upgrade` is accepted, prints one line and has no other effect.
  - `--uninstall` removes both servers and the old Redis and MySQL releases. The volumes of the events and of MySQL stay.
  - Move, way back, patches and removal: [scripts/recipes/gway/README.md](../scripts/recipes/gway/README.md#move-the-dedicated-redis-from-the-bitnami-chart).
- `kube-prometheus-stack` — Install or update Grafana + Prometheus + Alertmanager
  - The recipe stops before any change when the installed chart is newer than the pinned one, when a Helm operation is pending, and when it cannot read the release.
  - `--password <pass>` sets the Grafana password of a new installation. Without it, the chart generates one, and a rerun keeps the existing one. The option is refused when the Grafana Secret exists.
  - `ALERT_SMTP_HOST`, `ALERT_SMTP_PORT`, `ALERT_SMTP_FROM`, `ALERT_SMTP_TO`, `ALERT_SMTP_USER` and `ALERT_SMTP_PASSWORD_SECRET` in the environment or the env file make Alertmanager send alerts by email. There are no options for them. When none of them is set, alerts send no email, and a rerun removes an earlier email setup. `--uninstall` ignores them.
  - Incomplete settings and values with an unaccepted form are refused before any cluster call. `ALERT_SMTP_PASSWORD_SECRET` names an existing Secret in the namespace of the recipe. The recipe stops before any change when the Secret or its key `password` is missing. The password is never in the Helm values, the output or the command arguments.
  - After a run with these settings, the output has one command that adds a test alert. The recipe itself sends no email.
  - Alert email, update and way back: [scripts/recipes/kube-prometheus-stack/README.md](../scripts/recipes/kube-prometheus-stack/README.md).
- `market-signals` — Install or update a copy of Market Signals (access through a separate Tailscale pod, options below)
- `gha-runners` — Install self-hosted GitHub Actions runners for one repo (Actions Runner Controller, runner scale set; fixed namespaces, options below)
- `cloudroom` — Install a self-hosted Cloudroom Core with Claude Code (access through a Tailscale sidecar, options below)
- `claude-pod` — Install one pod with Claude Code Remote Control servers for one Claude login (options below)
- `stalwart` — Install a Stalwart mail, calendar and contacts server (options below)
- `watch` — Install cluster-watch, which counts the traffic and the DNS queries of each workload for Prometheus
  - Options: `--namespace <name>` (default: `cluster-watch`) and `--uninstall`, which requires confirmation (`CONFIRM=true` without a TTY). `--host` is not accepted.
  - The recipe changes only the key `cluster-watch.override` of the ConfigMap `coredns-custom` in `kube-system`. It creates the ConfigMap when it is missing and never deletes it.
  - The PodMonitor is installed only if the cluster has its CRD. Dry-run performs the live reads and no writes.
  - Metrics, limits, rights and removal: [scripts/recipes/watch/README.md](../scripts/recipes/watch/README.md).
- `cluster-backup` — Copy the K3s snapshots, the server token and the settings of K3s and Caddy to a second node, encrypted (options below)

`market-signals` recipe options:
- `--version <commit>` — One full commit, 40 lowercase hexadecimal characters, for the base files and the image (default: `MARKET_SIGNALS_VERSION` in `recipes.conf`). Required when the PVC `market-signals-db` exists without the deployment, for example after `--uninstall`. Such a run checks no order of versions and makes no backup.
- `--namespace <name>` — Namespace to install into, and the machine name in the tailnet (default: `market-signals`).
- `--node <name>` — Node for the pod of the copy (default: the scheduler chooses). The install refuses an unknown node, and a node that differs from the node of the existing database PVC. Repeat the option on each run.
- `--ts-authkey-file <path>` — File with the Tailscale auth key (env alternative: `TS_AUTHKEY`). Required when no Tailscale Secret exists. On a rerun, a supplied key replaces the stored key and restarts the Tailscale pod.
- `--uninstall` — Remove the workload. The PVCs, the Secrets and the namespace stay. The output names the deployed version. The printed commands that delete the data hold the kubeconfig and the context of the run. Requires confirmation (`CONFIRM=true` without a TTY).
- `--host` is not accepted, because the recipe creates no Ingress.
- An install needs `git`, `curl` and `openssl`, and access to GitHub and `ghcr.io`. A missing command, base files that do not load, and an image that the registry does not confirm are refused before the first change.
- An update to another version is refused when the running version is unknown or is not an ancestor of the wanted one. Otherwise, the install makes a backup before the first change. A failed backup stops it.
- Values with an unaccepted form are refused before any cluster call. A failed read stops the install.
- A rerun never writes to the Secret `market-signals`. The login, the tokens and the auth key travel on stdin, never in command arguments or output.
- Dry-run performs the live reads, loads the base files, checks the image and the order of the versions, and writes nothing to the cluster.
- Prerequisites, update, way back and removal: [scripts/recipes/market-signals/README.md](../scripts/recipes/market-signals/README.md).

`gha-runners` recipe options:
- Namespaces are fixed: the controller runs in `arc-systems`, the runners in `arc-runners`. The common `--namespace` and `--host` options are not accepted.
- `--repo <owner/name>` — GitHub repository the runners serve (required).
- `--name <name>` — Scale set name and `runs-on` label (default: the repo name). It must be a lowercase DNS label (letters, digits, `-`) of at most 45 characters. Names YAML reads as numbers (including all digits, `0x` and exponent forms), dates, booleans (`yes/no`, `true/false`, `on/off`) or null are refused. A repo whose name does not fit needs an explicit `--name`. Two repos with the same name under different owners need distinct names.
- `--token-file <path>` — File with the GitHub token for ARC. `GITHUB_PAT` is the env alternative. Without either, the existing Secret is reused when the scale set release exists or the Secret was written for the same `--repo`.
- `--container-mode <runner|kubernetes>` — `runner` (default) runs jobs in the runner pod on `--image`. `kubernetes` runs each job that sets `container: <image>` in its own pod on that image; a job without it runs in the small runner pod (100m CPU and 256Mi memory request, 1Gi memory limit), which suits only light jobs. The resource options then size the job pod through ConfigMap `gha-<name>-hook`, and the scale set keeps at most one runner per node. An install in runner mode deletes a leftover ConfigMap of that name. Warning: in `kubernetes` mode, a job without a container runs with the runner's service account, which can read every Secret in `arc-runners`, including the GitHub tokens of other repositories, and can execute commands in other runner pods. Use `kubernetes` mode only when everyone who can run a workflow in any repository served from `arc-runners` is trusted with all of those tokens.
- `--prepull-image <ref>` — Extra image to pre-pull on every node (repeatable), for example the job images of the kubernetes mode. Duplicates are dropped.
- `--block-private-egress` — Block private networks, the nodes, the API server addresses and all ingress for every pod in `arc-runners` (default: off). Details, limits and removal follow this list.
- `--uninstall` — Remove the repo's scale set, Secret, job pod template (ConfigMap `gha-<name>-hook`) and image pre-pull. The shared controller stays. The policies and the label of `--block-private-egress` stay too, because other scale sets can use the namespace. The output shows the commands that remove them.
- Runner lifecycle operations require the existing `netcup-kube` binary. The CLI supplies its own executable; direct scripts use `bin/netcup-kube` or `NETCUP_KUBE_BIN`. Help remains available without a binary.
- Ownership checks read structured Helm/Kubernetes JSON and refuse unreadable or mismatched identities before writes. An owned release permits tokenless Secret reuse even without a matching annotation; without a release, tokenless install requires matching `gha-runners.netcup-kube/repo` provenance. Explicit credentials may replace the intended Secret and record that provenance.
- Release presence uses status-independent Kubernetes storage reads, including Helm `unknown` releases. This requires list permission on Secrets (default `HELM_DRIVER`, `secret`/`secrets`) or ConfigMaps (`configmap`/`configmaps`) in the runner namespace. Other drivers are refused. The recipe script ignores `HELM_KUBE*` connection overrides, and the internal ownership check refuses nonempty ones; select the shared Kubernetes target through `KUBECONFIG`.
- Uninstall requires confirmation (`CONFIRM=true` without a TTY). An install and an uninstall first read the current context of the kubeconfig, and refuse without a change when the read fails or no context is set. In an uninstall, the confirmation prompt, or the `CONFIRM=true` check without a TTY, comes next; the live ownership and provenance reads run after confirmation, and a refusal after confirmation mutates nothing. Without a release, missing or unannotated Secrets are accepted, but conflicting provenance is refused. The Secret is retained if Helm fails/times out or the exact AutoscalingRunnerSet remains or cannot be read. Cleanup deletes the image pre-pull, then ConfigMap `gha-<name>-hook`, then the Secret.
- Dry-run performs live ownership reads, with `--block-private-egress` also the address reads, and no mutations. Installed-release uninstall previews Helm and cleanup without requiring the still-live RunnerSet to disappear; absent-release uninstall still requires live RunnerSet absence. Tokens travel through environment/file input and Secret stdin, never command arguments or preview output.
- See `--help` for image, runner count and resource options.

`gha-runners --block-private-egress` applies the same objects in each container mode. They cover all scale sets in `arc-runners`, including those of other repositories:
- NetworkPolicy `gha-runners` selects all pods. It denies all ingress. It allows egress to the cluster DNS on port 53, and to all IPv4 addresses except private, link-local and CGNAT ranges, the InternalIP and ExternalIP addresses of all nodes, and the API server addresses (the `kubernetes` service and its IPv4 endpoints). IPv6 egress is denied.
- NetworkPolicy `gha-runners-api` selects the runner pods. It allows egress to the address and port of the `kubernetes` service and of its IPv4 endpoints.
- The namespace label `pod-security.kubernetes.io/enforce=baseline` makes Kubernetes refuse new pods on the host network, privileged pods and host path volumes.
- The install reads the addresses before its first write. It refuses when a read fails, when the cluster has no nodes, when a node has no IPv4 address, or when the `kubernetes` service has no IPv4 address, port, IPv4 endpoint or endpoint port.
- Rerun the install with the option after you add a node, or after a node or API server address changes. A rerun without the option changes neither the policies nor the label.

Limits of `--block-private-egress`:
- A repository whose CI needs a service in the cluster, a private registry or a privileged container cannot use the option.
- There is no filter for internet targets. CI code can still send data to any other public IPv4 address.
- Public host names that point to a node or to the API server of the cluster are blocked too.
- A step without a job container runs in the runner pod. It can reach the API server with the rights of the runner's service account. In `runner` mode, this account has no rights.
- The recipe knows only the addresses that a node reports. If a node uses a private interface (`PRIVATE_IFACE`), set its public address as `NODE_EXTERNAL_IP` when you run `bootstrap` or `join` on that node. Otherwise the public address stays reachable.
- If `CLUSTER_CIDR` or `SERVICE_CIDR` is outside the private and CGNAT ranges, pods or services of the cluster can stay reachable. The default ranges are blocked.
- The network controller applies the rules shortly after a pod starts. A service container or a `docker://` step starts at once and can open a connection in this short time. A connection that is already open survives.
- Host processes on ports 30000 to 32767 of the node of the pod stay reachable.

Remove the block for all scale sets in `arc-runners`. `--kubeconfig` and `--context` must select the cluster of the install, because the current ones of the shell can select another cluster. The output of `--uninstall` holds both values. If you start the recipe script directly with a `KUBECONFIG` path list, the output holds `KUBECONFIG=<list> kubectl --context <context>` with the whole list. In all other cases, the commands have this form:

```bash
kubectl --kubeconfig <file> --context <context> -n arc-runners delete networkpolicy gha-runners gha-runners-api --ignore-not-found
kubectl --kubeconfig <file> --context <context> label namespace arc-runners pod-security.kubernetes.io/enforce-
```

Restore the block with a rerun of the install. Pass the same other options as in the last install (for example `--name`, `--container-mode` and `--prepull-image`), because a rerun uses the default of each omitted option:

```bash
netcup-kube install gha-runners --repo <owner/name> --block-private-egress
```

`cloudroom` recipe options:
- `--namespace <name>` — Namespace to install into (default: `cloudroom`).
- `--storage <size>` — Size of a new PVC, a whole number with `Mi`, `Gi` or `Ti` (default: `20Gi`; env alternative: `STORAGE`). An existing PVC keeps its size.
- `--node <name>` — Node for the pod (env alternative: `CLOUDROOM_NODE`; default: the scheduler chooses). The install refuses an unknown node, and a node that differs from the node of the existing PVC.
- `--ts-authkey-file <path>` — File with the Tailscale auth key (env alternative: `TS_AUTHKEY`). Required when no Tailscale Secret exists. On a rerun, a supplied key replaces the stored key.
- `--uninstall` — Remove the workload. The PVC, the Secrets and the namespace stay. Requires confirmation (`CONFIRM=true` without a TTY).
- Flags take precedence over the environment. `--host` is not accepted, because the recipe creates no Service or Ingress.
- Values with an unaccepted form are refused before any cluster call. All cluster reads come before the first write, and a failed read stops the install.
- The generated Core token stays the same on a rerun. The token and the auth key travel on stdin, never in command arguments or output.
- Dry-run performs the live reads and no writes.
- Prerequisites, limits, backup and upgrade: [scripts/recipes/cloudroom/README.md](../scripts/recipes/cloudroom/README.md).

`claude-pod` recipe options:
- `--namespace <name>` — Namespace to install into (default: `claude-pod`). Each namespace holds one install, for one Claude login. An install changes no object of another namespace.
- `--storage <size>` — Size of a new PVC, a whole number with `Mi`, `Gi` or `Ti` (default: `20Gi`). An existing PVC keeps its size.
- `--node <name>` — Node for the pod (default: the scheduler chooses). The install refuses an unknown node, and a node that differs from the node of the existing PVC.
- `--uninstall` — Remove the Deployment and then the NetworkPolicy. The PVC and the namespace stay, and the output shows the commands that delete them. Requires confirmation (`CONFIRM=true` without a TTY).
- The options have no environment alternative. `--host` is not accepted, because the recipe creates no Service or Ingress.
- Values with an unaccepted form are refused before any cluster call. All cluster reads come before the first write. The install refuses when a read fails, when the cluster has no nodes, when a node has no IPv4 address, or when the `kubernetes` service has no IPv4 address, port, IPv4 endpoint or endpoint port.
- The install waits up to 600 seconds until Claude Code is installed in the pod. Success does not mean that a server runs, because the sign-in comes after the install.
- Dry-run performs the live reads and no writes.
- Sign-in, repositories, update, limits and removal: [scripts/recipes/claude-pod/README.md](../scripts/recipes/claude-pod/README.md).

`stalwart` recipe options:
- `--node <name>` — Node for the pod and the host ports 25, 465 and 993 (required; env alternative: `STALWART_NODE`). The install refuses an unknown node, and a node that differs from the node of the existing PVC `stalwart` or `stalwart-backup`.
- `--backup-node <name>` — Node that stores the copies of the encrypted backups (required; env alternative: `STALWART_BACKUP_NODE`). It never runs the mail server. The install refuses an unknown node, the node of `--node`, and a node that differs from the node of the existing PVC `stalwart-backup-copy`.
- `--host <fqdn>` — Host name for mail and HTTPS (required; env alternative: `STALWART_HOST`). The install does not change Caddy. It prints the command that adds the host.
- `--storage <size>` — Size of a new PVC `stalwart`, a whole number with `Mi`, `Gi` or `Ti` (default: `20Gi`; env alternative: `STORAGE`). An existing PVC keeps its size.
- `--namespace <name>` — Namespace to install into (default: `stalwart`).
- `--uninstall` — Remove the workload. The PVCs, the Secret, the namespace and the storage class `stalwart-backup-copy` stay. Requires confirmation (`CONFIRM=true` without a TTY).
- The CronJob `stalwart-backup-copy` copies complete, encrypted backups to the backup node four times a day. The install creates an alert for it only if the cluster has the PrometheusRule CRD.
- Flags take precedence over the environment. Values with an unaccepted form are refused before any cluster call.
- The first install creates a recovery administrator password in the Secret `stalwart-recovery` and never prints it. A rerun with an existing PVC does not create the Secret again.
- Dry-run performs the live reads and no writes, and does not print the Caddy command.
- Prerequisites, first sign-in, mail setup, limits, backup and upgrade: [scripts/recipes/stalwart/README.md](../scripts/recipes/stalwart/README.md).

`cluster-backup` recipe options:
- `--node <name>` — The K3s server node (required). The install refuses an unknown node, and a node that differs from the node of the existing PVC `cluster-backup`.
- `--backup-node <name>` — Node that stores the copies (required). The install refuses an unknown node, the node of `--node`, and a node that differs from the node of the existing PVC `cluster-backup-copy`.
- `--recipient-cert <file>` — PEM file with the certificate that encrypts the archives (required). The install refuses a file that contains a private key, and a certificate that is not valid today or cannot encrypt. Only the certificate goes into the cluster.
- `--uninstall` — Remove the jobs, the backup server and the alert. The archives, the copies, the namespace and the storage class `cluster-backup-copy` stay. Requires confirmation (`CONFIRM=true` without a TTY).
- The namespace is `cluster-backup`. `--namespace` and `--host` are not accepted.
- The CronJob `cluster-backup-pack` writes an encrypted archive on the server node every 6 hours, and `cluster-backup-copy` copies it to the backup node. The server node keeps 2 archives, the backup node 28. The install creates an alert only if the cluster has the PrometheusRule CRD.
- Wrong option values and certificates are refused before any cluster call. All cluster reads come before the first write, and a failed read stops the install.
- An install needs `openssl` 3 or newer. Dry-run performs the live reads and no writes.
- Key pair, checks and limits: [scripts/recipes/cluster-backup/README.md](../scripts/recipes/cluster-backup/README.md).

**Common Options:**
- `--help`, `-h` — Show recipe-specific help
- `--host <fqdn>` — Create Traefik Ingress for this host (prints the `dns` command that adds the host to Caddy; not accepted by `gha-runners`, `cloudroom`, `market-signals`, `claude-pod`, `cluster-backup` and `watch`)
- `--namespace <name>` — Namespace to install into (recipe-specific default; not accepted by `gha-runners` and `cluster-backup`)

**Environment:**
- `KUBECONFIG`, `NETCUP_KUBE_CONTEXT` — Selection without `--env-file`

**Behavior:**
- `--env-file <file>` selects the deployment. It is accepted before `install`, before the recipe name and after it. Conflicting values refuse.
- `install` resolves the target once, with the rules of `netcup-kube target` below. A failed resolution, `KUBE_TRANSPORT=ssh` and an unreachable API server on a loopback address refuse before the recipe starts.
- `install` never copies a kubeconfig and never starts a tunnel. Run `scp <user>@<host>:/etc/rancher/k3s/k3s.yaml <file>` and `netcup-kube ssh tunnel start --env-file <file>` yourself.
- The recipe gets `KUBECONFIG=<private file>:<source kubeconfig>`. The private file (mode 0600) fixes the context, the namespace, the server and the CA for the whole run. It holds no user entry, and a `proxy-url` with userinfo refuses. It is removed after success, failure and `SIGINT`, `SIGTERM`, `SIGHUP` or `SIGQUIT`; these signals are forwarded to the recipe. After a forwarded signal, `install` prints a message, waits without a time limit until every remaining process of the recipe has ended, and then removes the file.
- The variables of "Ambient isolation" below are removed from the recipe environment, also when the env file sets them. This includes `EDGE_*` and `CADDY_*`, with and without `--env-file`. `KUBERC` is controlled as described under "Kubectl calls".
- `--dry-run` or `DRY_RUN=true` shows a preview for `claude-pod`, `cloudroom`, `cluster-backup`, `gha-runners`, `gway`, `market-signals`, `stalwart` and `watch`. The preview can read the cluster and write local files, for example the list of Helm repositories. It writes nothing to the cluster.
- Every other recipe has no preview. With `--dry-run` or `DRY_RUN=true`, it refuses an install and an uninstall with a nonzero exit code before the first call of `kubectl` or `helm`. This also applies to `remote install` and to a recipe script that is started directly. `--help` still works when it is the first option of the recipe. `remote install` and `remote run -- install` run the checkout of the server, and an older checkout does not refuse.
- The exit code of the recipe is kept. A recipe that a signal ends gives 128 plus the signal number.
- A recipe script that is started directly uses `KUBECONFIG`, else `/etc/rancher/k3s/k3s.yaml`, for `kubectl` and `helm`. It ignores `HELM_KUBE*` and `HELM_NAMESPACE`.
- A recipe that prints `kubectl` commands reads the current context of the kubeconfig before its first cluster call. When it cannot read the context, it refuses an install or an uninstall without a change.
- `install` and the recipe scripts never change Caddy, on a client and on the server. `--host`, `--admin-host` of `gway` and a host from the recipe environment, for example `STALWART_HOST`, only configure the workload. They are accepted with and without `--env-file`.
- `--host` and `--admin-host` of `gway` accept a comma-separated list of lowercase DNS names without a port. Each name gets one Ingress rule. Any other nonempty value refuses before the first cluster change. To change a name, pass the new and the old name until the clients have moved: [scripts/recipes/gway/README.md](../scripts/recipes/gway/README.md#change-a-name).
- `gway` installs the version `CHART_VERSION_LLM_PROXY` of `recipes.conf` for the chart and the image tag. `--chart-version` or `LLM_PROXY_CHART_VERSION` changes both, and `--image-tag` changes only the image. A version up to 0.2.0 also needs `--image-repo ghcr.io/mfittko/g-way`. With a local chart or a Git clone, `--chart-version` changes only the image tag. An empty version gives the pin. A version that is not of the form `X.Y.Z` refuses before the first cluster change. Update: [scripts/recipes/gway/README.md](../scripts/recipes/gway/README.md#update).
- For each host, the recipe prints one command for the operator to run. `gway` prints one command with all names of the run as `<host>`. `<bin>` is the running `netcup-kube`. For a script that is started directly, it is `NETCUP_KUBE_BIN`, else `bin/netcup-kube` of the checkout:

  | Case | Printed command |
  |---|---|
  | Env file known, selected or default | `<bin> remote --config <absolute file> run -- dns --type edge-http --add-domains <host>` |
  | No env file known | the same command with the literal placeholder `<deployment.env>` |
  | No explicit env file, and `/etc/caddy/Caddyfile` exists | `sudo <bin> dns --type edge-http --add-domains <host>` |

  - Without `--env-file`, the `/etc/caddy/Caddyfile` row applies when that file exists, also when a default env file exists.
  - `install` passes the absolute path of the env file to the recipe as `NETCUP_KUBE_CONFIG_SOURCE`. The default env file is `config/netcup-kube.env` of the working directory, else of the checkout. Without `--env-file`, no env file is known when `KUBECONFIG` or `NETCUP_KUBE_CONTEXT` is set in the environment, or when no default env file exists. A script that is started directly knows none either.
  - The command changes only the host list of the first site in the Caddyfile and reloads Caddy. The checkout on the server must contain this behavior: see the migration entry of [`netcup-kube dns`](#netcup-kube-dns).
  - No step is needed when a wildcard certificate already covers the host. The command refuses in that mode.
  - `remote --config` selects the server. `run --env-file` uploads a file with settings for the command and selects no server. Without a TTY, use `remote --config <file> run --no-tty --env-file <file with CONFIRM=true> -- dns ...`. A local `CONFIRM=true` does not reach the server.
  - The `dns` command keeps its own checks for root and confirmation. A failure of the command gives a nonzero exit code. A successful recipe does not mean that Caddy serves the host.

**Migration: the automatic Caddy step is removed**
- Earlier versions added the host to Caddy after a successful `install --host` or `install --admin-host`. Automation that relied on this step still exits with 0, but the host is not served until the explicit command above runs.
- `remote install` runs the checkout of the server. A server with an older checkout keeps the automatic step until `netcup-kube remote --config <file> git --branch <name> --pull` and `netcup-kube remote --config <file> build` update it.

**Migration: `gway` uses PostgreSQL and installs no MySQL**
- Earlier versions installed a dedicated MySQL server by default. Such an installation needs `--db-driver mysql` in each run until the [move to PostgreSQL](../scripts/recipes/gway/README.md#move-from-mysql-to-postgresql). Without the option, a run without `--create-secret` refuses before the first change, except when the Secret already has the key `DATABASE_URL_POSTGRES` from an earlier move. Then the run moves `gway` to PostgreSQL. A run with `--create-secret` and without `LLM_PROXY_DATABASE_URL` moves `gway` to the server of the recipe `postgres` when that server is ready. It copies no data, so the old projects and tokens stop working. When that server does not exist or is not ready, the run refuses before the first change.
- The options `--mysql-storage`, `--force-mysql-upgrade` and `--use-platform-postgres` of `gway` and `--password` of `postgres` are removed and refuse. The variables `LLM_PROXY_MYSQL_STORAGE`, `LLM_PROXY_FORCE_MYSQL_UPGRADE`, `LLM_PROXY_USE_PLATFORM_POSTGRES` and `LLM_PROXY_POSTGRES_SSLMODE` have no effect.

**Migration: the recipe `redis` and `--use-platform-redis` are removed.** The option refuses. `LLM_PROXY_USE_PLATFORM_REDIS` has no effect: without `--enable-redis`, the next run moves `gway` to the in-memory event bus without a Redis cache. Pass `--enable-redis` to get two own servers, which start empty. An installed release `redis` keeps running. Remove it with `helm -n <namespace> uninstall redis`, which keeps its volume.

**Migration:** The recipes `openclaw` and `metoro` and the tool `netcup-claw` are removed. An installed release keeps running without updates. To uninstall one, check out commit `dc6bf1c` and run `netcup-kube install <recipe> --uninstall --env-file <file>`. For `openclaw`, this deletes its volume and data. The image `ghcr.io/mfittko/netcup-claw` gets no more updates.

**Migration: `gway` publishes only `/v1` and `/health`**
- Earlier versions published every path of each `--host` name. After the next run of the recipe, `/manage`, `/metrics`, `/ready` and `/live` answer 404 on these names. The `--admin-host` names keep the path `/`.
- Use a port-forward for `/manage`: [scripts/recipes/gway/README.md](../scripts/recipes/gway/README.md#public-paths).

---

### 3. `netcup-kube remote`

**Purpose:** Provision remote hosts and execute `netcup-kube` commands remotely.

**Usage:**
```bash
netcup-kube remote [--host <host-or-ip>] [--user <name>] [--pubkey <path>] [--repo <url>] [--config <path>] <command> [command-options]
```

**Commands:**
- `provision` — Prepare target host (sudo user + repo clone/update)
- `git` — Remote git control (checkout/pull branch/ref)
- `build` — Cross-compile and upload `bin/netcup-kube` to the remote repo
- `smoke` — Run DRY_RUN smoke tests remotely (builds/uploads first)
- `run` — Run a netcup-kube command on target host (forces TTY by default)

**Common Options:**
- `<host-or-ip>` — Target host (defaults to `MGMT_HOST`/`MGMT_IP` from config)
- `--user <name>` — SSH user (default: `cubeadmin`, or `MGMT_USER` from config)
- `--pubkey <path>` — SSH public key to use (default: `~/.ssh/id_ed25519.pub` or `~/.ssh/id_rsa.pub`)
- `--repo <url>` — Git repository URL (default: `https://github.com/mfittko/netcup-kube.git` - this is the upstream repository)
- `--config <path>` — Config file path (default: `config/netcup-kube.env`). In a file given with `--config`, a `${VAR}` reference to a variable of "Ambient isolation" below must be assigned earlier in the same file, otherwise the command refuses before any SSH call. Other references expand from the environment.
- `--env-file <path>` does not select the server. Every `remote` command refuses it without `--config` or `--host`.

**Command: `provision`**
- Pushes SSH key to root@host (uses `sshpass` if available, prompts for password otherwise)
- Installs `sudo`, `git`, `curl`, `ca-certificates` on remote
- Creates sudo-enabled user with passwordless sudo
- Clones/updates repository in `/home/<user>/netcup-kube`

**Command: `git`**
```bash
netcup-kube remote git [--branch <name>] [--ref <ref>] [--pull|--no-pull]
```
- `--branch <name>` — Checkout branch (auto-enables `--pull` unless `--no-pull` specified)
- `--ref <ref>` — Checkout specific ref/commit (detached HEAD)
- `--pull` — Pull from remote (default for standalone `git` command)
- `--no-pull` — Skip pull

**Command: `run`**
```bash
netcup-kube remote run [--no-tty] [--env-file <path>] [--branch <name>] [--ref <ref>] [--pull|--no-pull] [--] <netcup-kube-args...>
```
- `--no-tty` — Disable forced TTY (default: forces TTY so prompts work)
- `--env-file <path>` — Copy env file to remote and source before running command
- `--branch <name>` — Checkout branch before running (auto-enables `--pull`)
- `--ref <ref>` — Checkout ref before running
- `--pull` — Pull from remote before running
- `--no-pull` — Skip pull
- `--` — Stop parsing remote flags (pass remaining args to netcup-kube)
- `<netcup-kube-args...>` — Arguments to pass to netcup-kube (supported: `bootstrap`, `join`, `pair`, `dns`, `install`, `ssh`, `help`)

**Command: `install`**
```bash
netcup-kube remote install [--no-tty] [--env-file <path>] [--branch <name>] [--ref <ref>] [--pull|--no-pull] <recipe> [recipe-options]
```
- Runs the `netcup-kube install` command on the remote management node
- Same options as `run` command. `--host`, `--user` and `--config` before the recipe name select the server; `--host` after the recipe name is a recipe option.
- `--dry-run` and `--dry-run-write-files` before the recipe name are passed on to the remote `install`. Any other flag there refuses.
- `--env-file` after the recipe name is a path on the server. `--env-file` and `--config` after the recipe name refuse without `--config` or `--host` before it.
- An uploaded env file that sets `KUBECONFIG` selects a kubeconfig path on the server. Use a file without `KUBECONFIG` for the upload.
- Supports all recipe names and options

**Environment:**
- `ROOT_PASS` — Pre-set root password for provision (avoids prompt)

---

### 4. `netcup-kube target`

**Purpose:** Show and verify the one cluster target (kubeconfig file plus context) that netcup-kube resolves. These commands perform no mutation.

**Usage:**
```bash
netcup-kube target inspect [selection flags] [-o|--output text|json] [--check]
netcup-kube target verify  [selection flags] --fingerprint sha256:<64 lowercase hex>
```

**Selection flags** (`--flag value` and `--flag=value`; `--kubeconfig` and `--context` are accepted only by the `target`, `app` and `overview` commands):
- `--env-file <file>` — The sole deployment configuration. Every command accepts the root `--env-file` flag; on `target` it applies the stricter selection rules below (one value only, no flag-like value). It must exist and be readable. It must set `KUBECONFIG` (relative to the file's directory), or the caller passes `--kubeconfig`. There is no fallback to `/etc/rancher/k3s/k3s.yaml` or `config/k3s.yaml`.
- `--kubeconfig <file>` — One kubeconfig file. Relative paths resolve from the invocation directory.
- `--context <name>` — Context in that file.
- Empty values, flag-like values, conflicting repeated values and `--kuberc` refuse before any tool runs.

**Resolution:**
- Explicit mode applies when `--env-file`, `--kubeconfig`, `--context`, `KUBECONFIG` or `NETCUP_KUBE_CONTEXT` is present.
  - With `--env-file`: kubeconfig is `--kubeconfig`, else the file's `KUBECONFIG`. Context is `--context`, else the file's `NETCUP_KUBE_CONTEXT`, else the kubeconfig's `current-context`.
  - Without `--env-file`: no default env file is loaded. Kubeconfig is `--kubeconfig`, else `KUBECONFIG`. Context is `--context`, else `NETCUP_KUBE_CONTEXT`, else `current-context`. Ambient `NETCUP_KUBE_CONTEXT` applies only when the kubeconfig also comes from ambient `KUBECONFIG`; it never selects a context in a `--kubeconfig` file. `--context` with ambient `KUBECONFIG` is allowed. A context without a kubeconfig refuses.
- `install` uses the same resolution. Direct recipe scripts read no env file and follow `KUBECONFIG` only.
- A `KUBECONFIG` path list refuses; select one file. The selected context must exist exactly once, with its cluster and user entries.
- Ambient isolation: for an env file, `KUBECONFIG`, `NETCUP_KUBE_CONTEXT`, `KUBE_TRANSPORT`, `DEFAULT_USER`, `MGMT_*`, `TUNNEL_*`, `EDGE_*`, `CADDY_*`, `HELM_KUBE*` and `HELM_NAMESPACE` are removed from the process environment before `${VAR}` interpolation. A reference to one of them must be assigned earlier in the same file, otherwise the command refuses. A reference to any other unset variable expands to the empty string. For example, `TUNNEL_HOST=${MGMT_HOST}` never picks up an ambient `MGMT_HOST`.
- Legacy mode (no selector): at most one of `./config/netcup-kube.env`, then the checkout's `config/netcup-kube.env` (no merge). Kubeconfig is its `KUBECONFIG`, else an existing `/etc/rancher/k3s/k3s.yaml`, else the checkout's `config/k3s.yaml`. An unreadable selected candidate refuses and never falls through to the next one. A missing kubeconfig prints a copy instruction. No command fetches a kubeconfig over SSH.
- Transport is `direct` unless the selected env file sets `KUBE_TRANSPORT=ssh`. The tunnel tuple comes from that file only: host `TUNNEL_HOST`, `MGMT_HOST`, `MGMT_IP`; user `TUNNEL_USER`, `MGMT_USER`, `DEFAULT_USER`, `ops`; local `127.0.0.1:${TUNNEL_LOCAL_PORT:-6443}`; remote `${TUNNEL_REMOTE_HOST:-127.0.0.1}:${TUNNEL_REMOTE_PORT:-6443}`. Ports must be decimal integers from 1 to 65535 without leading zeros; the ssh user, ssh host and remote host must be non-empty, contain no whitespace and not start with `-`. Otherwise the command refuses. The `target` commands never start a tunnel.

**Identity:**
- The API server must be `https://` without userinfo, query or fragment. `insecure-skip-tls-verify: true` refuses. A set CA (inline or file) must hold a valid PEM certificate; its bytes are hashed. Namespace is the context namespace, else `default`.
- The fingerprint is `sha256:` plus the lowercase hex SHA-256 of the schema-v1 canonical serialization (documented in `internal/target/target.go`). It covers the config source and kubeconfig paths (absolute, with symlinks resolved, so one file has one fingerprint), context, cluster, user, namespace, server, TLS server name, CA digest or system roots, transport and tunnel tuple. It excludes all authentication material, so credential rotation alone does not change it. It is not an approval token and does not prove which real-world deployment was meant.

**Kubectl calls:**
- `inspect` reads the kubeconfig with `kubectl config view --raw -o json` and keeps the output in memory. Without `--check` it runs no credential plugin and contacts no endpoint.
- Kubectl preferences: with no preference file or `KUBERC=off`, core kubectl calls run with `KUBERC=off`. If `KUBERC` or `$HOME/.kube/kuberc` names a file, it is read with `kubectl kuberc view`; only `credentialPluginPolicy` and `credentialPluginAllowlist` are kept in a temporary projection, so defaults and aliases cannot redirect the call. A client that cannot read the file, or an unknown preference format, refuses. The user's file is never modified.
- `--check` runs `kubectl get --raw /version --request-timeout=10s` for the selected context, pinned with `--server` (and `--tls-server-name` when set) to the captured identity. After the check it reads the kubeconfig again and fails unless the fingerprint is unchanged. The whole subprocess has a 10-second deadline; on timeout or on `SIGINT`, `SIGTERM`, `SIGHUP` or `SIGQUIT` its process group is killed and the command fails. The same signals during any core kubectl call kill that call and remove the temporary preference projection. `--check` with `ssh` transport refuses until exact tunnel verification exists.

**Output and exit codes:**
- `--output json` prints one object: `schema_version`, `config_source`, `selection_mode`, `kubeconfig`, `context`, `cluster`, `user`, `namespace`, `server`, `tls` (`server_name`, `ca_sha256`, `system_roots`), `transport`, `tunnel`, `fingerprint`, `live_check` (`not_requested` or `verified`). `config_source` is null when no env file was read. `tls.server_name` is null when the cluster sets no `tls-server-name`, and `tls.ca_sha256` is null when no CA is set (then `system_roots` is true). `tunnel` is null for `direct` transport; for `ssh` it is an object with the string fields `ssh_user`, `ssh_host`, `local_host`, `local_port`, `remote_host` and `remote_port`. Text output shows the same fields; a value that holds a non-printable character is printed as a quoted Go string literal.
- `verify` prints a match line and exits 0, or prints a mismatch on stderr and exits 1. It never runs `--check`.
- Errors go to stderr, exit 1, and never include captured kubeconfig data or credentials.

---

### 5. `netcup-kube app`

**Purpose:** Stop, start, inspect, check and enter an installed recipe, or copy one of its passwords. Supported recipes: `cloudroom`, `gway` and `market-signals`.

**Usage:**
```bash
netcup-kube app status <recipe> [flags] [-o|--output text|json]
netcup-kube app check  <recipe> [flags] [-o|--output text|json]
netcup-kube app stop   <recipe> [flags] [--dry-run]
netcup-kube app start  <recipe> [flags] [--dry-run]
netcup-kube app shell  <recipe> [flags]
netcup-kube app secret <recipe> <name> [flags]
```

**Flags:** `--env-file`, `--kubeconfig` and `--context` select the target with the rules of [`netcup-kube target`](#4-netcup-kube-target). `--namespace <name>` selects another copy of the recipe. `app` refuses `KUBE_TRANSPORT=ssh` and an unreachable tunnel, as `install` does. One command uses one target for all its `kubectl` calls. `status`, `check`, `shell` and `secret` ignore `--dry-run` and `DRY_RUN`.

**Commands:**
- `status` prints the namespace and, for each declared workload, the ready and the wanted number of replicas. With `--output json`, it prints the [result of the reading commands](#result-of-the-reading-commands). `data` then holds `recipe`, `namespace` and `workloads` (each with `name`, `ready` and `wanted`).
- `check` prints the problems of one installed copy: replicas, pods, restarts, warning events of the last hour and public addresses. See [Rules of `check`](#rules-of-check).
- `stop` saves the number of replicas of each declared workload in the annotation `netcup-kube/replicas` and scales the workload to 0, in one write per workload. It deletes nothing. A workload at 0 stays unchanged and keeps its saved number.
- `start` scales each declared workload to the saved number, or to 1 without a saved number. A workload that runs stays unchanged.
- `shell` opens an interactive login shell in the declared container: `bash`, or `sh` in an image without `bash`. It returns the exit code of the shell.
- `secret` copies one declared password to the clipboard with `pbcopy` (macOS) and never prints it. Names: `token` for `cloudroom`, `management-token` for `gway`, `login` for `market-signals` (form `<name>:<password>`). Without `pbcopy`, it refuses before it reads the Secret.

**Rules of `stop` and `start`:**
- They read all declared workloads first. If one is missing, or if a saved number that `start` needs is not a positive whole number, they refuse before the first change.
- They print the target and the workloads. Then they need `yes` on a terminal, or `CONFIRM=true` without a terminal. With `--dry-run` or `DRY_RUN=true`, they only print. If the output cannot be written, they refuse before the first change.
- They read `DRY_RUN` and `CONFIRM` only from the process environment. The same settings in the env file have no effect.
- If a workload changes between the read and the write, the write is refused. Run the same command again to finish.

**Data file:** `scripts/recipes/<recipe>/app.conf` holds one JSON object. The CLI reads it as data and never executes it. An unknown recipe, a recipe without this file, and a file with an unknown or a missing field refuse before any cluster call. All fields except `version` and `checks` are required:

| Field | Content |
|-------|---------|
| `namespace` | Default namespace |
| `workloads` | Names of the Deployments that `status`, `check`, `stop` and `start` use |
| `shell` | `workload` (one of `workloads`) and `container` for `shell` |
| `secrets` | For each password name, the `secret` (name of the Secret) and the `key` |
| `version` | Optional. The key in `scripts/recipes/recipes.conf` that holds the pinned version. `overview` compares it with the live version of the container in `shell`. |
| `checks` | Optional. For the name of an Ingress, the path that must answer. The name must not be empty, and the path must start with `/`. `app check` sends a request to this path on each host of the Ingress. |

#### Rules of `check`

`check` only reads. It makes these `kubectl get` calls in the namespace of the copy: one for each declared Deployment, one for all pods, one for all events and, only with `checks` in `app.conf`, one for all Ingresses. Each call has a limit of 30 seconds. With `--output json`, it prints the [result of the reading commands](#result-of-the-reading-commands).

| Field of `data` | Content |
|-------|---------|
| `recipe`, `namespace`, `workloads` | As in `status` |
| `pods` | For each pod: `name`, `ready`, `reason`, `restarts` (sum over its containers) and `lastExit` |
| `events` | For each object and reason: `object` (`<kind>/<name>`), `reason`, `count` and `lastSeen` |
| `addresses` | For each host: `ingress`, `url`, `status` and `certificateNotAfter` |

- `pods` holds the pods of the declared Deployments. The owner of such a pod is a ReplicaSet with the name of the Deployment and one more part. `reason` follows the rules of [`overview`](#6-netcup-kube-overview).
- `lastExit` is the latest known exit of a container that restarted: `container`, `reason`, `exitCode` and `finishedAt` (null when unknown). It is null when no container restarted or no exit is known.
- `events` holds the warning events of the declared Deployments, their ReplicaSets and the pods in `pods`. An event of a pod that no longer exists is left out. The age counts from the latest time in the event, and an event of 1 hour or more is left out. `count` is the number that Kubernetes reports, so it can include earlier occurrences.
- The address check sends one HTTPS GET request without credentials to each distinct host of each Ingress in `checks`. It verifies the certificate, does not follow a redirect and ends after 10 seconds. The request comes from the machine that runs the command and uses its `HTTPS_PROXY` setting. A status below 500 passes, so a redirect or a 404 passes as well.
- `check` skips an Ingress that does not exist, a rule without a host and a wildcard host. It gives no finding for them.
- `status` is null when the host gave no valid answer or its certificate is not valid. `certificateNotAfter` is null when the host gave no valid answer, except when its certificate is not valid.
- The output never holds the message of an event or of a container state, a response header or a response body, because they can hold private content of an app.

---

### 6. `netcup-kube overview`

**Purpose:** Show the state of the whole cluster in one call, with the next command for each problem. The command only reads.

**Usage:**
```bash
netcup-kube overview [--env-file <file>] [--kubeconfig <file>] [--context <name>] [-o|--output text|json]
```

The selection flags follow the rules of [`netcup-kube target`](#4-netcup-kube-target). `overview` refuses `KUBE_TRANSPORT=ssh` and an unreachable tunnel, as `install` does. It makes four `kubectl get` calls for all namespaces: nodes, pods, Deployments and CronJobs. Each call has a limit of 30 seconds.

**Fields of `data`:**

| Field | Content of each entry |
|-------|-----------------------|
| `nodes` | `name`, `ready`, `memoryRequestedBytes`, `memoryAllocatableBytes` |
| `recipes` | `recipe`, `namespace`, `workloads` (each with `name`, `ready` and `wanted`), `version`, `pinnedVersion` |
| `podsNotReady` | `namespace`, `name`, `reason` |
| `cronJobs` | `namespace`, `name`, `lastSchedule`, `lastSuccess` (both null when absent) |

**Rules:**
- `recipes` covers the recipes that have an `app.conf`. A recipe is installed in each namespace that has its first declared workload, so each copy has its own entry. `workloads` holds only the workloads that exist.
- A pinned value with a `/` is compared with the complete image, and any other value with the image tag. `version` is the complete image when the image has no tag, and null when the workload or the container does not exist. Without `version` in `app.conf`, `version` and `pinnedVersion` are null.
- The requested memory of a node is the sum over its pods that are not `Succeeded` or `Failed`. A pod counts with the requests of its containers and its restartable init containers, or with its largest init container if that is higher.
- A pod is not ready when its phase is not `Succeeded` and its condition `Ready` is not `True`. `reason` is the reason of a container state other than `Completed`, or the phase.
- `podsNotReady` lists each pod that is not ready. The finding `pod-not-ready` follows when the pod has not been ready for 5 minutes or more. The time counts from the last transition of the condition `Ready`, or from the creation of the pod when that condition is absent. A container or init container that waits with the reason `CrashLoopBackOff`, `ImagePullBackOff`, `ErrImagePull` or `CreateContainerConfigError` gives the finding at once, also when `reason` shows the state of another container.

#### Result of the reading commands

`overview`, `app status` and `app check` accept `--output text|json` (default `text`). The JSON result is one object:

| Field | Content |
|-------|---------|
| `schemaVersion` | `1` |
| `command` | `overview`, `app status` or `app check` |
| `target` | The object that `netcup-kube target inspect --output json` prints. Null when the command refuses before it resolves the target. |
| `ok` | False when a finding has the severity `error` |
| `findings` | A list of objects with `severity` (`error` or `warning`), `code`, `object`, `message` and `next` |
| `data` | The fields of the command. Null after a refusal. |

`object` is `<kind>/<name>` or `<kind>/<namespace>/<name>`, for example `pod/platform/web-1`. For a refusal, it is `recipe`, `target` or `cluster`. `next` is one command that reads more or fixes the problem. It is absent when there is no such command. It never deletes something. Each value in it is quoted for a shell, and a `kubectl` command names the kubeconfig and the context of the target.

| Code | Severity | Condition |
|------|----------|-----------|
| `node-not-ready` | error | The condition `Ready` of a node is not `True`. |
| `workload-missing` | error, or warning for a copy outside the `namespace` of `app.conf` | Only `overview`: an installed recipe does not have one of its declared workloads. `app status` and `app check` refuse with `read-failed`. |
| `replicas-not-ready` | error | A workload has fewer ready than wanted replicas. A stopped workload wants 0 and gives no finding. |
| `version-differs` | warning | The live version is not the pinned version. |
| `pod-not-ready` | error, or warning for a pod of a Job | A pod has not been ready for 5 minutes or more, or a container waits with one of the reasons in the rules of [`overview`](#6-netcup-kube-overview). |
| `cronjob-failed` | error | The last run started after the last success, or there is a last run and no success. No job is active. |
| `container-restarted` | warning | Only `app check`: a container or init container restarted. The message holds the count and the reason, the code and the time of the last exit. `next` shows the last 50 log lines before the restart. |
| `warning-event` | warning | Only `app check`: a warning event of the last hour, one finding for each object and reason. |
| `address-failed` | error | Only `app check`: a host gave no valid answer, or it answered with a status of 500 or more. |
| `certificate-invalid` | error | Only `app check`: the certificate of a host is expired, has another name or has an unknown issuer. |
| `certificate-expires` | warning | Only `app check`: the certificate of a host ends within 14 days. |
| `target-invalid` | error | Refusal: the target could not be resolved or bound. |
| `tunnel-closed` | error | Refusal: the API server on a loopback address does not answer. `next` starts the tunnel. It is absent when no env file selected the target. |
| `recipe-invalid` | error | Refusal: the recipe is unknown, or its `app.conf` is missing or malformed. For `overview`, also a `version` that `recipes.conf` does not set. |
| `read-failed` | error | Refusal: a call to the cluster failed or gave no valid answer. |

**Output and exit codes:**
- The exit code is 0 when the state was read, also with findings. It is 1 after a refusal.
- With `--output json`, a refusal prints the result with one finding. As text, it prints only a message to standard error. An error in the command line, such as an unknown flag, prints only a message to standard error in both formats.
- Standard output holds only the result. Messages of `kubectl` go to standard error.
- The output never holds the value of a Secret, an environment variable or a log line.
- The text output of `overview` and `app check` shows the same data and findings. A line that holds a non-printable character is printed as a quoted Go string literal. The text output of `app status` shows no findings.

---

## Commands and Arguments

### `netcup-kube bootstrap`

**Purpose:** Install and configure k3s server on the first (management) node.

**Usage:**
```bash
[ENV_VARS...] netcup-kube bootstrap
```

**Interactive Prompts (when TTY detected):**
1. Node IP to advertise (default: auto-detected from routing table)
2. Configure host TLS reverse proxy? (`none`/`caddy`, default: `caddy`)
3. Enable UFW firewall? (default: `true`)
4. Admin source CIDR for k3s API access (default: SSH client IP/32)
5. If `ENABLE_VLAN_NAT=true`:
   - Private vLAN CIDR for NAT
   - Public interface for NAT (default: default route interface)
6. If `EDGE_PROXY=caddy`:
   - Edge upstream (default: `http://127.0.0.1:30080`)
   - Certificate mode (`dns01_wildcard`/`http01`, default: `dns01_wildcard`)
   - If `dns01_wildcard`: Base domain (required)
   - If `http01`: HTTP-01 hostnames (required)
   - ACME email (optional, recommended)

**Non-Interactive Behavior:**
- All prompts return their default value
- No prompts shown
- Missing required values cause script to exit with error

**Steps Performed:**
1. Install base packages (`apt-get install` curl, systemd-timesyncd, etc.)
2. Ensure NTP time sync
3. Disable swap
4. Kernel/sysctl preparation (bridge netfilter, ip_forward)
5. Select nftables iptables backend (if available)
6. Resolve inputs (prompts for missing values on TTY)
7. If `ENABLE_UFW=true`: Enable UFW with safe defaults
8. If `MODE=bootstrap`: Configure NAT gateway (if `ENABLE_VLAN_NAT=true`)
9. Write Traefik NodePort HelmChartConfig manifest
10. Write k3s config (`/etc/rancher/k3s/config.yaml`)
11. Configure HTTP(S) proxy for k3s (if set)
12. Download k3s installer (to `/tmp/install-k3s.sh`)
13. Run k3s installer
14. Post-install checks (wait for k3s to be ready)
15. Wait for Traefik to be ready
16. If `EDGE_PROXY=caddy`: Setup Caddy
17. If `ENABLE_UFW=true`: Apply UFW rules
18. Print summary (node IP, kubeconfig location, Traefik ports, Caddy config, join token location)

**Environment Variables:** See [Environment Variables](#environment-variables) section.

---

### `netcup-kube join`

**Purpose:** Install and configure k3s agent (worker) node.

**Usage:**
```bash
[ENV_VARS...] netcup-kube join
```

**Required Environment Variables:**
- `SERVER_URL` — k3s server API URL (e.g., `https://192.168.1.10:6443`)
- `TOKEN` or `TOKEN_FILE` — Join token from management node

**Behavior:**
- Equivalent to `MODE=join netcup-kube bootstrap`
- Refuses with a nonzero exit, before any change, when `k3s.service` (a K3s server) is enabled or active on the host; when the host is the intended worker and its K3s server is no longer needed, run `systemctl disable --now k3s`, then re-run `join`
- Automatically sets `EDGE_PROXY=none` (unless explicitly overridden)
- Skips Caddy prompts
- Does not configure NAT gateway or write Traefik manifest

**Interactive Prompts (when TTY detected):**
1. Node IP to advertise (default: auto-detected)
2. Enable UFW firewall? (default: `false` for join nodes)

---

### `netcup-kube dns`

**Purpose:** Configure edge TLS via Caddy (DNS-01 wildcard or HTTP-01).

**Usage:**
```bash
netcup-kube dns [options]
```

**Options:**
- `--type <wildcard|edge-http>` — Certificate mode (default: `wildcard`)
- `--domains "host1,host2,host3"` — Comma-separated hostnames (required for `edge-http`; also accepts pipe `|` as separator)
- `--add-domains "host1,host2,host3"` — Add names to the host list of the first site (only for `edge-http`; also accepts pipe `|` as separator, with spaces around it). Refuses `--domains` and `--base-domain`
- `--base-domain <domain>` — Base domain (required for `wildcard`; optional for `edge-http`)
- `--show` — Print currently configured domains and exit
- `--format <human|csv>` — Output format for `--show` (default: `human`)
- `-h`, `--help` — Show help

**Behavior:**
- **Dangerous operation:** Overwrites `/etc/caddy/Caddyfile` and restarts Caddy (`--add-domains` changes only the host list and reloads Caddy)
- Requires TTY confirmation or `CONFIRM=true` environment variable
- **DNS-01 wildcard mode:**
  - Configures Caddy for `example.com, *.example.com`
  - Requires Netcup DNS API credentials (`NETCUP_CUSTOMER_NUMBER`, `NETCUP_DNS_API_KEY`, `NETCUP_DNS_API_PASSWORD`)
  - Writes credentials to `/etc/caddy/netcup.env` (mode 0600)
- **HTTP-01 mode:**
  - Configures Caddy for explicit hostnames only
  - No wildcard support
  - Multiple unrelated domains supported
- **`--add-domains` behavior:**
  - Only works with `edge-http` type
  - Adds each name that is not in the host list of the first site yet. Every other byte of `/etc/caddy/Caddyfile`, the mode and the owner stay
  - Accepts only lowercase DNS names without a port. An empty entry refuses
  - Skips comments and the global options. The next line must be a site label on one line with plain host names, for example `a.example.com, b.example.com {`. Any other form refuses and names the line. A file that is a symbolic link refuses too
  - Checks the new file with `caddy validate` and the variables of `/etc/caddy/netcup.env`. If the check fails, the live file is unchanged
  - Keeps the previous file as `/etc/caddy/Caddyfile.bak` and reloads Caddy. If the reload fails, the previous file is put back. If the live file changed during the failed reload, both files stay and the error names the backup. A reload needs a running Caddy
  - Changes no file when all names are in the list, and reloads Caddy
  - Ignores `EDGE_UPSTREAM`, `ACME_EMAIL`, `CADDY_*` and the other environment settings of the edge proxy
  - With `DRY_RUN=true`, writes nothing in `/etc/caddy`, also with `DRY_RUN_WRITE_FILES=true`, and does not reload Caddy
  - Fails if Caddyfile is in wildcard mode
- **`--show` behavior:**
  - Parses `/etc/caddy/Caddyfile` to extract configured domains
  - Auto-detects mode (wildcard vs edge-http) from Caddyfile content
  - `--format human`: outputs `cert_mode=...` and `domains=...`/`base_domain=...`
  - `--format csv`: outputs comma-separated list of domains
  - Ignores `--type` parameter

**Interactive Prompts (when TTY detected):**
1. Base domain (required for wildcard; optional for edge-http)
2. Confirmation: "This will overwrite /etc/caddy/Caddyfile and restart Caddy" (requires typing `yes`)

`--add-domains` shows only the confirmation "This will change the host list in /etc/caddy/Caddyfile and reload Caddy".

**Non-Interactive Behavior:**
- Requires `CONFIRM=true` to proceed (else exits with error)
- No confirmation prompt shown

**Examples:**
```bash
# DNS-01 wildcard (default)
sudo BASE_DOMAIN=example.com netcup-kube dns

# HTTP-01 for specific hosts
sudo netcup-kube dns --type edge-http --domains "kube.example.com,demo.example.com"

# Add domains to existing HTTP-01 config
sudo netcup-kube dns --type edge-http --add-domains "new.example.com"

# Show current config
sudo netcup-kube dns --show
sudo netcup-kube dns --show --format csv

# Non-interactive
sudo CONFIRM=true BASE_DOMAIN=example.com netcup-kube dns
```

**Migration: `--add-domains` changes only the host list**
- Earlier versions wrote the whole Caddyfile again. The dashboard sign-in, the ACME address, `EDGE_UPSTREAM` and sites added by hand were lost when they were not passed again.
- `remote run` runs the checkout of the server. Update an older checkout with `netcup-kube remote --config <file> git --branch <name> --pull` and `netcup-kube remote --config <file> build` before you use `--add-domains`.
- `--base-domain`, empty entries, invalid names and unusual site labels now refuse.

### Remove an installed Kubernetes Dashboard

The upstream project is archived and gets no security fixes. netcup-kube no longer installs the dashboard, and an update removes nothing from the cluster.

- If `DASH_ENABLE` is true, `bootstrap`, `join` and `dns` print one warning and continue. `dns --help`, `dns --show` and `dns --add-domains` write no new Caddyfile and print no warning. The other `DASH_*` variables have no effect.
- `dns --dash-host` refuses. Name the host in `--domains`.
- `bootstrap` with `CADDY_CERT_MODE=http01` needs `CADDY_HTTP01_HOSTS`. It no longer uses `DASH_HOST` or `kube.<BASE_DOMAIN>` as the default host.

Keep this order. A new Caddyfile has no password for the dashboard, so change Caddy last.

1. Remove the Helm release, the Traefik objects and the namespace. Run these commands where `helm` and `kubectl` reach the cluster. If you installed the recipe with `--namespace`, use that name. Keep the namespace if it holds other workloads.

   ```bash
   helm uninstall kubernetes-dashboard --namespace kubernetes-dashboard
   kubectl delete serverstransport.traefik.io dashboard-insecure --namespace kubernetes-dashboard --ignore-not-found
   kubectl delete ingress kubernetes-dashboard --namespace kubernetes-dashboard --ignore-not-found
   kubectl delete namespace kubernetes-dashboard
   ```

2. Show the cluster role binding `admin-user`. The recipe told the operator to create it.

   ```bash
   kubectl get clusterrolebinding admin-user --output wide
   ```

   Delete it only if its service account is `admin-user` in the namespace of the dashboard, by default `kubernetes-dashboard/admin-user`:

   ```bash
   kubectl delete clusterrolebinding admin-user
   ```

3. Delete the password file on the server. If you set `DASH_AUTH_FILE`, use that path.

   ```bash
   sudo rm -f /etc/caddy/dashboard.basicauth
   ```

4. Remove the host from Caddy on the server. The command writes the whole Caddyfile again, so set `ACME_EMAIL` and `EDGE_UPSTREAM` as before, and add sites from other sources again by hand. In the HTTP-01 mode, if the dashboard host is the only host and the Caddyfile holds no other site, run `sudo systemctl disable --now caddy` instead of the `dns` command.

   ```bash
   sudo netcup-kube dns --show

   # HTTP-01: name every host except the dashboard host
   sudo ACME_EMAIL=ops@example.com netcup-kube dns --type edge-http --domains "app.example.com,demo.example.com"

   # DNS-01 wildcard: the new file has no block for the dashboard host
   sudo ACME_EMAIL=ops@example.com BASE_DOMAIN=example.com netcup-kube dns
   ```

---

### `netcup-kube pair`

**Purpose:** Generate join command for worker nodes and optionally open UFW firewall.

**Usage:**
```bash
netcup-kube pair [options]
```

**Options:**
- `--server-url <url>` — Override server URL (default: auto-detected from node IP)
- `--allow-from <ip-or-cidr>` — Open UFW port 6443 from this source
- `-h`, `--help` — Show help

**Behavior:**
- Reads join token from `/var/lib/rancher/k3s/server/node-token`
- If `--allow-from` is specified:
  - Requires confirmation (TTY prompt or `CONFIRM=true`)
  - Runs `ufw allow from <source> to any port 6443 proto tcp`
  - Runs `ufw reload`
- Prints copy/paste command for worker node

**Output Example:**
```
Join pairing info
-----------------
SERVER_URL=https://192.168.1.10:6443

On the WORKER node, run:

  sudo env SERVER_URL="https://192.168.1.10:6443" TOKEN="K10xxx...xxxxx" ENABLE_UFW=false EDGE_PROXY=none \
    netcup-kube join
```

---

### `netcup-kube help`

**Purpose:** Show usage information.

**Usage:**
```bash
netcup-kube help
netcup-kube -h
netcup-kube --help
```

**Behavior:**
- Prints usage summary with all commands
- Exits with code 0

---

## Environment Variables

### Core Variables

| Variable | Default | Description | Prompted? |
|----------|---------|-------------|-----------|
| `MODE` | `bootstrap` | Operation mode: `bootstrap` (server) or `join` (agent) | No |
| `CHANNEL` | `stable` | k3s release channel | No |
| `K3S_VERSION` | (empty) | Specific k3s version (overrides `CHANNEL`) | No |
| `NODE_IP` | (auto-detected) | Node IP to advertise | Yes (TTY) |
| `NODE_EXTERNAL_IP` | `${NODE_IP}` | External IP (defaults to `NODE_IP` if no `PRIVATE_IFACE`) | No |
| `DRY_RUN` | `false` | Dry-run mode (log commands without executing) | No |
| `DRY_RUN_WRITE_FILES` | `false` | Write files in dry-run mode | No |
| `CONFIRM` | `false` | Auto-confirm dangerous operations (non-TTY requirement) | No |

### k3s Configuration

| Variable | Default | Description | Prompted? |
|----------|---------|-------------|-----------|
| `SERVER_URL` | (empty) | k3s server URL (required for `MODE=join`) | No |
| `TOKEN` | (empty) | Join token (required for `MODE=join`) | No |
| `TOKEN_FILE` | (empty) | Path to file containing join token | No |
| `FLANNEL_BACKEND` | `vxlan` | Flannel backend type | No |
| `SERVICE_CIDR` | `10.43.0.0/16` | Service CIDR | No |
| `CLUSTER_CIDR` | `10.42.0.0/16` | Cluster (pod) CIDR | No |
| `TLS_SANS_EXTRA` | (empty) | Additional TLS SANs for API server cert | No |
| `KUBECONFIG_MODE` | `0640` (sudo) / `0600` (root) | Kubeconfig file permissions | No |
| `KUBECONFIG_GROUP` | (sudo user's group) | Kubeconfig file group | No |
| `FORCE_REINSTALL` | `false` | Force k3s reinstall even if already installed | No |
| `INSTALLER_PATH` | `/tmp/install-k3s.sh` | Path to download k3s installer | No |

### Networking

| Variable | Default | Description | Prompted? |
|----------|---------|-------------|-----------|
| `PRIVATE_IFACE` | (empty) | Private interface (e.g., `eth1` for vLAN) | No |
| `PRIVATE_CIDR` | (empty) | Private vLAN CIDR for NAT (required if `ENABLE_VLAN_NAT=true`) | Yes (if VLAN NAT) |
| `ENABLE_VLAN_NAT` | `false` | Enable NAT gateway for vLAN-only nodes | No |
| `PUBLIC_IFACE` | (auto-detected) | Public interface for NAT | Yes (if VLAN NAT) |
| `PERSIST_NAT_SERVICE` | `true` | Create systemd unit for NAT persistence | No |
| `HTTP_PROXY` | (empty) | HTTP proxy for k3s | No |
| `HTTPS_PROXY` | (empty) | HTTPS proxy for k3s | No |
| `NO_PROXY_EXTRA` | (empty) | Additional no-proxy entries | No |

### UFW Firewall

| Variable | Default | Description | Prompted? |
|----------|---------|-------------|-----------|
| `ENABLE_UFW` | (prompted) | Enable UFW firewall | Yes (TTY) |
| `ADMIN_SRC_CIDR` | (SSH client IP/32) | Admin source CIDR for k3s API (6443) | Yes (if UFW enabled) |

### Caddy Edge Proxy

| Variable | Default | Description | Prompted? |
|----------|---------|-------------|-----------|
| `EDGE_PROXY` | `caddy` (bootstrap) / `none` (join) | Edge proxy type: `none` or `caddy` | Yes (TTY, bootstrap only) |
| `EDGE_UPSTREAM` | `http://127.0.0.1:30080` | Backend for Caddy to proxy to | Yes (if Caddy) |
| `BASE_DOMAIN` | (empty) | Base domain (e.g., `example.com`) | Yes (if Caddy + wildcard) |
| `ACME_EMAIL` | (empty) | Email for ACME/Let's Encrypt (optional) | Yes (if Caddy) |
| `CADDY_CERT_MODE` | `dns01_wildcard` | Caddy cert mode: `dns01_wildcard` or `http01` | Yes (if Caddy) |
| `CADDY_HTTP01_HOSTS` | (empty) | Space-separated hostnames for HTTP-01 mode | Yes (if http01) |
| `NETCUP_CUSTOMER_NUMBER` | (empty) | Netcup customer number (DNS API) | No |
| `NETCUP_DNS_API_KEY` | (empty) | Netcup DNS API key | No |
| `NETCUP_DNS_API_PASSWORD` | (empty) | Netcup DNS API password | No |
| `NETCUP_ENVFILE` | `/etc/caddy/netcup.env` | Path to write Netcup env file (mode 0600) | No |

### Traefik

| Variable | Default | Description | Prompted? |
|----------|---------|-------------|-----------|
| `TRAEFIK_NODEPORT_HTTP` | `30080` | Traefik HTTP NodePort | No |
| `TRAEFIK_NODEPORT_HTTPS` | `30443` | Traefik HTTPS NodePort | No |

---

## TTY vs Non-TTY Behavior

### TTY Detection

The scripts use a multi-stage TTY detection mechanism:

```bash
is_tty() {
  [[ -t 0 && -t 1 ]] && return 0  # stdin and stdout are TTYs
  # Fallback: check /dev/tty availability (for SSH contexts)
  if [[ -e /dev/tty ]] && { exec 3<> /dev/tty; } 2> /dev/null; then
    exec 3>&- 3<&-
    return 0
  fi
  return 1
}
```

**TTY is detected when:**
- Both stdin (fd 0) and stdout (fd 1) are TTYs, OR
- `/dev/tty` exists and can be opened (for SSH forced TTY contexts)

### Prompt Behavior

**Function:** `prompt(question, default)`

**TTY Mode:**
- Shows interactive prompt: `"${question} [${default}]: "`
- Reads input from `/dev/tty` if available, else stdin
- Returns user input or default if empty

**Non-TTY Mode:**
- No prompt shown
- Returns default immediately

**Function:** `prompt_secret(question)`

**TTY Mode:**
- Shows prompt: `"${question} (input hidden): "`
- Reads input with `-s` (silent/hidden) from `/dev/tty` if available
- Prints newline to `/dev/tty` or stderr (not stdout)
- Returns user input

**Non-TTY Mode:**
- Returns empty string immediately

### Conditional Logic Based on TTY

**Example: Edge Proxy Selection**
```bash
if [[ -z "${EDGE_PROXY}" ]]; then
  if [[ "${MODE}" == "join" ]]; then
    EDGE_PROXY="none"
  else
    EDGE_PROXY="$(is_tty && prompt "Configure host TLS reverse proxy now? (none/caddy)" "caddy" || echo "none")"
  fi
fi
```
- **Bootstrap + TTY:** Prompts user (default `caddy`)
- **Bootstrap + Non-TTY:** Sets to `none`
- **Join:** Always sets to `none`

### Summary Table

| Scenario | TTY | Non-TTY |
|----------|-----|---------|
| Missing required value | Prompt (with default) | Use default or exit with error |
| Missing optional value | Prompt (with default) | Use default |
| Secret input | Prompt (hidden) | Return empty string |
| Confirmation gate | Prompt for "yes" | Require `CONFIRM=true` |

---

## Confirmation Gates

Certain operations are considered **dangerous** and require explicit confirmation.

### Dangerous Operations

1. **`dns` command:** Overwrites `/etc/caddy/Caddyfile` and restarts Caddy. With `--add-domains`, it changes only the host list and reloads Caddy
2. **`pair --allow-from`:** Opens UFW firewall port 6443
3. **`app stop`:** Scales the declared workloads of a recipe to 0
4. **`app start`:** Scales the declared workloads of a recipe to the saved number of replicas, or to 1

### Confirmation Mechanism

**Function:** `confirm_dangerous_or_die(message, ok)`

**Behavior:**
- If `DRY_RUN=true`: Logs message and continues (no confirmation needed)
- If TTY detected:
  - Prompts: `"${message} (type 'yes' to continue) [no]: "`
  - User must type exactly `yes` to proceed
  - Any other input (or empty) causes script to exit with error: "Aborted."
- If no TTY:
  - Checks `CONFIRM` environment variable
  - If `CONFIRM=true`: Proceeds without prompting
  - If `CONFIRM` is unset or not `true`: Exits with error: "Non-interactive run requires CONFIRM=true. Refusing: ${message}"

### Examples

**TTY Mode:**
```bash
$ sudo netcup-kube dns --type edge-http --domains "example.com"
Will configure edge TLS via Caddy:
  - cert mode: http01
  - hosts: example.com

This will overwrite /etc/caddy/Caddyfile and restart Caddy (type 'yes' to continue) [no]: yes
# Proceeds...
```

**Non-TTY Mode (success):**
```bash
$ sudo CONFIRM=true BASE_DOMAIN=example.com netcup-kube dns
# Proceeds without prompting
```

**Non-TTY Mode (failure):**
```bash
$ sudo BASE_DOMAIN=example.com netcup-kube dns
# Exits with: ERROR: Non-interactive run requires CONFIRM=true. Refusing: This will overwrite /etc/caddy/Caddyfile and restart Caddy
```

---

## Exit Codes

All scripts follow standard Unix exit code conventions:

| Exit Code | Meaning | Examples |
|-----------|---------|----------|
| `0` | Success | Command completed successfully |
| `1` | General error | Missing required argument, validation failure, command execution failure |
| `1` | Permission denied | Not running as root when required (`require_root`) |
| `1` | User abort | User typed anything other than `yes` at confirmation prompt |
| `1` | Non-interactive abort | `CONFIRM=true` not set for dangerous operation in non-TTY mode |
| (any non-zero) | Pipeline failure | Any command in a pipeline fails (due to `set -euo pipefail`) |

**Note:** Scripts use `set -euo pipefail`, so:
- Any command failure exits immediately with that command's exit code
- Undefined variable access exits with code 1
- Pipeline failures propagate (exit with first failing command's code)

---

## Compatibility Matrix

This section defines what **must remain identical** vs. what **may change** in the Go implementation.

### Must Remain Identical (Breaking Changes)

These elements define the public CLI contract and **must not change** without a major version bump:

1. **Command Names and Hierarchy**
   - `netcup-kube bootstrap|join|dns|pair|help`
   - `netcup-kube install <recipe>`
   - `netcup-kube remote provision|git|run`
   - `netcup-kube ssh tunnel start|stop|status`

2. **Required Arguments**
   - `netcup-kube install` requires `<recipe>` positional argument
   - `netcup-kube dns --type edge-http` requires `--domains` (unless `--add-domains`)
   - `netcup-kube join` requires `SERVER_URL` and `TOKEN`/`TOKEN_FILE` env vars

3. **Flag Names and Formats**
   - All current flags (e.g., `--type`, `--domains`, `--host`, `--user`, `--branch`, etc.)
   - Both `--flag value` and `--flag=value` formats must be supported
   - Short flags where defined (e.g., `-h` for `--help`)

4. **Environment Variable Names**
   - All documented environment variables must be supported
   - Default values must remain the same (or improve, never regress)

5. **Exit Codes**
   - `0` for success
   - Non-zero for any error
   - `CONFIRM=true` requirement for dangerous non-TTY operations

6. **Confirmation Gates**
   - `dns` command must require confirmation (TTY prompt or `CONFIRM=true`)
   - `pair --allow-from` must require confirmation

7. **Output Format for Machine-Readable Commands**
   - `netcup-kube dns --show --format csv` output format
   - `netcup-kube pair` output format (parseable by scripts)

8. **File Paths and Locations**
   - `/etc/rancher/k3s/k3s.yaml` for kubeconfig
   - `/etc/rancher/k3s/config.yaml` for k3s config
   - `/etc/caddy/Caddyfile` for Caddy config
   - `/var/lib/rancher/k3s/server/node-token` for join token
   - `config/netcup-kube.env` for local config (relative to repo root)
   - `config/k3s.yaml` for the default local kubeconfig (relative to repo root)

9. **Behavior Contracts**
   - TTY detection mechanism (stdin/stdout or `/dev/tty`)
   - Non-TTY mode returns defaults without prompting
   - `DRY_RUN=true` logs commands without executing. A recipe without a preview refuses it
   - `netcup-kube remote run` forces TTY by default (unless `--no-tty`)
   - `netcup-kube install` fixes one cluster target per run and refuses when it cannot resolve it

### May Change (Non-Breaking Enhancements)

These elements **may be improved** in the Go implementation without breaking compatibility:

1. **Help Text Formatting**
   - Help text wording and layout may be improved for clarity
   - Additional examples may be added

2. **Error Messages**
   - Error messages may be improved for clarity
   - Additional context may be added to error messages
   - Error message wording may change (as long as exit codes remain correct)

3. **Logging Output**
   - Log formatting may be improved (e.g., structured logging)
   - Timestamp format may change (as long as it's still ISO 8601 compatible)
   - Additional log messages may be added (not removed)

4. **Performance**
   - Execution speed may be improved
   - Resource usage may be optimized

5. **Internal Implementation**
   - Internal code structure and algorithms may change
   - Dependencies may change (as long as user-facing behavior is identical)

6. **Default Values (Improvements Only)**
   - Defaults may be improved (e.g., smarter auto-detection)
   - Defaults must not regress (e.g., don't change `EDGE_PROXY` default from `caddy` to `none` for bootstrap)

7. **Validation**
   - Additional input validation may be added
   - Validation error messages may be improved
   - Must not reject previously valid inputs

8. **Additional Flags (Opt-in)**
   - New optional flags may be added (e.g., `--verbose`, `--json-output`)
   - Must not change behavior of existing commands when new flags are not used

9. **Additional Commands (Opt-in)**
   - New subcommands may be added (e.g., `netcup-kube status`, `netcup-kube upgrade`)
   - Existing commands must continue to work unchanged

10. **Prompt Defaults (Improvements Only)**
    - Prompt default values may be improved (e.g., smarter auto-detection)
    - Prompts must still appear in TTY mode for the same inputs
    - Non-TTY behavior must remain the same (return defaults)

### Version Compatibility Strategy

**Phase 1 (Go Implementation):**
- Goal: 100% compatible with bash implementation
- Users should be able to replace bash scripts with Go binary and see identical behavior
- Any deviation is considered a bug

**Future Phases:**
- Breaking changes require major version bump (e.g., 1.x → 2.x)
- Deprecation warnings for at least one minor version before removal
- Clear migration guide for any breaking changes

---

## Testing Compatibility

To validate compatibility between bash and Go implementations:

1. **Smoke Tests**
   - Run `make test` (existing integration tests)
   - All commands must execute without error in `DRY_RUN=true` mode, except `install` of a recipe without a preview, which must refuse

2. **Environment Variable Tests**
   - Test all environment variables individually
   - Verify defaults match specification

3. **TTY/Non-TTY Tests**
   - Test both TTY and non-TTY modes for all commands
   - Verify prompts appear in TTY mode
   - Verify defaults are used in non-TTY mode

4. **Confirmation Gate Tests**
   - Test dangerous operations with and without `CONFIRM=true`
   - Verify TTY confirmation prompts work correctly

5. **Flag Parsing Tests**
   - Test both `--flag value` and `--flag=value` formats
   - Test flag ordering (before and after positional args)
   - Test `--` separator for `netcup-kube remote run`

6. **Exit Code Tests**
   - Verify exit code `0` on success
   - Verify non-zero exit codes on various error conditions

7. **Output Format Tests**
   - Verify `dns --show --format csv` output format
   - Verify `pair` output format is parseable

---

## Notes for Go Implementation

1. **TTY Detection**
   - Go: use `golang.org/x/term.IsTerminal(int(os.Stdin.Fd()))` and similar for stdout
   - Fallback: try opening `/dev/tty` directly for SSH contexts

2. **Prompting**
   - Go: use `bufio.Reader` to read from `/dev/tty` when available, stdin otherwise
   - For secrets: use `golang.org/x/term.ReadPassword()`

3. **Bool Normalization**
   - Accept: `1`, `true`, `yes`, `y`, `on` (case-insensitive) → `true`
   - Reject: anything else → `false`

4. **CIDR Validation**
   - Use `net.ParseCIDR()` for strict validation
   - Current bash implementation uses loose regex: `^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[1-2][0-9]|3[0-2])$`

5. **Command Execution**
   - For `DRY_RUN=true`: log commands with proper shell escaping (like bash `printf '%q'`)

6. **Error Handling**
   - Prefer `die(message)` pattern that prints to stderr and exits with code 1
   - Preserve `set -euo pipefail` semantics: fail fast on any error

7. **File Writing**
   - Respect `DRY_RUN` and `DRY_RUN_WRITE_FILES` environment variables
   - Use `os.MkdirAll()` for directory creation
   - Set permissions atomically when creating files

8. **SSH Integration**
   - `netcup-kube remote`: May use `os/exec` to shell out to `ssh`/`scp` commands
   - `netcup-kube-tunnel`: Use SSH ControlMaster via `ssh` command (or native Go SSH library)

---

## Summary

This CLI contract specification documents the current behavior of the `netcup-kube` bash implementation. The Go implementation (Phase 1) must maintain 100% compatibility with this specification to ensure a seamless migration path for existing users.

Key compatibility requirements:
- ✅ Identical command names, flags, and arguments
- ✅ Identical environment variables and defaults
- ✅ Identical TTY vs non-TTY behavior
- ✅ Identical confirmation gates and `CONFIRM=true` requirements
- ✅ Identical exit codes
- ✅ Identical file paths and output formats
- ❌ Internal implementation may change
- ❌ Error messages may be improved
- ❌ Performance may be improved
- ❌ New opt-in features may be added

Any deviation from this specification in the Go implementation should be considered a bug and fixed to match the bash behavior.
