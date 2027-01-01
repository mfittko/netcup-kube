# stalwart recipe

Runs one [Stalwart](https://stalw.art) server for the mail, calendars and contacts of a small number of people. Clients use IMAP, SMTP, JMAP, CalDAV and CardDAV. The recipe installs the server. You configure domains, accounts, DNS, certificates, relay and backup inside Stalwart, and this guide describes the steps.

The examples use the host `mail.example.com` and the mail domain `test.example.com`. Start with such a test subdomain, and do not change the mail records of a domain that still receives mail elsewhere.

Follow this order:

1. Prepare the node, the firewall, the A record and the reverse DNS entry ([Prerequisites](#prerequisites)).
2. [Install](#install) the recipe.
3. Complete the [first sign-in](#first-sign-in). It includes the step that adds the host to Caddy.
4. Create the [DNS records](#dns-records) of the mail domain.
5. Request the [certificate](#certificates) for the mail ports.
6. Set up the [backup](#backup) and, if you need it, a [relay](#relay). Then create the accounts and connect the [clients](#clients).

## Prerequisites

Node:

- The node has its own public IPv4 address, sends outbound traffic from that address and runs the Caddy edge proxy. Only then can one host name serve mail and HTTPS and match the reverse DNS entry.
- The ports 25, 465 and 993 are free on the node.
- The cluster has a second node that stores the [copies of the backup](#backup). It needs free disk space for 15 compressed copies of the database, and 20 GB more. The job keeps 14 copies, and it copies a new backup before it deletes the oldest copy. It opens no port to the internet for this recipe.

Firewall:

- The default [netcup firewall](https://netcup.com/en/helpcenter/documentation/server/firewall) policy blocks SMTP. Remove it in the control panel.
- Allow inbound TCP 25, 465 and 993, next to 80 and 443 for the edge proxy. Allow outbound TCP 25 and 443, and DNS on UDP and TCP 53.
- Use the netcup firewall as the control for the three mail ports. Traffic to them can bypass the `ufw` input rules.

DNS:

- An A record points the host name to the public IPv4 address of the node. Create no AAAA record, because the cluster uses only IPv4.
- The reverse DNS entry of this address is the host name. Set it in the netcup control panel. Many receivers reject mail without it.
- The host name can be outside the mail domain, as in the example.

Edge proxy:

- The recipe does not change Caddy. Each real install prints the command that adds the host, and you run it during the [first sign-in](#first-sign-in).
- In wildcard mode, no step is needed if the wildcard certificate covers the host name. Otherwise add a site for the host name to the Caddyfile yourself.
- Until Caddy serves the host name, HTTPS does not work, and Stalwart cannot get its certificate.

## Install

```bash
netcup-kube install stalwart --node node-1 --backup-node node-2 --host mail.example.com
```

| Option | Environment | Default | Effect |
|---|---|---|---|
| `--node <name>` | `STALWART_NODE` | none, required | Node for the pod and the mail ports. |
| `--backup-node <name>` | `STALWART_BACKUP_NODE` | none, required | Another node, which stores the copies of the backup. It never runs the mail server. |
| `--host <fqdn>` | `STALWART_HOST` | none, required | Host name for mail and HTTPS. The install prints the command that adds it to Caddy. |
| `--storage <size>` | `STORAGE` | `20Gi` | Size of a new PVC. An existing PVC keeps its size. |
| `--namespace <name>` | | `stalwart` | Namespace to install into. |

Flags take precedence over the environment. The CLI reads `config/netcup-kube.env` only when you run it from the repository root. From any other directory, pass `--env-file <path>`.

The commands in this guide use the default namespace. If you installed with `--namespace`, replace `stalwart` after each `kubectl -n`, and pass the same `--namespace` to every later install command. In the path of the copies on the backup node, replace the first `stalwart` in `*_stalwart_stalwart-backup-copy`.

The installer refuses a node that does not exist, the same node for both options, and a node that differs from the node of an existing PVC. A rerun keeps the PVCs and the Secret, ends recovery mode and restores the Ingress.

## First sign-in

The first install creates a random password for a recovery administrator. The installer does not print it. This credential has full access while it is set, and it can open every mailbox.

Stalwart accepts a web sign-in only at its public HTTPS address. [Recovery mode](https://stalw.art/docs/configuration/recovery-mode/) is the exception, so this procedure uses it through a port-forward. The Kubernetes page of Stalwart describes a port-forward without recovery mode, but its [troubleshooting page](https://stalw.art/docs/install/troubleshooting/) says that this sign-in fails with `Unknown client id`. In recovery mode, the mail services are stopped and nothing limits password guessing. Therefore delete the Ingress first.

1. Close the public access and start recovery mode:

   ```bash
   kubectl -n stalwart delete ingress/stalwart
   kubectl -n stalwart set env statefulset/stalwart STALWART_RECOVERY_MODE=1
   kubectl -n stalwart rollout status statefulset/stalwart --timeout=300s
   ```

2. Read the credential. The output has the form `admin:<password>`:

   ```bash
   kubectl -n stalwart get secret stalwart-recovery -o jsonpath='{.data.STALWART_RECOVERY_ADMIN}' | base64 -d
   ```

3. Open the connection and keep it open. Then sign in at `http://127.0.0.1:8080/admin`:

   ```bash
   kubectl -n stalwart port-forward statefulset/stalwart 8080:8080
   ```

   If `/admin` returns `404 Not Found`, the server could not download its web interface. Check the outbound HTTPS access to GitHub.

4. Under Management, Domains, Domains, create the domain `test.example.com`. Leave the DKIM management at `Automatic`, and the DNS and the certificate management at `Manual`.
5. Under Settings, Network, General, set the default hostname to `mail.example.com` and the default domain to `test.example.com`.
6. Under Management, Directory, Accounts, create the permanent administrator. Set the role to `Admin`, and add a long random password under Credentials. Use this account only for administration.
7. Set up [console logging](#console-logging).
8. [Exempt the proxy address](#exempt-the-proxy-address). Do this before the server is public, because one request of a scanner can block the web interface for everybody.
9. End recovery mode. When the server is ready again, rerun the install to restore the Ingress:

   ```bash
   kubectl -n stalwart set env statefulset/stalwart STALWART_RECOVERY_MODE=0
   kubectl -n stalwart rollout status statefulset/stalwart --timeout=300s
   netcup-kube install stalwart --node node-1 --backup-node node-2 --host mail.example.com
   ```

10. Add the host to Caddy with the command that the install printed. Skip this step if Caddy already serves the host name. The A record must resolve first, because Caddy then requests its own certificate for HTTPS.
11. Sign in at `https://mail.example.com/admin` with the full address of the permanent administrator. Turn on two-factor authentication at `https://mail.example.com/account`, under Credentials, Password.
12. [Remove the recovery administrator](#remove-the-recovery-administrator).

### Remove the recovery administrator

Do this directly after the permanent administrator can sign in:

```bash
kubectl -n stalwart delete secret/stalwart-recovery
kubectl -n stalwart rollout restart statefulset/stalwart
```

A rerun of the install does not create the Secret again while the PVC exists.

If no administrator can sign in later, create a new credential. Then follow "First sign-in" from step 1 to step 3, repair the account, and continue with step 9:

```bash
printf 'admin:%s' "$(openssl rand -hex 32)" |
  kubectl -n stalwart create secret generic stalwart-recovery --from-file=STALWART_RECOVERY_ADMIN=/dev/stdin
```

### Console logging

A server without the setup wizard logs to files in `/var/log/stalwart`. This directory does not exist in the image, so the log is lost. Under Settings, Telemetry, Tracers, create a tracer of the type `Stdout` with the level `info`, and disable the tracer of the type `Log`. The change takes effect after a restart or the action "ReloadSettings" under Management, Actions. Then read the log:

```bash
kubectl -n stalwart logs statefulset/stalwart
```

The events that show the client address of each connection (`smtp.connection-start`, `imap.connection-start` and `http.connection-start`) need the level `debug`.

### Exempt the proxy address

Web requests pass Caddy and Traefik. With the default settings, Stalwart sees the address of Traefik for all web clients. Stalwart [bans an address](https://stalw.art/docs/server/auto-ban/) permanently after repeated failed sign-ins, or after one request for a path that matches `scanBanPaths`, for example `*.php*`. One client could therefore block everybody. Recovery mode enforces no bans.

1. Read the pod networks of the nodes:

   ```bash
   kubectl get nodes -o jsonpath='{range .items[*]}{.spec.podCIDR}{"\n"}{end}'
   ```

2. Under Settings, Security, Allowed IPs, add each network.
3. During the first sign-in, continue with the next step, because the restart applies the list. At any other time, run the action "ReloadSettings" under Management, Actions.

Addresses in this list also have no request limit. Web sign-ins therefore have no protection against password guessing, and every account needs a strong password. Bans continue to work for the mail ports, where Stalwart sees the client address.

Keep the HTTP setting `clientIpSource` at `peer`. Traefik discards the header with the client address that Caddy sends, unless its configuration trusts Caddy, and this recipe does not change Traefik.

## Mail domain

### DNS records

You create the records by hand at your DNS provider. With the DNS management `Manual` and the DKIM management `Automatic`, Stalwart creates one Ed25519 key and one RSA key for a new domain, signs with them at once and [never rotates them](https://stalw.art/docs/mta/authentication/dkim/rotation/). The DKIM records therefore stay valid until you replace a key yourself.

1. Create an account or an alias `postmaster` in the mail domain. It receives the DMARC and TLS reports.
2. Under Management, Domains, Domains, open the menu of the domain and select View Zone File. It lists the [records](https://stalw.art/docs/server/dns/records/) that Stalwart expects.
3. If the A record of `mail.example.com` comes from a wildcard, first create an explicit A record for this name. A name with its own record, for example the SPF record of type TXT, no longer matches the wildcard.

   Then create these records. Copy the DKIM records from the zone file. If the provider limits the length of a string, split the RSA record into several strings.

   | Name | Type | Value |
   |---|---|---|
   | `test.example.com` | MX | `10 mail.example.com.` |
   | `test.example.com` | TXT | `v=spf1 mx -all` |
   | `mail.example.com` | TXT | `v=spf1 a -all` |
   | `<selector>._domainkey.test.example.com`, one record for each key | TXT | from the zone file |
   | `_dmarc.test.example.com` | TXT | `v=DMARC1; p=reject; rua=mailto:postmaster@test.example.com` |
   | `_smtp._tls.test.example.com` | TXT | `v=TLSRPTv1; rua=mailto:postmaster@test.example.com` |

   The zone file contains the SPF record of the host name only when the host is inside the mail domain. This record covers bounces and reports that the server sends with its host name.

4. Optional: copy the SRV records `_imaps`, `_submissions`, `_jmap`, `_caldavs` and `_carddavs`, so that clients can find the server.
5. Check the records with a public resolver. Send mail only after the DKIM records are visible:

   ```bash
   dig +short @1.1.1.1 MX test.example.com
   dig +short @1.1.1.1 TXT test.example.com
   dig +short @1.1.1.1 TXT mail.example.com
   dig +short @1.1.1.1 TXT _dmarc.test.example.com
   dig +short @1.1.1.1 TXT '<selector>._domainkey.test.example.com'
   dig +short -x '<public IPv4 address>'
   ```

   Some providers, for example Gmail, report the Ed25519 signature as `neutral (no key)`. This is harmless when the RSA signature passes.

Leave out the other records of the zone file:

- `mta-sts`, `autoconfig`, `autodiscover` and `ua-auto-config` point further host names to the server, and Caddy serves only the one from `--host`.
- `_pop3s` announces a port that the recipe does not open.
- `TLSA` changes with every certificate renewal.
- `CAA` allows only the ACME account of Stalwart. If the host name is inside the mail domain, Caddy could then not renew its certificate.

For a domain that still receives mail elsewhere, do not change MX, SPF, DMARC or MTA-STS. When you move the domain later, change MX, SPF and DMARC together. This SPF record allows the hosts of the MX record, so your own mail fails without the new MX record.

#### Option: automatic DNS for a domain in CloudDNS

Stalwart can [write the records itself](https://stalw.art/docs/server/dns/automatic/) and then also rotates the DKIM keys. Its DNS provider type `Netcup` works only for domains that netcup has moved to [CloudDNS](https://stalw.art/docs/server/dns/provider/). Stalwart stores an API key that can change DNS records. The Stalwart documentation does not say how to create this key or which rights it needs.

Create the provider under Settings, Network, DNS, DNS Providers. In the domain, set the DNS management to `Automatic`, select the provider and set `origin` to the zone, for example `example.com`. Before you save, reduce `publishRecords` to `mx`, `spf`, `dkim`, `dmarc` and `tlsRpt`, or to `dkim` for a domain that still receives mail elsewhere. The save replaces existing records of these types. Create the SPF record of `mail.example.com` by hand. The ACME provider can then use the challenge type `Dns01`, with the same `subjectAlternativeNames` as below.

### Certificates

Caddy obtains the certificate for HTTPS. Stalwart needs its own certificate for the ports 25, 465 and 993. Until it has one, it presents a self-signed certificate that clients reject.

Stalwart gets the certificate with the [HTTP-01 challenge](https://stalw.art/docs/server/tls/acme/challenges/). Let's Encrypt requests a token from `http://mail.example.com` on port 80. Caddy redirects the request to HTTPS, and Let's Encrypt [follows the redirect](https://letsencrypt.org/docs/challenge-types/). Caddy, Traefik and the Ingress then forward it to Stalwart. The host must therefore be in Caddy before the first order, and it must stay there for the renewals.

1. Under Settings, TLS, ACME Providers, create a provider with the challenge type `Http01` and a contact address. The default directory is the production directory of Let's Encrypt. You cannot change the directory later. For repeated tests, use a second provider with the staging directory `https://acme-staging-v02.api.letsencrypt.org/directory`.
2. Open the domain `test.example.com`, set the certificate management to `Automatic` and select the provider. Add the full host name `mail.example.com` to `subjectAlternativeNames`, and add no other name. Then save the domain, which starts the order.

   Do not leave [the list](https://stalw.art/docs/server/tls/acme/configuration/) empty. Stalwart then orders names such as `autoconfig.test.example.com` and `mta-sts.test.example.com`, and it includes the host name only when the host is inside the mail domain. If one name fails, the whole order fails.

3. Check the certificate. The issuer is Let's Encrypt, and the only DNS name is the host name:

   ```bash
   openssl s_client -connect mail.example.com:993 -servername mail.example.com < /dev/null 2> /dev/null |
     openssl x509 -noout -text | grep -E 'Issuer:|Not After|DNS:'
   ```

Stalwart renews the certificate automatically. A failed order is under Management, Tasks with its reason, and Stalwart retries most failures at growing intervals. To order again at once, create a task of the type `AcmeRenewal` for the domain there.

### Relay

A new sending address can have a poor reputation, and receivers can treat its mail as spam. An outbound relay reduces this risk.

Before you add the relay, allow outbound TCP to its port, 465 or 587, in the netcup firewall. The prerequisites open only the outbound TCP ports 25 and 443, and 53 for DNS.

1. Under Settings, MTA, Outbound, Routes, create a route of the type `Relay` with the name `smarthost`. Set the host, the port, the user name and the password of the relay. For port 465, turn on `implicitTls`. For port 587, leave it off, because the connection uses STARTTLS.
2. Under Settings, MTA, Outbound, Strategy, set the route expression. Keep the first rule, so that local mail stays local:

   ```json
   {"match": {"0": {"if": "is_local_domain(rcpt_domain)", "then": "'local'"}}, "else": "'smarthost'"}
   ```

3. Replace the SPF record of the mail domain with one that contains the relay, for example `v=spf1 mx include:spf.relay.example.com -all`. Do not add a second record, because a domain can have only one SPF record. With automatic DNS, remove `spf` from `publishRecords` first.
4. Run the action "ReloadSettings".

## Clients

Users sign in with their full address. Mail and calendar programs cannot send a second factor, so an account with two-factor authentication needs an app password for each of them.

| Service | Setting |
|---|---|
| IMAP | `mail.example.com`, port 993, SSL/TLS |
| SMTP | `mail.example.com`, port 465, SSL/TLS |
| CalDAV and CardDAV | `https://mail.example.com` |
| JMAP | `https://mail.example.com/.well-known/jmap` |

Apple Mail can choose port 25 without a sign-in for outgoing mail. The server then answers `Relay not allowed`. Set the outgoing server by hand: port 465, TLS, password sign-in, and the full address as the user name.

### App password for an agent

Give an agent an app password of one account, never the administrator password. Mail content is untrusted input for an agent. A message can contain instructions that the agent must not follow.

1. Sign in at `https://mail.example.com/account` with the account that the agent uses.
2. Under Credentials, App Passwords, create a password with a description and an expiry date.
3. Limit the [permissions](https://stalw.art/docs/ref/permissions/) with the mode `Replace`. Every app password needs `authenticate`. Without `emailSend`, the agent cannot send mail.
4. Copy the password. Stalwart shows it only once.

The IP restriction of an app password works for IMAP and SMTP. For JMAP, CalDAV and CardDAV, Stalwart sees the proxy address, so an address of the agent does not match.

## Limits

- All mail is on the disk of one node. The [copies of the backup](#backup) are on a second node of the same cluster and the same provider. They protect against the loss of the mail node or its disk. They do not protect against the loss of both nodes or of the provider account, or against a cluster administrator who deletes both.
- Nothing takes over when the mail node is lost. You [rebuild the server](#rebuild-after-the-loss-of-the-mail-node) from the newest copy by hand, and mail since that copy is lost.
- A restore needs the encryption key. The server keeps its own copy of the key inside the backed-up data, so store the key outside the cluster.
- Each copy has the size of the compressed database. The `local-path` storage class does not enforce a PVC size, so 15 copies and 20 GB of free space must fit on the backup node, and the database with 3 backups on the mail node. The 15th copy is the new one, because the job copies before it deletes.
- An attacker who controls the mail node cannot write to the copies, but can offer invented backups that are newer than the real ones. The job copies them, and they push out the real copies.
- An alert reaches a person only if Alertmanager has a receiver.
- With DNS records created by hand, Stalwart never rotates the DKIM keys.
- Public DNS blocklists can refuse lookups that arrive through a public DNS resolver, so the spam filter is weaker. A fix is not part of this recipe.
- Mail delivery stops while the node is down. Sending servers normally retry for some days.
- A cluster administrator can read all mailboxes.
- The administration interface is reachable from the internet. Use a strong password and two-factor authentication for the permanent administrator.
- All web clients share the proxy address in the view of Stalwart. A sign-in ban or a scan ban of this address blocks all of them, so the guide [exempts it](#exempt-the-proxy-address). Neither ban then protects the web interface.
- Other pods in the cluster can reach the plain HTTP port 8080.
- The memory request is 512Mi and the limit is 3Gi. A local test with one account held about 520 MiB at the end and 800 MiB at the peak. Stalwart sizes its budget for messages in transit from the container limit, so a lower limit can refuse large messages. The live server used about 215 MiB with one nearly empty mailbox. A full mailbox was not measured live. The server can use more than its request, so Kubernetes can evict it early when the node runs out of memory.

## Backup

The database contains all mail, calendars, contacts, settings and keys. Stalwart [backs it up](https://stalw.art/docs/management/backup/) while it runs, and the recipe copies each backup to the backup node:

- Stalwart writes an encrypted backup every day at 03:00 UTC into its own folder on the mail node. It writes `manifest.json` last, so a folder without this file is not complete.
- The CronJob `stalwart-backup-copy` runs on the backup node at 04:30, 10:30, 16:30 and 22:30 UTC. It takes only complete, encrypted backups, compares every byte with the source, and gives a copy its final name only after that. The mail node has no write access to the copies.
- The mail node keeps the newest 2 complete backups, and the backup node keeps the newest 14. When new backups stop, both nodes keep what they have.
- The job refuses a copy that would leave less than 20 GB free on the backup node.
- The job refuses a backup with a start time [in the future](#delete-a-backup-from-the-future).

Until you complete the next section, no backup exists and the job fails.

### Set up the backup

1. Create a key with `openssl rand -base64 32`, and store it in a password manager outside both nodes. A restore needs this key. The copy inside Stalwart is part of the encrypted backup.
2. Under Settings, Encryption, Symmetric Keys, create an entry with this key.
3. Under Settings, Storage, Data Retention, Backup, set the target to a directory with the path `/var/backups/stalwart`. Select the encryption key, and set the verification to `full`. Keep the daily schedule, because the copy job fails when the newest backup is older than 30 hours.
4. Directly after that, run the action "ReloadSettings" under Management, Actions. Until then, the scheduler does not know the target. A backup by hand can work, but Stalwart skips the daily one without a message. A backup can also fail with "The backup encryption key is not available", and only the task list shows this error.
5. Start one backup by hand. Under Management, Tasks, create a task of the type `StoreMaintenance` with the maintenance type `backup`. A failed backup stays in this list with its reason. A finished backup logs the event `store.data-store-backed-up`.
6. Check that the backup is complete. The command must list a `manifest.json`:

   ```bash
   kubectl -n stalwart exec deployment/stalwart-backup -c serve -- sh -c 'ls -l /backup/backup-*/manifest.json'
   ```

7. Start one copy job by hand. The last line of its log must start with `OK: the newest copy is`:

   ```bash
   kubectl -n stalwart create job stalwart-backup-first --from=cronjob/stalwart-backup-copy
   kubectl -n stalwart logs -f --pod-running-timeout=5m job/stalwart-backup-first
   kubectl -n stalwart delete job stalwart-backup-first
   ```

8. [Test a restore](#test-a-restore).
9. On the next day after 04:30 UTC, check the first daily backup. Read the log of the newest copy job with the commands in [Monitor the backup](#monitor-the-backup). The last line must start with `OK: the newest copy is` and name a backup from about 03:00 UTC. The name has the form `backup-<date>T<time>Z`.

   If the backup is older, look at the lines from about 03:00 UTC in the Stalwart log. It needs [console logging](#console-logging). When Stalwart skipped the backup, the log contains `task-manager.task-scheduled` with `name = "backup"`, but no `task-manager.task-queued` with `type = "backup"`. Then repeat step 4, and check again on the next day.

The network between the nodes is not encrypted, so the job refuses a backup that Stalwart wrote without a key. It then fails until this backup is gone. Set the key as above, and delete the folder with the name from the log of the job:

```bash
kubectl -n stalwart exec deployment/stalwart-backup -c prune -- rm -r '/backup/<name of the backup>'
```

### Monitor the backup

One signal covers a failed backup in Stalwart, a failed copy, a full disk and an unreachable mail node: the time of the last successful job. It must be less than 36 hours ago:

```bash
kubectl -n stalwart get cronjob stalwart-backup-copy -o jsonpath='{.status.lastSuccessfulTime}{"\n"}'
```

If it is older, read the log of the last job:

```bash
kubectl -n stalwart get jobs --sort-by=.metadata.creationTimestamp
kubectl -n stalwart logs 'job/<name of the job>'
```

If the cluster has the [kube-prometheus-stack](../kube-prometheus-stack/README.md) recipe, the install also creates the alert `StalwartBackupCopyMissing`. It fires when no job succeeded for 36 hours, also when none ever succeeded. It reaches a person only if Alertmanager has a receiver. If you add Prometheus later, rerun the install to create the alert.

Check the free disk space of both nodes from time to time. The mail node holds up to 3 backups next to the database. A failed backup can leave an incomplete folder, which stays until two newer complete backups exist, so repeated failures can fill the disk.

### Delete a backup from the future

If the clock of a node is wrong, the name of a backup can be in the future. Such a backup would hide that new backups are missing. The job therefore does not copy it, and it fails until you delete the folder. If such a copy already exists on the backup node, the job also deletes no old copies. While the name is in the future, the mail node neither counts nor deletes the folder. After that time, the folder counts as a normal backup and can push out a real one, so delete it soon.

1. Run `timedatectl` on both nodes, and correct the clock that is wrong. If only the clock of the backup node was wrong, delete nothing and continue with step 4. If the clock of the mail node was behind, start a new backup by hand after the correction, because the mail node can delete a backup that got an old name.
2. Delete the folder on the mail node. The log of the job contains its name:

   ```bash
   kubectl -n stalwart exec deployment/stalwart-backup -c prune -- rm -r '/backup/<name of the backup>'
   ```

3. If the backup node has a copy with this name, delete it there:

   ```bash
   sudo sh -c 'rm -r /var/lib/rancher/k3s/storage/*_stalwart_stalwart-backup-copy/<name of the backup>'
   ```

4. Start one backup and one copy job by hand, as in the steps 5 to 7 of [Set up the backup](#set-up-the-backup).

### Change the backup node

The claim `stalwart-backup-copy` ties the copies to one node. To use another node, delete the CronJob, the claim and its volume. The files stay on the old node. Then rerun the install with the new node:

```bash
kubectl -n stalwart delete cronjob/stalwart-backup-copy
volume="$(kubectl -n stalwart get pvc stalwart-backup-copy -o jsonpath='{.spec.volumeName}')"
kubectl -n stalwart delete pvc/stalwart-backup-copy
kubectl delete pv "${volume}"
netcup-kube install stalwart --node node-1 --backup-node node-3 --host mail.example.com
```

The next job copies the backups that are still on the mail node. When the new node has a copy and the restore test passes, delete the files on the old node. Run both commands on the old node, and check the list before you delete:

```bash
sudo sh -c 'ls -d /var/lib/rancher/k3s/storage/*_stalwart_stalwart-backup-copy'
sudo sh -c 'rm -r /var/lib/rancher/k3s/storage/*_stalwart_stalwart-backup-copy'
```

The pattern matches the directory of every claim with this name that was ever on that node. If the backup node moved away and back, it also matches the directory of the current claim, which holds the live copies. In that case, delete the old directories by their full path. The name of the live directory starts with the volume name that this command prints:

```bash
kubectl -n stalwart get pvc stalwart-backup-copy -o jsonpath='{.spec.volumeName}{"\n"}'
```

### Test a restore

Test the restore regularly, as if the mail node were down. The test uses SSH to the backup node, the key from the password manager and a computer with Docker. It needs neither `kubectl` nor the mail node. The containers have no network access, so the restored server cannot send queued mail or change DNS records. Run the commands on your computer in the root directory of this repository, except where a step names the backup node.

1. On the backup node, list the complete copies. The name contains the start time of the backup:

   ```bash
   sudo sh -c 'ls -d /var/lib/rancher/k3s/storage/*_stalwart_stalwart-backup-copy/backup-*/manifest.json'
   ```

   Pack the newest folder. Set `folder` to its path without `/manifest.json`:

   ```bash
   folder='<path of the folder>'
   sudo tar -c -C "${folder}" . > stalwart-copy.tar
   ```

2. On your computer, fetch and unpack the copy. Then write the key to `restore/backup.key` with an editor:

   ```bash
   scp '<user>@<backup node>:stalwart-copy.tar' .
   mkdir restore
   tar -x -C restore -f stalwart-copy.tar
   ls -l restore/manifest.json
   ```

   The user 2000 in the container must be able to read the files. On Linux, run `chmod -R a+rX restore`.

3. Restore the backup into a new volume. The image is the pinned one of the recipe:

   ```bash
   image="$(. scripts/recipes/recipes.conf && echo "${IMAGE_STALWART}")"
   echo '{"@type": "RocksDb", "path": "/var/lib/stalwart"}' > config.json
   docker volume create stalwart-restore-test
   docker run --rm --network none -v stalwart-restore-test:/var/lib/stalwart \
     -v "${PWD}/config.json:/etc/stalwart/config.json:ro" -v "${PWD}/restore:/restore:ro" \
     "${image}" --config /etc/stalwart/config.json --restore-backup /restore --backup-key-file /restore/backup.key
   ```

4. Start the server, and read the newest message and the calendars of an account. An account with two-factor authentication needs an app password:

   ```bash
   docker run -d --name stalwart-restore-test --network none -v stalwart-restore-test:/var/lib/stalwart \
     -v "${PWD}/config.json:/etc/stalwart/config.json:ro" "${image}"
   docker exec -it stalwart-restore-test curl -k -u user@test.example.com 'imaps://127.0.0.1/INBOX;MAILINDEX=*'
   docker exec -it stalwart-restore-test curl -u user@test.example.com -X PROPFIND -H 'Depth: 1' \
     http://127.0.0.1:8080/dav/cal/user%40test.example.com/
   ```

   To list the events, repeat the last command with the path of a calendar from its output. To read an event, request its path without `-X PROPFIND`.

5. Delete the test files. Delete `stalwart-copy.tar` in your home directory on the backup node too:

   ```bash
   docker rm -f stalwart-restore-test
   docker volume rm stalwart-restore-test
   rm -r restore config.json stalwart-copy.tar
   ```

### Restore

This block replaces the database in the cluster with the backup in the directory `restore`, which you prepare as in the steps 1 and 2 of the test. Everything that arrived after the backup is lost. The volume needs free space for a second copy of the database. Run the whole block:

```bash
bash << 'RESTORE'
set -euo pipefail
trap 'kubectl -n stalwart delete pod stalwart-restore --ignore-not-found' EXIT

image="$(kubectl -n stalwart get statefulset stalwart -o jsonpath='{.spec.template.spec.containers[0].image}')"
kubectl -n stalwart scale statefulset/stalwart --replicas=0
kubectl -n stalwart wait --for=delete pod/stalwart-0 --timeout=120s

kubectl -n stalwart apply -f - << EOF
apiVersion: v1
kind: Pod
metadata:
  name: stalwart-restore
spec:
  automountServiceAccountToken: false
  restartPolicy: Never
  securityContext: {runAsNonRoot: true, runAsUser: 2000, runAsGroup: 2000, fsGroup: 2000, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: restore
      image: "${image}"
      command: [sleep, "86400"]
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"], add: ["NET_BIND_SERVICE"]}}
      volumeMounts:
        - {name: data, mountPath: /var/lib/stalwart}
        - {name: config, mountPath: /etc/stalwart, readOnly: true}
        - {name: restore, mountPath: /restore}
  volumes:
    - name: data
      persistentVolumeClaim: {claimName: stalwart}
    - name: config
      configMap: {name: stalwart}
    - name: restore
      emptyDir: {}
EOF
kubectl -n stalwart wait --for=condition=Ready pod/stalwart-restore --timeout=300s
kubectl -n stalwart exec stalwart-restore -- mkdir /restore/files
COPYFILE_DISABLE=1 tar -c -C restore . | kubectl -n stalwart exec -i stalwart-restore -- tar -x --no-same-owner -C /restore/files
kubectl -n stalwart exec stalwart-restore -- stalwart --config /etc/stalwart/config.json \
  --restore-backup /restore/files --backup-key-file /restore/files/backup.key --force

kubectl -n stalwart scale statefulset/stalwart --replicas=1
RESTORE
```

After an error, the server stays stopped. A failed restore leaves the old database in place, except when it stops during the last step, the exchange of the files. In that case, the next restore names the directory `.stalwart-previous`, which holds the old database. Fix the cause and run the block again. To start the server without a restore, scale it to 1.

### Rebuild after the loss of the mail node

Nothing starts the mail server on another node. You rebuild it by hand from the newest copy, and mail that arrived after this copy is lost.

1. Save the copies off the backup node before you change anything there. The scripts `k3s-uninstall.sh` and `k3s-agent-uninstall.sh` delete `/var/lib/rancher/k3s` with all copies. Follow the steps 1 to 4 of the [restore test](#test-a-restore), and keep `restore` and `stalwart-copy.tar` until the new server works. These steps save only the newest copy. The older copies on the node are lost too, unless you also pack and fetch their folders, each into its own archive.
2. Prepare the cluster:

   - If the control plane still works, remove the lost node, [uninstall](#uninstall) the recipe, and delete the old claims `stalwart` and `stalwart-backup` with the command that the uninstall prints. They are tied to the lost node, and the install refuses them on another one. Keep the claim `stalwart-backup-copy` if the backup node stays the same:

     ```bash
     kubectl delete node '<lost node>'
     netcup-kube install stalwart --uninstall
     ```

   - If the control plane ran only on the lost node, look first for a copy of the [cluster-backup](../cluster-backup/README.md) recipe on the backup node. With such a copy and its private key, follow the guide [Rebuild after the loss of the server node](../cluster-backup/README.md#rebuild-after-the-loss-of-the-server-node) in place of the steps below. It restores the old cluster and keeps the backup node with its copies.

     Set up a new cluster only without such a copy. The backup node must leave the old cluster before it can join the new one, and this deletes the copies on it. Complete step 1 first.

3. Choose the nodes. The recipe needs two different nodes, so add one if only one is left. If the old backup node becomes the mail node, another node must become the backup node. In a cluster that still has the old claim, now run only the delete commands of [Change the backup node](#change-the-backup-node), which are the lines above its install command. The install with the new names for `--node` and `--backup-node` follows in step 4.
4. Prepare the netcup firewall and the reverse DNS entry of the new mail node as in the [prerequisites](#prerequisites), but do not change the A record yet. If the new node has the address of the lost one, the A record already points to it. In that case, keep inbound TCP 25 closed in the netcup firewall until the restore is done.

   Then [install](#install) the recipe, and stop the server directly after it:

   ```bash
   kubectl -n stalwart scale statefulset/stalwart --replicas=0
   ```

   An empty server refuses incoming mail for good, and a stopped one lets the sending servers try again later. A rerun of the install starts the server again, so repeat the command after each rerun. Skip the next steps that the install prints, except the Caddy command, which step 5 uses.
5. Run the [restore](#restore). It also brings back the settings, the accounts and the encryption key, and it starts the server. Then set the A record to the address of the new node, and open inbound TCP 25 if it is closed. When the A record resolves to the new address, add the host to Caddy with the command that the install printed.
6. Sign in with the permanent administrator, and [remove the recovery administrator](#remove-the-recovery-administrator) of the new install.
7. Start one backup and one copy job by hand, as in the steps 5 to 7 of [Set up the backup](#set-up-the-backup). Delete the saved files only after that.

## Upgrade

1. Read the [upgrade guide](https://stalw.art/docs/install/upgrade/) and the release notes of every version since the current one. Security fixes appear only for the newest minor release.
2. Read the digest of the new version, and check that the output lists the platform of the node:

   ```bash
   docker buildx imagetools inspect docker.io/stalwartlabs/stalwart:v1.3.2
   ```

3. Set the version and the digest in `IMAGE_STALWART` in `scripts/recipes/recipes.conf`.
4. Start a backup and a copy job by hand, as in the steps 5 to 7 of [Set up the backup](#set-up-the-backup). An older version can fail to read data that a newer version wrote, so the backup is the only way back.
5. Rerun the install with the same options. The pod restarts, and mail delivery stops for a short time.

`IMAGE_RCLONE` in the same file pins the image of the backup copy. After a change, rerun the install and start one copy job by hand.

## Uninstall

```bash
netcup-kube install stalwart --uninstall
```

Without a TTY, set `CONFIRM=true`. The uninstall removes the mail server, the backup server, the copy job, the NetworkPolicy and the alert. The PVCs, the Secret, the namespace and the storage class stay, and a new install uses them again. The command prints how to delete them.

The copies on the backup node survive the deletion of the claim and of the namespace. The command prints a separate step that deletes them on the node.

The recipe does not change Caddy or the DNS zone. Remove the host name from the Caddyfile and the records from the zone yourself, and close the mail ports in the netcup firewall.
