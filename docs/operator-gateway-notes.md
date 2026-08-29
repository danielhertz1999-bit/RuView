# Operator gateway notes

Field notes on ISP-supplied ("operator") gateways as CSI illumination sources.
These boxes behave differently from retail routers in ways that break naive
setup, and they close off one path entirely.

Written from an observed example: a Cisco-branded **GEN9** running RDK-B
firmware. Device identifiers (MAC addresses, UPnP UUIDs, SSIDs) are
deliberately omitted; everything below is device-class behaviour, not
configuration specific to one unit.

---

## 1. Identifying an RDK-B gateway

RDK-B names its LAN bridge `brlan0`, and that name leaks into the UPnP device
description filename — `IGDdevicedesc_brlan0.xml`. Seeing that filename served
by the gateway itself is a reliable tell, distinct from a description file
merely saved under that name locally.

Other markers on the observed unit: `serialNumber` empty, `WANDevice`
`friendlyName`/`modelName`/`modelNumber` all empty, and a nested
`WANConnectionDevice` reporting a *different* model generation from the root
device — a firmware template not fully updated between hardware generations.
Retail firmware is rarely this sparse.

## 2. The router-as-CSI-source path is closed

`archive/v1`'s design assumed flashing OpenWRT and applying ath9k CSI patches.
An operator gateway has no OpenWRT image, no root SSH, and is typically managed
remotely by the ISP over TR-069. You cannot make it export CSI.

Use it as an illuminator only, with ESP32 nodes doing the capture. See
[Hardware setup](hardware-setup.md) §1A.

## 3. UPnP tells you nothing about the radios

Worth stating explicitly, because it looks like it should. A stock IGD:1 tree
on these gateways is:

```
InternetGatewayDevice:1        -> Layer3Forwarding:1
└── WANDevice:1                -> WANCommonInterfaceConfig:1
    └── WANConnectionDevice:1  -> WANIPConnection:1
```

There is **no `LANDevice`**, and `WLANConfiguration:1` lives under `LANDevice`.
So no SSID, BSSID, channel, or band is reachable anywhere in the tree, no
matter how far you drill. Get those from a WiFi scan
([Hardware setup](hardware-setup.md) §2.1).

The UPnP HTTP surface also sits on its own high port — 49153 on the observed
unit, separate from the admin UI on port 80. That port is not guaranteed
stable across reboots on Broadcom-derived stacks, so discover it via SSDP
rather than hardcoding it.

## 4. Association: WPA/WPA2-mixed

Operator gateways commonly run WPA/WPA2 mixed compatibility mode. The firmware
previously rejected these outright with
`WIFI_REASON_NO_AP_FOUND_IN_AUTHMODE_THRESHOLD` (`reason=211`). Commit
`6f0114c` lowered the STA auth threshold from `WPA2_PSK` to `WPA_PSK` and
made the node log the disconnect reason and RSSI instead of retrying blind.

If a node will not associate to an operator gateway, check the firmware
predates that commit before debugging anything else.

## 5. Band steering is the main capture hazard

These gateways typically broadcast one SSID across 2.4 GHz and 5 GHz radios and
steer clients between them. A steered node changes radio mid-capture: the CSI
stream continues, but it is no longer describing the same link. Because
ESP32-S3/C6 are 2.4 GHz-only parts, a steer toward 5 GHz simply ends capture.

Mitigation is to pin both knobs, not one — `--channel` *and* `--filter-mac`
(ADR-060). Either alone still admits the other kind of drift. See
[Hardware setup](hardware-setup.md) §2.4.

Auto-channel selection and DFS compound this: the gateway moves channel on its
own schedule and the pinned node goes deaf silently. Fix the channel in the
admin UI where the ISP firmware permits it; otherwise re-scan and re-provision
after each gateway reboot.

## 6. Security surface, for deployment planning

IGD version 1 has **no authentication**. On a stock tree, any device on the LAN
can invoke every action, including the writes:

| Action | Effect |
|---|---|
| `AddPortMapping` / `DeletePortMapping` | Open or close WAN to LAN holes |
| `SetConnectionType` | Change the connection type |
| `RequestTermination` / `ForceTermination` | Drop the WAN connection |
| `SetDefaultConnectionService` | Change the default routing service |

This is the protocol's design, not a misconfiguration. RuView requires none of
it — node-to-aggregator traffic is LAN-local UDP (default port 5005) — so
disabling UPnP on the gateway costs nothing for sensing purposes and removes
the surface.

To audit what is already open, walk `GetGenericPortMappingEntry` from index 0
until it returns `SpecifiedArrayIndexInvalid`. Note there is no
`GetPortMappingNumberOfEntries` **action** in IGD:1 —
`PortMappingNumberOfEntries` is a state variable only.

## 7. Byte counters are 32-bit

`WANCommonInterfaceConfig:1` exposes `TotalBytesSent`/`TotalBytesReceived` as
`ui4`, so they wrap at 4 GiB — minutes to hours on a modern connection. They
are only meaningful as deltas sampled faster than the wrap. This is a known
IGD:1 limitation, not a gateway defect.

`PhysicalLinkStatus` is evented, so subscribing to the service's `eventSubURL`
gives WAN link up/down notifications without polling — useful for correlating
capture gaps against ISP outages.

## See also

- [Hardware setup](hardware-setup.md) — the full scan-and-pin walkthrough
- `firmware/esp32-csi-node/Find-CsiBssid.ps1` — automates scan-and-pin on Windows
- `docs/adr/ADR-060-provision-channel-mac-filter.md` — channel override and MAC filter
