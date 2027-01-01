# postgres recipe

Installs one PostgreSQL 18 server with the official image and a metrics exporter. The server has the database `app` for one application. The recipe [`g-way`](../llm-proxy/README.md#database) uses it by default.

## Install

```bash
netcup-kube install postgres
```

The recipe waits up to 5 minutes until the server is ready. The output names the address of the server and the commands that read the passwords.

| Object | Name | Content |
|---|---|---|
| Service | `postgres` | port 5432 for PostgreSQL, port 9187 for the metrics |
| StatefulSet | `postgres` | the pod `postgres-0` with the containers `postgres` and `metrics` |
| ConfigMap | `postgres` | the script of the first start, which creates the user `app` and its database `app` |
| NetworkPolicy | `postgres` | port 5432 for every pod, port 9187 only for the namespace `monitoring` |
| Secret | `postgres` | `password` for the user `app`, and `postgres-password` for the administrator `postgres` |
| Claim | `data-postgres-0` | the data |
| ServiceMonitor | `postgres` | only when the cluster has the Prometheus Operator |

The user `app` owns its database and has no administrator rights.

- `--namespace` selects another namespace. `g-way` looks for the server only in `platform`.
- `--storage` sets the size of the volume (default: `DEFAULT_STORAGE_POSTGRES` in [recipes.conf](../recipes.conf)). It applies only to the first installation. Kubernetes refuses a later change, so pass the same value in every run.

A rerun keeps the passwords and the data. The server sets the passwords only at the first start, so a change of the Secret alone does not change them. At the end of each run, the recipe tests a login as the user `app` with the password in the Secret. If it fails, keep the claim. If the password does not fit the data, restore the original Secret and run the recipe again.

The recipe refuses and changes nothing in these cases:

| Case | Next step |
|---|---|
| The Secret has no value for `password` or `postgres-password` | Restore the original values of both keys |
| The claim `data-postgres-0` exists without the Secret | Restore the Secret. If you do not need the data, run the printed steps, which uninstall the server and delete the claim. |

An old Bitnami release `postgres` stays untouched. Its objects have the name `postgres-postgresql`, and this recipe copies no data from it.

## Access

Every pod of the cluster can reach the server and needs a password. Connections inside the pod need none, because the image trusts them. A port-forward ends inside the pod, so it needs no password either, also for the administrator. Everyone with the right to start a port-forward or a shell in this namespace can read and change all data.

```bash
kubectl -n platform port-forward svc/postgres 5432:5432
psql -h 127.0.0.1 -U app -d app
```

The metrics on port 9187 have no login, so only pods in the namespace `monitoring` can read them. If your Prometheus runs in another namespace, change `NAMESPACE_MONITORING` in [recipes.conf](../recipes.conf) and run the recipe again.

## Load a new minor release

`IMAGE_POSTGRES` in [recipes.conf](../recipes.conf) names only the major version. Each start of the pod loads its newest minor release. A start needs the registry `docker.io`, also when the node already has the image. During the restart, the server does not answer.

```bash
kubectl -n platform rollout restart statefulset/postgres
kubectl -n platform rollout status statefulset/postgres
```

Do not change `IMAGE_POSTGRES` to another major version for a server with data. The new version does not read the old data, and this repository has no guide for that move yet.

## When the server is not ready

The recipe fails and prints these commands for your cluster. First read the state and the log of the pod:

```bash
kubectl -n platform describe pod postgres-0
kubectl -n platform logs postgres-0 -c postgres
```

If the server has worked before, keep the claim. Fix the cause, then delete the pod `postgres-0`, because Kubernetes does not replace a pod that never became ready.

If the first start was interrupted, the data is incomplete, and the server never becomes ready. Start again with the printed commands, which contain the namespace, the `--env-file` and the `--storage` of your run. Step 2 deletes all data of this server.

1. `netcup-kube install postgres --uninstall`
2. `kubectl -n platform delete pvc data-postgres-0`
3. `netcup-kube install postgres --storage 20Gi`

The passwords stay the same, because the Secret stays.

## Uninstall

```bash
netcup-kube install postgres --uninstall
```

This removes the server, the Service, the ConfigMap, the NetworkPolicy and the ServiceMonitor. The claim `data-postgres-0` and the Secret `postgres` stay, and a new installation uses them again. To delete the data and the passwords for good:

```bash
kubectl -n platform delete pvc data-postgres-0
kubectl -n platform delete secret postgres
```
