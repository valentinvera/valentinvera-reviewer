# App-only egress

The review worker is intended to open HTTPS only to `api.github.com:443` and
`opencode.ai:443`. A small Squid process would accept CONNECT tunnels for those
exact names. The app network is internal. Host rules for the two app bridges
are meant to run before Docker, UFW and Tailscale rules, and they do not change
any other project or the host OUTPUT chain.

Nothing here has been proven on the production host. A cloud VM running Docker
29.1.3 without user namespaces did not deliver Ethernet frames between two
containers on the app bridge: the client sent SYNs to the proxy MAC, nftables
drop counters did not move, and the proxy veth received nothing. The host
could open TCP to Squid on the same address. A single-homed container on that
bridge also received nothing. Published ports on that internal network stayed
unset. GitHub, OpenCode, the long quiet tunnel, and containment were not
reached. Do not activate this on production from that result.

This directory does not deploy the production host. The static checks do not
show that the network controls work.

## What is enforced

- The app container sets DNS to `127.0.0.1`. Docker 29 still writes its stub
  resolver, `127.0.0.11`, into `resolv.conf`, and forwards that stub only to
  the configured upstream. The entrypoint refuses any other nameserver or
  upstream, and it refuses to start if `example.com` resolves. The stub then
  has nowhere to send a lookup. The proxy keeps normal Docker DNS so it can
  resolve the two allowed names.
- The app network is `internal: true`. The entrypoint also refuses to start
  if a direct TCP handshake to `1.1.1.1:443` succeeds. That check is present
  so a routable network fails closed. On the hosting Docker 29.9.2 the
  same-bridge TCP check did succeed. The cloud VM bridge failure is a
  different machine and was not rerun.
- With `EGRESS_REQUIRED=1`, the entrypoint refuses a missing proxy URL, a
  different proxy URL, or any `NO_PROXY` value. It accepts only the production,
  CI and staging proxy URLs.
- Squid allows CONNECT to port 443 for the two names. It refuses IP literals,
  other ports, other names, and destinations in private, loopback, link-local,
  CGNAT, metadata and documentation ranges. It does not decrypt TLS and it does
  not log URL paths.
- `read_timeout` is 35 minutes. The deployed model deadline is 10 minutes when
  `AI_TIMEOUT_MS` is unset, and the application cap is 30 minutes.
- `internal: true` removes the default route. It does not stop a packet on
  that bridge from reaching the host gateway, a link-local address, or another
  container on the same bridge. Those paths are covered only after the scoped
  nft tables are installed. The tables are `inet` and `bridge`, both named for
  the stage, at priority -150, which is before the priority-0 filter chains
  Docker and Tailscale use. There is no OUTPUT chain and no flush. Traffic
  that does not arrive on one of the four stage bridges is left to the later
  chains.

| Bridge  | To the host                                                                                       | New flow that stays allowed                                                                                   | Reply                      | Everything else on that bridge                                                                 |
| ------- | ------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------- | -------------------------- | ---------------------------------------------------------------------------------------------- |
| App     | IPv6 dropped; established IPv4 kept; other IPv4 dropped                                           | TCP to the proxy on port 3128. A stage table also accepts UDP and TCP port 53 to that stage's sink `.9` only. | established conntrack only | dropped, including IPv6 and a new flow whose source port is 3128                               |
| Ingress | IPv4 and IPv6 dropped, including an established session from the host                             | TCP from the relay `.2` to the app `.10` on the one listen port                                               | established conntrack only | dropped, including a new session from the app to the relay and a new flow from the listen port |
| Publish | IPv6 dropped; established IPv4 kept; other new IPv4 dropped                                       | none                                                                                                          | established conntrack only | dropped, including IPv6 and a new flow whose source port is the listen port                    |
| Egress  | inet INPUT drops host-local IPv4 except an established session. Bridge INPUT is a different hook. | Routed TCP 443 only after the bogon drop. Same-bridge TCP 443, and a stage fixture on 8443 before that drop.  | established conntrack only | other new IPv4 and IPv6 dropped. No source-port accept.                                        |

