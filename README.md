# PUL

Two native macOS apps that turn an Android phone into part of your Mac.

| | | |
|---|---|---|
| **PUL** | See it. Control it. Interact with it. | Screen mirroring and input |
| **[PUL Device](PULDevice/README.md)** | Use it. Extend it. Map it. | Trackpad, sensors, camera, haptics |
| **[PUL Link](#pul-link--start-from-the-phone)** | Open it on the phone. | Menu-bar helper that starts either one when its phone app opens |

They are siblings, not alternatives — both can be connected at once. They
share a philosophy and will eventually share a transport core, but they
have separate targets, separate entitlements, and separate product
experiences.

This README covers **PUL**. For PUL Device, see
**[PULDevice/README.md](PULDevice/README.md)**.

---

## PUL

A native macOS app for mirroring and controlling an Android phone.

PUL doesn't wrap the `scrcpy` client. It reimplements the client side from scratch in Swift — speaking scrcpy's wire protocol directly, decoding H.264 with VideoToolbox, and rendering through `AVSampleBufferDisplayLayer`. The Android side is unmodified upstream `scrcpy-server v4.1`, vendored and pinned by SHA256.

Verified on a Samsung Galaxy S24 Ultra (Android 16), over both USB and Wi-Fi.

---

## What it does

- **Mirror** the phone screen with hardware H.264 decoding
- **Control** it with your cursor — tap, drag, swipe, scroll, long-press
- **Type** with your Mac keyboard, including Backspace, Enter, arrows, Escape
- **Clipboard both ways** — ⌘V pastes into the phone; copying on the phone lands on your Mac pasteboard
- **Audio** forwarded from the phone to your Mac speakers
- **Turn the phone's screen off** while mirroring keeps working
- **Wireless** over Wi-Fi, no cable
- **Auto-reconnect** — unplug, replug, sleep, wake; it comes back on its own

---

## Requirements

| | |
|---|---|
| macOS | 26.5 or later (see [Older macOS](#older-macos)) |
| Xcode | Required to build |
| `adb` | `brew install android-platform-tools` |
| Android | 5.0+ for mirroring; 11+ for audio |

On the phone: **Developer Options → USB Debugging** enabled, and tap **Allow** when prompted.

---

## PUL Link — start from the phone

Open **PUL** (or **PUL Device**) on the phone, and the Mac follows: adb connects over Wi-Fi, the server starts, and the matching Mac app opens and connects. No terminal, no cable, no Connect button.

```
phone app opens
  └─ finds PUL Link on the Wi-Fi (Bonjour _pul-link._tcp, or last-known address)
       └─ authenticated "wake" ─────────────►  PUL Link (menu bar, Mac)
                                                 ├─ adb connect  (Wireless debugging via mDNS, or tcpip 5555)
                                                 ├─ PUL:        push + launch scrcpy-server, open pul://connect
                                                 └─ PUL Device: adb forward 2740, open puldevice://connect
```

There are two phone apps: `Android/PUL` (new — a one-screen remote that starts mirroring) and `Android/PULDevice` (the trackpad, which now wakes the Mac on open too). Both use the shared `Android/PULLink` module.

### One-time setup

**1. Build and run PUL Link, PUL and PUL Device once from Xcode** (schemes `PULLink`, `Pul`, `PULDevice`), so macOS knows where they are. PUL Link lives in the menu bar; turn on **Open at login** there. Allow **Local Network** access when macOS asks.

**2. Install the phone apps:**

```bash
export JAVA_HOME=/Library/Java/JavaVirtualMachines/jdk-17.jdk/Contents/Home
(cd Android/PUL && ./gradlew assembleDebug) && adb install -r Android/PUL/app/build/outputs/apk/debug/app-debug.apk
(cd Android/PULDevice && ./gradlew assembleDebug) && adb install -r Android/PULDevice/app/build/outputs/apk/debug/app-debug.apk
```

**3. Pair.** In the PUL Link menu choose **Pair a Phone…**:

- *Wireless debugging* — on the phone, **Developer options → Wireless debugging → Pair device with QR code**, and scan the QR. Once per phone; it survives reboots. (A phone already authorised over USB can skip this.)
- *Phone apps* — open PUL and PUL Device on the phone and type the six-digit code. One code works for both while the window is open.

That's it. From then on, opening either app on the phone is the whole workflow.

### Why this fixes flaky wireless

- **No more USB after a reboot.** `adb tcpip 5555` is forgotten on every restart. Wireless debugging keeps its pairing, and the phone apps switch it back on themselves when they open — PUL Link grants them `WRITE_SECURE_SETTINGS` over adb after the first successful link.
- **No more stale IPs.** The phone reports where it is; PUL Link finds the random Wireless-debugging port through adb's own mDNS, with `ip:5555` as a fallback.
- **No more Doze drops before connecting.** The phone initiates, so it is awake by definition.

### Security

PUL Link listens on the LAN (port 27190), so every command carries an HMAC-SHA256 proof over a per-connection nonce, keyed by a 256-bit secret handed out at pairing. Captured commands can't be replayed, and the secret never crosses the wire after pairing. Pairing codes expire after three minutes and lock after five misses. What a verified command can do is fixed: connect adb to the requesting phone's address, start a server, open a Mac app — adb's own key authorisation still guards everything that touches the phone. PUL itself stays sandboxed and loopback-only.

Wire format and trust model: [`PULLink/Protocol/LinkProtocol.swift`](PULLink/Protocol/LinkProtocol.swift).

### Known limitations

- On some networks adb's built-in mDNS browser does not list the phone even though macOS Bonjour does (`dns-sd -B _adb-tls-connect._tcp`). PUL Link relies on `adb mdns services`, so the wake then ends with "couldn't reach adb". Workaround: connect once by hand with `adb connect <ip>:<port>`.
- A phone attached over USB is not used by the wake; PUL Link only looks for a Wi-Fi transport.
- On Samsung phones with a Secure Folder profile, the automatic `pm grant` may fail; grant it by hand with `adb shell pm grant --user 0 com.khushi.pul android.permission.WRITE_SECURE_SETTINGS`.

---

## Quick start (manual, without PUL Link)

```bash
git clone https://github.com/KhushiBagga20/Pul.git
cd Pul
```

**1. Plug the phone in and start the server:**

```bash
./start.sh
```

Leave this running — it's the bridge, not the viewer. `start.sh` runs `start-server.sh --watch`, which relaunches automatically whenever a session ends.

If you've set up the `pul` shell alias (see [start.sh](#startsh) below), you can run this from anywhere:

```bash
pul
```

**2. Open `Pul.xcodeproj` in Xcode and press ⌘R.**

**3. Click Connect.**

---

## Going wireless

Bootstrap once over USB:

```bash
./scripts/connect-wireless.sh
```

Then unplug the cable and start the server as normal. PUL remembers the device, so later sessions need no cable at all — even if the phone's IP changes.

When you're done, close the debugging port:

```bash
./scripts/connect-wireless.sh --off
```

> **Security:** `adb tcpip` makes the phone's debug port reachable by anything on the same network, authenticated only by the existing adb key. Use it on networks you trust, and run `--off` afterwards.

**Wireless feels laggy?** The single biggest factor is which Wi-Fi band your phone is on. A phone on 2.4 GHz talking to a Mac on 5 GHz crosses bands through the router and picks up serious jitter — measured on this setup at **19 ms average with 73 ms spikes**, versus ~4 ms to the router. Put both on the same 5 GHz network before tuning anything else.

---

## Controls

| Input | Action |
|---|---|
| Left click / drag | Tap, swipe, long-press |
| Right click | Back |
| Middle click | Home |
| Scroll wheel / trackpad | Scroll |
| ⌘V | Paste Mac clipboard into the phone |
| Typing | Text input |
| `Esc` | Back |
| `Return` | Enter |
| `Delete` | Backspace |
| `↑ ↓ ← →` | D-pad |
| `Tab`, `Home`, `End` | Tab, Move-home, Move-end |

Other `⌘` shortcuts (⌘Q, ⌘W…) stay with macOS.

The button row under the screen has Back, Home, Recents, Paste, and a screen-off toggle.

---

## Scripts

### `start.sh`

Top-level convenience wrapper. Resolves its own path so it works from any working directory, and delegates to `scripts/start-server.sh --watch`. Any extra flags are passed through.

```bash
./start.sh                  # default: --watch enabled
./start.sh --low-latency    # pass any start-server.sh flag
```

**Shell alias (`pul`):** add a one-liner to `~/.zshrc` so you can type `pul` from any terminal:

```bash
alias pul="/path/to/Pul/start.sh"
```

Then `source ~/.zshrc` (or open a new terminal) and run:

```bash
pul
pul --low-latency
```

### `start-server.sh`

```
-s, --serial SERIAL   Target a specific device
-w, --watch           Relaunch automatically on replug / session end
    --bit-rate BPS    Video bitrate (default 2000000)
    --max-size PX     Longest edge in pixels (default 1920)
    --max-fps N       Cap capture frame rate (default 60)
    --low-latency     Preset for laggy links: 1024px, 60fps, 4 Mbps
    --no-stay-awake   Allow the device to sleep during the session
    --no-audio        Disable audio (must also be unticked in the app)
    --audio-codec C   raw (default) | opus | aac | flac
```

**Tuning for lag:** fewer pixels helps far more than a lower bitrate. Halving `--max-size` quarters what the phone encodes and the Mac decodes. Try `--low-latency` first.

### `connect-wireless.sh`

```
(no args)                 Bootstrap from USB, auto-detecting the IP
<ip> | <ip:port>          Connect to a known address
--pair IP:PORT CODE       Android 11+ pairing, no cable needed
--off                     Revert to USB-only and close the port
```

---

## Architecture

```
Android device
  └─ scrcpy-server v4.1  (app_process, unmodified upstream)
       └─ localabstract:scrcpy
            └─ adb forward  ── USB or TCP/Wi-Fi ──┐
                                                  ▼
Mac                                    127.0.0.1:27183
  ├─ StreamConnection   → ScrcpyVideoParser → H264Decoder → VideoRenderer
  ├─ AudioConnection    → AudioPlayer (AVAudioEngine)
  └─ ControlConnection  ⇄ InputController  (touch, keys, clipboard)
       └─ ConnectionCoordinator sequences all three
```

~3,700 lines of Swift across 15 files. No third-party dependencies.

`Pul.xcodeproj` builds three targets: **Pul** (this app, sandboxed),
**PULDevice** (the sibling, unsandboxed because it must post `CGEvent`s), and
**PULLink** (the menu-bar helper, unsandboxed because it runs adb; it bundles
`vendor/scrcpy-server-v4.1` and checks its SHA256 before every push).
Nothing in `Pul/` is shared with PUL Device today — see
[PULDevice/README.md](PULDevice/README.md) for why the shared core was
deliberately deferred rather than extracted up front.

**Why the app never changes between USB and Wi-Fi:** PUL always connects to `127.0.0.1:27183`, and `adb forward` carries the bytes over whichever transport the device happens to be attached by. adb hides the difference entirely.

### Source layout

| Path | Role |
|---|---|
| `Protocol/` | Wire format — video parser, control and device messages |
| `Connection/` | The three sockets, plus the coordinator that sequences them |
| `Decoder/` | H.264 → CVPixelBuffer via VideoToolbox |
| `Renderer/` | Display layer, and the view that captures mouse/keyboard |
| `Audio/` | PCM playback |
| `Input/` | Cursor→touch coordinate mapping and gesture state |

Every wire layout is annotated with the upstream file it was verified against (`control_msg.c`, `device_msg.c`, `Streamer.java`, `DesktopConnection.java`).

### Socket ordering

The server exposes video, audio and control on **one** listening socket and accepts them in a **fixed order**:

```
video  →  audio  →  control
```

Only the *first* socket receives the dummy byte and device metadata. `ConnectionCoordinator` therefore connects them in sequence, each step waiting for the previous socket to be accepted.

> This is why the app's audio setting **must match the server's**. If the server runs without audio but the app expects it, the app's "audio" socket becomes the *control* socket and the real control socket is stranded — mirroring works but nothing responds to input. Both default to on.

### Why raw PCM for audio

scrcpy can send Opus, AAC, FLAC or raw. Opus has no native macOS decoder, and AAC needs magic-cookie plumbing built from the stream's `AudioSpecificConfig` that fails in quiet, hard-to-diagnose ways. Raw PCM costs ~1.5 Mbps — nothing on a LAN, where jitter rather than bandwidth is the constraint — and has no decoder to add latency or go wrong.

---

## Troubleshooting

**The phone app says it can't find your Mac.**
Check PUL Link is running (menu-bar icon), both devices are on the same Wi-Fi, and macOS Local Network access is allowed for PUL Link (System Settings → Privacy & Security → Local Network). Networks with client isolation block this, as they block adb.

**"Your Mac couldn't reach adb on this phone."**
Wireless debugging is off and the app doesn't yet have permission to turn it on. Tap **Open Developer options** in the app and switch it on once; after the first successful link the app keeps it on by itself. `adb mdns services` on the Mac should list the phone.

**Wireless stops working after the phone sleeps.**
Android's Doze stops the phone answering inbound connections. The tell is asymmetry: the phone can still ping your Mac, but not the reverse. Wake the phone and re-run `connect-wireless.sh`. Sessions started with `stay_awake=true` (the default) hold the phone awake while running — the vulnerable window is *before* you connect.

**`adb connect` says "No route to host" but the port is reachable.**
The adb server caches per-transport state and wedges after a `tcpip` switch. Confirm with `nc -z -v -w 5 <ip> 5555` — if that succeeds, the network is fine and adb is at fault. `connect-wireless.sh` restarts the server automatically; by hand it's `adb kill-server`.

**"Address already in use", or the server won't accept connections.**
scrcpy allows **one session at a time**, and PUL's auto-reconnect will grab it the moment a server appears. If you're testing with your own client, disconnect PUL first.

**Input stops responding but the picture is fine.**
Almost always an audio mismatch between the app and the server — see [Socket ordering](#socket-ordering).

**Changes to the app don't seem to take effect.**
Xcode keeps the previous process alive under the debugger. Press ⌘R to rebuild and relaunch; `kill` won't dislodge an LLDB-held process.

**`xcodebuild` says it "requires Xcode".**
`xcode-select` is pointing at the Command Line Tools. Override it per-invocation rather than changing the system setting:

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -project Pul.xcodeproj -scheme Pul build
```

### Older macOS

The project targets macOS 26.5 because that's what it was developed against, not because of a hard dependency. The lowest realistic target is **macOS 14**, which is where `AVSampleBufferDisplayLayer.sampleBufferRenderer` was introduced. Lower `MACOSX_DEPLOYMENT_TARGET` in build settings and see what the compiler objects to.

---

## Development notes

The app is sandboxed with only `com.apple.security.network.client`. It talks exclusively to `127.0.0.1`, so it needs no other entitlement — and no Local Network permission, since loopback isn't the local network.

`vendor/scrcpy-server-v4.1` is checked in and verified by SHA256 on every launch:

```
deacb991ed2509715160ffdc7907e47b4160eb30d1566217e9047fd5b8850cae
```

It comes from the [scrcpy v4.1 release](https://github.com/Genymobile/scrcpy/releases/tag/v4.1). Replacing it means updating the checksum — and re-verifying the wire formats, which are pinned to that version.

### Milestones

| | |
|---|---|
| **M0–M4** | TCP transport, protocol parser, H.264 decode, rendering, lifecycle hardening |
| **M5** | Control channel — cursor, keyboard, navigation |
| **M6.0–M6.3** | Wireless, latency work, session resilience, clipboard Mac→phone |
| **M6.4–M6.6** | Clipboard phone→Mac, screen-off, audio |
| **M-D0–M-D7** | [PUL Device](PULDevice/README.md) — sibling product: trackpad, sensors, haptics, physical controls, camera |
| **M7** | PUL Link — start from the phone: menu-bar helper, PUL phone app, Wireless debugging kept on, paired HMAC wake |

### Ideas not yet built

Screen recording to MP4 (the encoded H.264 is already in hand, so it muxes without re-encoding), drag-and-drop file push and APK install, pinch-to-zoom via `POINTER_ID_VIRTUAL_FINGER`, aspect-locked window resizing, and an FPS/latency HUD.

---

## Credits

Built on [scrcpy](https://github.com/Genymobile/scrcpy) by Genymobile — PUL uses its server unmodified and implements a native client against its protocol.

## License

Apache License 2.0 — see [LICENSE](LICENSE) and [NOTICE](NOTICE).

Apache 2.0 matches the license of the vendored `scrcpy-server` binary, so the
project and its one redistributed dependency sit under the same terms. It also
carries an explicit patent grant, which a bare MIT licence does not.
