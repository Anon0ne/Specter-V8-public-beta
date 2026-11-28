# Specter V8 — Public Beta (GUI + Firmware)

**WiFi & BLE field-assessment firmware for the Marauder V8 (ESP32-C5), with its companion desktop GUI.**

Built on [ESP32 Marauder](https://github.com/justcallmekoko/ESP32Marauder) (MIT) with
touchscreen workflows, organized evidence, WiFi automation, a BLE inspection suite,
and a captive-portal toolkit — everything you need in one repo for this beta.

---

## ⚠️ Tested on Marauder V8 only — so far

**This has only been tested on the Marauder V8 (ESP32-C5).** Nothing here has been
verified on any other Marauder revision or ESP board. The firmware image targets the
V8's TFT/touch + PSRAM + 8 MB layout and the release build **rejects other targets**.
Some other hardware may partially work over serial with the GUI, but it is **untested
and unsupported**. Do **not** flash the firmware image onto non‑V8 hardware.

> **Public beta window:** this repository is published for community beta testing for
> roughly **3 weeks (through ~2026‑12‑17)**, after which it will be taken private or
> archived. Treat it as a time‑limited prerelease, not a stable release.

Report issues on the tracker. **Do not** attach real passwords, tokens, employee data,
or live captures to public issues.

---

## What makes this better than stock Marauder

### New in this beta (fixes & features added here)
- **Evil Portal reliability fix** — the SoftAP now reliably starts after a `stopscan`.
  Root cause was a torn‑down network‑interface stack not being rebuilt before the AP
  came up; fixed by re‑initializing the netif/event loop like the other AP modes.
- **Portal DHCP fix** — the captive‑portal DHCP server is now explicitly started, so
  clients actually receive an IP on every portal start (closes the known
  "no IP on a later portal start" issue).
- **Credential‑format validation** — the portal validates submissions like a real login
  page: email‑address format and basic password rules, re‑prompting on malformed input
  so operator loot stays clean. Applies across all portal templates.
- **Portal telemetry** — the firmware emits machine‑readable `@PORTAL:STEP / ACCEPT /
  REJECT / ERROR` events, and the GUI surfaces them live in its Event Log (bring‑up
  progress, accept/reject counters, and a "switch to Red Team" hint when blocked).
- **Template lint** — loading a portal template with no email/username/password field
  warns `@PORTAL:WARN NO_CAPTURE_FIELDS`, so you never deploy a page that can't capture.
- **GUI Evil Portal panel** — a dedicated sidebar panel: browse SD templates (recursive),
  filter, offline sandboxed preview, type a WiFi name or clone an AP (Evil Twin), start/stop,
  and watch live status. Plus a **Sync UTC** button so SD files get correct timestamps.

### Firmware feature set
| Area | Features |
| --- | --- |
| **Specter Sessions** | Named runs, session folders, output index, history, interrupted‑run detection, device health. |
| **Evil Portal** | Captive‑portal AP, SD templates, per‑submission evidence log, credential‑format validation, reliable AP/DHCP bring‑up. |
| **WiFi workflows** | Deauth Guardian, AP tap‑to‑deauth/clone (Evil Twin), exact‑SSID Probe‑to‑Portal automation, scoped IoT Recon with SD reports. |
| **WiFi core** | AP/station discovery, probe/beacon/deauth sniffing, EAPOL/PMKID capture, raw capture, packet monitoring, channel analysis, ping/ARP/TCP scanners, Karma, Remote ID, Pwnagotchi/Pineapple/MultiSSID detection, GPS/wardrive. |
| **BLE (BT+) suite** | Tracker, Phantom, Beacon, Spoofer, Predator, SkeletonKey, WhisperPair, KARR, Skimmer, plus BadBLE keyboard; read‑only GATT inspection. |
| **BadBLE DuckyScript** | Paged SD script selection, manual Run with live progress, Stop/Back, metadata event logs, built‑in harmless hello test. |
| **SD & time** | SD File Browser, UTC clock sync from GPS or serial, correction of known file modification dates. |
| **Team modes** | Persistent Blue/Red Team selection, offensive WiFi gating, separate BT+ arming for active modules. |

### Desktop GUI
Cross‑platform control app: serial console, Targets/Sessions tabs, SD file manager,
live portal telemetry, event log, and guided command builder. Windows and Linux.

> **Pro / Premium only — not included in this public beta build.** These tools ship in
> the separately‑licensed Pro package and are listed here only so you know the
> capabilities exist:
> - **WiFi heatmapping** — maps signal coverage and exports to WiGLE and Google Earth (KML).
> - **MITM proxy** — on‑path traffic inspection for authorized assessments.

---

## Repository layout
```
Firmware/
  Specter-V8-public-beta-flash-all.bin   # prebuilt 8 MB image (flash at 0x0)
  firmware-source/                       # Arduino/ESP32-C5 source (build it yourself)
  flash_linux.sh / flash_windows.ps1     # backup-first flashers (esptool >= 5.1.0)
GUI/                                     # Python desktop GUI (Windows + Linux)
LICENSE                                  # MIT
```

## Flashing (Marauder V8 / ESP32‑C5 only)
The flashers take a full 16 MB chip backup **before** writing and verify the chip is a C5.
They need **esptool ≥ 5.1.0** (older 4.x cannot drive the C5).

```bash
cd Firmware && ./flash_linux.sh
```
Roll back anytime with `./flash_linux.sh -w backups/<your-backup>.bin`.

## Running the GUI
```bash
cd GUI && ./INSTALL_AND_RUN.sh      # Linux
```
See `GUI/WINDOWS_INSTALL.txt` for Windows.

## Build the firmware yourself
Dependencies and exact `arduino-cli` build flags are in
`Firmware/firmware-source/tools/` (`v8_dependencies.json`, `build_v8_ble.sh`).

---

## Legal
For **authorized** security testing, research, and education only. You are responsible
for complying with all applicable laws and for only operating against networks and
devices you own or have explicit written permission to test. Licensed MIT (see `LICENSE`).
