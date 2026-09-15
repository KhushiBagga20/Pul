# PUL Device

Use your Android phone as hardware for your Mac.

PUL Device is a sibling to [PUL](../README.md), not a replacement for it.

| | |
|---|---|
| **PUL** | See your phone. Control it. Interact with it. |
| **PUL Device** | Use your phone. Extend your Mac. Map it. |

PUL streams the phone's screen *to* the Mac. PUL Device turns the phone
*into* Mac hardware — a trackpad, a set of sensors, a camera, a haptic
actuator, a row of physical buttons.

Verified on a Samsung Galaxy S24 Ultra (Android 16) over Wi-Fi.

---

## What works

- **Trackpad** — pointer, tap, right click, middle click, scroll, drag
- **Click bar** — explicit Left and Right buttons; hold Left and drag the pad for a two-handed drag
- **Haptics** — a tick on every click, and the Mac can trigger vibration on demand
- **Volume keys** — the phone's volume buttons drive the Mac's volume
- **Sensors** — accelerometer and gyroscope stream at ~80 Hz each
- **Camera** — the phone's camera as a live H.264 preview inside PUL Device
- **Settings on the phone** — pointer speed and natural scrolling, adjusted from the device in your hand
- **Auto-reconnect** with capped backoff, and a clear reason shown when input stops

### Gestures

| On the phone | On the Mac |
|---|---|
| One finger drag | Move cursor |
| Tap | Left click |
| Two-finger tap | Right click |
| Three-finger tap | Middle click |
| Two-finger drag | Scroll |
| Long-press, then drag | Press-and-drag |

---

## Requirements

| | |
|---|---|
| macOS | 26.5 or later |
| Android | 7.0 (API 24) or later |
| `adb` | `brew install android-platform-tools` |
| Android Studio | To build the phone app |

On the phone: **Developer Options → USB Debugging**.
On the Mac: **Accessibility permission** — see below, it fails silently without it.

---

## Quick start

