# UC Keepalive

A tiny macOS menu bar app that keeps **Universal Control** from dropping every couple of minutes.

If your keyboard and mouse keep "disconnecting" from a second Mac you control through Universal Control, and the only fix is to switch the mouse off and on again, this is for you.

**[⬇ Download the latest release](../../releases/latest)** (universal: Apple silicon + Intel, macOS 13 or later)

---

## The symptom

- Two Macs side by side. The keyboard, mouse and trackpad are paired with one of them (here a **Mac Studio**), and Universal Control moves the cursor onto the other (here an **Intel MacBook Pro**).
- Roughly every minute or two, the second Mac stops responding to the keyboard and mouse. It looks exactly like a Bluetooth disconnect.
- Resetting Bluetooth on the second Mac does nothing.
- Turning the mouse off and on, then dragging the cursor back onto the second Mac, brings everything back… until the next drop.

## What's actually going on

It is **not** a Bluetooth problem with the mouse or keyboard. It's Universal Control deciding the other Mac has gone away.

Universal Control has two separate parts:

| Part | Carries | Transport |
|---|---|---|
| **Input stream** | Your mouse movements, clicks and keystrokes | Peer-to-peer Wi-Fi (AWDL) |
| **Proximity check** | "Is the other Mac still physically near me?" | Bluetooth Low Energy (BLE) "still here" adverts |

Each Mac keeps its own list of Macs it considers *nearby*. A Mac stays on that list only while fresh BLE adverts from it keep arriving. **If none arrives for 120 seconds, the Mac is removed from the list and the Universal Control session is torn down**, even while your input is still streaming over Wi-Fi perfectly well.

### The evidence

macOS logs all of this. On the Mac that kept losing control, Universal Control's proximity log (`category == "PROX"`) showed the other Mac (`STUDIO`) being removed from the *Nearby* list **exactly two minutes** after it was last added, over and over:

```
10:24:59  PROX  Nearby: [STUDIO, PHONE]   ← Mac Studio seen
10:26:59  PROX  Nearby: [PHONE]           ← dropped, exactly 120 s later
10:27:11  PROX  Nearby: [STUDIO, PHONE]
10:29:11  PROX  Nearby: [PHONE]           ← 120 s again
10:29:31  PROX  Nearby: [STUDIO, PHONE]
10:31:31  PROX  Nearby: [PHONE]           ← and again
```

Each removal is followed immediately by the session ending, while input events from the other Mac are **still flowing in**:

```
10:41:46.846  RPCnx  Received event ID 'EVNT' …        ← mouse input still arriving
10:41:46.983  PROX   Nearby: [PHONE]
10:41:46.983  EVNT   Key focus target is another device which has transitioned to unavailable
10:41:46.987  CONN   Disconnected (connectionControllerUpdateConfiguredDevices)
```

Things that were ruled out along the way:

- **Signal strength.** The other Mac's BLE signal was strong the whole time (RSSI −52 to −58 dBm at desk distance).
- **Wi-Fi interference.** The Wi-Fi was on 5 GHz, which doesn't share the 2.4 GHz band with Bluetooth. No USB 3 hubs were attached either (a classic 2.4 GHz noise source).
- **Devices paired to both Macs.** Removing the keyboard, mouse and trackpad from the second Mac, so only the Mac Studio owned them, *reduced* the problem but didn't end it.

The key test was running the same log query **on both Macs**:

- The **Mac Studio** (macOS 27) kept the MacBook on its *Nearby* list for the whole hour. No drops.
- The **MacBook** (Intel, macOS 26, which is as far as it can be updated) kept dropping the Mac Studio every two minutes.

So the failure is one-sided: **the older Mac sometimes doesn't receive (or doesn't accept) the newer Mac's "still here" adverts in time.** Two likely contributors:

1. **Different major macOS versions** on each Mac (27 vs. 26). Universal Control across major versions is supported, but it's the least-tested setup.
2. **Bluetooth duty cycling.** When nothing asks for continuous scanning, the Bluetooth radio only listens part of the time to save power. On an older Mac whose Bluetooth chip shares its antenna with Wi-Fi, a few missed adverts in a row are enough to cross the 120-second deadline.