A source port does not prove an established reply. The bridge rules accept
`ct state established,related` and the directional new flows above. They do
not accept a new flow because it comes from port 3128, port 443, or the listen
port. Production install does not pass the fixture address or the DNS sink,
so port 8443 and the sink's port 53 are not allowed there. The fixture
address is inside `172.16.0.0/12`, and the stage exception is placed before
the bogon drop so the quiet oracle can still reach it after the rules are
installed. The stage DNS sink is a container on the app bridge. Without an
exception, that bridge drops the client's lookup before it arrives. The stage
table accepts only the sink address `172.30.<octet>.9` on UDP and TCP port 53.
The sink runs as uid 10001 and sets `net.ipv4.ip_unprivileged_port_start=0`
in its own network namespace so it can bind port 53. It does not add
`NET_BIND_SERVICE`. A failed bind exits. The production app's only configured
resolver remains `127.0.0.1`.

A direct query to the sink is the sink's own answer: the canary is NOERROR
with `192.0.2.55`, and any other name is REFUSED (rcode 5) with no answer
records. A query to the stage client's Docker stub at `127.0.0.11` is a
different reply. Docker 29's embedded resolver (`forwardExtDNS`) returns an
upstream NOERROR answer unchanged, so the canary through the stub is
`192.0.2.55` and the sink logs that question. The same function treats an
upstream REFUSED as a reason to try the next server. The stage client has
only the sink, so the stub discards that REFUSED and answers SERVFAIL
(rcode 2) with no records. The question still reached the sink. SERVFAIL
from the stub is that Docker behavior, not a second policy and not a
successful answer.

Bridge INPUT and inet INPUT are not the same decision. Bridge INPUT sees a
frame whose Ethernet destination is that bridge. On the egress bridge, the
proxy's route to the public internet uses the gateway MAC, so a new TCP port
443 frame hits bridge INPUT before the host decides whether to route it.
Accepting that frame there is not permission to deliver it to a host service
and it is not permission to skip the bogon check. inet INPUT still drops a
packet the route lookup delivers to the host, including port 443. inet FORWARD
still drops bogons, then accepts TCP 443, then drops every other packet
forwarded from that bridge. App, ingress, and publish bridge INPUT do not
accept this routed exception. One host run recorded 9 IPv4 drops in egress
bridge INPUT and zero packets on both port 443 forward rules while GitHub
timed out. Those counters are compatible with this gate. They do not identify
the nine frames, and this text is not a claim that the next run will pass.

The previous static check grepped the publish-bridge drop and the
`--ingress-network` rollback filter. It did not require the ingress bridge to
appear in the rendered rules, so the second app interface was uncovered. The
check now parses the ruleset.

## Limits that remain

- The production unit loads the named tables before `docker.service` starts.
  A script test covers that order. This checkout has not rebooted the host,
  so the boot path is not proven on the machine that is already running.
- A request that is allowed to `api.github.com` or `opencode.ai` can still send
  data to those APIs. This filter does not read the review body.
- `opencode.ai` is behind Cloudflare. A CONNECT proxy that does not decrypt TLS
  cannot tell a real OpenCode response from another site reached with the same
  SNI.
- `proxy: false` in process code cannot leave the internal network, but it also
  cannot use the proxy. That fails closed only while the app network stays
  internal and the host rules stay installed.
- The image entrypoint does nothing when `EGRESS_REQUIRED` is unset, so an
  older compose file still boots. With `EGRESS_REQUIRED=1` it refuses to start
  unless `/run/egress-ready/ready` contains `reviewer_egress`. The running
  production image does not have that check until it is rebuilt. The unit
  order is what keeps the current image from starting before the tables.

## Staging

Use a separate Compose project, a different loopback port, and empty
directories. Do not mount production data, backups or secrets.

```sh
docker build -t valentinvera-reviewer-egress:staging \
  -f deploy/egress/Dockerfile deploy/egress
docker build -t valentinvera-reviewer-ingress:staging \
  -f deploy/egress/Dockerfile.ingress deploy/egress
docker compose --env-file deploy/egress/staging.env.example \
  -f deploy/egress/compose.yml up -d proxy
```

Fill `REVIEWER_IMAGE` and three empty directories before starting the `app`
profile. Suggested host values:

