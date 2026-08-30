# Hardware setup (archived v1)

The canonical hardware setup guide lives at
[`docs/hardware-setup.md`](../../../docs/hardware-setup.md) in the repository
root.

This stub exists because the archived v1 sources under `archive/v1/src/` refer
to `docs/hardware-setup.md` relative to `archive/v1/`, as anticipated by
ADR-011. Those references are raised from:

- `archive/v1/src/hardware/router_interface.py:221`
- `archive/v1/src/hardware/csi_extractor.py:417`
- `archive/v1/src/services/pose_service.py:414`
- `archive/v1/src/services/pose_service.py:526`

Note for readers arriving from those errors: the v1 router-as-CSI-source path
is a design, not an implementation. Its Atheros and router-response parsers
raise deliberately. The supported path is the ESP32-S3/C6 mesh described in the
canonical guide.
