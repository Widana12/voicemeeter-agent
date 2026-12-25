# VM Agent

Node.js agent for **Voicemeeter** (Standard, Banana and Potato) on a Windows PC, part of **VM Remote** — control the whole Voicemeeter mixer from your phone on the same Wi-Fi.

| Part | Repository | What it is |
| --- | --- | --- |
| **VM Agent** | this repo | HTTP + auto-search server that runs on the PC and talks to `VoicemeeterRemote64.dll` |
| **VM Remote Desktop** | [voicemeeter-remote-desktop](https://github.com/Widana12/voicemeeter-remote-desktop) | Windows tray app that runs this agent, shows the pairing code and answers auto search — no Node install needed |
| **VM Remote** | [voicemeeter-remote-android](https://github.com/Widana12/voicemeeter-remote-android) | Android app (mixer, FX, devices) |

The agent is a single file, [server.mjs](server.mjs), with no npm dependencies (Node 24 built-ins only). All Voicemeeter reads/writes go through one long-lived PowerShell helper, [vm-helper.ps1](vm-helper.ps1), which logs in to the Voicemeeter Remote API (`VoicemeeterRemote64.dll`).

What the phone can read and change:

- **Input strips** (physical hardware inputs and virtual inputs): Gain (−60…+12 dB), Mute, Solo, Mono, M.C, EQ on / A-B, routing to A1–A5 and B1–B3, Comp / Gate / Denoiser amounts plus their detailed settings (Comp Gain In, Ratio, Threshold, Attack, Release, Knee, Gain Out, Make-up; Gate Threshold, Damping, Sidechain, Attack, Hold, Release; Denoiser Threshold, Bypass, Learn), EQGain1/2/3 (Bass / Med / Treble), Audibility, IntelliPan (Pan_x, Pan_y), Colour (Color_x, Color_y), FX sends (Reverb, Delay, Fx1, Fx2) and Post flags
- **Output buses** (A1–A5, B1–B3): Gain, Limit, Mute, Mono (off / on / reverse), EQ on / A-B, bus mode (normal, amix, bmix, repeat, composite, tvmix, upmix21/41/61, centeronly, lfeonly, rearonly, leftonly, rightonly), FX returns (Reverb, Delay, Fx1, Fx2), Sel, Monitor
- **Internal FX**: Reverb and Delay On and A/B
- **Applications** (like Voicemeeter Potato's Master Section app rows): apps that use audio on a virtual input (Desktop, AUX, VAIO3) with their icon, name, volume fader, mute and live peak meter (Windows Core Audio sessions). An app appears as soon as its session produces sound and then stays listed while its session is open — a voice chat that goes quiet between sentences does not disappear and reappear. Streams that have never played anything (for example an idle emulator holding a silent stream open) are hidden until they make a sound
- **Labels** and **audio devices** for every strip and bus (device enumeration via the Voicemeeter input/output device list)
- **In-app updates**: publishes and serves the Android APK

## Quick start

Requires Windows, Node 24 and Voicemeeter installed (`C:\Program Files (x86)\VB\Voicemeeter\VoicemeeterRemote64.dll`).

The easiest setup is the **VM Remote Desktop** tray app: it bundles this agent and runs it for you.

To run the console agent directly:

1. Run `start-vm-agent.cmd` (or `node server.mjs`).
2. On first run it creates `config.json` with a random 8-character pairing code; the console prints the port and pairing code.
3. In the VM Remote app, tap **Auto search for PC** — it fills the address and port automatically — then enter the pairing code shown on the PC.

- `install-autostart.cmd` creates a minimized Startup shortcut (`VM Agent.lnk`); `uninstall-autostart.cmd` removes it.
- Windows Firewall may ask to allow Node — allow it on **Private** networks: TCP `8789` (HTTP) and UDP `8797` (auto search). The agent is LAN-only; do not expose these ports to the internet.

## Auto search

The agent answers discovery probes on **UDP 8797** (`VM_DISCOVERY_PORT` overrides the port). The phone broadcasts the magic string `VMREMOTE_DISCOVER_V1` to the subnet and the agent replies with JSON:

```json
{ "app": "vm-remote-agent", "version": "1.0.0", "name": "DESKTOP-…", "port": 8789 }
```

If UDP broadcast is blocked, the phone falls back to probing `GET /ping` on port 8789 across the local `/24` (checking `app == "vm-agent"`).

`VM_AGENT_CONFIG` points the agent at a different `config.json` (the desktop app keeps its own at `%APPDATA%\VM Remote\config.json`).

## Pairing code and config.json

`config.json` is created automatically next to `server.mjs` (ignored by git) when missing or when `token` is empty/short:

```json
{ "port": 8789, "token": "a1b2c3d4" }
```

- `token` is the pairing code the phone must send; generated randomly per install.
- `port` defaults to `8789`.
- Delete `config.json` and restart the agent to get a new pairing code (the phone must be paired again).

## HTTP API

Every `/api/*` request must send `x-vm-token: <token>` (compared in constant time); otherwise `401 {"ok":false,"error":"Wrong pairing code"}`. `GET /ping` is the only route without the header check; the updater routes are LAN-only like the rest of the agent.

| Method | Path | Purpose |
| --- | --- | --- |
| GET | `/ping` | Health check / discovery fallback: `{ ok, app: "vm-agent", version, name, mac }` |
| GET | `/api/status` | PC name, user, platform, agent version, uptime, `mac`, `addresses`, `lastClient` |
| GET | `/api/state` | Full Voicemeeter snapshot: `running`, `type` (1 Standard, 2 Banana, 3 Potato), `version`, `strips[]`, `buses[]`, `fx` — or `running: false` with `error` when Voicemeeter is not open |
| POST | `/api/set` | `{ param, value }` or `{ changes: [{ param, value }] }` (max 64): set Voicemeeter parameters such as `Strip[0].Gain`, `Strip[3].A1`, `Bus[0].mode.normal` |
| POST | `/api/text` | `{ param, value }`: set a label (`Strip[i].Label`, `Bus[i].Label`) or device (`Strip[i].device.wdm`, `Bus[i].device.asio`, …) |
| GET | `/api/devices` | Voicemeeter input and output device list: `inputs[]`, `outputs[]` with `type`, `driver` (`mme`, `wdm`, `ks`, `asio`), `name`, `id` |
| POST | `/api/device` | `{ kind: "strip"\|"bus", index, driver, name }`: change a channel's audio device (restarts Voicemeeter's audio engine briefly) |
| POST | `/api/fx` | `{ target: "reverb"\|"delay", on?, ab? }`: internal FX on/off and A/B |
| GET | `/api/apps` | Per-app audio sessions on the Voicemeeter virtual inputs that have produced sound (silent streams that never played are hidden; once heard, an app stays listed while its session is open): `apps[]` with `virtual` (0 Desktop, 1 AUX, 2 VAIO3), `pid`, `name`, `process`, `exe`, `volume` (0–100), `mute`, `level` (0–1 peak), `state`, `icon` (PNG base64) |
| POST | `/api/appvol` | `{ virtual, pid, volume?, mute? }`: set an app's volume (0–100) and/or mute state |
| GET | `/api/app/latest` | In-app updater manifest from `app/manifest.json` |
| GET | `/api/app/download` | Streams `app/vm-remote.apk` for the in-app updater |

Successful `/api/state`, `/api/set`, `/api/status`, `/api/apps` and `/api/appvol` requests are not written to the console log (they are polled continuously); device and label changes are logged.

Parameter validation lives in `vm-helper.ps1`: each parameter has a fixed range, strip-only settings are rejected on buses and vice versa, and virtual inputs have no audio device.

## Publishing an app update

`app/manifest.json` (tracked) and `app/vm-remote.apk` (ignored by git) are what the phone's in-app updater downloads. Build the Android app, then publish:

```bat
publish-apk.cmd [apk-path] ["release notes"]
```

This copies the APK to `app/vm-remote.apk` and rewrites `app/manifest.json` (`versionCode`, `versionName`, `sha256`, `notes`, `publishedAt`) using the version from the Android app's `app/build.gradle.kts` (the `voicemeeter-remote-android` repo, cloned next to this one in a folder named `vm-remote-android-app`). The phone checks `GET /api/app/latest` and downloads from `GET /api/app/download`.

## Files

| File | Purpose |
| --- | --- |
| `server.mjs` | HTTP server, auth, UDP discovery, Voicemeeter helper bridge, updater endpoints |
| `vm-helper.ps1` | Long-lived helper for the Voicemeeter Remote API (state snapshot, parameter whitelist/ranges, labels, devices) |
| `start-vm-agent.cmd` | Starts the agent in a "VM Agent" console window |
| `install-autostart.cmd` / `uninstall-autostart.cmd` | Manage the Startup shortcut |
| `publish-apk.cmd` / `publish-apk.mjs` | Publish an APK build for the in-app updater |
| `app/manifest.json`, `app/vm-remote.apk` | Latest published app build served to the phone |
| `config.json` | Port + pairing code (generated, gitignored) |

## Security

The agent is designed for a trusted home LAN: it accepts unencrypted HTTP on port 8789 and grants full control of Voicemeeter (including audio device switching) to anyone who has the pairing code. Do not port-forward it, put it on a public network, or reuse the same code on untrusted networks. Use **New code** in the desktop app (or edit `config.json`) if the code was ever shared.