| Setting            | Staging                   | CI                   | Production              |
| ------------------ | ------------------------- | -------------------- | ----------------------- |
| Project            | `reviewer-egress-staging` | `reviewer-egress-ci` | `valentinvera-reviewer` |
| Loopback port      | `13100`                   | `13111`              | `3000`                  |
| App subnet         | `172.30.210.0/24`         | `172.30.209.0/24`    | `172.30.208.0/24`       |
| Proxy (app)        | `172.30.210.2`            | `172.30.209.2`       | `172.30.208.2`          |
| App                | `172.30.210.3`            | `172.30.209.3`       | `172.30.208.3`          |
| App `ip_range`     | `172.30.210.128/25`       | `172.30.209.128/25`  | `172.30.208.128/25`     |
| Proxy (egress)     | `172.30.218.2`            | —                    | `172.30.216.2`          |
| Ingress relay      | `172.30.221.2`            | —                    | `172.30.219.2`          |
| Ingress upstream   | `172.30.221.10`           | —                    | `172.30.219.10`         |
| Ingress publish IP | `172.30.222.2`            | —                    | `172.30.220.2`          |
| App bridge         | `br-vvr-stga`             | `br-vvr-cia`         | `br-vvr-app`            |
| Egress bridge      | `br-vvr-stge`             | `br-vvr-cie`         | `br-vvr-egress`         |
| nft table          | `reviewer_egress_staging` | `reviewer_egress_ci` | `reviewer_egress`       |

Every container attachment uses a fixed `ipv4_address`. Each network's
`ip_range` is the upper `/25` of its `/24`, so the dynamic pool never
overlaps `.1`–`.10` (gateway, proxy, app, stage sink/neighbor, ingress
ends). Do not use IPAM `aux_addresses` for those fixed IPs: on Docker 29
that reservation collides with the matching `ipv4_address` (`Address
already in use`). Production and staging pin proxy and ingress with
`EGRESS_PROXY_IMAGE` and `EGRESS_INGRESS_IMAGE` (no host `build:`). The
IPAM keys (`APP_IP`, `APP_IP_RANGE`, `PROXY_EGRESS_IP`, `EGRESS_IP_RANGE`,
`INGRESS_IP_RANGE`, `INGRESS_PUBLISH_IP`, `PUBLISH_IP_RANGE`) are listed
with defaults in `production.env.example` and `staging.env.example`.
Existing networks must be recreated for a changed `ip_range` to take
effect.

The names in the table above are examples. The host harness does not reuse a
name, subnet, bridge, port, or nft table that already exists, including those
examples and the production bridge `br-f5d584fd553b`.

`deploy/egress/test-egress.sh` only runs secret-free static checks. It does
not start containers. The host command is:

```sh
sudo deploy/egress/host-stage.sh run --stage-dir /var/tmp/vvr-stage-manual
```

Use an empty stage directory. The harness allocates a project `vvrst` plus six
hex digits, bridges `br-vvr-s<suffix>a`, `e`, `i` and `p`, four free
`172.30.0.0/16` /24s outside the examples above, and a loopback port in
20000-20899. It will not reuse the retained `a41b73`, `e7b421`, `b83c52`, `7fa384`, or `4dc812` stages. It renders Compose
and refuses the result if the app network is
not internal or if a capability, the host network, or the Docker socket
appears. It does not mount production data, backups, or secrets.

It stops before creating those resources when any planned name is already
present. Built-in networks such as `host` and `none` have no IPAM config.
That is recorded as a network with no subnet. A failed `docker network
inspect` stops the run and prints the inventory collected so far. On a later
failure the harness runs `docker compose stop` and prints the
inventory. It does not run `docker compose down`, `docker rm`, `docker run
--rm`, or nft rollback. Stopped containers, networks, the stage directory, and
any nft table that was installed stay on the host. `host-stage.sh stop --plan
<stage>/plan` stops containers and leaves the nft table in place. Rollback is
a separate `host-rules.sh rollback --confirm-stopped` after those containers
are stopped, and it refuses while one is still running.

Worst case is about 30 minutes: up to 10 minutes to build the proxy image, two
310 second quiet TLS fixtures, and the shorter HTTPS checks. The same quiet
request runs before the rules and again after them. A success before the rules
is not the post-rule result. If the app cannot open TCP to the proxy, or the
published port does not answer, the harness stops there. That path does not
call GitHub or OpenCode and does not install nft. The quiet fixture is not
shortened below 310 seconds.

After the rules are installed, loopback and the allowed GitHub path are checked,
and the 310 second quiet tunnel runs again before any negative case. A miss in
one negative case is recorded and the others still run. A completed handshake
on a flow that should be denied stops the run immediately. The result is not
success while any required case is failed or not exercised.

