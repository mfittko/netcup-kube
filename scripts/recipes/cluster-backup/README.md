# cluster-backup recipe

Copies what a rebuild of the cluster needs from the K3s server node to a second node, encrypted:

- the newest K3s snapshot, which contains all Secrets and objects of the cluster
- the server token, without which K3s cannot restore the snapshot on another node
- `/etc/rancher/k3s` and `/etc/caddy`

How it works:

1. The CronJob `cluster-backup-pack` runs on the server node at 01:00, 07:00, 13:00 and 19:00 UTC. It packs and encrypts the files in one stream and writes the folder `backup-<time of the snapshot>`, with `manifest.json` last. It has no network, no token of the Kubernetes API, and reads only the paths above.
2. A Deployment on the server node serves these folders read-only. Only the copy job can connect to it.
3. The CronJob `cluster-backup-copy` runs on the backup node half an hour later. It copies each complete folder and compares every byte with the source.

The server node keeps the newest 2 archives. The backup node keeps the newest 28, which is one week.

## Prerequisites

- A cluster with a K3s server node that writes snapshots, and a second node. `netcup-kube bootstrap` sets up a snapshot every 6 hours. Compressed snapshots (`etcd-snapshot-compress`) are not supported.
- The directories `/etc/rancher/k3s` and `/etc/caddy` on the server node. Without one of them, the pack job does not start.
- More than 20 GB of free disk space on the backup node. The copy job refuses a copy that would leave less.
- OpenSSL 3 or newer on the computer that runs the install.

## Create the key pair

Run this command on your own computer, outside a Git repository:

```bash
openssl req -x509 -newkey rsa:4096 -noenc -days 3650 -subj /CN=cluster-backup \
  -keyout cluster-backup.key.pem -out cluster-backup.cert.pem
```

1. Store the content of both files in your password manager.
2. Delete `cluster-backup.key.pem`. The private key must never reach the cluster or a node.

Without the private key, nobody can open an archive. The certificate only encrypts, so it is no secret.

## Install

```bash
netcup-kube install cluster-backup --env-file <deployment.env> \
  --node <server node> --backup-node <other node> --recipient-cert cluster-backup.cert.pem
```

The install refuses a file that contains a private key, and a certificate that is not valid today or cannot encrypt. Repeat the same options on a rerun.

With `netcup-kube remote install`, the certificate file must be on the server.

## Check the first backup

Start both jobs by hand, one after the other. The last line of the first log starts with `OK: backup-`, and the last line of the second log starts with `OK: the newest copy is`:

```bash
kubectl -n cluster-backup create job pack-first --from=cronjob/cluster-backup-pack
kubectl -n cluster-backup logs -f --pod-running-timeout=5m job/pack-first
kubectl -n cluster-backup create job copy-first --from=cronjob/cluster-backup-copy
kubectl -n cluster-backup logs -f --pod-running-timeout=5m job/copy-first
kubectl -n cluster-backup delete job pack-first copy-first
```

If the pod of the pack job does not start, a path on the server node is missing. `kubectl -n cluster-backup describe pod -l app=cluster-backup-pack` names it.

## Monitor the backup

One signal covers a missing snapshot, a failed encryption, a failed copy and a full disk: the time of the last successful copy job. It must be less than 14 hours ago:

```bash
kubectl -n cluster-backup get cronjob cluster-backup-copy -o jsonpath='{.status.lastSuccessfulTime}{"\n"}'
```

If it is older, read the logs of the last jobs:

```bash
kubectl -n cluster-backup get jobs --sort-by=.metadata.creationTimestamp
kubectl -n cluster-backup logs 'job/<name of the job>'
```

If the cluster has the [kube-prometheus-stack](../kube-prometheus-stack/README.md) recipe, the install also creates the alert `ClusterBackupCopyMissing`. It fires when no copy job succeeded for 14 hours, also when none ever succeeded. It reaches a person only if Alertmanager has a receiver. If you add Prometheus later, rerun the install to create the alert.

## Replace the key pair

Create a new pair and rerun the install with the new certificate. The next snapshot uses it. Keep the old private key as long as you keep an archive that needs it. The field `key` in the `manifest.json` of an archive holds the SHA-256 fingerprint of its certificate:

```bash
openssl x509 -in cluster-backup.cert.pem -noout -fingerprint -sha256 | sed 's/.*=//; s/://g'
```

The jobs do not check the end date of the certificate. The install does, so a rerun after 10 years needs a new pair.

## Limits

- This is no failover. You rebuild the server by hand. A guide for the restore test and the rebuild follows in a later change.
- Snapshots contain no volume data. Each app needs its own backup.
- Both nodes are at the same provider and in the same account. The loss of the account takes the cluster and all copies.
- Without the private key, no copy can be restored.
- Symbolic links in `/etc/rancher/k3s` and `/etc/caddy` are stored as links. The content of a target outside these directories is not in the archive.
- When new snapshots stop, the alert fires up to about 28 hours after the last one. The copy jobs succeed until the newest copy is 14 hours old, and the alert waits another 14 hours.
- The snapshot schedule follows the system time of the server node. If that is not UTC, an archive holds a snapshot that is up to 6 hours old when the job runs, and the copy job fails earlier when a snapshot is missing.
- An attacker who controls the server node has the plain data in any case. They can also offer invented archives, which push out the real copies.
- K3s applies the network rules shortly after a pod starts, so the block of the pack job has a short gap at its start.
- The uninstall script of K3s deletes `/var/lib/rancher/k3s` and with it the copies on that node. Save the newest copy to another computer first.

## Uninstall

```bash
netcup-kube install cluster-backup --env-file <deployment.env> --uninstall
```

Without a TTY, set `CONFIRM=true`. The uninstall removes the jobs, the server, the network rules and the alert. The archives, the copies, the namespace and the storage class stay, and a new install uses them again. The command prints how to delete them.