Why does turning the mouse off and on "fix" it? Reconnecting the mouse causes fresh activity on the Mac Studio, which sends new adverts, and the MacBook puts it back on the *Nearby* list.

### It can happen on either side

A few weeks later the same setup failed the other way round. This time it was the **Mac Studio** that dropped the **MacBook** from *its* *Nearby* list, sometimes for more than ten minutes. On the MacBook it showed up differently: the MacBook kept the Mac Studio on its own list, and its session ended with a different reason, **exactly 60 seconds** after the Mac Studio gave up:

```
Mac Studio                                         MacBook
16:00:34  PROX  Nearby: [PHONE]          ← drops the MacBook
16:00:34  CONN  Disconnected (…UpdateConfiguredDevices)
                                                   16:01:34  CONN  Disconnected (…PeerCoordinatorDeactivated)
16:02:54  PROX  Nearby: [MACBOOK, PHONE] ← back    16:02:55  CONN  Connected
```

So each Mac runs its own proximity check on the other, and **either one giving up ends the session for both**. `PeerCoordinatorDeactivated` on one Mac is the delayed echo of the other Mac's proximity check failing.

## What UC Keepalive does

You can't send Apple's private proximity adverts yourself, and macOS doesn't let third-party apps create them. So UC Keepalive works on the **receiving** side. Since either Mac can be the one that stops hearing the other, **run it on both Macs**:

1. **Keeps Bluetooth listening all the time.** It runs a continuous BLE scan with duplicate reporting on (`CBCentralManager` with `AllowDuplicates`). As long as any app asks for that, the radio stays in high-duty scanning, so the other Mac's "still here" adverts are much more likely to arrive before the 120-second deadline. The scan results themselves are ignored.
2. **Watches Universal Control's own log** (`log stream` on `UniversalControl`, categories `PROX` and `CONN`). It learns the other Mac's Universal Control ID from the first connection. It then counts the other Mac as working only while it is on the *Nearby* list **and** the session is connected, so it catches both kinds of failure the moment they start, with the reason (`not nearby`, or `session ended (PeerCoordinatorDeactivated)` and so on), and records how long each outage lasted. At launch it reads the last ten minutes of the log, so an outage that was already under way is noticed too.
3. **Optional automatic recovery.** With **Auto-restart on Drop** turned on, it restarts Universal Control 3 seconds after an outage starts, then again after 30 s, 60 s, 2 min and so on (at most every 5 minutes) while the outage lasts. This only helps when the Mac running it is the stuck side, which is why it's **off by default**.

> **Restarting Universal Control properly.** It runs as the launchd agent `com.apple.ensemble` with `EnableTransactions`, so a plain `killall UniversalControl` (SIGTERM) runs its exit handler but the process **doesn't quit**. UC Keepalive asks launchd to restart it and, since launchd doesn't allow that for Apple's system jobs, falls back to `SIGKILL`, after which launchd relaunches it on demand. The log records the old and new process IDs, so you can see that the restart really happened.

It needs no special privileges: no root, no helper tools, no network access. Only Bluetooth permission.

## Install

1. Download `UC-Keepalive-x.y.zip` from the **[latest release](../../releases/latest)** and unzip it.
2. Move **UC Keepalive.app** into `Applications` (or `~/Applications`) and double-click it.
3. Allow Bluetooth access if macOS asks.

The app is signed with a Developer ID and **notarized by Apple**, so it opens without Gatekeeper warnings.

Install it on **both** Macs. Each one keeps its own Bluetooth listening and shows its own view of the connection.

## Use

An antenna icon appears in the menu bar:

- **Normal colour:** the other Mac is nearby and the Universal Control session is connected.
- **Orange:** the connection is lost. Hover over the icon, or open the menu, to see why.
- **A number next to it:** outages since launch.

Click it for:

| Item | What it does |
|---|---|
| Status / Drops / Restarts | Live state, the reason for an outage, and counters |
| **Open Log** | Opens `~/Library/Logs/uc-keepalive.log` in Console |
| **Restart Universal Control Now** | Really restarts the `UniversalControl` process once |
| **Auto-restart on Drop** | Restarts Universal Control automatically during an outage, backing off up to every 5 min (off by default) |
| **Open at Login** | Starts UC Keepalive automatically after every restart (on by default) |
| **Reset Drop Count** | Zeroes the counters |
| **About UC Keepalive** | Version and credits |
| **Quit UC Keepalive** | Stops it |

