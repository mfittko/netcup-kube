# netcup-kube
Bootstrap a production-ready k3s cluster on a Netcup Debian 13 server.

Features
- k3s server bootstrap/join
- Traefik forced to NodePort (30080/30443) via HelmChartConfig
- Optional edge TLS via Caddy (wildcard dns-01 using Netcup CCP DNS API, or http-01)
- Optional Kubernetes Dashboard via Helm with Traefik Ingress and optional Caddy Basic Auth
- Optional UFW setup with safe defaults
- Advanced: Optional NAT gateway for private vLAN worker nodes (opt-in via `ENABLE_VLAN_NAT=true`)

Project layout
- `bin/netcup-kube` – Go CLI binary (entrypoint)
- `scripts/main.sh` – orchestrator and defaults
- `scripts/lib/*.sh` – shared helpers
- `scripts/modules/*.sh` – logical units (system, k3s, traefik, nat, dashboard, caddy, helm)
- `cmd/netcup-kube/` – Go CLI source code
- `internal/` – Go internal packages

Building
- Build the CLI: `make build` (requires Go 1.26+)
- This creates `bin/netcup-kube` binary (not committed to repository)
- The CLI delegates to shell scripts in `scripts/` for all operations

Container image (`netcup-claw`)
- Canonical image reference: `ghcr.io/mfittko/netcup-claw`
- Published by GitHub Actions workflow: `.github/workflows/publish-netcup-claw.yml`
- Tags:
  - `latest` on `main`
  - Semver tags on `v*` pushes (for example `v1.2.3`, `v1.2`)
  - Immutable short-SHA tags (`sha-<shortsha>`)

Container image (`cluster-watch`)
- Canonical image reference: `ghcr.io/mfittko/cluster-watch` (amd64 and arm64)
- Published by GitHub Actions workflow: `.github/workflows/publish-cluster-watch.yml`
- Tags:
  - `latest` on `main`
  - Semver tags on `v*` pushes (for example `v1.2.3`, `v1.2`)
  - Immutable short-SHA tags (`sha-<shortsha>`)

Container image (`cloudroom`)
- Contents: [Cloudroom](https://github.com/davidondrej/cloudroom) Core (commands `room-cli` and `cloudroom`), Claude Code, `gh` and `bun`, at the versions pinned in `Dockerfile.cloudroom`, and the Debian packages `lsof`, `unzip` and `zip`
- Canonical image reference: `ghcr.io/mfittko/cloudroom` (amd64 and arm64)
- Published by GitHub Actions workflow: `.github/workflows/publish-cloudroom.yml`, after the image test in CI passes
- Agent: the build argument `HARNESS` selects it. The default and only supported value is `claude`.
- Tags (each tag names the agent):
  - `claude` on `main`
  - `claude-<version>` on `v*` pushes (for example `claude-1.2.3` for `v1.2.3`)
  - `claude-sha-<shortsha>` on both
- Test the image locally: `tests/integration/cloudroom-image.sh` (requires Docker 26+)

Remote bootstrap from Netcup root credentials
- Use the Go CLI subcommand: `./bin/netcup-kube remote`
- Examples:
  - `./bin/netcup-kube remote --host <host-or-ip> provision`
  - `./bin/netcup-kube remote --host <host-or-ip> build`
  - `./bin/netcup-kube remote --host <host-or-ip> run bootstrap`

Remote update + CLI build
- Update the remote repo to the latest branch/ref:
  - `./bin/netcup-kube remote --host <host-or-ip> --user <name> git --branch main --pull`
- Build the Go CLI for the remote host and upload it into the repo (`~/netcup-kube/bin/netcup-kube`):
  - `./bin/netcup-kube remote --host <host-or-ip> --user <name> build`
- Run a safe live smoke test on the management node (non-destructive, uses `DRY_RUN=true`):
  - `./bin/netcup-kube remote --host <host-or-ip> --user <name> smoke`

Quick start (on the target Debian 13 server)
1) Copy the repo (or just `bin/netcup-kube` + `scripts/` folder) to the server
2) Run: `sudo ./bin/netcup-kube bootstrap`
   - On a TTY, the script prompts for missing values (e.g., BASE_DOMAIN, Netcup DNS creds if dns-01)
3) To join another node: set MODE=join, provide `SERVER_URL` and `TOKEN` or `TOKEN_FILE` and run the same command.

Commands
- `bootstrap`: install/configure k3s server + Traefik NodePort, optionally Caddy + Dashboard
- `join`: install/configure a k3s **agent** (worker)
  - Defaults on join nodes: `EDGE_PROXY=none`, `DASH_ENABLE=false` (no prompts) unless explicitly set
