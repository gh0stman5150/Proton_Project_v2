# Runbook: server pool and latency selection

Related: [host routing and tunnels](../architecture/host-routing-and-tunnels.md),
[port synchronization](qbittorrent-port-sync.md).

## Pool selection

If `/etc/wireguard/proton-pool` contains one or more `*.conf` files, the active path treats that directory as a rotation pool. Reconnect or bad node recovery may select the lowest latency candidate by probing the endpoint IP from each config.

The selector stores the active choice in `/run/proton/<instance>/current-server.env` and tracks that instance's cooldowns in `/run/proton/<instance>/bad-servers.tsv`. A cooldown affects only the instance that recorded it and is never shortened: `mark-bad` on a profile whose cooldown already lasts longer keeps that cooldown and its reason, and still requests a reselect. It uses hysteresis so the current server is kept unless a replacement is meaningfully better or the current server is degraded. When a tunnel start fails before it changes the tunnel, `proton-wg-up-safe.sh` restores the previous selection and any pending reselect: the selection keeps naming the server that tunnel used (there is no tunnel after a restart's stop) and the next start chooses again, and the selector's next run releases the claim the failed start took.

When `PORT_FORWARD_REQUIRED=on`, the pool also learns which profiles have actually returned a Proton forwarded port. Successful profiles are recorded in `PF_CAPABLE_PROFILES_FILE`, failed profiles can be recorded in `PF_INCAPABLE_PROFILES_FILE`, and the selector effectively treats the pool as three categories:

1. `proven-good` which are in `PF_CAPABLE_PROFILES_FILE`
2. `unproven` which are in neither file yet
3. `port-forward incapable` which are in `PF_INCAPABLE_PROFILES_FILE`

`port-forward incapable` remains a hard exclusion until the profile is proven again or the incapable state is reset. When the proven-good set is non-empty, the selector prefers those proven-good nodes first. If every proven-good node is temporarily cooling down or otherwise unavailable, the selector can temporarily widen to healthy unproven nodes instead of immediately recycling a cooling-down proven-good node.

## Transient failures versus quarantine

The port-forward loop distinguishes a temporary NAT-PMP hiccup from a genuinely port-forward incapable server:

1. When a **proven-good** server (one already in `PF_CAPABLE_PROFILES_FILE`) hits `MAX_FAILURES`, the failure is treated as transient. The tunnel is kept and retried in place so the forwarded port stays stable and qBittorrent's published port -- and therefore its container -- is not recreated. Only after `PROVEN_TRANSIENT_MAX_KEEPS` consecutive transient windows without a successful port does it fall back to a full reconnect.
2. When an **unproven** server hits `MAX_FAILURES`, the port-forward loop records a consecutive incapability strike via `proton-server-manager.sh mark-incapable-attempt` and reconnects to a different server. Strikes accumulate in `/run/proton/pf-incapable-strikes.tsv` and reset the instant the server proves it can forward a port (`mark-capable`).
3. Once an unproven server accumulates `PF_INCAPABLE_STRIKE_THRESHOLD` consecutive strikes (default 3), the server manager quarantines it in `PF_INCAPABLE_PROFILES_FILE`. Its pool config remains in `WG_POOL_DIR` for review. A proven-good server is not quarantined by transient strikes; it is only cooled down.

This avoids unnecessary rotation during transient failures without deleting
operator-managed pool configurations. Claims reserve profiles, not endpoint IPs
or numeric ports. Interrupted selection publication may retain a conservative
claim until retry or expiry; do not bypass it by deleting shared state.

The port-forward service must be able to write both `/etc/proton` for the learned PF-capable/incapable lists and the directory containing `QBT_PORT_ENV_FILE` for Compose port-artifact updates.

By default the selector lints each candidate before selection. It rejects configs that contain `PreUp`, `PostUp`, `PreDown`, `PostDown`, or `SaveConfig`, and it expects `DNS` to match `WG_EXPECTED_DNS` unless `WG_LINT_ALLOW_MISSING_DNS=on`.