Example log:

```
[2026-11-27 10:20:27] UC Keepalive started
[2026-11-27 10:20:28] Watching for the first Universal Control connection (auto-restart off)
[2026-11-27 10:20:30] Bluetooth scan running
[2026-11-27 10:21:02] Other Mac detected: 1A2B3C4D
[2026-11-27 10:43:31] ⚠️  1A2B3C4D lost: not nearby (drop #1)
[2026-11-27 10:43:34] ✅ 1A2B3C4D back after 2.6s  (drops: 1, restarts: 0)
[2026-12-07 15:39:52] ⚠️  1A2B3C4D lost: session ended (PeerCoordinatorDeactivated) (drop #2)
[2026-12-07 15:45:54] ✅ 1A2B3C4D back after 362.0s  (drops: 2, restarts: 0)
```

### Advanced: pin the other Mac

With three or more Macs, you can pin which one to watch. Use its 8-character Universal Control ID from the log:

```bash
defaults write local.uc-keepalive peer 1A2B3C4D
```

To go back to automatic detection:

```bash
defaults delete local.uc-keepalive peer
```

## Diagnose it yourself (no app needed)

Run this on **each** Mac and compare. If one Mac's *Nearby* list keeps losing the other Mac (often about every 120 seconds), or sessions end with `PeerCoordinatorDeactivated`, you have this problem:

```bash
/usr/bin/log show --last 1h --style compact --predicate 'process == "UniversalControl" AND category IN {"PROX","CONN"}' | grep -E "Nearby|IDS [0-9A-F]{8}: (Connected|Disconnected)"
```

The Mac whose *Nearby* list drops the other one is the side that stopped hearing it.

> In zsh, plain `log` is a shell built-in, so type the full `/usr/bin/log`.

## Other things worth trying

- Pair the keyboard, mouse and trackpad to **one** Mac only. Remove them from the other Mac's Bluetooth settings, and don't plug them into it with a cable, which pairs them again.
- Keep both Macs on the same macOS major version if the hardware allows it.
- Same Apple Account, Handoff on, same Wi-Fi network on both Macs.
- If the problem persists, run `sudo sysdiagnose` on both Macs right after a drop and send it to Apple through **Feedback Assistant**.

## Build from source

Requires Xcode (or the Command Line Tools) on macOS 13 or later.

```bash
./build.sh            # builds build/UC Keepalive.app (universal) and dist/UC-Keepalive-<version>.zip
./build.sh install    # also installs into ~/Applications and launches it
```

The whole app is a single file, [`main.swift`](main.swift).

To check the detection against a real log without restarting anything, save a log and replay it:

```bash
/usr/bin/log show --last 10h --style compact --predicate 'process == "UniversalControl" AND category IN {"PROX","CONN"}' > uc.log
"build/UC Keepalive.app/Contents/MacOS/uc-keepalive" --replay uc.log
```

It prints every outage it would have reported, with its start time and reason.

## Caveats

- This is a workaround, not a fix. The real fix has to come from Apple.
- Continuous Bluetooth scanning keeps the radio busy. On a Mac plugged into power that costs nothing noticeable; on battery, expect a little extra drain.
- It relies on Universal Control's log messages, which Apple may change in any macOS update. If drops stop being logged after an update, the log parsing needs adjusting. The Bluetooth scan part keeps working regardless.

## About

UC Keepalive was created by **Filipe Carvalho** ([@FilipeCarvalhoWS](https://github.com/FilipeCarvalhoWS)). He tracked the problem down on his own two-Mac desk, an Intel MacBook Pro on macOS 26 and a Mac Studio on macOS 27, and turned the fix into this app so others with the same setup don't have to.

Found it useful, or found a case it doesn't fix? Open an [issue](../../issues). Logs from `Open Log` are especially helpful.

## License

MIT. See [LICENSE](LICENSE).
