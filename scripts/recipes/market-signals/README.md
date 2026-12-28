# market-signals recipe

Runs a copy of [Market Signals](https://github.com/mfittko/market-signals): one pod with the app, one volume for the database and one volume for the backups. A separate Tailscale pod serves the console over HTTPS on your tailnet. The recipe creates no Ingress and no public endpoint.

The recipe loads the base files from GitHub at the same commit as the image. The rules of the app are in [platform/deploy/README.md](https://github.com/mfittko/market-signals/blob/main/platform/deploy/README.md) of Market Signals.

## Prerequisites

- An amd64 node, and a default storage class with block storage for one node, for example `local-path` of k3s.
- `git`, `curl`, `openssl` and `kubectl` on the computer that runs the install, and access to GitHub and `ghcr.io`.
- In the Tailscale admin console, under DNS, turn on MagicDNS and HTTPS certificates.
- Create a Tailscale auth key. Do not make it ephemeral, because Tailscale removes an ephemeral machine after it goes offline.

## Install

```bash
netcup-kube install market-signals --ts-authkey-file ~/market-signals-authkey
```

| Option | Default | Effect |
|---|---|---|
| `--ts-authkey-file <path>` | none | Tailscale auth key, or set `TS_AUTHKEY`. Required on the first install. On a rerun, it replaces the stored key and restarts the Tailscale pod. |
| `--version <commit>` | `MARKET_SIGNALS_VERSION` in `recipes.conf` | Full commit of the base files and the image, for this run only. |
| `--node <name>` | the scheduler chooses | Node for the pod of the copy. |
| `--namespace <name>` | `market-signals` | Namespace to install into, and the machine name in the tailnet. |

Repeat `--node` and `--namespace` on each run. A run without the earlier `--node` changes the pod template and restarts the copy. The database volume ties the pod to its first node, and the installer refuses another node.

The commands in this README use the default namespace. For another one, replace `market-signals` after each `kubectl -n`.

A rerun is safe. It keeps the login, the tokens and all volumes. After an interrupted install, run the same command again. If the message then asks for `--version`, use the version of the interrupted install.

`DRY_RUN=true` reads the cluster, GitHub and the registry, and changes nothing in the cluster.

## Login

The installer prints the address. The login name is `owner`. This command prints `<name>:<password>`:

```bash
kubectl -n market-signals get secret market-signals -o jsonpath='{.data.MS_LOGIN}' | base64 -d
```

Enter the key of the model provider on the Settings page. When Tailscale is down, use `kubectl -n market-signals port-forward service/market-signals 3100:3000` and open `http://127.0.0.1:3100`.

If the machine gets another name in the tailnet, run the install again. Each run reads the name from the Tailscale pod.

## Update

Set the new commit in `MARKET_SIGNALS_VERSION`, or pass it with `--version`, and run the install again. The copy is offline for a short time.

Before the first change, the installer checks that the image exists and that the new version follows the running one. Then it makes a backup and prints its folder. Write down this folder, because the way back needs it.

If the new version does not get ready, the copy stays offline until you act. The message names the previous version and the next step.

Each successful backup deletes backups that are older than seven days. Each start of the copy makes a backup, and then one follows every 24 hours. For a later way back, [copy the backup to another place](https://github.com/mfittko/market-signals/blob/main/platform/deploy/README.md#copy-the-backups-to-another-place) in time. The backups are on the same cluster as the database, and they hold the provider keys as plain text.

## Way back

An older version starts on a newer database without a warning, but it does not know the newer tables. The installer therefore refuses an older version while a copy is deployed. The way back restores the backup that the update made. It loses every change since that backup. Use the same steps to restore any other backup. If you do not know the folder of the backup, list the folders before the uninstall with `kubectl -n market-signals exec deployment/market-signals -c api -- ls /backup`.

1. Run `netcup-kube install market-signals --uninstall`. This replaces step 2 of [Restore a copy in a cluster](https://github.com/mfittko/market-signals/blob/main/platform/deploy/README.md#restore-a-copy-in-a-cluster).
2. Download [restore.yaml](https://github.com/mfittko/market-signals/blob/main/platform/deploy/restore.yaml) of Market Signals into a local folder, which is `<folder>` in the linked steps. Then follow the other steps there up to step 4.
3. Run `netcup-kube install market-signals --version <commit>` with the version that made the backup. This replaces step 5 there.

If the new image never started, the database is unchanged. Then skip step 2 and install the previous version.

## Access

- Tailscale forwards each port without a serve rule to the loopback address of its own pod. The api of Market Signals trusts callers from its loopback address and gives them the model key. Tailscale therefore runs in its own pod, where no process listens on loopback. Never add it to the pod of the copy.
- The NetworkPolicy lets only the Tailscale pod reach the copy, and only on port 3000. It does not limit outgoing connections.
- The app has no limit for login attempts. Everyone whom the tailnet policy allows to reach this machine can try to log in.

## Uninstall

```bash
netcup-kube install market-signals --uninstall
```

Without a TTY, set `CONFIRM=true`. The volumes, both Secrets and the namespace stay. The output names the deployed version, the command that installs it again, and the commands that delete the data in the cluster of the run. The next install needs `--version`, because the version of the database is then unknown. It makes no backup before the change.

Remove the machine in the Tailscale admin console yourself. After that, supply a new auth key on the next install, because the removal invalidates the login state on the kept volume.
