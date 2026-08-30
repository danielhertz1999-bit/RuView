# Hardware setup for CSI collection

How to get real Channel State Information into RuView: which hardware works,
how to choose and pin the access point that illuminates the space, and what
data formats the ingest path accepts.

This document is the target of the `docs/hardware-setup.md` references raised
by `archive/v1/src/hardware/router_interface.py`,
`archive/v1/src/hardware/csi_extractor.py`, and
`archive/v1/src/services/pose_service.py`.

> WiFi sensing is not camera-grade and must never be described as such. Any
> accuracy or performance figure in this repository carries a `MEASURED`,
> `CLAIMED`, or `SYNTHETIC` tag; hardware support claims require evidence from
> real silicon, normally a captured boot/runtime log.

---

## 1. Two hardware paths

### A. ESP32-S3 / ESP32-C6 mesh — the active path

The supported way to collect CSI. Small ESP32 nodes associate to an existing
access point as ordinary stations and extract CSI themselves; the AP is only an
**illuminator** and needs no modification, no custom firmware, and no SSH.

- Nodes: ESP32-S3 (production) or ESP32-C6 (research target, ADR-110).
- Frame rate: ~20 Hz per channel (documented in
  `firmware/esp32-csi-node/README.md`; `CLAIMED` — reproduce locally before
  quoting it).
- Wire format: the ADR-018 binary serialization, streamed over UDP to the
  aggregator.
- Requirements on the AP: it exists, it transmits, and the node can associate
  to it.

Setup lives in `firmware/esp32-csi-node/README.md`. Section 2 below covers the
one step that README cannot know for you: *which* radio to point a node at.

### B. Router-as-CSI-source — archived, and not implemented

`archive/v1` contains a design for extracting CSI from the router itself
(Atheros AR9xxx under OpenWRT with CSI patches, or an Intel 5300 NIC). **The
parsers for this path do not exist.** Both entry points raise deliberately:

- `archive/v1/src/hardware/router_interface.py:215` — `_parse_csi_response()`
- `archive/v1/src/hardware/csi_extractor.py:412` — `_parse_atheros_format()`

Do not plan work against this path expecting it to function. The SSH connection
layer (`asyncssh`, retries, a channel validator bounding input to 1–196) is
real; everything downstream of "bytes arrived" is not.

Consumer gateways supplied by an ISP cannot serve this path at all — see
[Operator gateway notes](operator-gateway-notes.md).

---

## 2. Choosing and pinning the illumination AP

An ESP32 node captures CSI from frames on the channel it is tuned to. If the AP
moves channel, or the node is steered to a different radio, the capture breaks
or silently changes character. Pinning is therefore part of setup, not tuning.

You need three facts about the target radio: **BSSID**, **channel**, **band**.
None are reachable over UPnP — an IGD device description exposes no
`LANDevice`, so no `WLANConfiguration` service. They come from a WiFi scan.

### 2.1 Scan

These are the commands the `wifi-densepose-wifiscan` adapters invoke
(ADR-022), so their output is what the crate's parsers expect:

| Platform | Command | Adapter |
|---|---|---|
| Linux | `sudo iw dev <iface> scan` (or `scan dump` for cached) | `linux_scanner.rs` |
| Windows | `netsh wlan show networks mode=bssid` | `netsh_scanner.rs` |
| macOS | CoreWLAN Swift helper (ADR-025) | `macos_scanner.rs` |

On Windows, `firmware/esp32-csi-node/Find-CsiBssid.ps1` automates sections
2.1–2.4 end to end. On macOS without building the helper,
`system_profiler SPAirPortDataType` is a workable substitute — Apple removed
the old `airport -s` binary.

### 2.2 Identify your own AP

A scan returns every AP in range. Filter to yours by MAC prefix; the gateway's
LAN MAC (from your ARP/neighbor table) and its radio BSSIDs normally share an
OUI:

```bash
sudo iw dev wlan0 scan | grep -i '<first three octets>'
```

