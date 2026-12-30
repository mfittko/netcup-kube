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

## Test a restore

Test the restore after the install and after each change of the key pair. You need SSH to the backup node, the private key, OpenSSL 3 and Docker. Run the commands on your own computer.

1. List the copies. The newest one has the latest time in its name:

   ```bash
   ssh <user>@<backup node> "sudo sh -c 'ls /var/lib/rancher/k3s/storage/*_cluster-backup_cluster-backup-copy/backup-*/manifest.json'"
   ```

2. Fetch the newest copy. `<folder>` is its path without `/manifest.json`. The checksum must be equal to `archive.sha256` in the manifest:

   ```bash
   umask 077
   mkdir cluster-restore && cd cluster-restore
   ssh <user>@<backup node> 'sudo tar -C <folder> -cf - .' | tar -xf -
   openssl dgst -sha256 cluster.tar.cms
   cat manifest.json
   ```

3. Write the private key to `cluster-backup.key.pem` in this directory with an editor. Then decrypt the archive. The result contains all Secrets in plain text:

   ```bash
   openssl cms -decrypt -binary -inform DER -in cluster.tar.cms -inkey cluster-backup.key.pem -out cluster.tar
   mkdir plain && tar -C plain -xf cluster.tar
   ```

4. Restore the snapshot in a container without network access. It starts no app. `ssh <user>@<backup node> k3s --version` prints the version. In the image tag, write `-` in place of `+`, for example `v1.33.6-k3s1`:

   ```bash
   docker create --name cluster-restore-test --network none --entrypoint sh rancher/k3s:<version> -c '
     set -e
     cd /var/lib/rancher/k3s/server
     set -- --disable-agent --node-ip 127.0.0.1 --token-file "${PWD}/token"
     k3s server "$@" --cluster-reset --cluster-reset-restore-path "$(ls -d "${PWD}"/db/snapshots/*)"
     exec k3s server "$@"'
   docker cp plain/var/lib/rancher cluster-restore-test:/var/lib/
   docker start cluster-restore-test
   ```

5. After about a minute, check that your nodes, apps and Secrets are in the lists. The states can be from the time of the snapshot:

   ```bash
   docker exec cluster-restore-test kubectl get nodes,deployments,statefulsets,secrets,configmaps -A
   ```

6. Delete the container and the plain data:

   ```bash
   docker rm -f -v cluster-restore-test
   cd .. && rm -r cluster-restore
   ```

## Rebuild after the loss of the server node

Use this guide only when the old server does not come back. Keep it switched off.

Leave K3s on the backup node installed. `k3s-agent-uninstall.sh` deletes the copies and the volumes of the apps on that node. The new server needs the K3s version and the node name of the lost one, because volumes and jobs are tied to that name. Its address can be different.

1. Follow the steps 1 to 3 of the [restore test](#test-a-restore) and keep the files. Also save the copies that other recipes store on the backup node.
2. Prepare the new server with `netcup-kube remote --host <new server> --user <user> provision`. Do not run `bootstrap` yet, because it starts an empty cluster. Then set the name and send the files:

   ```bash
   ssh <user>@<new server> 'sudo hostnamectl set-hostname <server node>'
   ssh <user>@<new server> 'sudo sh -c "umask 077; mkdir /root/restore; tar -C /root/restore -xf -"' < cluster.tar
   ```

3. On the new server, open a root shell with `sudo -i`. In `/root/restore/etc/rancher/k3s/config.yaml`, replace every address of the old server (`node-ip`, `node-external-ip`, `tls-san`), and check `flannel-iface`. Then install K3s without a start and restore the snapshot. Only this restore needs the old token:

   ```bash
   mkdir -p /etc/rancher
   cp -a /root/restore/etc/rancher/k3s /etc/rancher/
   cp -a /root/restore/etc/caddy /etc/
   curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION='<version>' INSTALL_K3S_SKIP_ENABLE=true sh -s - server
   old=/root/restore/var/lib/rancher/k3s/server
   K3S_TOKEN="$(cat "${old}/token")" k3s server --cluster-reset --cluster-reset-restore-path "$(ls -d "${old}"/db/snapshots/*)"
   ```

   The command ends with `Managed etcd cluster membership has been reset`. If an old address was still in the file, the next start fails with `cannot assign requested address`, and a later correction is not enough. Correct the file in both places, run `mv /var/lib/rancher/k3s/server /root/restore/failed`, and repeat the last command.

4. If the address changed, correct it in the node object. Otherwise K3s stops again and again with `failed to find interface with specified node ip`. Run `k3s server --disable-agent`, which starts no pods. In a second root shell, run:

   ```bash
   k3s kubectl patch node <server node> --subresource=status \
     -p '{"status":{"addresses":[{"type":"InternalIP","address":"<node-ip of the new server>"}]}}'
   ```

   Do not delete this node object. K3s would then try to remove its own etcd member, and the deletion hangs. The node password of the server needs no change. Stop K3s in the first shell with Ctrl-C.

   In all cases, start the service then:

   ```bash
   systemctl enable --now k3s
   k3s kubectl get nodes
   ```

   Delete only the objects of nodes that no longer exist: `k3s kubectl delete node <name>`.

5. Run `netcup-kube bootstrap` on the new server with the settings of the first bootstrap. It keeps the installed K3s and sets up the firewall and Caddy. It also overwrites two files, so put them back:

   ```bash
   cp -a /root/restore/etc/caddy/. /etc/caddy/
   cp -a /root/restore/etc/rancher/k3s/config.yaml /etc/rancher/k3s/
   systemctl restart caddy
   ```

6. Join the backup node again. If the new server uses UFW, first run `netcup-kube pair --allow-from <address of the backup node>` there. On the backup node, replace the old address in the line `server:` of `/etc/rancher/k3s/config.yaml` and in the firewall rules. The token stays the same. Then run `sudo systemctl restart k3s-agent`.

   If you had to replace this node too, its log can show `Node password rejected`. Run `k3s kubectl delete node <backup node>` on the server. This also deletes the Secret with the old node password, and the node joins by itself.

7. Change the DNS records to the new address, and `MGMT_HOST` in your `<deployment.env>`. The archive holds no TLS certificates of Caddy, so Caddy requests new ones.
8. Restore the data of the apps. Volumes on the backup node still have their data. The pods with a volume on the lost server wait, because its directory `does not exist`. List the directories on the new server:

   ```bash
   k3s kubectl get pv -o custom-columns='CLAIM:.spec.claimRef.name,NODE:.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0],PATH:.spec.local.path'
   mkdir -p -m 700 /var/lib/rancher/k3s/storage
   ```

   Then take one app after the other. Create its directory with `mkdir -m 777 '<path>'`, and restore the data as its README describes. The app starts empty within a few minutes, and its backup job can then push out good backups. For `cluster-backup`, create the directory of the claim `cluster-backup` and repeat [the first backup](#check-the-first-backup).
9. When everything works, run `rm -r /root/restore` on the new server, and delete `cluster-restore` on your computer.

## Replace the key pair

Create a new pair and rerun the install with the new certificate. The next snapshot uses it. Keep the old private key as long as you keep an archive that needs it. The field `key` in the `manifest.json` of an archive holds the SHA-256 fingerprint of its certificate:

```bash
openssl x509 -in cluster-backup.cert.pem -noout -fingerprint -sha256 | sed 's/.*=//; s/://g'
```

The jobs do not check the end date of the certificate. The install does, so a rerun after 10 years needs a new pair.

## Limits

- This is no failover. You [rebuild the server](#rebuild-after-the-loss-of-the-server-node) by hand.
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