Useful knobs:

1. `WG_POOL_DIR=/etc/wireguard/proton-pool`
2. `SERVER_POOL_ENABLED=auto`
3. `BAD_SERVER_COOLDOWN=900` (default for `mark-bad` without a duration)
4. `SERVER_SWITCH_MIN_IMPROVEMENT_MS=10`
5. `SERVER_SWITCH_DEGRADED_LATENCY_MS=75`
6. `PING_TIMEOUT_SECONDS=1`
7. `PING_COUNT=1`
8. `SERVER_POOL_STRICT_LINT=on`
9. `WG_EXPECTED_DNS=10.2.0.1` (script default; the template sets `10.2.0.1,2a07:b944::2:1`, and the IPv6 entry applies only with WireGuard IPv6 enabled)
10. `WG_LINT_ALLOW_MISSING_DNS=off`
11. `PORT_FORWARD_REQUIRED=on`
12. `PF_CAPABLE_PROFILES_FILE=/etc/proton/pf-capable-profiles.tsv`
13. `PF_INCAPABLE_PROFILES_FILE=/etc/proton/pf-incapable-profiles.tsv`
14. `PF_INCAPABLE_STRIKES_FILE=/run/proton/pf-incapable-strikes.tsv`
15. `PF_INCAPABLE_STRIKE_THRESHOLD=3`
16. `PROVEN_TRANSIENT_MAX_KEEPS=5` (set in `proton-port-forward.env`)
17. `EXIT_DNSBL_CHECK=auto` (`auto`, `log`, or `off`; see [exit-IP DNSBL screen](#exit-ip-dnsbl-screen-docker-fallback-owner))
18. `EXIT_DNSBL_ZONE=dnsbl.dronebl.org`
19. `EXIT_DNSBL_COOLDOWN_SECONDS=86400`
20. `EXIT_DNSBL_RECHECK_SECONDS=3600`
21. `EXIT_DNSBL_RETRY_SECONDS=300`
22. `EXIT_DNSBL_MAX_ROTATIONS=3` (`0` reports a listing without rotating)
23. `EXIT_DNSBL_ROTATION_WINDOW_SECONDS=86400`

Items 17 to 23 are set in `proton-port-forward.env`; a per-instance override goes in that instance's `proton.env`.

Manual helpers:

`select` and `current` are not operator helpers: `proton-wg-up-safe.sh` runs the selector under the instance's own environment and applies the result. A manual `select` rewrites the instance's selection and claims without reconnecting, so the selection would no longer name the server its tunnel uses. Read the current choice with `sudo cat /run/proton/<instance>/current-server.env`.

To move an instance off a server (with explicit runtime authorization), cool the server down for that instance and restart the instance through [proton-fleet-services.sh](host-verification.md#starting-and-stopping-instance-services). The restart changes the forwarded port and recreates only `qbittorrent-<instance>`. It moves the instance only when another server qualifies; otherwise the instance reconnects to the same server. On `DOCKER_FALLBACK_INSTANCE`, ordinary containers also lose egress behind the kill switch until the reconnect finishes.

```bash
sudo env STATE_DIR=/run/proton/<instance> /usr/local/bin/proton/proton-server-manager.sh mark-bad <profile> <reason> [seconds] &&
sudo /usr/local/bin/proton/proton-fleet-services.sh restart <instance>
```

Items 1 to 5 change the cooldowns or reselect request of the instance named by `STATE_DIR`; without it the server manager writes under `/run/proton`, which no instance reads. To move an instance off its server, use that instance. For `mark-incapable` and `mark-incapable-attempt`, use the instance currently on the profile; they also update the host-wide capability state:

1. `sudo env STATE_DIR=/run/proton/<instance> /usr/local/bin/proton/proton-server-manager.sh mark-bad <profile> <reason> [seconds]`
2. `sudo env STATE_DIR=/run/proton/<instance> /usr/local/bin/proton/proton-server-manager.sh show-bad`
3. `sudo env STATE_DIR=/run/proton/<instance> /usr/local/bin/proton/proton-server-manager.sh reset-bad`
4. `sudo env STATE_DIR=/run/proton/<instance> /usr/local/bin/proton/proton-server-manager.sh mark-incapable <profile> <reason>`
5. `sudo env STATE_DIR=/run/proton/<instance> /usr/local/bin/proton/proton-server-manager.sh mark-incapable-attempt <profile> <reason>`
6. `sudo /usr/local/bin/proton/proton-server-manager.sh mark-capable <profile> <port>`
7. `sudo /usr/local/bin/proton/proton-server-manager.sh show-capable`
8. `sudo /usr/local/bin/proton/proton-server-manager.sh show-incapable`
9. `sudo /usr/local/bin/proton/proton-server-manager.sh show-incapable-strikes`
10. `sudo /usr/local/bin/proton/proton-server-manager.sh reset-capable`
11. `sudo /usr/local/bin/proton/proton-server-manager.sh reset-incapable`
12. `sudo /usr/local/bin/proton/proton-server-manager.sh reset-incapable-strikes`

Items 6 to 12 are host-wide. `show-bad` prunes expired rows under the selector lock; `sudo cat /run/proton/<instance>/bad-servers.tsv` only reads. `reset-bad` clears every cooldown of that instance. A cooldown takes effect at the next reselection.

## Exit-IP DNSBL screen (Docker fallback owner)

Every non-qBittorrent container on the Docker network egresses through `DOCKER_FALLBACK_INSTANCE`'s tunnel (the fallback rule at priority 130), so that tunnel's public exit address is their shared identity. IRC networks refuse DNSBL-listed addresses (for example `465 G-Lined: Proxy/Drone detected`); qBittorrent trackers ignore DNSBLs. With `EXIT_DNSBL_CHECK=auto`, the fallback owner's port-forward loop therefore screens its exit against DroneBL and moves off a listed server when the pool and its rotation budget allow; otherwise it keeps the exit with a warning and syncs its port. One-shot refreshes and the healthcheck never screen.

**When.** After each granted NAT-PMP renewal and before that renewal's qBittorrent sync decision: for each new exit address, then every `EXIT_DNSBL_RECHECK_SECONDS`. A failed lookup is retried after `EXIT_DNSBL_RETRY_SECONDS`.

**Source and privacy.** The exit is the `Public IP address : a.b.c.d` line that natpmpc already prints; `CURRENT_IP` in the lease is the tunnel address, not the exit. Only a public unicast IPv4 address is screened; IPv6 exits are not. The query goes only to the owner's tunnel resolver (`NATPMP_GATEWAY`, `10.<subnet>.0.1`), sourced from the tunnel address, and is sent only after `ip -4 route get` confirms the resolver is routed through the instance interface. It never uses systemd-resolved or a LAN or public resolver, so the home connection never sees which exit is checked.

**Verdicts.** Each query runs `dig` with a 1-second timeout and 2 tries, killed after 3 seconds.

| Answer for `d.c.b.a.<zone>` | Verdict |
| --- | --- |
| `NXDOMAIN` | not listed |
| `NOERROR` whose A answers are all `127.0.0.N`, and the RFC 5782 control `1.0.0.127.<zone>` answers `NXDOMAIN` | listed |
| Anything else: no reply, `SERVFAIL`, `REFUSED`, no A answer, any other address, a failed control, or a failed route guard | lookup failed; fail open |

**Listing action.**

1. Take the instance's recovery lock and qBittorrent sync lock without waiting, and confirm the tunnel generation and selected profile have not changed.
2. Run `mark-bad <profile> dnsbl-listed <EXIT_DNSBL_COOLDOWN_SECONDS>`, then record the rotation in the ledger.
3. Run `proton-wg-up-safe.sh <instance>` without `PROTON_FORCE_RECONNECT`:
   - **Moved** (new tunnel generation): the listed lease is dropped and never synced. The next renewal requests a port on the new server, screens its exit, and then syncs, so only `qbittorrent-<owner>` is recreated. Ordinary containers lose egress for the seconds of the reconnect behind the kill switch; nothing leaks. When no proven server is free, the new server can be an unproven one; if it never forwards a port, the ordinary [port-forward failure handling](#transient-failures-versus-quarantine) applies (forced reconnects that are neither screened nor counted in the ledger) until a forwarding server is reached.
   - **Kept** (same generation, because the selector had no other server): the tunnel, lease, and port normally stay unchanged, and the exit is kept with a warning until its next recheck. The reselection runs inside the renewal loop, so one that outlasts the lease (it normally takes seconds) can cost the port, which recreates only the owner's container.

A running sync, a busy recovery or sync lock, a failed `mark-bad`, or less than 8 seconds of lease slack before the next renewal defers the rotation. It is retried on each renewal for `EXIT_DNSBL_RETRY_SECONDS`, after which the exit is kept until its next lookup. While a rotation is deferred, the listed port's sync is held for at most 2 renewals and then proceeds. Lease timings that leave less than 10 seconds beyond the renewal budget, for example `NATPMP_TIMEOUT_SECONDS` above 15 with the default 60-second lease and 5-second lock wait, give the renewal and lookups less than 2 seconds of headroom beyond that 8-second gate (below 8 seconds it can never pass), so the screen then logs a startup warning and reports only.

**Bounds.**

1. At most `EXIT_DNSBL_MAX_ROTATIONS` reselections per `EXIT_DNSBL_ROTATION_WINDOW_SECONDS` per instance (default 3 per 24 hours), recorded in `/run/proton/<instance>/exit-dnsbl-rotations.tsv`. The ledger survives service restarts and is cleared at reboot. Deleting it resets the budget; it is not a lock. Once the budget is spent, the exit is kept with a warning at each recheck.
2. The `dnsbl-listed` cooldown is per instance and soft: the selector reuses a cooling-down server only when nothing else qualifies, and other instances may keep using it.
3. A reselection that returns to the listed exit it left is kept without another rotation.

**Fails open.** Port forwarding always continues. The screen stays off for the life of the process when `dig` is missing (package `bind9-dnsutils`), an `EXIT_DNSBL_*` value is invalid, or no tunnel address is derived. A missing or non-public NAT-PMP address skips screening, and every failed lookup above leaves the server in place.

**Other instances.** With `auto`, other instances never look up or rotate. `EXIT_DNSBL_CHECK=log` in one instance's `proton.env` screens and reports without rotating; `off` disables lookups. After a change, restart only `proton-port-forward@<instance>`; the tunnel and lease are kept.

This is a deliberate, bounded exception to [transient failures do not rotate a proven server](../decisions.md#transient-failures-do-not-rotate-a-proven-server): a listing is not transient.

Verify (read-only; Sonarr on tunnel subnet 4 shown):

```bash
journalctl -u proton-port-forward@sonarr --since -1d --no-pager -o cat | grep -F 'Exit DNSBL'
sudo cat /run/proton/sonarr/bad-servers.tsv /run/proton/sonarr/exit-dnsbl-rotations.tsv
ip -4 route get 10.4.0.1 from 10.4.0.2 # must show dev pvsonarr
# DroneBL's test entry must answer 127.0.0.1 through the tunnel resolver:
dig -r -4 -b 10.4.0.2 @10.4.0.1 +timeout=1 +tries=2 +noall +comments +answer 2.0.0.127.dnsbl.dronebl.org. A
```

To check a particular exit, reverse its octets from the journal line and query it the same way; never look an exit up through the host resolver. The exit seen from inside an ordinary container on the Docker network should equal the screened exit.

Any server rotation logic must preserve the repository routing rules, kill switch behavior, qBittorrent port synchronization, and DNS policy after reconnect.
