# cloudroom recipe

Runs a self-hosted [Cloudroom](https://github.com/davidondrej/cloudroom) Core with Claude Code in one pod. A Tailscale sidecar serves Core over HTTPS on your tailnet. The recipe creates no Service, Ingress or public endpoint.

## Prerequisites

- In the Tailscale admin console, under DNS, turn on MagicDNS and HTTPS certificates. Without them, the sidecar has no HTTPS address.
- Create a Tailscale auth key. Do not make it ephemeral, because Tailscale removes an ephemeral machine after it goes offline.
- The GHCR package `ghcr.io/mfittko/cloudroom` must be public. The recipe adds no image pull secret.

## Install

```bash
netcup-kube install cloudroom --ts-authkey-file ~/cloudroom-authkey
```

The installer prints the next steps: get the tailnet URL, sign in to Claude Code, read the token and connect the desktop app. It never prints the token or the auth key.

| Option | Environment | Default | Effect |
|---|---|---|---|
| `--ts-authkey-file <path>` | `TS_AUTHKEY` | none | Tailscale auth key. Required on the first install. On a rerun, it replaces the stored key. |
| `--node <name>` | `CLOUDROOM_NODE` | the scheduler chooses | Node for the pod. |
| `--storage <size>` | `STORAGE` | `20Gi` | Size of a new PVC. An existing PVC keeps its size. |
| `--namespace <name>` | | `cloudroom` | Namespace to install into. |

Flags take precedence over the environment.

The commands in this README use the default namespace. If you installed with `--namespace`, replace `cloudroom` after each `kubectl -n`, and pass the same `--namespace` to every later `netcup-kube install cloudroom` command, including `--uninstall`.

Set `CLOUDROOM_NODE` in `config/netcup-kube.env`, so that reruns keep the node selection. The CLI reads this file only when you run the command from the repository root. From any other directory, pass `--env-file <path>`. Otherwise the install ignores the setting without a warning. The volume ties the pod to its first node. The installer refuses a node that does not exist, and a node that differs from the node of the existing PVC. To move the pod, migrate the data of the PVC to the new node first.

A rerun is safe. It keeps the token, the PVC and the sign-ins. After an interrupted install, run the same command again.

A rerun replaces the pod and interrupts running agents if the node selection, an image or the pod template of the recipe changed since the last install. Omitting an earlier `--node` value also changes the node selection.

The sidecar uses the auth key only while it has no valid login. It reads a replaced key when it starts:

```bash
kubectl -n cloudroom rollout restart deployment/cloudroom
```

This restart interrupts running agents.

## Limits

- All agents share one pod and one account with Core. Each agent can read the Core token, the Claude Code sign-in and the files of the other agents. Use this install for one trusted user.
- The NetworkPolicy blocks egress to private, link-local and CGNAT addresses, and to the node addresses as of the last install. Rerun the install after you add a node or the address of a node changes. Until then, agents can reach a new public node address. Agents cannot open sites that the cluster itself hosts, because these sites use the node addresses.
- The sidecar runs in userspace mode. It serves Core on port 443 and forwards every other port of its tailnet address to the same port on `127.0.0.1` in the pod. A port that an agent opens, for example for a development server, is therefore reachable from the tailnet without the Core token. The default tailnet policy allows all ports. Replace that rule in the tailnet policy, so that your devices can reach only TCP port 443 of this machine.
- The `local-path` storage class does not enforce the PVC size. Agents can fill the disk of the node. Core pauses agents below 2 GB of free space.
- The desktop app can install its own Claude Code version in the agent home (`~/.local/bin/claude`). Core prefers that version to the version in the image, and an image upgrade does not change it.

## Backup

The history directory contains all conversations. This script stops Core, copies the history to `cloudroom-history.tgz` in the current directory and starts Core again. Run the whole block. The script stops at the first error, and it replaces an earlier archive only after the new copy passes the integrity check.

```bash
bash << 'BACKUP'
set -eu
archive="$(mktemp ./cloudroom-history.tgz.XXXXXX)"
trap 'rm -f "${archive}"; kubectl -n cloudroom delete pod cloudroom-backup --ignore-not-found' EXIT

kubectl -n cloudroom scale deployment/cloudroom --replicas=0
kubectl -n cloudroom wait --for=delete pod -l app=cloudroom --timeout=120s

image="$(kubectl -n cloudroom get deployment cloudroom -o jsonpath='{.spec.template.spec.containers[0].image}')"
kubectl -n cloudroom apply -f - << EOF
apiVersion: v1
kind: Pod
metadata:
  name: cloudroom-backup
spec:
  automountServiceAccountToken: false
  restartPolicy: Never
  securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 1000, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: backup
      image: "${image}"
      command: [sleep, "3600"]
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}}
      volumeMounts:
        - {name: data, mountPath: /history, subPath: history, readOnly: true}
  volumes:
    - name: data
      persistentVolumeClaim: {claimName: cloudroom}
EOF
kubectl -n cloudroom wait --for=condition=Ready pod/cloudroom-backup --timeout=120s
kubectl -n cloudroom exec cloudroom-backup -- tar -cz -C /history . > "${archive}"
gzip -t < "${archive}"
mv -f "${archive}" cloudroom-history.tgz

kubectl -n cloudroom scale deployment/cloudroom --replicas=1
BACKUP
```

After an error, Core can stay stopped. Fix the cause and run the block again. To start Core without a backup, first check that no Core pod is left, then scale the deployment to 1:

```bash
kubectl -n cloudroom get pods -l app=cloudroom
kubectl -n cloudroom scale deployment/cloudroom --replicas=1
```

## Upgrade

The image and its digest change in two pull requests, because the digest exists only after the publish.

1. Change the pins in `Dockerfile.cloudroom`: `CORE_VERSION`, both SHA-256 values and `CLAUDE_CODE_VERSION`. Use the Claude Code version that `core/install/update.py` of the new Core release names. Merge the pull request. The CI on `main` then publishes the image.
2. Read the new digest, and check that the output lists `linux/amd64` and `linux/arm64`:

   ```bash
   docker buildx imagetools inspect ghcr.io/mfittko/cloudroom:claude
   ```

3. Set the digest in `IMAGE_CLOUDROOM` in `scripts/recipes/recipes.conf`, and merge this second pull request.
4. Wait until the agents are idle, and make a [backup](#backup). The upgrade replaces the pod and interrupts running agents.
5. Run `netcup-kube install cloudroom` again, and upgrade the desktop app at the same time. The app and Core must stay compatible.

To upgrade the sidecar, change the tag and the digest in `IMAGE_TAILSCALE` and run the install again.

## Uninstall

```bash
netcup-kube install cloudroom --uninstall
```

Without a TTY, set `CONFIRM=true`. The PVC, the Secrets and the namespace stay, and a new install uses them again. The command prints how to delete them. Remove the machine in the Tailscale admin console yourself. After you remove the machine, supply a new auth key on the next install, because the removal invalidates the login state on the kept volume and the kept auth key can be used or expired.