Expect several hits. A single gateway commonly advertises a 2.4 GHz BSSID, a
5 GHz BSSID, and often a guest or community-hotspot SSID, each with its own
BSSID at a small offset from the base MAC. Matching on three octets is a
heuristic — a same-vendor neighbour will also match, so confirm by eye.

### 2.3 Pick the 2.4 GHz radio

**ESP32-S3 and ESP32-C6 are 2.4 GHz-only parts.** Choose a BSSID whose channel
is in 1–14. The band mapping used across the codebase is
`BandType::from_channel` in
`v2/crates/wifi-densepose-wifiscan/src/domain/bssid.rs`: `1..=14` is 2.4 GHz,
`32..=177` is 5 GHz. Prefer channels 1, 6, or 11 — they do not overlap.

A trap worth naming: the firmware test matrix in
`firmware/esp32-csi-node/README.md` includes a `5ghz-channel` fixture with
`channel=36`. Read that table's own column header — it is `Validates`, and
those rows validate **NVS parsing**, not radio capability. A 5 GHz channel
stores cleanly on an S3 and then captures nothing.

### 2.4 Pin the node

Both knobs come from ADR-060 and are exposed by `provision.py`:

```bash
python firmware/esp32-csi-node/provision.py --port /dev/ttyUSB0 \
  --ssid "YourSSID" --password "YourPass" \
  --target-ip 192.168.1.100 \
  --channel 6 \
  --filter-mac AA:BB:CC:DD:EE:FF
```

They do different jobs and you want both:

- `--channel` stops the node hopping or following a band steer.
- `--filter-mac` discards CSI from every transmitter except the chosen radio.
  Format is `AA:BB:CC:DD:EE:FF`; `provision.py` validates it and stores it as a
  `hex2bin` NVS blob.

Add `--dry-run` to generate the NVS image without flashing.

To sweep several channels instead, `--hop-channels "1,6,11" --hop-dwell 200`
(ADR-029, NVS keys `hop_count` / `chan_list` / `dwell_ms`). Not recommended for
first bring-up: hopping divides the per-channel frame rate across the list and
introduces dwell-boundary discontinuities.

### 2.5 Verify

At 115200 baud (`firmware/esp32-csi-node/read_serial.ps1` on Windows):

```
I (566) main: WiFi STA initialized, connecting to SSID: <yours>
I (1023) main: Connected to WiFi
I (1025) main: CSI streaming active -> 192.168.1.100:5005 (edge_tier=2, ...)
```

If association fails, the firmware logs the disconnect reason and RSSI rather
than retrying blind. `reason=211`
(`WIFI_REASON_NO_AP_FOUND_IN_AUTHMODE_THRESHOLD`) means the AP runs
WPA/WPA2-mixed and the firmware predates commit `6f0114c`, which lowered the
STA auth threshold from `WPA2_PSK` to `WPA_PSK`.

### 2.6 Re-check after gateway reboots

An AP with auto-channel selection will move off the pinned channel on its own,
and the node goes deaf without erroring. If the AP's admin UI allows a fixed
channel, set one. Otherwise re-scan and re-provision after any AP reboot.

---

## 3. Building the sensing server

### 3.1 Clone only the submodules the build needs

`git submodule update --init --recursive` clones all nine submodules at full
history. The sensing server needs four of them, and shallow they total about
6 MB:

| Submodule | Why it is required |
|---|---|
| `vendor/rufield` | path-dep of `wifi-densepose-rufield` (`v2/crates/wifi-densepose-rufield/Cargo.toml`) |
| `v2/crates/worldgraph` | path-dep of the sensing server (`../worldgraph/...`) |
| `v2/crates/ruview-swarm` | workspace member; its manifest must parse |
| `v2/crates/ruv-neural` | workspace member; its manifest must parse |

```bash
git submodule update --init --depth 1 \
  vendor/rufield v2/crates/worldgraph v2/crates/ruview-swarm v2/crates/ruv-neural
cd v2
cargo build --release -p wifi-densepose-sensing-server
```

