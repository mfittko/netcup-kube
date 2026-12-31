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
| | `CLOUDROOM_REMOTE_CONTROL_DIR` | no server | Folder in the pod for [Remote Control](#remote-control). |

Flags take precedence over the environment.

The commands in this README use the default namespace. If you installed with `--namespace`, replace `cloudroom` after each `kubectl -n`, and pass the same `--namespace` to every later `netcup-kube install cloudroom` command, including `--uninstall`.

If you use `CLOUDROOM_NODE` or `CLOUDROOM_REMOTE_CONTROL_DIR`, set it in `config/netcup-kube.env`, so that reruns keep the node selection and the Remote Control folder. The CLI reads this file only when you run the command from the repository root. From any other directory, pass `--env-file <path>`. Otherwise the install ignores these settings without a warning. This file must also set `KUBECONFIG`, relative to its own directory. The volume ties the pod to its first node. The installer refuses a node that does not exist, and a node that differs from the node of the existing PVC. To move the pod, migrate the data of the PVC to the new node first.

A rerun is safe. It keeps the token, the PVC and the sign-ins. After an interrupted install, run the same command again.

A rerun replaces the pod and interrupts running agents if the node selection, the Remote Control folder, an image or the pod template of the recipe changed since the last install. Omitting an earlier `--node` value also changes the node selection. Omitting an earlier `CLOUDROOM_REMOTE_CONTROL_DIR` value also turns the Remote Control server off.

The sidecar uses the auth key only while it has no valid login. It reads a replaced key when it starts:

```bash
kubectl -n cloudroom rollout restart deployment/cloudroom
```

This restart interrupts running agents.

## GitHub sign-in

This sign-in is optional. Agents need it to use `gh` and to push commits. Use a separate bot account, and invite it only to the repositories and project boards that the agents need.

1. Create a personal access token (classic) for the bot account. The bot needs a token of this type with these scopes:

   | Scope | Purpose |
   |---|---|
   | `repo` | Read and push code, and work with issues and pull requests. |
   | `read:org` | `gh auth login` names it as a minimum scope. |
   | `project` | Read and change project boards. |

   The scope `workflow` is optional and was not tested. Add it only if agents must change files in `.github/workflows`.

2. Sign in to `gh` with the token from the clipboard. The command uses `pbpaste`, which is a macOS command. First put this line into the terminal, but do not run it. Then copy the token and press Enter in the terminal. If you copy the line after the token, the line replaces the token in the clipboard. The token goes to `gh` through standard input, so it does not enter the shell history or a command argument.

   ```bash
   [ -n "$(pbpaste)" ] && pbpaste | kubectl -n cloudroom exec -i deployment/cloudroom -c cloudroom -- gh auth login --with-token
   ```

   If the clipboard is empty, nothing happens. If the output contains `HTTP 401: Bad credentials`, GitHub rejected the clipboard text. Put the line into the terminal again, copy the token again and press Enter. A successful sign-in prints nothing. Check that the output of this command names the bot account:

   ```bash
   kubectl -n cloudroom exec deployment/cloudroom -c cloudroom -- gh auth status
   ```

3. Let git use this sign-in for GitHub over HTTPS:

   ```bash
   kubectl -n cloudroom exec deployment/cloudroom -c cloudroom -- gh auth setup-git
   ```

4. Set the name and email for the commits. Replace both placeholders:

   ```bash
   kubectl -n cloudroom exec deployment/cloudroom -c cloudroom -- git config --global user.name '<bot name>'
   kubectl -n cloudroom exec deployment/cloudroom -c cloudroom -- git config --global user.email '<bot email>'
   ```

The commands run as the agent account. `gh` stores the token in `~/.config/gh/hosts.yml`. The git setup, the name and the email are in `~/.gitconfig`. The home directory `/home/cloudroom-agent` is on the PVC, like the Claude Code sign-in, so these files stay when the pod is replaced.

## Remote Control

This option is off by default. It starts a [Claude Code Remote Control](https://code.claude.com/docs/en/remote-control) server in one folder of the pod, so that you can work with Claude Code in the pod from the Claude app on a phone. The server has the name `cloudroom` and allows 3 sessions at the same time.

First sign in to Claude Code, as the installer describes. The folder must exist in the pod, for example as a clone in `/code`. Do not use the home directory, because Claude Code does not save its trust. Replace `/code/my-project` with your folder in these steps:

1. Give the two confirmations in an interactive run in the folder:

   ```bash
   kubectl -n cloudroom exec -it deployment/cloudroom -c cloudroom -- sh -c 'cd /code/my-project && PATH="$HOME/.local/bin:$PATH" && claude && claude remote-control'
   ```

   The command and the server use the same Claude Code version: the one in `~/.local/bin` if it exists, else the version in the image.

   Claude Code asks whether you trust the folder. Confirm, then enter `/exit`. The second command asks whether to enable Remote Control. Confirm. If Claude Code asks for the spawn mode for the project, choose `same-dir`. Claude Code saves this answer, and the limits below assume that the sessions share the folder. Wait until the server runs, then press Ctrl+C. Claude Code stores both confirmations on the PVC, so they stay when the pod is replaced. A different folder needs its own trust confirmation.

2. Set the folder in `config/netcup-kube.env`, so that reruns keep it. The path must be absolute and contain only letters, digits, `.`, `_`, `-` and `/`.

   ```bash
   CLOUDROOM_REMOTE_CONTROL_DIR=/code/my-project
   ```

3. Wait until the agents are idle, because the change replaces the pod. Then run `netcup-kube install cloudroom` from the repository root. Run every later install from there too, or pass `--env-file <path>`. An install without the variable replaces the pod and turns the server off without a warning.

The server starts together with Core. After each exit, it starts again 30 seconds later. An error of the server does not stop Core and does not fail the install. Read its errors in the container log:

```bash
kubectl -n cloudroom logs deployment/cloudroom -c cloudroom
```

`Workspace not trusted` means that the trust confirmation for the folder is missing. Repeat step 1.

To turn the option off, remove the line from `config/netcup-kube.env` and run the install again. This also replaces the pod.

Remote Control has these limits:

- The sessions go through Anthropic and are not limited to the tailnet. Everybody with access to your Claude account can control them.
- The sessions share the folder, the GitHub sign-in, the memory limit and the files with the Cloudroom threads. The server runs without the variable `CLOUDROOM_TOKEN`, but an agent can still read the Core token.
- A pod replacement ends running work.
- If the sessions and the Cloudroom threads together exceed the memory limit of 4 GiB, Kubernetes can restart the whole container, including Core.
- Core can stop a detached background process of a session if the process uses CPU for 15 minutes while no Cloudroom thread works.

## Mac access

Mac access is a feature of the Cloudroom desktop app. It lets cloud agents run commands on a paired computer with `room-cli mac run`. Set it to "Off". Web previews work with Mac access off.

Desktop app 217.0.0 hides this control when it uses a self-hosted Core without a Cloudroom account. The level after the setup can be "Full". To turn Mac access off, run this command on the paired computer:

```bash
echo '{"level":"off"}' > ~/.gui-cloudroom/cloudroom-mac-access.json
```

The change takes effect in about one minute and needs no restart. Then check the connection from the pod. Run this command while the computer is awake and the desktop app runs. It can take up to 85 seconds:

```bash
kubectl -n cloudroom exec deployment/cloudroom -c cloudroom -- room-cli mac status
```

The output must contain `"connected":false`. If the output contains `"connected":true`, wait one minute and repeat the check. If the value stays, write the file again. The command reports the connection and does not show the level. An offline or sleeping computer gives the same value, so this result alone does not prove that Mac access is off.

## Limits

- All agents share one pod and one account with Core. Each agent can read the Core token, the Claude Code sign-in and the files of the other agents. Use this install for one trusted user.
- Each agent can read the GitHub token of the bot and use all its permissions. Give the bot account and the token only the access that the agents need.
- If Mac access is on, cloud agents can run commands on the paired computer. Keep [Mac access](#mac-access) off.
- The NetworkPolicy blocks egress to private, link-local and CGNAT addresses, and to the node addresses as of the last install. Rerun the install after you add a node or the address of a node changes. Until then, agents can reach a new public node address. Agents cannot open sites that the cluster itself hosts, because these sites use the node addresses.
- The sidecar runs in userspace mode. It serves Core on port 443 and forwards every other port of its tailnet address to the same port on `127.0.0.1` in the pod. A port that an agent opens, for example for a development server, is therefore reachable from the tailnet without the Core token. The default tailnet policy allows all ports. Replace that rule in the tailnet policy, so that your devices can reach only TCP port 443 of this machine.
- The `local-path` storage class does not enforce the PVC size. Agents can fill the disk of the node. Core pauses agents below 2 GB of free space.
- The desktop app can install its own Claude Code version in the agent home (`~/.local/bin/claude`). Core and the [Remote Control](#remote-control) server prefer that version to the version in the image, and an image upgrade does not change it.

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

1. Review the pull request with the new pins in `Dockerfile.cloudroom`. If it is a draft, mark it as ready for review, because GitHub does not merge a draft. Then merge it. The CI on `main` then publishes the image. See [Weekly pin update](#weekly-pin-update) and [Manual pin change](#manual-pin-change).
2. Read the new digest, and check that the output lists `linux/amd64` and `linux/arm64`:

   ```bash
   docker buildx imagetools inspect ghcr.io/mfittko/cloudroom:claude
   ```

3. Set the digest in `IMAGE_CLOUDROOM` in `scripts/recipes/recipes.conf`, and merge this second pull request.
4. Wait until the agents are idle, and make a [backup](#backup). The upgrade replaces the pod and interrupts running agents.
5. Run `netcup-kube install cloudroom` again, and upgrade the desktop app at the same time. The app and Core must stay compatible.

To upgrade the sidecar, change the tag and the digest in `IMAGE_TAILSCALE` and run the install again.

### Weekly pin update

The workflow [`update-cloudroom.yml`](../../../.github/workflows/update-cloudroom.yml) runs every Monday at 05:23 UTC. If a pin changes, it creates or updates one draft pull request from the branch `chore/update-cloudroom`. Each run that finds new pins overwrites all commits on this branch. If a manual pin change replaces an open weekly pull request, close that pull request yourself.

The workflow needs one repository setting: under Settings, Actions, General, turn on "Allow GitHub Actions to create and approve pull requests".

To start the workflow manually, run this command. GitHub turns off the schedule after 60 days without activity in the repository. In that case, first run `gh workflow enable update-cloudroom.yml`.

```bash
gh workflow run update-cloudroom.yml
```

| Component | Selected version |
|---|---|
| Core, `gh` | The highest stable release that is at least 7 days old. |
| Claude Code | The version that `core/install/update.py` of the selected Core release names. |
| `bun` | The version in the `packageManager` value of dev-loops on `main`. It can be lower than the current pin. |
| Base image | The current digest of the same tag. |

Core, Claude Code and `gh` never change to a lower version.

CI does not start on this pull request until you select "Approve workflows to run". After each update of the pull request, approve the run again. The summary of the `cloudroom-image` job shows the number of high and critical vulnerabilities in the amd64 image. Findings do not fail the job. An error of the scanner does. On `main`, it blocks the publish until you rerun the job.

These checks cannot prove that a release is harmless:

- A checksum proves only that the file matches the release page. Upstream publishes no build attestation for the Core files.
- The scan finds only known vulnerabilities. It does not detect malicious code.
- The minimum age gives others time to find a bad release. It counts from the publish date of the release, so it does not detect a file that upstream replaced later. It does not apply to `bun` and the base image.

Your review of the upstream changes is the main protection, together with the minimum age. The pull request links the comparisons for Core and `gh`.

### Manual pin change

For an urgent fix, do not wait for the minimum age. Change the pins in `Dockerfile.cloudroom` in your own pull request:

- Core: `CORE_VERSION` and both `core_sha256` values.
- Claude Code: `CLAUDE_CODE_VERSION`. Use the version that `core/install/update.py` of the new Core release names.
- `gh`: `GH_VERSION` and both `gh_sha256` values.
- `bun`: `BUN_VERSION`. Use the version in the `packageManager` value of dev-loops.
- Base image: the digest in `NODE_IMAGE`, and the Node.js version in the comment above it.

## Uninstall

```bash
netcup-kube install cloudroom --uninstall
```

Without a TTY, set `CONFIRM=true`. The PVC, the Secrets and the namespace stay, and a new install uses them again. The command prints how to delete them. Remove the machine in the Tailscale admin console yourself. After you remove the machine, supply a new auth key on the next install, because the removal invalidates the login state on the kept volume and the kept auth key can be used or expired.
