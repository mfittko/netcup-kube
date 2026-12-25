# stalwart recipe

Runs one [Stalwart](https://stalw.art) server for the mail, calendars and contacts of a small number of people. Clients use IMAP, SMTP, JMAP, CalDAV and CardDAV. The recipe installs the server. You configure domains, accounts, DNS, certificates, relay and backup inside Stalwart, and this guide describes the steps.

The examples use the test subdomain `test.example.com` and the host `mail.test.example.com`. Start with such a subdomain, and do not change the mail records of a domain that still receives mail elsewhere.

## Prerequisites

Node:

- The node has its own public IPv4 address, sends outbound traffic from that address and runs the Caddy edge proxy. Only then can one host name serve mail and HTTPS and match the reverse DNS entry.
- The ports 25, 465 and 993 are free on the node.

Firewall:

- The default [netcup firewall](https://netcup.com/en/helpcenter/documentation/server/firewall) policy blocks SMTP. Remove it in the control panel.
- Allow inbound TCP 25, 465 and 993, next to 80 and 443 for the edge proxy. Allow outbound TCP 25 and 443, and DNS on UDP and TCP 53.
- Use the netcup firewall as the control for the three mail ports. Traffic to them can bypass the `ufw` input rules.

DNS:

- An A record points the host name to the public IPv4 address of the node. Create no AAAA record, because the cluster uses only IPv4.
- The reverse DNS entry of this address is the host name. Set it in the netcup control panel. Many receivers reject mail without it.
- The mail domain is the direct parent of the host name, as in the example. The certificate covers only `test.example.com` and `*.test.example.com`.

Edge proxy:

- Save the Caddyfile on the edge node before each install and each rerun, for example with `sudo cp -p /etc/caddy/Caddyfile /root/Caddyfile.before-stalwart`. The install overwrites the file and restarts Caddy. Settings that are not present in the environment of the edge node, such as the dashboard sign-in, can get lost. After the install, compare both files, restore the missing settings and check the other sites.
- In wildcard mode, the automatic step reports an error. If the wildcard certificate covers the host name, ignore the error. Otherwise add a site for the host name to the Caddyfile yourself.

## Install

```bash
netcup-kube install stalwart --node node-1 --host mail.test.example.com
```

| Option | Environment | Default | Effect |
|---|---|---|---|
| `--node <name>` | `STALWART_NODE` | none, required | Node for the pod and the mail ports. |
| `--host <fqdn>` | `STALWART_HOST` | none, required | Host name for mail and HTTPS. The install adds it to the edge proxy. |
| `--storage <size>` | `STORAGE` | `20Gi` | Size of a new PVC. An existing PVC keeps its size. |
| `--namespace <name>` | | `stalwart` | Namespace to install into. |

Flags take precedence over the environment. The CLI reads `config/netcup-kube.env` only when you run it from the repository root. From any other directory, pass `--env-file <path>`.

The commands in this guide use the default namespace. If you installed with `--namespace`, replace `stalwart` after each `kubectl -n`, and pass the same `--namespace` to every later install command.

The installer refuses a node that does not exist, and a node that differs from the node of the existing PVC. A rerun keeps the PVC and the Secret, ends recovery mode and restores the Ingress.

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

4. Under Management, Domains, create the domain `test.example.com`. Leave the DNS and the certificate management at `Manual` for now.
5. Under Settings, Network, General, set the default hostname to `mail.test.example.com` and the default domain to the new domain.
6. Under Management, Directory, Accounts, create the permanent administrator. Set the role to `Admin`, and add a long random password under Credentials. Use this account only for administration.
7. Set up [console logging](#console-logging).
8. [Exempt the proxy address](#exempt-the-proxy-address). Do this before the server is public, because one request of a scanner can block the web interface for everybody.
9. End recovery mode. When the server is ready again, rerun the install to restore the Ingress:

   ```bash
   kubectl -n stalwart set env statefulset/stalwart STALWART_RECOVERY_MODE=0
   kubectl -n stalwart rollout status statefulset/stalwart --timeout=300s
   netcup-kube install stalwart --node node-1 --host mail.test.example.com
   ```

10. Sign in at `https://mail.test.example.com/admin` with the full address of the permanent administrator. Turn on two-factor authentication at `https://mail.test.example.com/account`, under Credentials, Password.
11. [Remove the recovery administrator](#remove-the-recovery-administrator).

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

### DNS and DKIM

Stalwart can write the [DNS records](https://stalw.art/docs/server/dns/automatic/) through the netcup API. The type `Netcup` works only for domains that netcup has moved to CloudDNS. Its API key differs from the credentials that Caddy uses for the wildcard certificate. The Stalwart documentation does not say how to create the key or which rights it needs. If the domain is not in CloudDNS, the DNS-01 certificate in this guide is not available with netcup DNS.

Stalwart stores the key, and the key can change DNS records. Treat the server and its backups accordingly.

1. Under Settings, Network, DNS, DNS Providers, create a provider of the type `Netcup` with the API key.
2. Under Settings, Network, Services, remove `pop3` and `managesieve`, because the recipe does not open their ports. The records then do not announce them.
3. Create an ACME provider as described in step 1 of [Certificates](#certificates).
4. Open the domain. Set the DNS management to `Automatic`, select the provider, and set `origin` to the zone, for example `example.com`. Keep the DKIM management at `Automatic`. Do not save yet. The save publishes every type in `publishRecords`, and the default set contains all types of the next table.
5. Select the record types in `publishRecords`, and then save the domain:

   | Record types | Test subdomain | Domain that still receives mail elsewhere |
   |---|---|---|
   | `dkim` | yes | yes |
   | `srv` | yes | no, while clients use the other server |
   | `mx`, `spf`, `dmarc`, `tlsRpt` | yes | no |
   | `mtaSts` | no | no |
   | `autoConfig`, `autoConfigLegacy`, `autoDiscover` | no | no |
   | `caa` | no | no |

6. Create an account or an alias `postmaster`. It receives the DMARC and TLS reports.

For the selected types, Stalwart replaces the existing `MX`, `SRV` and SPF records of the domain, and the TXT records for DMARC at `_dmarc` and for TLS-RPT at `_smtp._tls`. If you remove a type later, its records stay in the zone. `mtaSts` and the autoconfiguration types point further host names to the server, and the edge proxy serves only the one from `--host`. A `caa` record allows only the ACME account of Stalwart, so Caddy could not renew its certificate for the same host name.

The records have these values:

| Record | Value |
|---|---|
| MX | `mail.test.example.com` |
| SPF | `v=spf1 mx -all` |
| DKIM | One key each for Ed25519 and RSA. Stalwart rotates them with automatic DNS management. |
| DMARC | `v=DMARC1; p=reject` with the report address `postmaster` |

When you move a domain to Stalwart later, add `mx`, `spf`, `dmarc` and `tlsRpt` together. SPF allows the hosts of the MX record, so SPF without MX makes your own mail fail.

Check the records with a public resolver. The menu of the domain shows the DKIM selectors under View Zone File:

```bash
dig +short @1.1.1.1 MX test.example.com
dig +short @1.1.1.1 TXT test.example.com
dig +short @1.1.1.1 TXT _dmarc.test.example.com
dig +short @1.1.1.1 TXT '<selector>._domainkey.test.example.com'
dig +short -x '<public IPv4 address>'
```

### Certificates

Caddy obtains the certificate for HTTPS. Stalwart needs its own certificate for the ports 25, 465 and 993. Until it has one, it presents a self-signed certificate that clients reject.

1. Under Settings, TLS, ACME Providers, create a provider with the challenge type `Dns01` and a contact address. The default directory is the production directory of Let's Encrypt. For repeated tests, use a second provider with the staging directory `https://acme-staging-v02.api.letsencrypt.org/directory`.
2. Open the domain, set the certificate management to `Automatic` and select the provider. DNS-01 requires the automatic DNS management. The certificate covers the domain and its wildcard.
3. Check the certificate:

   ```bash
   openssl s_client -connect mail.test.example.com:993 -servername mail.test.example.com < /dev/null
   ```

Failed orders are under Management, Tasks. If a DNS record appears too late, increase `propagationTimeout` of the DNS provider.

### Relay

A new sending address can have a poor reputation, and receivers can treat its mail as spam. An outbound relay reduces this risk.

Before you add the relay, allow outbound TCP to its port, 465 or 587, in the netcup firewall. The prerequisites open only the outbound TCP ports 25 and 443, and 53 for DNS.

1. Under Settings, MTA, Outbound, Routes, create a route of the type `Relay` with the name `smarthost`. Set the host, the port, the user name and the password of the relay. For port 465, turn on `implicitTls`. For port 587, leave it off, because the connection uses STARTTLS.
2. Under Settings, MTA, Outbound, Strategy, set the route expression. Keep the first rule, so that local mail stays local:

   ```json
   {"match": {"0": {"if": "is_local_domain(rcpt_domain)", "then": "'local'"}}, "else": "'smarthost'"}
   ```

3. Remove `spf` from `publishRecords`. The existing SPF record stays in the zone. Replace it with one that contains the relay, for example `v=spf1 mx include:spf.relay.example.com -all`. Do not add a second record, because a domain can have only one SPF record.
4. Run the action "ReloadSettings".

## Clients

Users sign in with their full address. Mail and calendar programs cannot send a second factor, so an account with two-factor authentication needs an app password for each of them.

| Service | Setting |
|---|---|
| IMAP | `mail.test.example.com`, port 993, SSL/TLS |
| SMTP | `mail.test.example.com`, port 465, SSL/TLS |
| CalDAV and CardDAV | `https://mail.test.example.com` |
| JMAP | `https://mail.test.example.com/.well-known/jmap` |

### App password for an agent

Give an agent an app password of one account, never the administrator password. Mail content is untrusted input for an agent. A message can contain instructions that the agent must not follow.

1. Sign in at `https://mail.test.example.com/account` with the account that the agent uses.
2. Under Credentials, App Passwords, create a password with a description and an expiry date.
3. Limit the [permissions](https://stalw.art/docs/ref/permissions/) with the mode `Replace`. Every app password needs `authenticate`. Without `emailSend`, the agent cannot send mail.
4. Copy the password. Stalwart shows it only once.

The IP restriction of an app password works for IMAP and SMTP. For JMAP, CalDAV and CardDAV, Stalwart sees the proxy address, so an address of the agent does not match.

## Limits

- All mail is on the disk of one node. Without a backup outside the cluster, a disk failure loses it. The `local-path` storage class does not enforce the PVC size.
- Mail delivery stops while the node is down. Sending servers normally retry for some days.
- A cluster administrator can read all mailboxes.
- The administration interface is reachable from the internet. Use a strong password and two-factor authentication for the permanent administrator.
- All web clients share the proxy address in the view of Stalwart. A sign-in ban or a scan ban of this address blocks all of them, so the guide [exempts it](#exempt-the-proxy-address). Neither ban then protects the web interface.
- Other pods in the cluster can reach the plain HTTP port 8080.
- The memory request of 1Gi and the limit of 3Gi are unmeasured start values.

## Backup

The database contains all mail, calendars, contacts, settings and keys. Stalwart [backs it up](https://stalw.art/docs/management/backup/) while it runs, to S3-compatible storage outside the cluster.

1. Create a key with `openssl rand -base64 32`, and store it in a password manager outside the server. A restore needs this key. The copy inside Stalwart is part of the encrypted backup.
2. Under Settings, Encryption, Symmetric Keys, create an entry with this key.
3. Create a bucket at another provider, and access credentials that allow only `s3:PutObject`.
4. Under Settings, Storage, Data Retention, Backup, set the target to `S3` with the bucket, the region and the credentials. For a provider that is not in the list, select the region `Custom` and enter its URL. Set `keyPrefix`, for example `mail/`, select the encryption key, and set the verification to `full`. This check needs free disk space for one compressed backup.
5. Add a lifecycle rule to the bucket that deletes old objects. Stalwart never deletes old backups.

The backup runs daily at 03:00 unless you change the schedule. A finished backup logs the event `store.data-store-backed-up`. A failed backup is under Management, Tasks. To start a backup at once, create a task of the type `StoreMaintenance` with the maintenance type `backup` there.

### Test a restore

Test the restore regularly on a computer with Docker. The containers have no network access, so the copy cannot send queued mail or change DNS records. Use the image from `IMAGE_STALWART` in `scripts/recipes/recipes.conf`.

1. Create a directory `restore`. Download the content of one complete backup folder directly into it, so that `restore/manifest.json` exists. The folder name starts with `backup-`. Use credentials that can read the bucket. Write the key to `restore/backup.key`. The user 2000 in the container must be able to read the files.
2. Restore the backup into a new volume. If the backup is not encrypted, omit `--backup-key-file`:

   ```bash
   image="$(. scripts/recipes/recipes.conf && echo "${IMAGE_STALWART}")"
   echo '{"@type": "RocksDb", "path": "/var/lib/stalwart"}' > config.json
   docker volume create stalwart-restore-test
   docker run --rm --network none -v stalwart-restore-test:/var/lib/stalwart \
     -v "${PWD}/config.json:/etc/stalwart/config.json:ro" -v "${PWD}/restore:/restore:ro" \
     "${image}" --config /etc/stalwart/config.json --restore-backup /restore --backup-key-file /restore/backup.key
   ```

3. Start the server, and read the newest message and the calendars of an account. An account with two-factor authentication needs an app password:

   ```bash
   docker run -d --name stalwart-restore-test --network none -v stalwart-restore-test:/var/lib/stalwart \
     -v "${PWD}/config.json:/etc/stalwart/config.json:ro" "${image}"
   docker exec -it stalwart-restore-test curl -k -u user@test.example.com 'imaps://127.0.0.1/INBOX;MAILINDEX=*'
   docker exec -it stalwart-restore-test curl -u user@test.example.com -X PROPFIND -H 'Depth: 1' \
     http://127.0.0.1:8080/dav/cal/user%40test.example.com/
   ```

   To list the events, repeat the last command with the path of a calendar from its output. To read an event, request its path without `-X PROPFIND`.

4. Delete the copy:

   ```bash
   docker rm -f stalwart-restore-test
   docker volume rm stalwart-restore-test
   rm -r restore config.json
   ```

### Restore

This block replaces the database in the cluster with the backup in the directory `restore`, which you prepare as in step 1 of the test. Everything that arrived after the backup is lost. The volume needs free space for a second copy of the database. Run the whole block. If the backup is not encrypted, remove the option `--backup-key-file` with its value.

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

If the node is lost, remove it from the cluster, [uninstall](#uninstall) the recipe and delete the old PVC. Install the recipe on the new node, and change the A record and the reverse DNS entry. Then run the restore, and [remove the recovery administrator](#remove-the-recovery-administrator) of the new install.

## Upgrade

1. Read the [upgrade guide](https://stalw.art/docs/install/upgrade/) and the release notes of every version since the current one. Security fixes appear only for the newest minor release.
2. Read the digest of the new version, and check that the output lists the platform of the node:

   ```bash
   docker buildx imagetools inspect docker.io/stalwartlabs/stalwart:v1.3.2
   ```

3. Set the version and the digest in `IMAGE_STALWART` in `scripts/recipes/recipes.conf`.
4. Make a [backup](#backup), and wait until it is complete. An older version can fail to read data that a newer version wrote, so the backup is the only way back.
5. Rerun the install with the same options. The pod restarts, and mail delivery stops for a short time.

## Uninstall

```bash
netcup-kube install stalwart --uninstall
```

Without a TTY, set `CONFIRM=true`. The PVC, the Secret and the namespace stay, and a new install uses them again. The command prints how to delete them. Do not pass `--host`, because the CLI would add the host name to the edge proxy again.

The host name stays in the Caddyfile, and the DNS records stay in the zone. Remove both yourself, and close the mail ports in the netcup firewall.
