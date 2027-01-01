# Recipe Infrastructure

This directory contains installation recipes for Kubernetes applications. They use Helm charts or own manifests.

## Configuration Management

All Helm chart versions, container images, and default settings are centrally managed in `recipes.conf`.

### Updating Configuration

1. Edit `scripts/recipes/recipes.conf`
2. Update the relevant variable(s). A new version or image needs a source comment or an exception comment directly above it: [docs/dependency-updates.md](../../docs/dependency-updates.md#add-a-version-to-recipesconf)
3. Test the installation
4. Commit the change

### Configuration Variables

- **Chart Versions**: `CHART_VERSION_*` - Helm chart versions (check artifacthub.io)
- **Images**: `IMAGE_*` - Full image references, for example `IMAGE_GHA_RUNNER`
- **Namespaces**: `NAMESPACE_*` - Default namespaces for each recipe
- **Storage**: `DEFAULT_STORAGE_*` - Default PV sizes per service (override with the storage flag of the recipe)

### Overriding Defaults

Override the defaults with the flags of the recipe. `netcup-kube install <recipe> --help` lists the flags and any environment alternatives.

```bash
# Use custom storage size
netcup-kube install redis --storage 20Gi

# Use custom namespace
netcup-kube install kube-prometheus-stack --namespace my-monitoring

# Combine overrides
netcup-kube install postgres --namespace prod-db --storage 50Gi
```

## Available Recipes

- **kube-prometheus-stack**: Grafana + Prometheus + Alertmanager monitoring stack (update and way back: [kube-prometheus-stack/README.md](kube-prometheus-stack/README.md))
- **redis**: Redis with Prometheus metrics
- **postgres**: One PostgreSQL server with the official image and Prometheus metrics (see [postgres/README.md](postgres/README.md))
- **argo-cd**: GitOps continuous delivery
- **sealed-secrets**: Encrypted secrets management
- **g-way** (alias: `llm-proxy`): Install g-way from its Helm chart (Secret-backed config; uses the server of the recipe `postgres` by default; `--enable-redis` adds two own Redis servers; see [llm-proxy/README.md](llm-proxy/README.md))
- **market-signals**: Market Signals with a database and daily backups (access through a separate Tailscale pod, no `--host`; see [market-signals/README.md](market-signals/README.md))
- **metoro**: Metoro eBPF monitoring (exporter + node-agent) and in-cluster OTLP collector
- **openclaw**: OpenClaw agent with mandatory kernel-level network monitoring
- **gha-runners**: Self-hosted GitHub Actions runners for one repository (Actions Runner Controller in scale set mode, optional kubernetes container mode where the workflow picks the job image, image pre-pull, optional `--block-private-egress`, which blocks private networks, the nodes and the Kubernetes API for job containers, token from `--token-file` or `GITHUB_PAT`; fixed namespaces `arc-systems` and `arc-runners`, no `--namespace` or `--host`)
- **cloudroom**: Self-hosted Cloudroom Core with Claude Code for one trusted user (access through a Tailscale sidecar, no `--host`; see [cloudroom/README.md](cloudroom/README.md))
- **claude-pod**: One pod with Claude Code Remote Control servers for one Claude login (one namespace for each login, options as flags only, no `--host`; see [claude-pod/README.md](claude-pod/README.md))
- **stalwart**: Stalwart server for mail, calendars and contacts (`--node`, `--backup-node` and `--host` are required, or set `STALWART_NODE`, `STALWART_BACKUP_NODE` and `STALWART_HOST`; opens the ports 25, 465 and 993 on the node; copies encrypted backups to the backup node; see [stalwart/README.md](stalwart/README.md))
- **watch**: cluster-watch, which counts for Prometheus which workload talks to which target, and the DNS queries (no `--host`; see [watch/README.md](watch/README.md))
- **cluster-backup**: Encrypted copies of the K3s snapshots, the server token and the settings of K3s and Caddy on a second node (`--node`, `--backup-node` and `--recipient-cert` are required; fixed namespace `cluster-backup`, no `--namespace` or `--host`; see [cluster-backup/README.md](cluster-backup/README.md))

## Usage

Install recipes using the dispatcher:

```bash
# Install locally (with KUBECONFIG set)
netcup-kube install kube-prometheus-stack

# Install remotely
netcup-kube remote --host kube.example.com install kube-prometheus-stack

# With custom options
netcup-kube install redis --storage 20Gi
netcup-kube install kube-prometheus-stack --namespace my-monitoring
```

## Operate an Installed Recipe

`cloudroom`, `g-way` and `market-signals` have a data file `app.conf`. It declares the default namespace, the Deployments, the shell container and the passwords of the recipe. The optional field `version` names the key in `recipes.conf` that holds the pinned version, and `netcup-kube overview` reads it. The optional field `checks` maps the name of an Ingress to the path that must answer, and `netcup-kube app check` reads it. The `app` commands use the file:

```bash
netcup-kube app status g-way
netcup-kube app check g-way     # shows problems of the pods, the events and the public addresses
netcup-kube app stop g-way      # keeps the databases and saves the number of replicas
netcup-kube app start g-way
netcup-kube app shell cloudroom
netcup-kube app secret market-signals login   # copies to the clipboard (macOS)
```

The `app.conf` of `g-way` describes the default release name `llm-proxy`. The fields and the rules are in [docs/cli-contract.md](../../docs/cli-contract.md#5-netcup-kube-app).

## Recipe Structure

Each recipe follows a consistent pattern:

```
recipe-name/
├── install.sh        # Main installation script
├── values.yaml       # Helm values (optional)
├── *.yaml            # Additional manifests (optional)
├── app.conf          # Data for the app and overview commands (optional)
└── README.md         # Recipe-specific docs (optional)
```

All recipes:
- Source `scripts/lib/common.sh` for shared functions
- Source `scripts/recipes/recipes.conf` for configuration management
- Follow consistent argument parsing (`--namespace`, `--host`, etc.; exceptions: `gha-runners` and `cluster-backup` use fixed namespaces and reject `--namespace` and `--host`, `cloudroom`, `market-signals`, `claude-pod` and `watch` reject `--host`)
- Provide clear output with connection instructions

