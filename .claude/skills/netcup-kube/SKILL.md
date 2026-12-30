---
name: netcup-kube
description: Operate a netcup-kube cluster with its CLI. Use for a task on a k3s cluster, node, recipe, tunnel or Caddy host list of this repository, and before any raw kubectl command.
---

# Operate a cluster with netcup-kube

Find the task in the table and run its command. `netcup-kube --help` and `--help` after a command show the options. The [CLI contract](../../../docs/cli-contract.md) holds the full rules.

| Task | Command | Approval |
|---|---|---|
| Show the selected cluster and its fingerprint | `netcup-kube target inspect` | no |
| Confirm that the target is still the same | `netcup-kube target verify --fingerprint <value>` | no |
| Check the configuration values | `netcup-kube validate` | no |
| Show the replicas of an installed recipe | `netcup-kube app status <recipe>` | no |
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
| Print the join command, which contains the join token | `netcup-kube pair` | no |
| Also open port 6443 in the firewall for a source | `netcup-kube pair --allow-from <ip-or-cidr>` | yes |
| Show the host list of the first Caddy site | `netcup-kube dns --show` | no |
| Change the Caddy configuration | `netcup-kube dns` | yes |
| Prepare a new server | `netcup-kube remote provision` | yes |
| Change the checkout on the server | `netcup-kube remote git` | yes |
| Upload a new CLI to the server | `netcup-kube remote build` | yes |
| Upload a new CLI and test it in dry-run mode | `netcup-kube remote smoke` | yes |
| Run a command on the server | `netcup-kube remote run -- <command>` | as for that command |
| Run a recipe on the server | `netcup-kube remote install <recipe>` | yes |

The recipes call `netcup-kube recipe-internal` themselves. Do not run `netcup-kube recipe-internal llm-proxy-secret`, `netcup-kube recipe-internal gha-runners-credentials` or `netcup-kube recipe-internal gha-runners-uninstall`.

## Select the target

- `netcup-kube target` and `netcup-kube app` accept `--env-file`, `--kubeconfig` and `--context`. An env file must set `KUBECONFIG`, unless you also pass `--kubeconfig`. Always pass a selection, because a call without one uses defaults.
- `netcup-kube install` accepts only `--env-file`.
- For `netcup-kube app`, `--namespace <name>` selects another copy of a recipe.
- `netcup-kube remote` selects the server with `--config <deployment.env>` or `--host <host>`.

## Get an approval

- Reading commands need no approval. Every change of the cluster, a server, Caddy or DNS needs an approval of the operator before you run it. Name the target and the effect when you ask.
- `CONFIRM=true` only answers the prompt of a command. It is no approval. Set it only after the operator approved that command.
- Many changing commands, for example `netcup-kube bootstrap` and `netcup-kube install`, start without a prompt.
- `--dry-run` is a preview for `app stop`, `app start`, `bootstrap`, `join`, `dns` and `pair --allow-from`. For `install`, it is a preview only for the recipes `cloudroom`, `g-way`, `gha-runners` and `market-signals`. Other recipes can change the cluster with it.
- `netcup-kube remote run` passes `--dry-run` to the server only after `--`. The other `remote` commands ignore it, except `remote install`.
- Do not repeat a join token or a password in an answer, a file or a commit.

## Use raw kubectl

Use raw `kubectl` only for a task without a command in the table. Name the missing command to the operator, for example "`netcup-kube` has no command for logs". Pass `--kubeconfig` and `--context` explicitly. The approval rules above apply.