**With PUL Link** (recommended): follow the one-time setup in the
[main README](../README.md#pul-link--start-from-the-phone). After that,
opening PUL Device on the phone arms the forward and opens PUL Device on the
Mac, connected — steps 2–4 below happen by themselves.

**Manually:**

**1. Build and install the phone app:**

```bash
cd Android/PULDevice
JAVA_HOME=/Library/Java/JavaVirtualMachines/jdk-17.jdk/Contents/Home ./gradlew assembleDebug
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

Gradle needs **JDK 17**. Android Studio bundles JDK 25, which Gradle 8.11 rejects outright.

**2. Point the Mac at the phone:**

```bash
./scripts/pul-device-forward.sh
```

**3. Open `Pul.xcodeproj`, select the `PULDevice` scheme, press ⌘R.**

**4. Open PUL Device on the phone, then press Connect on the Mac.**

The phone app must be **in the foreground** — Android only delivers touches and key presses to the app on screen.

### Accessibility

PUL Device moves your cursor by posting system input events, which macOS
blocks until you allow it. Grant it when the app asks, or add it manually
under **System Settings → Privacy & Security → Accessibility**.

This matters more than it sounds. `CGEvent.post()` fails **silently**
without the grant: no error, no log, the cursor simply does not move. The
app checks the grant before every injection and surfaces it in the UI
rather than letting you wonder.

---

## Architecture

```
Android phone                                    Mac
┌──────────────────────┐                 ┌────────────────────────┐
│ MainActivity         │                 │ PULDeviceView (SwiftUI)│
│  ├ TrackpadView      │                 │        │               │
│  ├ ClickBarView      │                 │  PULSession            │
│  ├ SensorStreamer    │                 │   ├ PointerInjector    │
│  ├ CameraStreamer    │                 │   ├ MediaKeyInjector   │
│  └ Haptics           │                 │   └ CameraReceiver     │
│         │            │                 │        │               │
│  PULServer (:2740)   │                 │  PULTransport          │
└─────────┬────────────┘                 └────────┬───────────────┘
          │                                       │
          └────── adb forward ── USB or Wi-Fi ────┘
```

### Transport

The phone listens on `127.0.0.1:2740`; the Mac connects through
`adb forward`. This rides adb deliberately, exactly as PUL does:

- adb's authentication and pairing are inherited wholesale
- USB and Wi-Fi are the same code path — adb hides the difference
- nothing is reachable from the LAN, so there is no unauthenticated
  network control surface

The cost is that adb must be installed and the phone in developer mode.
Direct Wi-Fi with PUL's own pairing is future work, which is why the Mac
talks to a `PULTransport` protocol rather than to a socket.

PUL uses port 27183, PUL Device uses 2740. They are siblings, not
alternatives — both can be connected at once.

### Protocol

One connection, multiplexed by channel. Protocol version **2**.

```
┌────────┬────────┬──────────────┬───────────────┐
│ channel│  type  │  length (BE) │    payload    │
│  u8    │  u8    │     u32      │   0…4 MiB     │
└────────┴────────┴──────────────┴───────────────┘
```

| Channel | | Direction |
|---|---|---|
| 0 | `control` | both |
| 1 | `input` | phone → Mac |
| 2 | `sensor` | phone → Mac |
| 3 | `haptic` | Mac → phone |
| 4 | `camera` | both |

Reserved: 5 microphone, 6 clipboard, 7 file, 8 notification, 9 command.

Everything is big-endian, matching Java's `DataOutputStream` — so the
Kotlin side needs no byte-swapping at all.

A session opens with `HELLO`, carrying the protocol version, a capability
bitmask, and the device name. **A version mismatch is a hard failure, not
a negotiation**: silently coping with an unknown layout would mean
injecting input decoded from bytes we do not understand.

Capabilities exist so the UI never offers a control the device cannot
deliver — a phone with no gyroscope shows a greyed row, not a button that
does nothing.

### Backpressure

The phone writes through a bounded queue on a dedicated thread. When the
link stalls, high-rate frames — pointer motion, scroll, sensors, camera —
are **dropped**; a pointer delta that arrives late is worse than one that
never arrives, and buffering video would grow without bound. Stateful
frames — button up/down, control, camera config — wait instead, because
dropping a button-up leaves the Mac with a stuck mouse button.

---

## Findings

Things that were measured, not assumed. Each cost real debugging time.

**An installed app cannot use `adb forward localabstract:`.** scrcpy does
exactly this, so it was the obvious design. The socket binds and listens
correctly — visible in `/proc/net/unix` with `SO_ACCEPTCON` — but adbd can
never connect, so `accept()` blocks forever and the Mac sees a socket that
opens and goes silent. The reason is SELinux domains: scrcpy's server runs
as the *shell* uid via `app_process`, not as an app. PUL Device must be a
real app — it needs a touch surface, sensors and a vibrator — so it cannot
borrow that trick. Hence a loopback TCP socket, and the `INTERNET`
permission Android requires for any socket at all.

**`InetAddress.getLoopbackAddress()` returns `::1`.** The listener bound
IPv6-only while `adb forward tcp:` connects over IPv4 — the same
silent-socket symptom. Bind `127.0.0.1` explicitly.

**`ServerSocket(port, …)` binds in the constructor**, so setting
`reuseAddress` afterwards is a silent no-op that strands the port for a
minute after a restart. Build it unbound and bind explicitly.

**Android forbids socket writes on the main thread.** Both producers here
are main-thread — `onTouchEvent` and the sensor callback — so every send
threw `NetworkOnMainThreadException`. The instrumented build read
`reg=2 rx=565 tx=0`: sensors firing, every write rejected. Hence the
dedicated writer thread, which also serialises the stream so two producers
cannot interleave bytes mid-frame.

**Samsung suppresses this app's logcat output entirely** — zero lines from
its PID, including `Log.i`. The bug above was only found by putting
counters on screen and reading them over `adb screencap`. That is why the
phone UI shows errors in its status line: it is the only diagnostic
channel that exists.

**The pointer accumulator must resync.** Holding a cursor position and only
accumulating deltas means PUL Device and the Mac's own trackpad keep
separate ideas of where the pointer is; interleave them and the cursor
teleports. It now resyncs from the real cursor after a 150 ms pause —
never mid-drag, which would tear the gesture.

**Camera access is exclusive.** If another app holds the camera, PUL Device
cannot open it. Phone-as-webcam and phone-on-a-call are mutually exclusive,
always.

---

## Limitations

- **The phone app must be foreground.** Android delivers touch and keys
  only to the app on screen. A call or the notification shade stops the
  trackpad while sensors keep streaming; the Mac shows a banner explaining
  why rather than appearing to be broken.
- **One session at a time.** A second client waits in the backlog.
- **The camera is preview-only.** It is not selectable in Zoom or FaceTime
  — that needs a CoreMediaIO system extension. See below.
- **Sensors drive nothing yet.** They stream correctly and are displayed
  as raw values; nothing is mapped to them.
- **Not sandboxed.** Posting `CGEvent`s requires Accessibility, and
  sandboxed apps are not supported there. Whether a sandboxed build could
  work once granted is untested — it decides Mac App Store viability, not
  whether the product functions.

---

## Source layout

| Path | Role |
|---|---|
| `Protocol/` | Framing, message types, capabilities |
| `Connection/` | Transport abstraction and session lifecycle |
| `Pointer/` | Cursor injection via `CGEvent` |
| `Input/` | Media keys via `NSSystemDefined` events |
| `Camera/` | H.264 receive, Annex-B → AVCC, display |
| `UI/` | The window |
| `../Android/PULDevice/` | The phone app (Kotlin, no dependencies) |
