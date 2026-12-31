# Agents

This repository ships with opinionated guidance for AI agents and copilots working on netcup-kube. The goal is to keep scripts reliable, secure, and testable.

Core principles
- Never run destructive commands without explicit confirmation.
- Prefer idempotent operations and dry-run modes.
- Validate assumptions with checks (e.g., command existence, OS version).
- Keep user prompts minimal; support non-interactive execution.
- To operate a cluster, follow the [netcup-kube skill](.claude/skills/netcup-kube/SKILL.md): it maps each task to a command and says which commands need an approval.

Agents

1) Provisioning Agent
- Purpose: Prepare a fresh Netcup Debian 13 host from root credentials, create sudo user, set up SSH keys, and clone the repo.
- Primary files: cmd/netcup-kube/remote.go, internal/remote/*, scripts/modules/system.sh
- Start prompt:
  - Ensure passwordless SSH for root or instruct user to run ssh-copy-id.
  - Install sudo, git, curl; create sudo user with authorized_keys.
  - Clone repo to /home/<user>/netcup-kube.

2) Cluster Bootstrap Agent
- Purpose: Install k3s, force Traefik NodePort, and optionally configure Caddy.
- Primary files: scripts/main.sh, scripts/modules/k3s.sh, scripts/modules/caddy.sh
- Start prompt:
  - Require root; prepare kernel/sysctl, disable swap, ensure nftables backend.
  - Resolve inputs; prompt on TTY only; otherwise use env defaults.
  - Enforce Traefik NodePort manifest before/alongside k3s.

3) Security Agent
- Purpose: Minimal, explicit firewalling and secrets handling.
- Primary files: scripts/modules/ufw.sh, scripts/modules/caddy.sh
- Start prompt:
  - If UFW enabled, default deny except required ports.
  - Do not expose 6443 unless ADMIN_SRC_CIDR is provided.

4) NAT Agent
- Purpose: Provide outbound NAT for vLAN-only nodes via a persistent unit.
- Primary files: scripts/modules/nat.sh
- Start prompt:
  - Require PRIVATE_CIDR and PUBLIC_IFACE when ENABLE_VLAN_NAT=true.
  - Install /usr/local/sbin/vlan-nat-apply and a oneshot systemd unit.

5) Docs & Release Agent
- Purpose: Keep docs current, enforce formatting and lint in CI, and prepare changelogs.
- Primary files: README.md, AGENTS.md, .github/workflows/ci.yml, Makefile
- Start prompt:
  - Ensure `make check` passes; update docs for behavior changes.

Conventions
- Shell: bash, set -euo pipefail, use `run` wrapper for DRY_RUN.
- Files: use `write_file <path> <mode> <content>` to avoid partial writes.
- Kubernetes: use `kctl()` with KUBECONFIG pointing to k3s default.

Kubectl access (SSH tunnel)
- Many setups keep the k3s API server (port 6443) private. In that case, `kubectl` from your laptop typically talks to `https://localhost:6443` and requires an SSH tunnel.
- Start/stop/check the tunnel with:
  - `netcup-kube ssh tunnel start`
  - `netcup-kube ssh tunnel status`
  - `netcup-kube ssh tunnel stop`
- Tunnel configuration is read from `config/netcup-kube.env` (or `--env-file`), using:
  - `MGMT_HOST`, `MGMT_USER` (or explicit `TUNNEL_HOST`, `TUNNEL_USER`)
  - `TUNNEL_LOCAL_PORT` (default 6443)
  - `TUNNEL_REMOTE_HOST` (default 127.0.0.1)
  - `TUNNEL_REMOTE_PORT` (default 6443)
- Workflow: start tunnel → verify `kubectl cluster-info` works → run `netcup-kube install ...` recipes.

Cluster target selection
- Before a cluster operation, confirm the target: `netcup-kube target inspect --env-file <deployment.env> --output json` (add `--check` for a bounded `/version` read). Keep the `fingerprint` and confirm it later with `netcup-kube target verify --env-file <deployment.env> --fingerprint <value>`.
- An explicit `--env-file` is the only selection; ambient `KUBECONFIG`, `NETCUP_KUBE_CONTEXT`, `MGMT_*`, `TUNNEL_*` and similar target settings do not fill it in.
- Without `--env-file`, ambient `NETCUP_KUBE_CONTEXT` applies only when the kubeconfig also comes from ambient `KUBECONFIG`; it never selects a context in a `--kubeconfig` file. `--context` with ambient `KUBECONFIG` is allowed.
- The `target` commands are read-only. They never fetch a kubeconfig, start a tunnel or change files. Only the `target`, `app` and `overview` commands accept `--kubeconfig`/`--context`. Contract: `docs/cli-contract.md` ("`netcup-kube target`").
- `netcup-kube install <recipe> --env-file <deployment.env>` fixes the same target for the whole run. `install` never fetches a kubeconfig and never starts a tunnel. Run `scp <user>@<host>:/etc/rancher/k3s/k3s.yaml <file>` and `netcup-kube ssh tunnel start --env-file <deployment.env>` first.
- `netcup-kube remote` selects its server with `--config <deployment.env>` or `--host <host>`. Its `--env-file` only uploads a file and refuses without one of them.
- A recipe script that is started directly follows `KUBECONFIG` only (default `/etc/rancher/k3s/k3s.yaml`).

Installed recipes
- For `cloudroom`, `g-way` and `market-signals`, use `netcup-kube app status|check|stop|start|shell <recipe>` and `netcup-kube app secret <recipe> <name>`. These commands replace raw `kubectl` calls for these tasks.
- `stop` and `start` need a confirmation on a terminal, or `CONFIRM=true` without one. Preview them with `--dry-run`.
- `scripts/recipes/<recipe>/app.conf` declares the workloads, the shell container and the password names. When a recipe changes one of these names, change its `app.conf` in the same commit. `TestAppConfMatchesRecipe` compares them. The optional field `version` names the key in `scripts/recipes/recipes.conf` that holds the pinned version, and `netcup-kube overview` reads it. The optional field `checks` maps the name of an Ingress to the path that must answer, and `netcup-kube app check` reads it. Contract: `docs/cli-contract.md` ("`netcup-kube app`").

Recipe authoring ("add a recipe for installing X")

When someone asks to "add an install recipe", the expected change is:

1) Add the recipe folder + installer
- Create `scripts/recipes/<recipe-name>/install.sh` (executable)
- Optional: `scripts/recipes/<recipe-name>/values.yaml` and/or `README.md`
- A new version or image in `scripts/recipes/recipes.conf` needs a source comment or an exception comment directly above it: [docs/dependency-updates.md](docs/dependency-updates.md#add-a-version-to-recipesconf)
- Script conventions:
  - Start with `#!/usr/bin/env bash` + `set -euo pipefail`
  - Source helpers:
    - `source "${SCRIPTS_DIR}/lib/common.sh"`
    - `source "${SCRIPTS_DIR}/recipes/lib.sh"`
  - With this line, the recipe refuses `--dry-run`. If its dry run writes nothing to the cluster, for install and uninstall, declare the preview on the same line: `RECIPE_HAS_DRY_RUN=true source "${SCRIPTS_DIR}/recipes/lib.sh"`. Then add the recipe to the preview lists in `docs/cli-contract.md` and `.claude/skills/netcup-kube/SKILL.md`. Add a test that proves both cases.
  - Implement `usage()` and support `-h|--help`
  - Support both `--flag value` and `--flag=value` where reasonable
  - For destructive actions (uninstall, overwriting configs), gate with `recipe_confirm_or_die` and allow `CONFIRM=true` for non-TTY
  - Be idempotent (`helm upgrade --install`, `kubectl apply -f -`, `--ignore-not-found=true`)
  - Do not print secrets; avoid passing secrets via CLI args when possible

2) Update documentation and recipe inventory
- Add the recipe to `scripts/recipes/README.md` (human-facing list)
- Add the recipe to `docs/cli-contract.md` under "Available Recipes" (contract/spec)
- If the recipe adds new env vars or common flags, mention them in the recipe's README

3) Validate
- At minimum: `bash -n scripts/recipes/<recipe-name>/install.sh`
- Prefer: `make check` (shfmt + shellcheck) and `make test` (DRY_RUN container smoke)