`vendor/ruvector` is **not** used by the build. It is vendored for reference
while the workspace takes `ruvector-mincut` from crates.io — see the note at
`v2/Cargo.toml:213`. The same holds for `vendor/midstream`,
`vendor/sublinear-time-solver`, `vendor/rvcsi`, and `vendor/metaharness`.
Cloning them recursively at full depth is the usual cause of a `fatal: write
error: No space left on device` partway through `submodule update`. If a
previous recursive attempt left partial clones behind, clear them with
`git submodule deinit -f <path>` before retrying.

### 3.2 Disk and time

`MEASURED` on Linux x86_64, cargo 1.89.0, from a clean `target/`:

| | |
|---|---|
| Four submodules, shallow | 6 MB |
| `v2/target/` after the release build | 841 MB |
| `~/.cargo/registry` | 273 MB |
| Wall-clock build time | 5m 06s |

Budget a few GB free rather than the ~1.1 GB above: `target/` grows with
further builds, and debug profiles are substantially larger. Reproduce with
`du -sh v2/target ~/.cargo/registry` after the build. These figures are from
one Linux host and are not a cross-platform guarantee; Windows and macOS were
not measured.

### 3.3 The binary name differs from the package name

The package is `wifi-densepose-sensing-server`; the binary it produces is
`sensing-server`:

```bash
./target/release/sensing-server --help
```

### 3.4 `--source wifi` is RSSI, not CSI

`--source <SOURCE>` accepts `auto`, `wifi`, `esp32`, and `simulate`. The `wifi`
source reads **signal strength only** from the host's own WLAN interface —
`netsh` on Windows, the platform scanners in `wifi-densepose-wifiscan`
elsewhere. It needs no ESP32 and no AP changes.

It is not a substitute for CSI. RSSI is one scalar per AP per scan, with no
subcarrier or phase information, so it can support coarse presence and motion
signals but not pose. Do not report pose figures from this source, and do not
describe its output as camera-grade. Section 1A remains the path for real CSI.

Because the source auto-selects, run it explicitly while testing so a silent
fallback to `simulate` is not mistaken for live data. A Linux container has no
`netsh`, so `--source wifi` inside Docker on a Windows host does not reach the
Windows radio.

---

## 4. Supported data formats

| Format | Status | Parser |
|---|---|---|
| ESP32 binary (ADR-018) | Active | `firmware/esp32-csi-node/main/csi_collector.c` + Rust ingest |
| ESP32 text | Active | `ESP32CSIParser` in `archive/v1/src/hardware/csi_extractor.py` |
| Qualcomm QCS1 envelope (ADR-269) | Defined boundary | Rust adapter; RuView ingests only the validated envelope |
| Atheros CSI Tool binary | **Not implemented** | `_parse_atheros_format()` raises |
| Intel 5300 (`linux-80211n-csitool`) | Archived design only | none |

On the Qualcomm side, ADR-268 sets QCA9300 as the first physical baseline
(802.11n, up to 3x3 MIMO, 20/40 MHz) and treats QCN9074 / QCN9274 as explicitly
experimental simulator profiles — upstream ath11k/ath12k connectivity support
does not by itself prove that public firmware exports raw per-packet complex
CSI. Simulated frames are never labelled as hardware.

---

## 5. What counts as hardware validation

A successful build, a simulator run, or a passing unit test is **not** hardware
evidence. Physical support requires captured fixtures, firmware provenance,
antenna ordering, scaling, and repeatability tests. Record a boot/runtime log
from real silicon and tag any figure derived from it `MEASURED`, with a
reproducer.

## See also

- `firmware/esp32-csi-node/README.md` — flashing, NVS keys, Kconfig, troubleshooting
- [Operator gateway notes](operator-gateway-notes.md) — ISP-supplied gateway constraints
- `docs/user-guide.md` — mesh topology and aggregator setup
- `docs/TROUBLESHOOTING.md` — runtime symptoms