- `pair`: print a copy/paste worker join command (and optionally open UFW 6443 from a source IP/CIDR)
  - Run on the management node after bootstrap: `sudo ./bin/netcup-kube pair`
  - Optional: `sudo ./bin/netcup-kube pair --allow-from <worker-ip-or-cidr>`
- `dns`: configure edge TLS via Caddy (default DNS-01 wildcard via Netcup DNS API)
  - DNS-01 wildcard (default): `sudo BASE_DOMAIN=example.com ./bin/netcup-kube dns`
  - HTTP-01 explicit hosts (can span multiple base domains): `sudo ./bin/netcup-kube dns --type edge-http --domains "abc.com,abc.org"`
  - Optional dashboard host in HTTP-01 mode: `sudo ./bin/netcup-kube dns --type edge-http --domains "abc.com,abc.org" --dash-host "kube.abc.com"`
  - Safety: this overwrites `/etc/caddy/Caddyfile` and restarts Caddy (requires TTY confirmation or `CONFIRM=true`)
  - Add hosts to an HTTP-01 setup: `sudo ./bin/netcup-kube dns --type edge-http --add-domains "new.example.com"`. This changes only the host list of the first site and reloads Caddy (same confirmation).
- `app`: stop, start, inspect, check and enter an installed recipe, or copy one of its passwords. See [docs/cli-contract.md](docs/cli-contract.md#5-netcup-kube-app).
- `overview`: show the state of the whole cluster and the next command for each problem. See [docs/cli-contract.md](docs/cli-contract.md#6-netcup-kube-overview).

Cluster target inspection
- `netcup-kube target inspect [--env-file <file>] [--kubeconfig <file>] [--context <name>] [-o|--output text|json] [--check]` prints the cluster target that netcup-kube resolves and its `sha256:` fingerprint.
- `netcup-kube target verify [selection flags] --fingerprint sha256:<hex>` exits 0 only when the resolved target matches.
- An explicit `--env-file` is the only deployment configuration. Ambient `KUBECONFIG`, `NETCUP_KUBE_CONTEXT`, `KUBE_TRANSPORT`, `DEFAULT_USER`, `MGMT_*`, `TUNNEL_*`, `EDGE_*`, `CADDY_*`, `HELM_KUBE*` and `HELM_NAMESPACE` do not fill it in.
- Without a selector the legacy defaults apply (`./config/netcup-kube.env`, else the checkout's file; then its `KUBECONFIG`, `/etc/rancher/k3s/k3s.yaml` or `config/k3s.yaml`). The `target` commands never copy a kubeconfig from the server; copy it yourself, for example `scp ops@<host>:/etc/rancher/k3s/k3s.yaml config/k3s.yaml`.
- Only the `target`, `app` and `overview` commands accept `--kubeconfig` and `--context`. `install` selects with `--env-file`. See [docs/cli-contract.md](docs/cli-contract.md).

Manage a second cluster
1) Create a directory outside the checkout, and copy the kubeconfig of the second server:
   ```bash
   mkdir -p ~/.config/netcup-kube/b
   scp ops@b.example.com:/etc/rancher/k3s/k3s.yaml ~/.config/netcup-kube/b/kubeconfig.yaml
   chmod 600 ~/.config/netcup-kube/b/kubeconfig.yaml
   ```
2) Give the cluster its own local tunnel port. The k3s cluster and context names are `default`:
   ```bash
   kubectl --kubeconfig ~/.config/netcup-kube/b/kubeconfig.yaml config set-cluster default --server https://127.0.0.1:16443
   ```
3) Create `~/.config/netcup-kube/b/b.env`. `KUBECONFIG` is relative to the directory of this file:
   ```bash
   KUBECONFIG=kubeconfig.yaml
   MGMT_HOST=b.example.com
   MGMT_USER=ops
   TUNNEL_LOCAL_PORT=16443
   ```
4) Start the tunnel, check the target and install. `ssh tunnel` prefers `MGMT_*` and `TUNNEL_*` variables of your shell over the file, so unset them first:
   ```bash
   ./bin/netcup-kube ssh tunnel start --env-file ~/.config/netcup-kube/b/b.env
   ./bin/netcup-kube target inspect --env-file ~/.config/netcup-kube/b/b.env --check
   ./bin/netcup-kube install redis --env-file ~/.config/netcup-kube/b/b.env
   ```
5) For commands on the second server, use `remote --config`: `./bin/netcup-kube remote --config ~/.config/netcup-kube/b/b.env install argo-cd --host cd.example.com`

`install` no longer copies a kubeconfig and no longer starts a tunnel, also for the default cluster. Run these commands yourself:
- Missing kubeconfig: `scp ops@<host>:/etc/rancher/k3s/k3s.yaml config/k3s.yaml`
- Closed tunnel: `./bin/netcup-kube ssh tunnel start`, for a second cluster with `--env-file <file>`