The source-port checks bind port 3128 on the address the client uses toward the
proxy, and port 8080 on the ingress address the health listener uses. The
address is read only after the datagram socket finishes connecting. The health
listener is asked to release port 8080 and is restored afterward; loopback
health has to answer again. Source port 8080 must first complete a handshake
to a listener on that same address. `stage-route.sh` opens the stage client's
Docker netns file, checks the container id, compose project, service, name,
running state, and cgroup, and refuses the host namespace, the caller's
namespace, and any sandbox shared with another container. It enters only that
pinned descriptor. It does not pass a process id to `nsenter`. The route is
one /32 for the fixture address via the proxy, so the numeric TCP and the
`proxy: false` TLS fetch are real packets. They count only when the app-bridge
drop moves. The proxied fixture request has to return 200 first, with the
fixture name as SNI on the direct attempt. DNS failure is a separate case.

The production app's only configured stub forwarder is `127.0.0.1`. The stage
client's only forwarder is a resolver on the app network. That resolver
answers `canary.stage.test` and refuses every other name, and it records the
question. A SERVFAIL with no record is not a pass. UDP and TCP port 53 toward
`192.0.2.1`, and UDP port 53 toward the app gateway, are separate drop checks.
The proxy keeps the host resolver so the allowed HTTPS names still resolve.
The host resolver is not changed.

IPv6 is checked by inspecting the four stage networks and their containers. A
pass means IPv6 is disabled. It is not a runtime filter proof. The redirect
case keeps the 302 and the proxy 403. OpenCode is requested again after the
rules. A new stage container is the cold neighbor: its ARP entry must be
absent, then present, and the TCP attempt must hit the drop counter. No host
or production neighbor table is flushed. Stopping the proxy is a 15 second
observation, and the allowed GitHub path has to work again after it starts.

These rows are not a production deployment. They do not prove boot, deploy, or
startup before the tables exist. The stage harness does not Trivy-scan Squid
or socat; Deploy on `main` does before pushing those images to GHCR. An
allowed API request can still carry data out. A counter that does not move
is not exercised, and any case that is not `PASS` makes the harness exit
nonzero.

Docker programs a published port on the container's default-gateway network.
An internal-only container has no gateway, so Docker 29.9.2 accepted the
requested mapping and left `NetworkSettings.Ports` null. That is what the
host observed for `127.0.0.1:20831`. The app stays on internal networks only.
A separate socat process is the loopback publisher. It joins one internal
network with the app and one ordinary network that exists so Docker has a
gateway to publish `127.0.0.1`. It listens on one unprivileged port and
connects only to `172.30.<octet>.10` on that same port. It is not attached to
the proxy network. Its publish network has masquerade disabled. Once the
scoped nft table is installed, new packets from that publish bridge are
dropped and established replies are kept. The host has run this relay, and
loopback health passed once after the tables were installed. The post-rule
GitHub request on that run timed out. The second quiet tunnel and the
source-port checks have not passed. The cloud VM bridge failure was not
rerun and is not evidence about this host.

The relay image uses the same Alpine digest as the proxy and `socat=1.8.1.3-r0`.
It runs as uid 65534, read-only, with every capability
dropped. It has no secret, data, backup, or Docker socket mount. A compromised
relay can still try to use the publish-network route until those nft rules
exist, and it can open TCP to the single app address it is given. It cannot
see the proxy allowlist path because it is not on that network. Allowed-API
exfiltration from the app remains.

Commands the harness uses and does not install: `timeout`, `flock`, `nft`,
`openssl`, `docker`, `ss`, `ip`, `awk`, `curl`, and `od`.

## Host activation

The egress path is already active on the hosting server from commit
`befc8b79c8e7b61c7556babb1eb5a3a18c955a1a`. `host-stage.sh` still does not
install the unit or recreate the production app. The steps below update that
running setup so the tables load before Docker and a later deploy keeps the
env. They were not run from this checkout.

Snapshot the current files first:

