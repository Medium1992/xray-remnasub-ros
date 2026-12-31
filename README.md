[English](/README.md) | [Русский](/README_RU.md) · [Telegram](https://t.me/+96HVPF3Ww6o3YTNi)

# xray-remnasub-ros

> A multi-architecture container for **MikroTik RouterOS** that runs a JSON subscription with [Xray-core](https://github.com/XTLS/Xray-core). The subscription is an array of complete Xray JSON configurations; the container selects one, adds only the fragments RouterOS interception needs, validates the result, and runs it. Subscription and container management is provided by an embedded BusyBox `httpd` + shell CGI WebUI.

[![Docker Pulls](https://img.shields.io/docker/pulls/medium1992/xray-remnasub-ros?logo=docker&label=docker%20pulls)](https://hub.docker.com/r/medium1992/xray-remnasub-ros)
[![Docker Image Size](https://img.shields.io/docker/image-size/medium1992/xray-remnasub-ros/latest?logo=docker&label=image%20size)](https://hub.docker.com/r/medium1992/xray-remnasub-ros)
[![License](https://img.shields.io/github/license/Medium1992/xray-remnasub-ros)](./LICENSE)
![Platforms](https://img.shields.io/badge/arch-amd64%20%7C%20arm64%20%7C%20armv7%20%7C%20armv5-blue)
[![Telegram](https://img.shields.io/badge/Telegram-group-blue?logo=telegram)](https://t.me/+96HVPF3Ww6o3YTNi)

![RemnaSub Xray RoS WebUI](/docs/screenshots/subscriptions.png)

## ✨ Features

- 📚 Multiple subscription profiles with an active selection, manual and scheduled refresh, and per-profile settings.
- 🧾 The provider response is stored unchanged, so the exact JSON stays inspectable even when it is invalid.
- 🧩 The selected configuration is kept whole: `dns`, `routing`, every outbound, `dialerProxy` chains, observatories, policy and reverse sections all survive.
- 🔗 The chosen item is pinned by SHA-256, so a provider reordering the array does not silently switch servers.
- ✅ Atomic activation: a candidate replaces the running configuration only after `xray run -test` succeeds over the final `confdir`.
- ♻️ An unchanged subscription leaves Xray running, so a scheduled refresh does not drop connections.
- ↩️ Rollback to the last good source and runtime on transport, JSON, Xray, or install failures.
- 🧯 A configuration that passes validation but crashes the core is rolled back to the previous working one after three consecutive failures, and a scheduled refresh will not reinstall it.
- 🔁 Automatic failover to the fastest live configuration when the active one fails the HTTP check twice in a row.
- 🧪 A Check button builds the configuration with the overrides currently in the form and hands it to the core, saving nothing and leaving interception alone.
- 🧬 Overrides: your own `dns` section, your own `routing.rules` at either end of the list, and your own `outbounds` alongside the provider's.
- 🔀 REDIR + TPROXY, pure TPROXY, and REDIR + TUN interception, selected according to RouterOS kernel support.
- 🩺 Real HTTP health checks through the configuration's own outbounds, not a bare TCP connect.
- 🌍 Geodata bootstrapped before the core starts, then refreshed by Xray's own scheduler.
- 🧰 Inbounds carried by the subscription are stripped, while the container's own SOCKS and HTTP proxies are configured separately and start disabled.
- 📝 Xray log level, error and access files, `dnsLog` and address masking — written to memory by default, not to the drive.
- 🧾 The core's own log is available from the panel: the output of `xray run` is kept in memory, so reading it needs no access to the RouterOS log.
- 🎨 Built-in WebUI on port `80` with colour themes, no Clash API and no external dashboard.
- 🔐 HTTP Basic Auth with an in-app `BASIC_AUTH_HASH` generator; the default login is `admin` / `admin`.
- 💾 Profiles persist under `/etc/xray`; generated configurations, jobs, events and geodata stay in `/dev/shm`.
- 🗃 Settings and profiles back up to a single text file, restored from the panel.
- 🌐 `amd64`, `arm64`, `armv7` and `armv5` images.

## 🚦 Lifecycle

1. Add a URL that returns a JSON array of complete Xray configurations. Saving a new or changed URL starts a download automatically.
2. Remnawave headers, global and optionally per-profile, are sent with the request.
3. The response body is stored as received, then the selected item is pinned by its SHA-256 fingerprint.
4. Container fragments are merged through `-confdir`: geodata assets, the log section, and the local and interception inbounds.
5. The candidate is validated with `xray run -test` and becomes the runtime configuration only when validation succeeds.
6. A failed update never stops a previously valid running configuration.
7. The selected subscription and the run/stop state survive container restarts.

## ⚡ Quick Docker Start

```bash
docker run -d \
  --name xray-remnasub-ros \
  --restart unless-stopped \
  --cap-add NET_ADMIN \
  --device /dev/net/tun \
  -p 8080:80 \
  -v ./xray-remnasub:/etc/xray \
  -e BASIC_AUTH_USER=admin \
  -e BASIC_AUTH_HASH='$1$xrayremn$Gr4qGSm.dBD8OHZ43KD2a.' \
  ghcr.io/medium1992/xray-remnasub-ros:latest
```

Open `http://127.0.0.1:8080/`. The default credentials are `admin` / `admin`.

Generate your own hash with `openssl passwd -1 'replace-with-a-long-password'`, or from the panel's "Access" tab, which produces the stronger sha512crypt.

## 🛠 RouterOS Installation

> The example uses RouterOS 7.21+ `mountlists` and `envlists` syntax. Adjust disk paths and addresses for your router.

Enable containers in device mode on a new router first:

```routeros
/system/device-mode/print
/system/device-mode/update mode=advanced container=yes
```

```routeros
/interface/veth/add name=XrayRemnaSub address=192.168.255.14/30 gateway=192.168.255.13
/ip/address/add address=192.168.255.13/30 interface=XrayRemnaSub
/container/mounts/add list=xray-remnasub-ros src=usb1/xray-remnasub dst=/etc/xray
/container/envs/add list=xray-remnasub-ros key=BASIC_AUTH_USER value=admin
/container/envs/add list=xray-remnasub-ros key=BASIC_AUTH_HASH value="\$1\$xrayremn\$Gr4qGSm.dBD8OHZ43KD2a."
/container/config/set registry-url=https://ghcr.io tmpdir=usb1/pull
/container/add remote-image=ghcr.io/medium1992/xray-remnasub-ros:latest interface=XrayRemnaSub root-dir=usb1/xray-remnasub-root mountlists=xray-remnasub-ros envlists=xray-remnasub-ros logging=yes start-on-boot=yes comment=XrayRemnaSub
```

Route selected clients through the container:

```routeros
/routing/table/add name=XrayRemnaSub fib
/ip/route/add dst-address=0.0.0.0/0 gateway=192.168.255.14 routing-table=XrayRemnaSub check-gateway=ping comment=XrayRemnaSub
/routing/rule/add src-address=192.168.88.100/32 action=lookup-only-in-table table=XrayRemnaSub comment="XrayRemnaSub client"
```

The container blocks gateway ICMP until Xray and the interception rules are ready, so `check-gateway=ping` gives fail-closed route health. Open the UI at `http://192.168.255.14/`.

## 🖥 WebUI

The panel is served by busybox `httpd` on port `80` and needs neither a Clash API nor an external dashboard. The Subscriptions page shows a card per profile: the state of the last update, HTTP status and response size, the list of configurations in the subscription with a health-check button on every row, and a "check all" button.

A subscription's own settings open from its card: URL, refresh interval, timeout, TLS verification, and per-profile headers.

![Subscription editor](/docs/screenshots/subscription-editor.png)

The resulting runtime configuration and the provider's own JSON are available straight from the panel, with syntax highlighting.

![Runtime configuration](/docs/screenshots/runtime-json.png)

Settings are split into tabs: Headers, Inbound traffic, Alpine network, Xray core, Overrides, Local inbounds, Geodata, Appearance and Access. Appearance offers seven themes and a custom accent colour; the choice is stored in the container and applies to everyone opening the panel.

![Settings - overrides](/docs/screenshots/settings-overrides.png)

![Settings - Alpine network](/docs/screenshots/settings-network.png)

![Settings - appearance](/docs/screenshots/settings-appearance.png)

## 🧾 Subscription Model

This container consumes JSON subscriptions only. The response root must be a JSON array, and every array item is one complete Xray configuration:

```json
[
  {
    "remarks": "Server A",
    "dns": {},
    "routing": {},
    "outbounds": []
  },
  {
    "remarks": "Server B",
    "outbounds": []
  }
]
```

The container does not extract the first proxy outbound and does not synthesize a shared balancer. The selected item keeps its `dns`, `routing`, all `outbounds`, `proxySettings`/`dialerProxy` chains, observatories, policy, reverse configuration, and other native Xray fields.

Later `confdir` fragments only add:

- the managed asset directory and default geodata when needed;
- the log section: level, error and access files, `dnsLog` and `maskAddress`;
- whichever local SOCKS and HTTP inbounds are enabled, plus the inbounds required by the interception mode.

Outbounds in the old format are converted, because the core from v26.12.22 on rejects `settings.vnext` and `settings.servers` and ignores `mux` next to `settings`: the server fields move straight into `settings`, and `mux` of VLESS and VMess becomes `settings.multiplex`. The event log names the outbounds this touched.

Source inbounds are handled by the rules described under "Inbounds, Theirs and Yours".

Container-managed inbound tags are stable and reserved:

| Tag | Used by |
|---|---|
| `xray-remnasub-socks` | the local SOCKS inbound, when enabled |
| `xray-remnasub-http` | the local HTTP inbound, when enabled |
| `xray-remnasub-tproxy` | combined TCP/UDP inbound in `tproxy` mode |
| `xray-remnasub-tcp` | TCP REDIR in `redir-tproxy` and `redir-tun` modes |
| `xray-remnasub-udp` | UDP TPROXY in `redir-tproxy` mode |
| `xray-remnasub-tun` | TUN in `redir-tun` mode |

The container does not rewrite `routing.rules[].inboundTag`. Rules without `inboundTag` continue to apply to every inbound. A rule containing a source inbound tag remains scoped to that source inbound; list the required tags from the table in the subscription template to target RouterOS traffic. A source inbound using a reserved tag is rejected so that a later `confdir` fragment cannot replace it silently.

By default the container-managed inbounds take their sniffing settings from the subscription inbounds: `destOverride`, `domainsExcluded`, `routeOnly` and the rest are carried over as is. Intercepting inbounds (`dokodemo-door`, `tun`) are looked at first, then `socks`/`mixed` and `http`; among equals the one with sniffing enabled wins. When the subscription inbounds carry no sniffing settings, the container settings apply. The "Sniffing from the subscription" switch turns inheritance off, and then the container settings always apply: the enable switch, `destOverride` (HTTP, TLS and QUIC one by one; `fakedns` is added by itself when the configuration uses it), `routeOnly` and `metadataOnly`. Note that `metadataOnly` also turns off the fork's protocol sniffers (`bittorrent`, `stun`, `discordrtc`), so `protocol` routing rules on them stop matching.

The exclusion lists, `domainsExcluded` (domains in routing-rule syntax, `geosite:` included) and `ipsExcluded` (addresses, networks, `geoip:`), apply in both modes. When inheriting, they are appended to the subscription's lists rather than replacing them, so you take everything from the subscription and add your own. `geosite:` and `geoip:` references in exclusions, yours or inherited, count when geodata is prepared.

Fakedns adds one correction to the exclusions. The core does not sniff an address listed in `ipsExcluded` at all, so fakedns never turns it back into its domain: such a fake address either hits the pool block or goes to the proxy as a plain IP. Entries of `ipsExcluded` that touch a fakedns pool (the pool itself, part of it, or a wider network such as `198.0.0.0/8`) are therefore dropped from the container inbounds, with a warning in the log naming where each came from, the subscription or the container settings. What `geoip:` and `ext-ip:` contain cannot be known without reading the geodata, so they only get a warning: `geoip:private` in the usual geodata includes `198.18.0.0/15`. And when the configuration uses fakedns but `destOverride` lacks it, the container adds it, since otherwise no fake address would ever become a domain again.

An authoritative empty response or an explicit HWID restriction disables the active runtime at once. HTTP `401/403/404/410/451` disables it after three refusals in a row: a single refusal can also come from a protection layer in front of the panel, so after the first and the second one the working configuration is kept and the request is repeated in five minutes. Any other response or a transport error breaks the series, and a new URL or new headers start it over. When there is no working configuration yet, the refusal applies at once. Old credentials do not keep working after the third refusal. Transport errors, timeouts, `5xx`, malformed JSON, and invalid Xray configurations retain the last-good version.

## 📨 Request Headers

![Settings - headers](/docs/screenshots/settings-headers.png)

Remnawave picks the subscription format from the `User-Agent`, so the container sends a client header set: `x-hwid`, `x-device-os`, `x-ver-os`, `x-device-model` and `user-agent`. A value you set explicitly always wins over the substituted one. The default `x-hwid` is generated on first start and is unique per installation; installations made before this feature keep the previous shared value until you set your own.

Every row carries a send checkbox. Clearing it removes that header from the request entirely — for a required key that means its default is not sent either. The row itself is kept along with its value, so one checkbox brings it back without retyping anything.

Per-profile headers take precedence over the global ones. Editing headers or clearing a checkbox triggers a fresh download of the active subscription, because the request is now a different one.

## ♻️ Core Restarts

A scheduled refresh that returns the same subscription does not restart Xray. Before publishing a candidate the container compares it with the running version: the subscription fragment, the container's own fragments, the configuration set, the listener metadata, the source digest, and the geodata asset key. When all of them match, the candidate is discarded, `configuration unchanged` is written to the event log, and established connections survive.

The comparison covers the whole subscription response, so a provider changing an item you have not selected still counts as a change and does restart the core.

### When the core will not run

`xray run -test` checks a configuration but opens no ports and contacts no servers, so a configuration can pass and still not work: a transport this RouterOS kernel lacks, a rejected certificate, a port already taken. Such a core used to be restarted forever, three seconds apart.

An exit within thirty seconds of a start now counts as a consecutive failure. The pause grows: 3, 6, 12, 24, 48, 60 seconds. After the third one the container returns the previous version directory, which is why installing a new configuration no longer deletes the previous one. The fingerprint of the configuration that crashed is remembered, so a scheduled refresh will not install it again -- only Apply again will.

A core that starts but never listens on the interception port is treated the same way: the configuration passed validation but cannot be used.

A core the container stopped itself, because the interception rules would not apply, is not counted: the configuration is not at fault there, and rolling it back would fix nothing.

The output of `xray run` is written to a size-capped file in `/dev/shm` and is available in the panel under Core log. The reason shown by the banner on the subscriptions page comes from it.

### Automatic failover

Off by default. When on, the container checks the active configuration on an interval with an HTTP request, the way the Check all button does. For a configuration with a balancer its servers are checked, and one answer is enough to count it as live. If the same configuration fails twice in a row, the others are checked and the fastest live one is selected. A check that did not finish does not count as a failure. The switch counts only once the core runs with it: if the core does not accept it, the previous one stays and the next one is tried. If none answer, the container stays where it is and says so in the event log.

Each check starts a separate core instance next to the running one, which is why the default interval is 300 seconds rather than tens.

## 🌍 Geodata

Xray refreshes geodata itself. Its built-in scheduler honours `geodata.cron`, downloads through `geodata.outbound`, replaces the files transactionally, and hot-reloads them without a restart. The container does not touch an asset set that a running core owns. Once an hour it removes the sets no built configuration refers to any more.

What the container does own is the gap Xray leaves: if an asset file does not exist when the core starts, Xray neither downloads nor creates it — it simply fails to parse the configuration. So the container bootstraps missing assets before `xray run -test`, and only that. An existing file is never re-downloaded and never even touched.

Routing rules of your own are added from the same tab: an array of rule objects is spliced into the subscription's `routing.rules`, at the start or the end of the list. They are added rather than substituted, unlike DNS. Order matters: Xray applies the first rule that matches.

A separate `confdir` file cannot do this — `Config.Override` in Xray replaces the whole `routing` section instead of merging the lists. For the same reason both the rules and the DNS override are spliced into the subscription fragment.

The `dns` section can be replaced: the "Own DNS section" switch on the Xray core tab substitutes a JSON object of your own for whatever the provider sent. It replaces rather than merges — merging would leave the provider's servers in the list with no way to remove them. Off by default.

Geo databases are prepared only when the configuration references `geoip:` or `geosite:` somewhere — routing rules, `dns.servers`, your own DNS override, or an `ext:` reference. With no such reference nothing is downloaded, and a `geodata` section carried by the subscription is dropped as well: nothing would read those files, and the core would wait for them to arrive.

When there are references and the selected JSON has its own `geodata`, its cron, assets and outbound are preserved. Otherwise the container adds a section only if the configuration references `geoip:` or `geosite:` somewhere — in routing rules, in `dns.servers`, or through `ext:`. A configuration that needs no geo databases downloads nothing. When it does, the Loyalsoldier `geoip.dat` and `geosite.dat` releases are added with schedule `0 4 * * *` and outbound `direct`. If `direct` is unavailable or belongs to a non-`freedom` outbound, a tagged `freedom` is reused or a dedicated helper is appended without changing the original outbound order.

Loyalsoldier URLs are verified against their adjacent `.sha256sum` files. Custom assets must use HTTPS, a safe relative path, and stay under 128 MiB per file.

![Settings - geodata](/docs/screenshots/settings-geodata.png)

| Storage | Directory | Behaviour |
|---|---|---|
| `memory` | `/dev/shm/xray-remnasub/geodata/<hash>` | Default. Avoids large flash writes; assets disappear on container restart and are bootstrapped again. |
| `persistent` | `/etc/xray/remnasub/geodata/<hash>` | Keeps assets on the mounted drive across restarts. |

Memory is the default on purpose. Router flash is typically small, and roughly 20 MB of geodata rewritten on every update is a poor trade for it, so writing to disk stays a deliberate choice.

The asset directory is pinned with `xray.location.asset` and an explicit `geodata.assets[].path`, so Xray reads exactly the managed files. If the same asset name also exists in `/usr/local/share/xray`, `/usr/share/xray`, or `/opt/share/xray`, the container reports a warning rather than letting the shadowed copy pass unnoticed.

## 🩺 Health Checks

Health checks perform an HTTP request through the real outbound rather than a TCP connect to the server address. Parameters are selected in this order:

1. matching `burstObservatory.pingConfig`;
2. matching `observatory`;
3. the URL, timeout, and method configured in the container UI.

A short-lived isolated Xray keeps the full outbound array, so `sockopt.dialerProxy`, `proxySettings.tag`, and related dependencies continue to work. Check-all runs sequentially to limit RouterOS load.

## 🧰 Inbounds, Theirs and Yours

Interception here is built by the container's own rules, so inbounds carried by a subscription are of no use to it. `dokodemo-door`, `tunnel` and `tun` are **always** removed: a template carrying one would otherwise sit on the container's own ports. `socks` (along with its `mixed` alias) and `http` are removed by switches on the Xray core tab, both on by default — leaving a stranger's open proxy on a router should be a deliberate choice. Whatever is removed is named in the log.

The subscription's `dns-in` goes along with its other inbounds, and packets addressed to the container itself bypass interception. The container therefore runs its own DNS inbound, **enabled** by default: `dokodemo-door` on `0.0.0.0:53` (TCP and UDP), and an `inboundTag` rule at the very top of `routing.rules`. The rule leads to the subscription's first `dns` outbound: its `settings.rules`, `dialerProxy` and address are the subscription author's, and the container leaves them alone. When the subscription has no such outbound, the container appends its own, `xray-remnasub-dns`; with no `rules` the core answers A and AAAA from Xray's built-in DNS according to the subscription's `dns` section or your override, and gives other types an empty answer. The inbound is tagged `xray-remnasub-dns` too, and that tag is reserved. A `dokodemo-door` without `address` gives each query the destination `127.0.0.1:53`, so if the subscription's outbound forwards some queries to their destination (`{"action": "direct"}`) with neither `dialerProxy` nor its own `address`, they come back into the same inbound; the build warns about such an outbound in the log. The switch and port live on the Local inbounds tab. If the `dns` section lists `localhost` and RouterOS sends its own DNS to the container, make sure the container's system resolver does not point back at the router.

When the configuration uses fakedns, the container makes sure its pool cannot reach a proxy. Fakedns is turned on by a `fakedns` section or by a `"fakedns"` server in `dns.servers`; in the latter case the core sets up the `198.18.0.0/15` and `2001:2::/48` pools itself according to `queryStrategy`. An address the core has mapped to a domain is already replaced with that domain by sniffing, even with `routeOnly`. A fake address with no mapping (evicted from the pool, or the core restarted) would otherwise go to the proxy as a plain IP. So the container always puts `{"ip": [pool], "network": "tcp,udp", "outboundTag": <blackhole>}` at the top of `routing.rules`. The blackhole outbound is taken from the subscription, or the container appends its own, `xray-remnasub-block`, when there is none. The "Block the fakedns pool" switch on the Overrides tab turns this off. The same fakedns test adds `fakedns` to `destOverride` on the container's own inbounds.

Your own local proxies are configured on the same tab and start **disabled**. SOCKS and HTTP are independent, so both can run at once, each with its own port, username and password. An empty username means no authentication. The two ports must differ, since Xray will not bind two listeners to one.

The container's own inbounds take a listen address: the DNS inbound, SOCKS and HTTP default to `0.0.0.0`, every address of the container, while `127.0.0.1` keeps an inbound for the container alone. Only an IPv4 or IPv6 literal is accepted. The TUN MTU (REDIR + TUN mode) is set on the Inbound traffic tab and defaults to 1500. A full JSON override of the inbounds is left out on purpose: ports, `followRedirect`, `tproxy` and the TUN name are tied to the container's nft/iptables rules, and a foreign edit would break interception.

![Settings - Xray core](/docs/screenshots/settings-xray.png)

## 📝 Xray Logging

The log level and the error and access files are set on the Xray core tab and merged in as their own fragment:

```json
{
  "log": {
    "loglevel": "warning",
    "error": "/dev/stderr",
    "access": "/dev/stdout",
    "dnsLog": false,
    "maskAddress": ""
  }
}
```

The `/dev/stderr` and `/dev/stdout` defaults send the log to the container stream, which is RouterOS `/log` and RAM. `none` turns a log off. A path on the drive is accepted, but writing logs there wears the router's flash exactly as geodata would, so it stays a deliberate choice. The DNS log switch sets `dnsLog`, and address masking sets `maskAddress: "quarter"`, which hides part of the IP and domain in the access log.

## 🔀 Interception Modes

![Settings - inbound traffic](/docs/screenshots/settings-traffic.png)

| Mode | TCP | UDP | Backend |
|---|---|---|---|
| `auto` | REDIR | TPROXY when supported, otherwise TUN | kernel capability probe |
| `redir-tproxy` | REDIR `12345` | TPROXY `12346` | nftables |
| `tproxy` | TPROXY `12346` | TPROXY `12346` | nftables |
| `redir-tun` | REDIR `12345` | `Xray` TUN | nftables or iptables-legacy |

RouterOS gained nftables in the kernel with 7.21, and only on `arm64` and `amd64`. There `auto` picks REDIR + TPROXY. On older releases, and on `armv7` and `armv5`, the kernel has no nftables and interception runs on iptables-legacy in REDIR + TUN.

To keep the image small, `iptables` is not shipped in the `arm64` and `amd64` builds: it is only needed on firmware older than 7.21. At startup the container checks for the `nf_tables` module and, when it is missing, installs `iptables` and `iptables-legacy` through `apk` and repoints the standard names at the legacy binaries. The `armv7` build carries them outright, and the `armv5` rootfs already contains them. Cleanup only removes container-owned tables, chains, routes, and policy rules.

MPTCP cannot be intercepted, so both backends drop TCP option 30 on the LAN interface and clients fall back to plain TCP. nftables does this in its own chain; iptables uses `mangle` `PREROUTING`, because `DROP` is not allowed in the `nat` table.

Alpine normalizes the standard rules to `local=0`, `main=32766`, and `default=32767`. TPROXY adds `fwmark 1` in table `100` at priority `100`. TUN uses table `110` and priorities `10000..10005`.

### Container socket TCP tuning

The Alpine network tab tunes the container's own sockets, meaning Xray's outbound connections to your servers, not the clients' transit traffic. The container lives in its own network namespace, so some `net.ipv4.tcp_*` values are private to it and writable while others belong to RouterOS and are read-only. Each value is written separately, read back, and reported in the panel as applied, kernel value, read-only in the container, absent from this kernel, or algorithm unavailable in the kernel.

| Setting | sysctl | Recommended | Why |
|---|---|---|---|
| Unsent buffer limit | `tcp_notsent_lowat` | 128 KB | with no limit a socket queues unbounded unsent data: wasted memory and bufferbloat |
| Reset window after idle | `tcp_slow_start_after_idle` | off | long-lived mux and xhttp connections otherwise ramp up from scratch after a pause |
| MTU probing | `tcp_mtu_probing` | on loss | rescues stalls behind PPPoE and tunnels that drop ICMP |
| FIN_WAIT2 | `tcp_fin_timeout` | 30 s | how long half-closed sockets are held |
| Congestion control | `tcp_congestion_control` | system | the list is whatever the RouterOS kernel provides |
| Socket buffer ceiling | `tcp_rmem`/`tcp_wmem` | system | lower means less memory per connection at the cost of single-stream throughput on long links |

"System" restores what the kernel had when the container started: the original values are captured once, on the first apply, so this is a rollback rather than "keep whatever was set before". Only the minimum and the ceiling change; the kernel's default stays as it was unless it exceeds the ceiling. The Recommended button fills the whole recommendation column at once, and like everything else it is stored only when you press Save.

## 💾 Storage

`/etc/xray/remnasub` contains profiles, source subscriptions, response metadata, and — only when explicitly enabled — persistent geodata. Everything generated at runtime lives in `/dev/shm/xray-remnasub`: confdirs, status, jobs, events, logs, and memory geodata. That split is deliberate: the router's flash is small, and the container is built to leave it alone unless the user opts in.

## 🛡 Security

Subscription files contain credentials. Keep `/etc/xray` private, retain Basic Auth on untrusted networks, and use a unique long password. The container does not add or expose an Xray API itself; API and inbound sections supplied by the selected full JSON are retained, so control the subscription template.

### Backups

The Access tab hands out the container settings and every subscription profile as a single text file, and takes one back. Downloaded JSON is not included: after a restore the subscriptions are fetched again. URLs, request headers and local inbound passwords are in there verbatim, so keep the file where you keep other secrets.

A restore replaces every current profile. Whether the core runs is decided by the container, not by the file: a restore neither drops a working gateway nor starts a stopped one.

A backup is restored whole or not at all. If the request was interrupted, the file is cut or the storage is full, the present subscriptions stay. A replacement interrupted by a power loss is finished or undone when the container starts.

## 🩻 Diagnostics

```sh
cat /dev/shm/xray-remnasub/events.log
cat /dev/shm/xray-remnasub/network.log
ip rule show
ip route show table 100
ip route show table 110
nft list tables
```

## 🐳 Build

```bash
docker buildx build \
  --platform linux/arm64 \
  --build-arg XRAY_CUSTOM_CORE=1   --build-arg XRAY_RELEASE_REPO=Medium1992/xray-proxy-ros   --build-arg XRAY_RELEASE_TAG=stable \
  --provenance=false \
  --sbom=false \
  -t xray-remnasub-ros:v26.7.28-arm64 \
  --load .
```

The core comes from the rolling `stable` release of [xray-proxy-ros](https://github.com/Medium1992/xray-proxy-ros), where Xray is built from XTLS sources on the newest stable Go. Such a core reports itself as `X.Y.Z-ros`, and the panel shows that version. To take the official XTLS binary instead, build with `--build-arg XRAY_CUSTOM_CORE=0 --build-arg XRAY_RELEASE_REPO=XTLS/Xray-core --build-arg XRAY_RELEASE_TAG=v26.7.28`; the published workflow accepts the same choice as the `xray_custom_core` input.

Docker versions using the containerd image store may export an OCI layout that older RouterOS releases cannot import. Convert it to a legacy `docker-archive`:

```bash
skopeo copy --format v2s2 \
  docker-daemon:xray-remnasub-ros:v26.7.28-arm64 \
  docker-archive:xray-remnasub-ros-v26.7.28-arm64.tar:xray-remnasub-ros:v26.7.28
gzip -9 xray-remnasub-ros-v26.7.28-arm64.tar
```

A compatible archive contains `manifest.json`, `repositories`, and `*/layer.tar`, not `oci-layout` and `blobs/sha256/*`.

`armv5` has no Alpine base image, so that platform builds from `scratch` plus the Buildroot `rootfs.tar` tracked in this repository.

## 💖 Support the project

If this saved you time configuring MikroTik and its scripts:

- **USDT (TRC20):** `TWDDYD1nk5JnG6FxvEu2fyFqMCY9PcdEsJ`
- **USDT (Polygon PoS):** `0xa4f2d9035e8bacf4cdff27904f03ecc5479f7e17`
