---
name: netcup-kube
description: Operate a netcup-kube cluster with its CLI. Use for a task on a k3s cluster, node, recipe, tunnel or Caddy host list of this repository, and before any raw kubectl command.
---

# Operate a cluster with netcup-kube

Start each session with `netcup-kube overview --output json` and a [target selection](#select-the-target). It shows the nodes, the installed recipes, the pods that are not ready and the CronJobs. Each finding has a stable `code`, and most findings have a `next` command that reads more or fixes the problem.

Then find the task in the table and run its command. `netcup-kube --help` and `--help` after a command show the options. The [CLI contract](../../../docs/cli-contract.md) holds the full rules.

| Task | Command | Approval |
|---|---|---|
| Show the state of the whole cluster | `netcup-kube overview` | no |
| Show the selected cluster and its fingerprint | `netcup-kube target inspect` | no |
| Confirm that the target is still the same | `netcup-kube target verify --fingerprint <value>` | no |
| Check the configuration values | `netcup-kube validate` | no |
| Show the replicas of an installed recipe | `netcup-kube app status <recipe>` | no |
| Find the problems of an installed recipe: pods, restarts, warning events and public addresses | `netcup-kube app check <recipe>` | no |
| Scale a recipe to 0 and save its replicas | `netcup-kube app stop <recipe>` | yes |
| Restore the saved replicas | `netcup-kube app start <recipe>` | yes |
| Open a shell in a recipe | `netcup-kube app shell <recipe>` | for each change in the shell |
| Copy a password to the clipboard (macOS), without printing it | `netcup-kube app secret <recipe> <name>` | no |
| Install, update or uninstall a recipe | `netcup-kube install <recipe>` | yes |
| Open a shell on the management node | `netcup-kube ssh` | for each change in the shell |
| Start the tunnel to the API server | `netcup-kube ssh tunnel start` (default action of `netcup-kube ssh tunnel`) | no |
| Check the tunnel | `netcup-kube ssh tunnel status` | no |
| Stop the tunnel | `netcup-kube ssh tunnel stop` | no |
| Install the k3s server on this host | `netcup-kube bootstrap` | yes |
| Join this host as a worker | `netcup-kube join` | yes |
| Print the join command, which contains the join token | `netcup-kube pair` | do not run it; the operator runs it in their own terminal |
| Also open port 6443 in the firewall for a source | `netcup-kube pair --allow-from <ip-or-cidr>` | yes, and do not run it; the operator runs it in their own terminal |
| Show the host list of the first Caddy site | `netcup-kube dns --show` | no |
| Change the Caddy configuration | `netcup-kube dns` | yes |
| Prepare a new server | `netcup-kube remote provision` | yes |
| Change the checkout on the server | `netcup-kube remote git` | yes |
| Upload a new CLI to the server | `netcup-kube remote build` | yes |
| Upload a new CLI and test it in dry-run mode | `netcup-kube remote smoke` | yes |
| Run `bootstrap`, `join`, `pair`, `dns`, `install` or `ssh` on the server | `netcup-kube remote run -- <command>` | as for that command; yes with `--branch`, `--ref` or `--pull`, which first change the checkout on the server |
| Run a recipe on the server | `netcup-kube remote install <recipe>` | yes |

The recipes call `netcup-kube recipe-internal` themselves. Do not run `netcup-kube recipe-internal llm-proxy-secret`, `netcup-kube recipe-internal gha-runners-credentials` or `netcup-kube recipe-internal gha-runners-uninstall`.

To find which workload talks to which target, query the metrics `watch_*` in Prometheus. The recipe `watch` creates them, and its [README](../../../scripts/recipes/watch/README.md) describes the metrics, the labels and the limits.

## Select the target

- `netcup-kube target`, `netcup-kube app` and `netcup-kube overview` accept `--env-file`, `--kubeconfig` and `--context`. An env file must set `KUBECONFIG`, unless you also pass `--kubeconfig`. Always pass a selection, because a call without one uses defaults.
- `install` accepts only `--env-file`.
- For `netcup-kube app`, `--namespace <name>` selects another copy of a recipe.
- `netcup-kube remote` selects the server with `--config <deployment.env>` or `--host <host>`.
- `ssh` and `ssh tunnel` select the server with `--host <host>` or `--env-file <deployment.env>`. `--host` wins. A `MGMT_*` or `TUNNEL_*` variable that is set in the environment wins over the same variable in the env file. Unset these variables before you use `--env-file`.

## Get an approval

- Reading commands need no approval. Every change of the cluster, a server, Caddy or DNS needs an approval of the operator before you run it. Name the target and the effect when you ask.
- `CONFIRM=true` only answers the prompt of a command. It is no approval. Set it only after the operator approved that command.
- Many changing commands, for example `bootstrap` and `install`, start without a prompt.
- `--dry-run` is a preview for `app stop` and `app start`. For `install`, it is a preview only for the recipes `claude-pod`, `cloudroom`, `cluster-backup`, `gha-runners`, `gway`, `market-signals`, `stalwart` and `watch`. Other recipes refuse it and change nothing. For their options, pass `--help` as the first option of the recipe.
- `remote install` and `remote run -- install` run the recipes of the checkout on the server. In a checkout from before this refusal, the other recipes change the cluster with `--dry-run`. Update the checkout first.
- `bootstrap`, `join` and `dns` still write files with `--dry-run` when `DRY_RUN_WRITE_FILES=true`. That call needs an approval as well.
- `remote run` passes `--dry-run` to the server only after `--`. The other `remote` commands ignore it, except `remote install`.
- Do not repeat a join token or a password in an answer, a file or a commit.
- The recipe `cluster-backup` needs a key pair. The operator creates it and keeps the private key. Ask only for the file with the certificate, and never read or request the private key.
- The option `--api-config` of the recipe `gway` replaces the allowed paths and models for all projects. Follow its [guide](../../../scripts/recipes/gway/README.md#change-the-allowed-paths-and-models).

## Use raw kubectl

Use raw `kubectl` only for the `next` command of a finding, or for a task without a command in the table. For such a task, name the missing command to the operator, for example "`netcup-kube` has no command for logs". Pass `--kubeconfig` and `--context` explicitly. The approval rules above apply.