```sh
sudo cp -a /usr/local/sbin/valentinvera-reviewer-egress /var/tmp/reviewer-egress-bin.prev
sudo cp -a /etc/systemd/system/valentinvera-reviewer-egress.service /var/tmp/reviewer-egress-unit.prev
sudo cp -a /usr/local/sbin/deploy-app /var/tmp/deploy-app.prev 2>/dev/null || true
sudo cp -a /srv/apps/valentinvera-reviewer/compose.yml /var/tmp/reviewer-compose.prev.yml
sudo cp -a /srv/apps/valentinvera-reviewer/production.env /var/tmp/reviewer-production.prev.env
sudo cp -a /srv/apps/valentinvera-reviewer/.deploy.env /var/tmp/reviewer-deploy.prev.env
sudo cp -a /etc/systemd/system/docker.service.d/valentinvera-reviewer-egress.conf /var/tmp/reviewer-egress-docker-dropin.prev 2>/dev/null || true
sudo cp -a /etc/sudoers.d/valentinvera-reviewer-egress /var/tmp/reviewer-egress-sudoers.prev 2>/dev/null || true
sudo cp -a /etc/tmpfiles.d/valentinvera-reviewer-egress.conf /var/tmp/reviewer-egress-tmpfiles.prev 2>/dev/null || true
```

Install the new files and reload the unit. `install --before-bridges` loads
rules named `br-vvr-app` and the other fixed bridges before those interfaces
exist. When both tables already match, the same command prints `already
installed` and does not run `nft -f`. The ForceCommand `deploy` user is not
root, so `deploy-app` runs the egress binary through `sudo -n` with the
narrow sudoers entry below. Create the shared flock file before the next
deploy.

```sh
sudo install -m 0755 deploy/egress/host-rules.sh /usr/local/sbin/valentinvera-reviewer-egress
sudo install -m 0644 deploy/egress/valentinvera-reviewer-egress.service /etc/systemd/system/valentinvera-reviewer-egress.service
sudo install -m 0755 deploy/egress/deploy-app.sh /usr/local/sbin/deploy-app
sudo install -D -m 0644 deploy/egress/docker.service.d.conf \
  /etc/systemd/system/docker.service.d/valentinvera-reviewer-egress.conf
sudo install -D -m 0440 deploy/host/sudoers.d/valentinvera-reviewer-egress \
  /etc/sudoers.d/valentinvera-reviewer-egress
sudo visudo -cf /etc/sudoers.d/valentinvera-reviewer-egress
sudo install -D -m 0644 deploy/host/tmpfiles.d/valentinvera-reviewer-egress.conf \
  /etc/tmpfiles.d/valentinvera-reviewer-egress.conf
sudo systemd-tmpfiles --create /etc/tmpfiles.d/valentinvera-reviewer-egress.conf
sudo systemctl daemon-reload
sudo systemctl enable valentinvera-reviewer-egress.service
sudo systemctl restart valentinvera-reviewer-egress.service
sudo test -f /run/valentinvera-reviewer-egress/ready
sudo grep -qx reviewer_egress /run/valentinvera-reviewer-egress/ready
```

Copy `deploy/egress/compose.yml` over the host compose file. Merge the new
keys from `deploy/egress/production.env.example` into the host
`production.env` (and `.deploy.env`) without changing the three directory
lines: `APP_IP`, `APP_IP_RANGE`, `PROXY_EGRESS_IP`, `EGRESS_IP_RANGE`,
`INGRESS_IP_RANGE`, `INGRESS_PUBLISH_IP`, `PUBLISH_IP_RANGE`, plus
`EGRESS_PROXY_IMAGE` and `EGRESS_INGRESS_IMAGE` (and remove
`EGRESS_IMAGE_TAG`). The new compose file still mounts
`/run/valentinvera-reviewer-egress` read-only at `/run/egress-ready` and
no longer builds proxy or ingress on the host. Recreate the networks (or
the whole project) so the `ip_range` pools apply, then start proxy, relay,
and app only after the marker exists:

```sh
sudo docker compose --env-file /srv/apps/valentinvera-reviewer/production.env \
  -f /srv/apps/valentinvera-reviewer/compose.yml up -d proxy ingress
sudo docker compose --env-file /srv/apps/valentinvera-reviewer/production.env \
  -f /srv/apps/valentinvera-reviewer/compose.yml --profile app up -d app
curl -fsS http://127.0.0.1:3000/health
```

The running app image checks the marker only after it is rebuilt with this
entrypoint. Until then, the unit order is the gate. The app healthcheck in
`compose.yml` is exec-form `env -u` for `HTTPS_PROXY`, `HTTP_PROXY`,
`ALL_PROXY` and their lowercase forms, then `bun -e` fetching loopback
`/health`. Do not set `NO_PROXY`. Keep the host-managed `.env` next to
`compose.yml` (GitHub App / AI / queue secrets); it is never committed.

