# Minecraft network observability

Research notes + options for exporting Prometheus metrics from the recusant
Minecraft network and viewing them in Grafana.

## Status — what's wired up

All of the following is implemented in `minecraft.nix`. Everything binds all
interfaces but is reachable **only over the tailnet** — recusant opens just
Velocity's 25565 publicly and trusts `tailscale0`. Point your external Prometheus
at `recusant-tailnet-ip:<port>`. On-demand backends are down most of the time →
their scrape `up=0` with gaps, which is expected (use mc-monitor for clean
up/down).

| Layer | Tool | Port | Covers | Dashboard |
|---|---|---|---|---|
| Host | node_exporter | 9100 | recusant | [1860](https://grafana.com/grafana/dashboards/1860-node-exporter-full/) |
| JVM | JMX agent 1.6.0 (`jvmOpts`) | **game-port + 10000** (355xx) | **every** JVM (Velocity, lobby, sdfs, all 11 backends) | [JVM/Micrometer 4701](https://grafana.com/grafana/dashboards/4701) |
| Network | mc-monitor 0.16.7 (systemd) | **9150** | pings proxy + lobby + all backends → up/down + players | [mc-monitor.json](https://github.com/itzg/mc-monitor/blob/master/examples/mc-monitor-prom/dashboards/mc-monitor.json) |
| Paper TPS | sladkoff 3.1.2 (lobby, sdfs) | **game-port + 20000** (455xx, via `-D` sysprops) | lobby, sdfs | [11993](https://grafana.com/grafana/dashboards/11993-minecraft-server/) |
| Modded TPS | cpburnz mod 1.2.1 (per loader+ver) | **game-port + 20000** (455xx) | all 11 modded backends | [16508](https://grafana.com/grafana/dashboards/16508-minecraft-server-stats/) |
| Proxy | bungeecord/velocity exporter 3.2.7 | **45565** (25565+20000) | Velocity — player connects/disconnects/kicks, per-server distribution, online players + latency (`velocity_*`); JVM metrics off (JMX covers those) | weihao repo dashboard |

Port scheme per server: JMX on `+10000`, MC exporter (sladkoff/cpburnz) on
`+20000`. e.g. atm10 (25569) → JMX 35569, cpburnz 45569.

**Coverage:** all 11 modded backends have the cpburnz mod. Note `evolution`
(NeoForge 1.21.0, which cpburnz has no build for) uses the 1.21.1 jar as the
closest match — verify it loads, else it falls back to JMX + mc-monitor.

## What we're monitoring

The network is heterogeneous, which matters a lot for tool choice:

| Component | Software | State |
|---|---|---|
| Proxy | Velocity 3.4+ | always-on |
| Lobby | Paper (latest) | always-on |
| `sdfs` | Paper | on-demand |
| `atm9` | Forge 1.20.1 | on-demand |
| `atm10`, `evolution`, `ob2`, `sb4`, `skies2` | Forge/NeoForge 1.21.x | on-demand |
| `bettermc` | NeoForge 1.21.1 | on-demand |
| `baplus` | Fabric 1.21.11 | on-demand |
| host | NixOS | — |

Two consequences:

- **No single agent covers everything.** Paper plugins ≠ Forge/Fabric mods ≠
  Velocity plugins. Expect 2–3 different exporters.
- **On-demand backends are usually *down*.** A normal Prometheus scrape of a
  stopped server just reports the target down (`up=0`) with gaps — that's fine,
  but it means a ping/health exporter is the most reliable source of
  "is it up + how many players" across the fleet.

The host already runs `services.prometheus.exporters.node` (+ smartctl), so
host-level metrics are done. Everything below feeds your existing Prometheus +
Grafana; expose the new metrics on the **tailnet** (recusant already trusts
`tailscale0`) and add scrape jobs — don't open these ports to the internet.

## Layered approach (recommended)

1. **Host** — `node_exporter` ✅ already on. Grafana [1860](https://grafana.com/grafana/dashboards/1860-node-exporter-full/).
2. **Network up/down + player counts** (loader-agnostic, on-demand-friendly) — **itzg/mc-monitor**.
3. **Proxy metrics** — a Velocity Prometheus plugin.
4. **Per-server deep metrics** (TPS, MSPT, entities, chunks, heap) — Paper plugin
   for Paper servers, a cross-loader mod for the modded backends.
5. *(optional)* **JVM-universal fallback** — Prometheus JMX Java agent on any JVM.

---

## Tooling options

### Per-server deep metrics

**Paper (lobby, `sdfs`) — sladkoff/minecraft-prometheus-exporter**
A Bukkit/Spigot/Paper plugin: TPS, tick time, players, loaded chunks, entities,
JVM, optional per-player stats. Drop the jar in `plugins/`.
- Repo: <https://github.com/sladkoff/minecraft-prometheus-exporter>
- SpigotMC: <https://www.spigotmc.org/resources/prometheus-exporter.36618/>
- Grafana dashboard **11993** "Minecraft Server": <https://grafana.com/grafana/dashboards/11993-minecraft-server/> (plus the sample dashboards in the repo's `dashboards/`).
- Newer fork/alt for current MC (26.1.x): hank880907's "Prometheus Exporter" plugin, `/metrics` on port 9940 — <https://modrinth.com/project/jeG4qkik>

**Forge / NeoForge / Fabric (all modded backends) — cpburnz Prometheus Exporter mod**
One mod with builds for **all three loaders**. Exports server + JVM metrics. Drop
the jar in `mods/`; config is auto-generated at
`world/serverconfig/prometheus_exporter-server.toml` (Forge/Fabric) or
`config/prometheus_exporter-server.toml` (NeoForge) — set the listen port there.
- Repo: <https://github.com/cpburnz/minecraft-prometheus-exporter>
- CurseForge: <https://www.curseforge.com/minecraft/mc-mods/prometheus-exporter>
- Grafana dashboard **16508** "Minecraft Server Stats" (randombk): <https://grafana.com/grafana/dashboards/16508-minecraft-server-stats/> (documented as compatible in the mod's `dashboards.md`).
- ⚠️ Confirm it publishes a build matching each pack's exact MC version + loader
  (e.g. Forge 1.20.1 for `atm9`, NeoForge 1.21.1 for `atm10`/`bettermc`, Fabric
  1.21.11 for `baplus`).

**Fabric-only alternative (`baplus`) — ruscalworld/FabricExporter**
- Modrinth: <https://modrinth.com/mod/fabricexporter> · Repo: <https://github.com/ruscalworld/fabric-exporter>
- Grafana dashboard **14492**: <https://grafana.com/grafana/dashboards/14492>

### Proxy (Velocity)

- **weihao/bungeecord-prometheus-exporter** — BungeeCord **and Velocity**; player
  ping histogram, per-server player list, connects/disconnects/kicks, chat
  counters. Most maintained Velocity option. <https://github.com/weihao/bungeecord-prometheus-exporter>
- **mineGrafana** — Paper **+ Velocity**; network-wide player counts, per-server
  distribution, online/offline, per-player ping. <https://www.spigotmc.org/resources/minegrafana.134235/>
- **UnifiedMetrics** (Cubxity) — Paper / Velocity / Fabric, Prometheus +
  InfluxDB. Convenient if you want one project across Paper+Velocity+Fabric, but
  less actively maintained and **no Forge/NeoForge**. Grafana **18372**: <https://grafana.com/grafana/dashboards/18372-unifiedmetrics-0-3-x-prometheus/>
- ⚠️ **nokb/velocity-prometheus-exporter** (Hangar) only lists Velocity 3.0–3.2
  (last release Apr 2023) — likely stale for our 3.4+. <https://hangar.papermc.io/nokb/velocity-prometheus-exporter>

### Universal / external (great for the on-demand fleet)

- **itzg/mc-monitor** — pings the Server List protocol and exports Prometheus
  metrics (online/offline, player count, latency, version). **Loader-agnostic**
  and degrades cleanly when a backend is stopped, so it's the best "is X up and
  how many players" source. Point one instance at the Velocity proxy (total
  network players) and optionally at each backend on `127.0.0.1:<port>`.
  Repo: <https://github.com/itzg/mc-monitor> · dashboard JSON: <https://github.com/itzg/mc-monitor/blob/master/examples/mc-monitor-prom/dashboards/mc-monitor.json>
- **Joshi425/minecraft-exporter** — external exporter that reads world NBT +
  advancement files and (optionally) RCON for live player/TPS data; supports
  Forge/Paper/vanilla, needs filesystem access + RCON. Dashboards **11993 / 11994**
  and the modded **20659** ("Minecraft modded 1.20.1 forge"). <https://github.com/Joshi425/minecraft-exporter> · <https://grafana.com/grafana/dashboards/20659-minecraft-modded-1-20-1-forge/>
- **Prometheus JMX exporter** (Java agent) — attach to *any* JVM for heap/GC/
  threads/CPU, regardless of loader, via `-javaagent`. Universal fallback; in
  nixpkgs as `prometheus-jmx-exporter`. <https://github.com/prometheus/jmx_exporter>

---

## Recommended stack for recusant

| Layer | Tool | Dashboard |
|---|---|---|
| Host | node_exporter ✅ | 1860 |
| Network up/down + players | itzg/mc-monitor → proxy + each backend | repo JSON |
| Velocity | bungeecord-prometheus-exporter (or mineGrafana) | — / mineGrafana docs |
| Paper lobby + `sdfs` | sladkoff plugin | 11993 |
| Modded backends | cpburnz Prometheus Exporter mod | 16508 |
| (optional) uniform JVM | JMX exporter agent | any JVM dashboard |

Rationale: `mc-monitor` gives a reliable fleet-wide up/down + player view that
survives the on-demand lifecycle; the per-server plugin/mod give the deep TPS/
heap detail when a server is actually running; the Velocity plugin gives proxy +
routing stats.

## How this fits the NixOS config

- **Velocity + lobby plugins**: pin with `pkgs.fetchurl` and drop into
  `symlinks` (exactly like the AutoServer/Ambassador/Via jars already in
  `minecraft.nix`), e.g. `symlinks."plugins/prometheus.jar" = …`.
- **Modded mod on the nix-minecraft Modrinth backends** (`bettermc`, `baplus`):
  add it to `mods/` the same way we add the forwarding mod — via the pack's
  `.addFiles { "mods/zz-prometheus.jar" = …; }`.
- **Modded mod on the custom-module backends** (`atm9`, `atm10`, …): drop the jar
  into `/mc/<name>/mods` when staging the pack (or extend the custom module with
  an `extraMods` symlink option).
- **`sdfs` Paper plugin**: stage the jar in `/mc/sdfs/plugins`.
- **JMX agent**: append to a server's `jvmOpts`:
  `-javaagent:${pkgs.prometheus-jmx-exporter}/…/jmx_prometheus_javaagent.jar=<port>:<config.yaml>`.
- **Ports**: give each exporter a port (suggested below), bind to `127.0.0.1` or
  the tailnet, and **do not** `openFirewall`. Scrape from your Prometheus host
  over tailscale.
- **On-demand caveat**: scraping a stopped backend yields `up=0` + gaps. That's
  expected; lean on `mc-monitor` for clean up/down, and treat the per-server
  exporter series as "present only while running."
- **mc-monitor** can run as its own `systemd` service (single Go binary;
  packaged upstream as a container, also trivially a `systemd` unit) pointed at
  `localhost:25565` (proxy) and the backend ports.

### Suggested metrics-port map (example)

| Server | Exporter | Port |
|---|---|---|
| velocity | bungeecord-prometheus-exporter | 9940 |
| lobby | sladkoff | 9941 |
| sdfs | sladkoff | 9942 |
| atm9 | cpburnz mod | 9943 |
| atm10 | cpburnz mod | 9944 |
| evolution | cpburnz mod | 9945 |
| ob2 | cpburnz mod | 9946 |
| sb4 | cpburnz mod | 9947 |
| skies2 | cpburnz mod | 9948 |
| bettermc | cpburnz mod | 9949 |
| baplus | cpburnz mod (or FabricExporter) | 9950 |
| mc-monitor | (its own) | 8080 |

## Grafana dashboards — quick reference

| ID / link | For |
|---|---|
| [1860](https://grafana.com/grafana/dashboards/1860-node-exporter-full/) | node_exporter (host) |
| [11993](https://grafana.com/grafana/dashboards/11993-minecraft-server/) | sladkoff / Paper |
| [16508](https://grafana.com/grafana/dashboards/16508-minecraft-server-stats/) | cpburnz modded mod |
| [14492](https://grafana.com/grafana/dashboards/14492) | FabricExporter |
| [18372](https://grafana.com/grafana/dashboards/18372-unifiedmetrics-0-3-x-prometheus/) | UnifiedMetrics |
| [20659](https://grafana.com/grafana/dashboards/20659-minecraft-modded-1-20-1-forge/) | Joshi425 external exporter (modded) |
| [mc-monitor.json](https://github.com/itzg/mc-monitor/blob/master/examples/mc-monitor-prom/dashboards/mc-monitor.json) | mc-monitor (network) |

## Sources

- sladkoff plugin: <https://github.com/sladkoff/minecraft-prometheus-exporter>
- hank880907 plugin (Modrinth): <https://modrinth.com/project/jeG4qkik>
- cpburnz cross-loader mod: <https://github.com/cpburnz/minecraft-prometheus-exporter> · <https://www.curseforge.com/minecraft/mc-mods/prometheus-exporter>
- ruscalworld FabricExporter: <https://github.com/ruscalworld/fabric-exporter> · <https://modrinth.com/mod/fabricexporter>
- weihao bungeecord/velocity exporter: <https://github.com/weihao/bungeecord-prometheus-exporter>
- nokb velocity exporter (stale): <https://hangar.papermc.io/nokb/velocity-prometheus-exporter>
- mineGrafana (Paper+Velocity): <https://www.spigotmc.org/resources/minegrafana.134235/>
- UnifiedMetrics dashboard: <https://grafana.com/grafana/dashboards/18372-unifiedmetrics-0-3-x-prometheus/>
- itzg/mc-monitor: <https://github.com/itzg/mc-monitor>
- Joshi425/minecraft-exporter: <https://github.com/Joshi425/minecraft-exporter>
- Prometheus JMX exporter: <https://github.com/prometheus/jmx_exporter>
- Grafana dashboards: [11993](https://grafana.com/grafana/dashboards/11993-minecraft-server/), [16508](https://grafana.com/grafana/dashboards/16508-minecraft-server-stats/), [20659](https://grafana.com/grafana/dashboards/20659-minecraft-modded-1-20-1-forge/), [14492](https://grafana.com/grafana/dashboards/14492)
