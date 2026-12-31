# watch recipe

Installs `cluster-watch`. It counts for Prometheus which workload talks to which target, how many bytes flow, and which domains a workload looks up. The data stays in the cluster.

## Install

```bash
netcup-kube install watch
```

Install [kube-prometheus-stack](../kube-prometheus-stack/README.md) first. Without it, the cluster does not know the kind PodMonitor, and nothing reads the metrics. If you install it later, rerun this recipe.

The package `cluster-watch` on `ghcr.io` must be public, because the pods have no registry password. GitHub creates it as private with the first publish. The operator changes this once in the settings of the package.

`--namespace <name>` selects another namespace than `cluster-watch`. A cluster holds only one copy, because the rights and the CoreDNS setting exist once.

The recipe installs two DaemonSets:

- `cluster-watch-collector` reads the connection table of its node every 30 seconds.
- `cluster-watch-byte-counters` switches the byte counters of the kernel on at each start of the node.

While the image tag in `recipes.conf` is `latest`, a rerun of the recipe does not update the pods. This command starts them again with the newest image:

```bash
kubectl -n cluster-watch rollout restart daemonset
```

## Metrics

| Metric | Labels | Meaning |
|---|---|---|
| `watch_connections_total` | `workload`, `direction`, `target`, `port` | New connections |
| `watch_unanswered_connections_total` | same | Connections that ended without an answer |
| `watch_sent_bytes_total` | same | Bytes that the workload sent |
| `watch_received_bytes_total` | same | Bytes that the workload received |
| `watch_dns_queries_total` | `workload`, `domain` | DNS queries |

- `workload` is `<namespace>/<name>`. The name is that of the Deployment, StatefulSet, DaemonSet, CronJob or Job. A pod with another kind of owner has this kind as its name, and a pod without an owner has its own name. An owner name or kind with characters other than letters, digits, `.`, `-` and `_` counts as `other`.
- `direction` is `outgoing` when the workload opened the connection, and `incoming` when the target opened it.
- `target` is a workload, an address on the internet, `node` for a node of the cluster, or `internal` for any other private address, for example that of a deleted pod.
- `port` is the port of the side that accepts the connection. For a Service, it is the port of the pod behind it.
- `domain` is the name of the query. Service names have the form `<service>.<namespace>.svc.cluster.local`. Other names below `cluster.local` count as `cluster.local`, and reverse lookups as `in-addr.arpa` or `ip6.arpa`.

A connection between two workloads counts once for each of them. This query shows the largest targets of one workload:

```
topk(10, sum by (target, port) (increase(watch_sent_bytes_total{workload="shop/web"}[7d])))
```

Each counter also has its time of creation (`_created`). The Prometheus of `kube-prometheus-stack` uses it to count the first value of a new counter.

## Limits

- Each workload has at most 200 targets for each direction, and at most 200 domains. Further ones count as `other`. A name with characters other than letters, digits, `.`, `-` and `_`, a name that is an address, and a name without a dot, for example that of a pod, also count as `other`. The limits start again when a collector restarts.
- The number of workloads has no limit, and the collector keeps the counters of each workload until it restarts. Each pod without an owner that has a new name adds a workload. Many such pods can exceed the memory limit of 64 MB. The collector then restarts, and its counters start again.
- Connections that exist when the collector starts do not count as new, and only their later bytes count.
- Byte counters cover only connections that started after the switch. Restart a workload to count the bytes of its old connections.
- Pods that use the network of the host, and programs on the host, do not count as workloads.
- Most refused TCP connections are missing. When the only answer is a reset, the kernel deletes the entry at once. So `watch_unanswered_connections_total` mainly shows dropped packets.
- DNS queries count when they are at least 5 seconds older than the last pod list. Newer ones wait for the next read. Queries that still wait when the log rotates or CoreDNS restarts do not count.
- The kernel keeps a closed TCP connection for up to 2 minutes, so short connections count. The last bytes of a UDP connection can be missing.
- Addresses and domains are two separate lists, because the connection table holds no names.
- The memory limit of the collector is 64 MB for each node.

## Rights

- The collector runs as root without any Linux capability, in the network of its pod. It sees one file of the node, `/proc/1/net/nf_conntrack`, read-only.
- Its service account can list all pods and read the logs of all pods in `kube-system`. Kubernetes cannot limit the second right to CoreDNS.
- The pod for the byte counters runs as root without any Linux capability in the network of the node. It sees only the file of the setting, and it has no port and no Kubernetes token.
- Every pod in the cluster can read the metrics on port 8080 of the collector, unless a NetworkPolicy blocks it.

## Query log of CoreDNS

The recipe adds the key `cluster-watch.override` with the value `log` to the ConfigMap `coredns-custom` in `kube-system`. Other keys stay. CoreDNS then logs each DNS query with the address of the pod and the full name. These lines are in the container logs of the node that runs CoreDNS, until Kubernetes rotates them, and everyone who can read the logs of `kube-system` can read them.

## Check

```bash
kubectl -n cluster-watch get pods
kubectl -n cluster-watch logs -l app=cluster-watch-collector
```

The collector stops with a message when it cannot read the connection table or the first list of pods. When a later call to the Kubernetes API fails, it logs the error and uses the last list.

## Uninstall

```bash
netcup-kube install watch --uninstall
```

This removes the DaemonSets, the rights, the PodMonitor and the key `cluster-watch.override`. The namespace, the ConfigMap `coredns-custom` with its other keys, and the data in Prometheus stay. The byte counters stay on until the node restarts.

After an install with `--namespace <name>`, pass the same `--namespace <name>` to the uninstall. Otherwise the DaemonSets keep running in that namespace.
