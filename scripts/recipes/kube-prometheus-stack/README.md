# kube-prometheus-stack recipe

Installs Prometheus, Alertmanager and Grafana from the Helm chart `kube-prometheus-stack`, and imports some dashboards. `CHART_VERSION_KUBE_PROMETHEUS_STACK` in [recipes.conf](../recipes.conf) pins the version of the chart.

```bash
netcup-kube install kube-prometheus-stack --host grafana.example.com
```

A rerun updates an existing installation to the pinned version. It keeps the metrics, the Grafana database and the login. The recipe stops before any change in these cases:

- The installed chart is newer than the pinned one.
- A Helm operation is pending. The message names the `helm rollback` command.
- The recipe cannot read the state of the release.
- `--password` is set and the Grafana Secret exists.
- The settings for the [alert email](#alert-email) are incomplete or malformed, or their Secret is not usable.

K3s runs the controller manager, the scheduler and the network proxy inside its own process. The recipe therefore switches off their rules, scrape targets and dashboards.

The `kubectl` and `helm` commands in this README use the current context of your shell. Make sure that it is the cluster that `netcup-kube install` selects. The commands use the default namespace. For another one, replace `monitoring`.

## Password

`--password` sets the password of a new installation. Without it, the chart generates one. The installer prints the command that shows it.

Grafana keeps the login in its database. To change the password later, do all three steps:

1. Change the password in the profile of the user `admin` in Grafana.
2. Update the Secret, because the dashboard import reads the password there. `read` waits for the new password and does not show it.

   ```bash
   read -rs GRAFANA_PASSWORD
   printf 'data:\n  admin-password: %s\n' "$(printf '%s' "$GRAFANA_PASSWORD" | base64 | tr -d '\n')" |
     kubectl -n monitoring patch secret kube-prometheus-stack-grafana --patch-file /dev/stdin
   unset GRAFANA_PASSWORD
   ```

3. Restart Grafana, because its sidecars read the password only at their start.

   ```bash
   kubectl -n monitoring rollout restart deployment kube-prometheus-stack-grafana
   ```

## Alert email

Alertmanager can send alerts through a mail server, for example the [Stalwart recipe](../stalwart/README.md). You need a mail account that may send from the sender address.

1. Store the password of the mail account in a Secret in the namespace of the recipe. If the namespace does not exist, first run `kubectl create namespace monitoring`. Run the `read` line alone and enter the password, which stays hidden. Then run the other lines. If you paste all lines together, some shells take the second line as the password.

   ```bash
   read -rs ALERT_PASSWORD
   printf '%s' "$ALERT_PASSWORD" |
     kubectl -n monitoring create secret generic alert-mail --from-file=password=/dev/stdin --dry-run=client -o yaml |
     kubectl -n monitoring apply --server-side -f -
   unset ALERT_PASSWORD
   ```

2. Set all six variables in your env file or in the environment:

   | Variable | Value |
   |---|---|
   | `ALERT_SMTP_HOST` | Host name of the mail server, for example `mail.example.com`. Its certificate must be valid for this name. |
   | `ALERT_SMTP_PORT` | `465` for implicit TLS. On every other port, for example `587`, Alertmanager requires STARTTLS. |
   | `ALERT_SMTP_FROM` | Sender, one plain address, for example `alerts@example.com`. |
   | `ALERT_SMTP_TO` | Recipient, one plain address, for example `ops@example.com`. |
   | `ALERT_SMTP_USER` | User name of the mail account. |
   | `ALERT_SMTP_PASSWORD_SECRET` | Name of the Secret, for example `alert-mail`. The password is in its key `password`. |

3. Run the recipe. Before you update an existing installation, read [Update](#update).

4. Check the delivery. The recipe prints a command that waits for Alertmanager and a command that adds a critical test alert. After a change of existing mail settings, also wait about two minutes before the test, because Alertmanager loads them without a restart. The first email arrives at once. The alert ends after 5 minutes, and a second email then reports it as resolved.

| Severity | Email |
|---|---|
| `critical` | At once, again every 12 hours while the alert fires, and when it is resolved. A further alert with the same name in the same namespace is reported within 5 minutes. |
| `warning` | One email a day for all warnings except the [overcommit alerts](#overcommit-alerts). The first one comes 5 minutes after the first warning. |
| Others | None |

A rerun without the variables removes the email setup. The Secret stays. To change the password, repeat step 1. Alertmanager needs no restart, but Kubernetes can take about a minute to update the mounted Secret.

Each email is plain text. It has these lines for each alert, and a line without a value is left out:

- The state and the name, for example `FIRING: KubePodCrashLooping`.
- The severity and the namespace.
- Every other label, for example `pod: web-0`. The label `prometheus` is left out.
- The summary and the description.
- The start time in UTC. A resolved alert also has the end time.

The recipe adds no link to Alertmanager, Prometheus or a runbook, because spam filters reject links to internal names. If a label, a summary or a description contains a link, the email shows it.

If an email arrives in the spam folder, open its source in the mail program. Some mail servers add their spam result as a header, for example `X-Spamd-Result`, `X-Rspamd-Action` or `X-Spam-Status`. The names of the rules differ between spam filters. These are names of Rspamd:

| Rule | Meaning |
|---|---|
| `URI_NO_TLD` | The email has a link to an internal name. This rule must not appear, unless a label, a summary or a description contains such a link. |
| `MIME_MA_MISSING_TEXT`, `MIME_HTML_ONLY` | The email has no plain text part. These rules must not appear. If they do, read [Update](#update) and run the recipe again with the same `ALERT_SMTP_*` variables. |
| `MID_RHS_NOT_FQDN` | The Message-ID contains the name of the pod. This rule can stay, because its score is low. |

Limits:

- A mail server in the same cluster cannot report its own failure or the failure of its node.
- A warning that starts and ends between two daily emails is not reported.
- After a start or a changed configuration of Alertmanager, the first warning email can come at once and hold only some of the warnings. The others follow a day later. The 24 hours also start again, so the time between two warning emails can be almost two days.

### Overcommit alerts

`KubeCPUOvercommit` and `KubeMemoryOvercommit` send no email. The condition depends on the number of nodes:

- On a cluster with several nodes, they fire when the requests of all pods are larger than the cluster without its largest node.
- On a cluster with one node, they fire when the requests of all pods are larger than that node.

On a small cluster with several nodes and CI runners, the first condition is a normal state, because a few running CI jobs are enough to cause it. The recipes keep data on the disk of one node, so most workloads there cannot move to another node in any case.

Prometheus, Alertmanager and Grafana still show both alerts.

## Update

Prometheus and Grafana restart during the update, so the metrics have a gap. An older Grafana does not support a database that a newer one changed. Copy the database first, because the way back needs it.

1. Compare the live values with [values.yaml](values.yaml). Helm drops each live value that is missing in the file. The output can contain the Grafana password.

   ```bash
   helm -n monitoring get values kube-prometheus-stack
   ```

2. Write down the current revision, which is the last line. The way back needs it.

   ```bash
   helm -n monitoring history kube-prometheus-stack
   ```

3. Stop Grafana and wait until its pod is gone.

   ```bash
   kubectl -n monitoring scale deployment kube-prometheus-stack-grafana --replicas=0
   kubectl -n monitoring wait --for=delete pod -l app.kubernetes.io/name=grafana,app.kubernetes.io/instance=kube-prometheus-stack --timeout=3m
   ```

4. Start a [temporary pod](#temporary-pod) that mounts the Grafana volume.

5. List the files. If the list shows `grafana.db-journal` or `grafana.db-wal`, Grafana did not stop cleanly. Then delete the temporary pod, set the replicas to 1, wait until Grafana is ready, and start again at step 3.

   ```bash
   kubectl -n monitoring exec grafana-copy -- ls -l /data
   ```

6. Copy the database to a new file that only you can read. The file holds the login data of Grafana. Use another file name for each update. The two checksums must be equal.

   ```bash
   GRAFANA_COPY="$HOME/grafana-before-update.db"
   (umask 077; test ! -e "$GRAFANA_COPY" && kubectl -n monitoring cp grafana-copy:/data/grafana.db "$GRAFANA_COPY")
   kubectl -n monitoring exec grafana-copy -- cksum /data/grafana.db
   cksum "$GRAFANA_COPY"
   ```

7. Delete the temporary pod and start Grafana again. The second command brings Grafana back when you run the update later.

   ```bash
   kubectl -n monitoring delete pod grafana-copy
   kubectl -n monitoring scale deployment kube-prometheus-stack-grafana --replicas=1
   ```

8. Run the recipe with the same `--namespace` and `--host` as before. If you use alert email, also set the same `ALERT_SMTP_*` variables as before, because a run without them removes the email setup. The recipe updates the CRDs first and then the chart.

   ```bash
   netcup-kube install kube-prometheus-stack
   ```

If the update fails or stops, correct the cause and run the recipe again, or use the way back. Delete the copy when you no longer need it.

## Way back

The way back loses every change in Grafana since the copy. The metrics stay, and the CRDs stay on the new version.

1. Stop Grafana as in step 3 of the update, and start the [temporary pod](#temporary-pod).

2. Put the copy back. The first command removes files of the newer database that would damage the copy. The two checksums must be equal.

   ```bash
   GRAFANA_COPY="$HOME/grafana-before-update.db"
   kubectl -n monitoring exec grafana-copy -- rm -f /data/grafana.db-journal /data/grafana.db-wal /data/grafana.db-shm
   kubectl -n monitoring cp "$GRAFANA_COPY" grafana-copy:/data/grafana.db
   kubectl -n monitoring exec grafana-copy -- cksum /data/grafana.db
   cksum "$GRAFANA_COPY"
   ```

3. Delete the temporary pod.

   ```bash
   kubectl -n monitoring delete pod grafana-copy
   ```

4. Run the rollback last. Replace `<revision>` with the revision from before the update. The rollback starts Grafana again.

   ```bash
   helm -n monitoring rollback kube-prometheus-stack <revision> --wait --timeout 10m
   ```

   - When Helm 3 reports a missing Role, run the same command again.
   - When Helm 4 stops with a conflict on the password in the Secret, run the same command with `--force-conflicts`.

The rollback puts the password of the old revision back into the Secret. If you changed the password after that revision, update the Secret again as in [Password](#password). Use the password that was valid at the time of the copy.

A later run of the recipe updates the installation again. To stay on the old version, do not run it.

## Temporary pod

The pod runs with the user and the group of Grafana. Start it only while Grafana is stopped.

```bash
kubectl -n monitoring apply -f - << 'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: grafana-copy
spec:
  terminationGracePeriodSeconds: 1
  securityContext:
    runAsUser: 472
    runAsGroup: 472
    fsGroup: 472
  containers:
    - name: copy
      image: docker.io/library/busybox:1.37
      command: ["sleep", "86400"]
      volumeMounts:
        - name: storage
          mountPath: /data
  volumes:
    - name: storage
      persistentVolumeClaim:
        claimName: kube-prometheus-stack-grafana
EOF
kubectl -n monitoring wait --for=condition=Ready pod/grafana-copy --timeout=2m
```