Limits
- Two deployments need different local tunnel ports and different CAs. `install` refuses `KUBE_TRANSPORT=ssh`.
- The selection protects against mistakes. Recipe code that sets its own kubeconfig can bypass it.
- `netcup-claw` has no target selection.

Serve a recipe host through Caddy
- `install <recipe> --host <fqdn>` creates the Ingress and no longer changes Caddy. The same applies to `--admin-host` of `llm-proxy`. The recipe prints the command to run next, for example:
  ```bash
  ./bin/netcup-kube install argo-cd --env-file ~/.config/netcup-kube/b/b.env --host cd.example.com
  ./bin/netcup-kube remote --config ~/.config/netcup-kube/b/b.env run -- dns --type edge-http --add-domains cd.example.com
  ```
- `remote install` runs the recipe on the server. If that server has `/etc/caddy/Caddyfile` and the recipe gets no explicit env file there, the recipe prints a `sudo ... dns` command. Run that command on the server.
- The printed `dns` command changes only the host list of the first site in the Caddyfile and reloads Caddy. Update the checkout on the server first. An older checkout rewrites the whole file: [docs/cli-contract.md](docs/cli-contract.md#netcup-kube-dns).
- No step is needed when a wildcard certificate already covers the host. The command refuses in that mode.
- Without a TTY, write `CONFIRM=true` to a file and pass it after `run`: `remote --config <deployment.env> run --no-tty --env-file <file> -- dns ...`. `--config` selects the server. `run --env-file` uploads settings for the command. A local `CONFIRM=true` does not reach the server.

How an update reaches the cluster
1) Renovate opens a draft pull request for a new version, for example of a chart in `scripts/recipes/recipes.conf`. Some updates wait in the issue "Dependency Dashboard" until the operator ticks them.
2) The operator reads the release notes, checks CI, marks the draft as ready for review and approves the pull request.
3) The operator merges it. Renovate never merges, and the cluster still runs the old version.
4) The operator updates the checkout. If the README of the recipe has a section "Upgrade" or "Update", the operator follows it first, because some recipes need a backup before the update. Then the operator runs the recipe again with the options of the first install: `./bin/netcup-kube install <recipe> --env-file <deployment.env>`. This step changes the cluster.

Setup, schedule and security updates: [docs/dependency-updates.md](docs/dependency-updates.md)

Contributing: install recipes
- Install recipes live under `scripts/recipes/<name>/` and are dispatched via `netcup-kube install <name>`.
- When adding a new recipe, follow the checklist in `AGENTS.md` and update both:
  - `scripts/recipes/README.md` (human-facing list)
  - `docs/cli-contract.md` (CLI contract/spec)

Environment variables (selected)
- MODE=bootstrap|join (default bootstrap)
- CHANNEL=stable (or set K3S_VERSION)
- KUBECONFIG_MODE=0600|0640 (defaults to 0640 when running via sudo; otherwise 0600)
- KUBECONFIG_GROUP=ops (defaults to sudo user's primary group; used for k3s write-kubeconfig-group)
- SERVER_URL, TOKEN, TOKEN_FILE (required for `MODE=join`)
- EDGE_PROXY=none|caddy, BASE_DOMAIN=example.com, ACME_EMAIL=user@example.com
- CADDY_CERT_MODE=dns01_wildcard|http01 (default dns01_wildcard)
- CADDY_HTTP01_HOSTS="kube.example.com demo.example.com" (optional; used for HTTP-01 mode)
- NETCUP_CUSTOMER_NUMBER, NETCUP_DNS_API_KEY, NETCUP_DNS_API_PASSWORD (dns-01)
- DASH_ENABLE=true|false (default prompts if EDGE_PROXY=caddy)
- DASH_AUTH_REGEN=true (optional; force regenerating dashboard basic auth hash)
- CONFIRM=true (required for non-interactive runs of commands that would overwrite configs / open firewall rules)

Advanced: vLAN NAT Gateway (optional)
- For advanced setups with private vLAN worker nodes that need NAT to reach the internet:
  - ENABLE_VLAN_NAT=true (enables NAT gateway configuration)
  - PRIVATE_CIDR (required when ENABLE_VLAN_NAT=true, e.g., "10.10.0.0/24")
  - PRIVATE_IFACE (optional, private network interface)
  - PUBLIC_IFACE (required when ENABLE_VLAN_NAT=true, e.g., "eth0")
  - Creates a persistent systemd unit with helper at `/usr/local/sbin/vlan-nat-apply`
- Note: NAT gateway is **opt-in only** and not required for typical single-server or multi-server deployments.


Testing
- Lint/format: `make check` (shfmt + shellcheck)
- Integration smoke (Docker, Debian 13/13-slim fallback trixie-slim): `make test`
  - Requires Docker locally; runs scripts in DRY_RUN mode inside the container to verify bootstrap/join flows wire up.
