# claude-pod recipe

Runs Claude Code Remote Control servers in one pod, so that you can work from the Claude app without a running computer. The pod starts one server for each repository. The recipe creates no Service, Ingress or Secret.

The image is `ghcr.io/mfittko/dev-loops-pod`. The [README of the image](https://github.com/mfittko/dev-loops/blob/main/docker/pod/README.md) describes its content, the volume and the start.

## Install

```bash
netcup-kube install claude-pod --env-file <deployment.env>
```

`--env-file` selects the cluster. Pass the same file to every later `netcup-kube install claude-pod` command.

| Option | Default | Effect |
|---|---|---|
| `--namespace <name>` | `claude-pod` | Namespace to install into. |
| `--node <name>` | the scheduler chooses | Node for the pod. The volume ties the pod to its first node. |
| `--storage <size>` | `20Gi` | Size of a new PVC. An existing PVC keeps its size. |

The options have no environment alternative. One install serves one Claude login. For a second login, install into a second namespace:

```bash
netcup-kube install claude-pod --env-file <deployment.env> --namespace <second namespace>
```

The `kubectl` commands in this README use the default namespace. If you installed with `--namespace`, replace `claude-pod` after each `kubectl -n`, and pass the same `--namespace` to every later `netcup-kube install claude-pod` command. The `kubectl` commands also use the current context of your shell. Select the cluster of the install first.

A rerun with the same values changes nothing. After an interrupted or failed install, run the same command again.

## Sign-in

Sign in once for each volume. Open a terminal in the pod:

```bash
kubectl -n claude-pod exec -it deployment/claude-pod -- bash
```

Then do the steps in [First sign-in](https://github.com/mfittko/dev-loops/blob/main/docker/pod/README.md#first-sign-in).

## Add a repository

1. Open a terminal in the pod with the command above, and do the steps in [Add a repository](https://github.com/mfittko/dev-loops/blob/main/docker/pod/README.md#add-a-repository) up to the restart.
2. Wait until the sessions of all repositories are idle. The restart ends running work in all of them.
3. Restart the pod:

   ```bash
   kubectl -n claude-pod rollout restart deployment/claude-pod
   ```

If a server does not appear in the Claude app, read the log and compare it with [Errors](https://github.com/mfittko/dev-loops/blob/main/docker/pod/README.md#errors):

```bash
kubectl -n claude-pod logs deployment/claude-pod
```

## Restarts

| Situation | Result |
|---|---|
| A server ends | The pod starts it again after 30 seconds. |
| The container or the node restarts | The pod starts all servers again. |
| The pod reaches its memory limit of 4Gi | The container restarts. Running work ends. The volume and `/tmp` stay. |
| The pod reaches its ephemeral-storage limit of 10Gi, which includes `/tmp`, or the disk of the node is full | Kubernetes replaces the pod. Running work and `/tmp` are lost. The volume stays. |
| The volume is lost with its node | Repeat the sign-in and the clones. Pushed work is on GitHub. |

## Update

1. Read the digest of the new `sha-<commit>` tag:

   ```bash
   docker buildx imagetools inspect ghcr.io/mfittko/dev-loops-pod:sha-<commit>
   ```

2. Set the tag and the digest in `IMAGE_CLAUDE_POD` in `scripts/recipes/recipes.conf`.
3. Wait until the sessions are idle, because the update replaces the pod and ends running work.
4. Run the install again with the same options, for each namespace.

## Limits

- An install that changes the image, the node selection or the pod template of the recipe ends running work. Adding or omitting `--node` changes the node selection. Wait until the sessions are idle.
- The `local-path` storage class ties the volume to one node and does not enforce its size. The pod can fill the disk of the node.
- All code and all sessions in a pod can read its logins. Put only trusted repositories into a pod.
- The NetworkPolicy denies incoming connections. It blocks outgoing connections to private ranges, the nodes and the Kubernetes API, and all IPv6 traffic. It does not filter the public internet.
- The policy applies shortly after the pod starts. It knows the addresses as of the last install, so rerun the install after you add a node or an address changes. A public address that no node reports stays reachable. Processes on ports 30000 to 32767 of the node of the pod stay reachable too.
- The peak memory of a complete dev loop and its use of `/tmp` are not known. Run one loop at a time until they are measured.
- A team account needs Remote Control enabled by its organization.

## Uninstall

```bash
netcup-kube install claude-pod --env-file <deployment.env> --uninstall
```

Without a TTY, set `CONFIRM=true`. The PVC and the namespace stay, and a new install uses them again. The command prints how to delete them.