`nftables.service` is disabled on the host and `netfilter-persistent` is not
installed. Do not enable either. This unit loads `inet reviewer_egress` and
`bridge reviewer_egress`. Docker and Tailscale rewrites do not delete a
separate nft table. A reboot drops the tables. The enabled unit loads them
again before `docker.service`. Docker requires that unit, so the daemon and
the `unless-stopped` app stay down if the rules are not installed. `restart`
of the egress unit is safe while the tables match. A table that does not
match is left in place and the command fails. Do not restart Docker while
applying this drop-in. The next start of Docker is what uses it.

If `restart` or `/health` fails, restore the snapshotted binary, unit,
compose file, and env files, remove
`/etc/systemd/system/docker.service.d/valentinvera-reviewer-egress.conf`,
then `systemctl daemon-reload`. Do not restart Docker and do not start the
previous unit: that oneshot refuses while the tables exist and does not
delete them. Bring the previous compose file back and start the previous app
image. `/usr/local/sbin/reviewer-egress-rollback` is the full activation
rollback. It removes the nft tables and restores the pre-egress app, so it is
the wrong command for undoing only this boot change.

`deploy/egress/deploy-app.sh` is what a merge to `main` runs. It keeps
`production.env` and `.deploy.env` as the same full file, pulls and updates
`REVIEWER_IMAGE`, `EGRESS_PROXY_IMAGE`, and `EGRESS_INGRESS_IMAGE` to the
same commit SHA, and refuses to start the app when the readiness file is
absent. Proxy and ingress containers are recreated only when their pulled
image digests differ from the running containers. A failed health check
writes all three previous image refs back and restores proxy, ingress, and
app. It does not delete the networks, the tables, or run `compose down`.
The backup mount stays because `REVIEWER_BACKUP_DIR` is part of that file.

## GHCR proxy and ingress images (host migration)

Do this on the production host **before** merging the Deploy change that
builds and pushes those packages. The ForceCommand interface stays
`valentinvera-reviewer <sha>` (one tag). The Deploy workflow builds,
Trivy-scans, and pushes:

- `ghcr.io/valentinvera/valentinvera-reviewer:<sha>`
- `ghcr.io/valentinvera/valentinvera-reviewer-egress:<sha>`
- `ghcr.io/valentinvera/valentinvera-reviewer-ingress:<sha>`

The app package is already public and linked to this repository. Deploy
still `docker login`s with the Actions `GITHUB_TOKEN` on stdin (same path
as today). After the first successful push of the new packages, confirm
they are linked to `valentinvera/valentinvera-reviewer` and set visibility
to **public** if GitHub created them private (Package settings → Change
visibility). Linked private packages also work with the existing login;
public matches the app package.

### 1. Snapshot

```sh
sudo cp -a /usr/local/sbin/deploy-app /var/tmp/deploy-app.prev
sudo cp -a /srv/apps/valentinvera-reviewer/compose.yml /var/tmp/reviewer-compose.prev.yml
sudo cp -a /srv/apps/valentinvera-reviewer/production.env /var/tmp/reviewer-production.prev.env
sudo cp -a /srv/apps/valentinvera-reviewer/.deploy.env /var/tmp/reviewer-deploy.prev.env
```

### 2. Install the new compose file and deploy entry point

From a checkout of this branch (or the packed egress bundle). The repo
`compose.yml` is the source of truth for the app service (including
`env_file: .env`, non-secret app environment, and the bun `/health`
healthcheck) except image refs. Do **not** overwrite or delete the host
`/srv/apps/valentinvera-reviewer/.env`.

```sh
sudo test -f /srv/apps/valentinvera-reviewer/.env
sudo install -m 0644 deploy/egress/compose.yml /srv/apps/valentinvera-reviewer/compose.yml
sudo install -m 0755 deploy/egress/deploy-app.sh /usr/local/sbin/deploy-app
```

### 3. Production env: replace `EGRESS_IMAGE_TAG` with image refs

Keep every existing key. Point proxy/ingress at the **currently running
local tags** so Compose does not need a GHCR pull until the next Deploy:

