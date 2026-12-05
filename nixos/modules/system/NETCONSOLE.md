# Netconsole → VictoriaLogs

Kernel-log shipping (`netconsole.nix`) plus the fleet node_exporter rollout
(`node-exporter.nix`). Senders stream their printk feed — including the last
oops/panic lines that never hit disk — as UDP to a collector k3s node, where a
host-level vector parses and ingests it into the cluster's VictoriaLogs. **All
three k3s nodes are collectors**; the default target is arquitens, and
arquitens itself sends to carrack, so every node's panics are captured.

```
recusant/galaxy/carrack/munificent ──UDP :6666──▶ arquitens ┐ (vector, host netns)
arquitens ───────────────────────────UDP :6666──▶ carrack   ┤ http :30428 (NodePort, local)
                                                            ▼
                                     victoria-logs (k8s ns `logs`) ─▶ logs.rooty.dev UI
```

## Topology facts this is built on

| Host | LAN IP (DHCP lease) | MAC | Role |
|---|---|---|---|
| recusant | 10.0.0.2 | — | sender → arquitens |
| galaxy | 10.0.0.3 | — | sender → arquitens |
| arquitens | 10.0.0.10 | `00:24:27:88:a9:c4` | **collector** + sender → carrack |
| carrack | 10.0.0.11 | `00:24:27:88:a9:bc` | **collector** + sender → arquitens |
| munificent | 10.0.0.12 | `00:24:27:88:a9:cd` | **collector** + sender → arquitens |
| constitution / excelsior | roaming laptops | — | not senders (netconsole is opt-in; Wi-Fi can't netpoll anyway) |

Everything is static config now: per-host source IP, egress device, and
collector IP/MAC live in the `hosts` map in `netconsole.nix` (read off `ip a`
2026-08-04) and land in a modprobe options line
(`netconsole=+@<src-ip>/enx<mac>,6666@<collector-ip>/<mac>`). The egress
device is addressed by its MAC-based `enx...` udev altname, so USB-port moves
and predictable-name changes don't break it — only a NIC swap or a moved DHCP
lease means updating the map. **Add router reservations for all five hosts** —
the source IP is stamped statically *and* is how the collector names senders
(boot-param targets can't carry the userdata host tag).

Netconsole rides the raw NIC (netpoll), **not** the tailnet — tun devices can't
netpoll. Sending is opt-in: the k3s module defaults it on for cluster nodes,
and recusant + galaxy enable it in their host configs; the roaming laptops
don't run it. The only moving part is module load timing: the USB LAN NICs
haven't enumerated when systemd-modules-load runs and netconsole's modprobe
fails hard on a missing device, so a oneshot loads it after network-online
with retries. A driver without netpoll support (possible for USB NICs) shows
up as that unit failing repeatedly. A module assertion prevents a collector
from targeting itself.

node_exporter binds each host's **tailnet IP only** (static map in
`node-exporter.nix`), so :9100 doesn't exist on the LAN regardless of firewall
state; the unit orders after tailscaled and bind-retries forever
(StartLimitIntervalSec=0) to tolerate slow tailnet come-up.

## Cluster-side steps (uorux/homelab, Flux)

Two manifests to add — I was blocked (correctly) from pushing these myself.

**1. Stable auth-free ingest endpoint.** The victoria-logs-single chart's
service is headless and `logs.rooty.dev` is Authelia-gated, so the host-level
vector needs a NodePort (verified: NodePorts answer on the nodes' LAN + tailnet
IPs in this cluster):

```yaml
apiVersion: v1
kind: Service
metadata:
  name: victoria-logs-nodeport
  namespace: logs
spec:
  type: NodePort
  selector:
    app.kubernetes.io/instance: victoria-logs
    app.kubernetes.io/name: victoria-logs-single
    app: server
  ports:
    - name: http
      port: 9428
      targetPort: 9428
      nodePort: 30428
```

**2. Scrape the new NixOS node_exporters** (pattern copied from the existing
`recusant-node-exporter` VMStaticScrape in `monitoring`; laptops sleeping →
`up=0` gaps are expected):

```yaml
apiVersion: operator.victoriametrics.com/v1beta1
kind: VMStaticScrape
metadata:
  name: nixos-node-exporters
  namespace: monitoring
spec:
  jobName: nixos-hosts
  targetEndpoints:
    - interval: 30s
      labels: { instance: galaxy }
      targets: ["100.101.3.42:9100"]
    - interval: 30s
      labels: { instance: constitution }
      targets: ["100.106.177.74:9100"]
    - interval: 30s
      labels: { instance: excelsior }
      targets: ["100.76.40.59:9100"]
```

(The k3s nodes are *not* listed: the in-cluster node-exporter DaemonSet already
serves and scrapes :9100 there, which is also why
`modules.system.node-exporter` defaults off on them. recusant keeps its
existing VMStaticScrape.)

## Verification after rebuild

```sh
# sender side (any host):
systemctl status netconsole-sender    # oneshot: modprobe succeeded?
journalctl -k | grep netconsole       # "network logging started"
cat /proc/sys/kernel/printk           # senders must read "5 4 1 7"
echo 'netconsole smoke test' | sudo tee /dev/kmsg
# (netconsole only transmits messages below the console loglevel — first
# printk field. Senders set "5 4 1 7" via netconsole.nix, so the plain echo
# above (level 4) transmits. If a host reads "3 3 3 3", the sysctl didn't
# apply and only <2>/crit and worse leave the box:
#   echo '<2>netconsole smoke test' | sudo tee /dev/kmsg )

# collector side (any k3s node):
journalctl -u vector -e
curl -s http://10.0.0.10:30428/select/logsql/query -d 'query=host:galaxy | limit 5'
```

Then check the `host` stream field in the logs.rooty.dev UI. Deploy order
doesn't matter much: vector retries/buffers until the NodePort exists.