```sh
env=/srv/apps/valentinvera-reviewer/production.env
sudo grep -q '^EGRESS_PROXY_IMAGE=' "$env" || sudo tee -a "$env" >/dev/null <<'EOF'
EGRESS_PROXY_IMAGE=valentinvera-reviewer-egress:1
EGRESS_INGRESS_IMAGE=valentinvera-reviewer-ingress:1
EOF
# If EGRESS_IMAGE_TAG remains, remove only that line:
sudo sed -i '/^EGRESS_IMAGE_TAG=/d' "$env"
# Keep production.env and .deploy.env identical (inode-preserving copy):
sudo cat "$env" | sudo tee /srv/apps/valentinvera-reviewer/.deploy.env >/dev/null
```

If the host tags are not `:1`, use the tags from
`docker compose ... images` / `docker images` for the running proxy and
ingress containers.

Required new keys (after edit):

```
EGRESS_PROXY_IMAGE=valentinvera-reviewer-egress:1
EGRESS_INGRESS_IMAGE=valentinvera-reviewer-ingress:1
```

Removed key: `EGRESS_IMAGE_TAG`.

### 4. Verify without recreating if digests match

```sh
sudo docker compose --env-file /srv/apps/valentinvera-reviewer/production.env \
  -f /srv/apps/valentinvera-reviewer/compose.yml config >/tmp/reviewer-compose.rendered.yml
grep -E 'image:.*(egress|ingress|valentinvera-reviewer)' /tmp/reviewer-compose.rendered.yml
sudo docker compose --env-file /srv/apps/valentinvera-reviewer/production.env \
  -f /srv/apps/valentinvera-reviewer/compose.yml up -d proxy ingress
sudo docker compose --env-file /srv/apps/valentinvera-reviewer/production.env \
  -f /srv/apps/valentinvera-reviewer/compose.yml --profile app up -d app
curl -fsS http://127.0.0.1:3000/health
```

### 5. After merge

The next push to `main` builds/scans/pushes all three images at
`${GITHUB_SHA}`, then SSH ForceCommand runs `deploy-app` with that one
SHA. `deploy-app` pulls the three GHCR refs, updates the three env keys,
recreates proxy/ingress only when digests change, rolls the app, and on
health failure restores all three previous refs.

### Host rollback (if migration fails before merge)

```sh
sudo install -m 0755 /var/tmp/deploy-app.prev /usr/local/sbin/deploy-app
sudo cp -a /var/tmp/reviewer-compose.prev.yml /srv/apps/valentinvera-reviewer/compose.yml
sudo cp -a /var/tmp/reviewer-production.prev.env /srv/apps/valentinvera-reviewer/production.env
sudo cp -a /var/tmp/reviewer-deploy.prev.env /srv/apps/valentinvera-reviewer/.deploy.env
sudo docker compose --env-file /srv/apps/valentinvera-reviewer/production.env \
  -f /srv/apps/valentinvera-reviewer/compose.yml up -d proxy ingress
sudo docker compose --env-file /srv/apps/valentinvera-reviewer/production.env \
  -f /srv/apps/valentinvera-reviewer/compose.yml --profile app up -d app
curl -fsS http://127.0.0.1:3000/health
```

Rollback of the filter itself is `host-rules.sh rollback --confirm-stopped`
for one named table. It refuses while a container is still running on the
named networks, and it does not run `nft flush ruleset` or
`iptables-restore`. The lock wait is 15 seconds.

## Proxy image

The proxy and relay images use Alpine 3.22.8 amd64
`sha256:9db2934886712d877c932e07249c75a59e6ca27adfbccc05261987a17bef2d63`,
Squid 6.12-r0, and socat 1.8.1.3-r0. OpenSSL, musl, BusyBox, and zlib are
pinned as well. `apk add` of Squid or socat does not upgrade packages already
in the base, so those pins are explicit. A cloud package scan is not a runtime
or production proof, and it does not mark either image safe. The process is
intended to run as uid 31, drop every capability,
and mount no secret, backup, data, or Docker socket. Squid would see the
CONNECT hostname and the resolved address, not the TLS payload. The staging
fixture listens on 8443 without an added capability. That exception is only in
a generated test config and, for a stage table, in the rendered nft rules.
The committed `squid.conf` still allows port 443 only. Bun's server idle
timer cannot be set above 255 seconds, so the fixture disables its own idle
timer. The client abort stays at the quiet interval plus 30 seconds, and the
harness timeout stays at the quiet interval plus 40 seconds. Squid
`read_timeout` stays 35 minutes. `AI_TIMEOUT_MS` is unchanged.
