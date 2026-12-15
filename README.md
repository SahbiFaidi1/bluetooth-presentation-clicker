<p align="center">
  <img src="docs/icon.png" width="128" alt="Clicker app icon">
</p>

<h1 align="center">Clicker</h1>

<p align="center">
  <b>Turn your iPhone into a Bluetooth presentation remote for your Mac.</b><br>
  Slides, videos, sound, screen brightness, freeze and zoom, all from your pocket.
  No Wi-Fi, no internet, no account.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/iPhone-iOS%2017%2B-black?logo=apple" alt="iPhone, iOS 17+">
  <img src="https://img.shields.io/badge/Mac-macOS%2014%2B-black?logo=apple" alt="Mac, macOS 14+">
  <img src="https://img.shields.io/badge/Android%20%2F%20Windows-not%20supported-lightgrey" alt="Android and Windows not supported">
</p>

> [!IMPORTANT]
> **Apple only: iPhone + Mac.** Clicker needs an **iPhone** (iOS 17 or later) as the remote
> and a **Mac** (macOS 14 or later) running the presentation. Android phones, Windows and
> Linux computers are not supported, and there are no plans to add them.

<p align="center">
  <img src="docs/screenshot.png" width="300" alt="The Clicker app on iPhone">
</p>

## What it does

| | |
|---|---|
| **Slides** | Next / Back with big buttons, a swipe, or the iPhone's volume buttons. Start / End jump to the first or last slide. Works with Keynote, PowerPoint, Google Slides and anything else that uses the arrow keys. |
| **Videos** | Play / Pause, a position bar to jump to any moment, and ±10 s. Works wherever the video is: YouTube in a browser, a video embedded in Slack or Teams, QuickTime, VLC… Start / End go to the beginning or end of the video. |
| **Freeze** | The audience keeps seeing a still picture while you carry on (find the next file, check notes…). With a projector or TV, only that screen freezes and your laptop stays live. With one screen or screen sharing, the whole screen freezes. |
| **Zoom** | A live, magnified view of the big screen, up to 5×. Drag on the phone to move around, tap to stop. Works on top of any app, including slideshows. |
| **Sound** | Mac volume up / down / mute: tap, or slide your finger along the bar. Shows the usual macOS volume indicator. |
| **Brightness** | The Mac's built-in screen, same way. |
| **Timer** | Tap the clock to time your talk. |

It also reminds you when the Mac app isn't running, reconnects by itself, and only
accepts the iPhone you paired first.

## How it works

```
 iPhone app  ──── Bluetooth LE ────▶  Mac menu-bar app  ──▶  key presses, Accessibility,
 (SwiftUI)   ◀── volume, video, ───   (Clicker Receiver)      ScreenCaptureKit, AppleScript
                 zoom status
```

- **The iPhone** advertises a small Bluetooth LE service. Each button press is a 1–3 byte
  message. Pairing is required (encrypted characteristics), and the Mac remembers the first
  iPhone that pairs and ignores all others.
- **The Mac app** lives in the menu bar and turns messages into actions:
  - **Slides:** arrow keys, Home and End.
  - **Videos:** it finds the video player's own Play button and seek bar on screen through
    macOS Accessibility (the same way VoiceOver does) and works them directly. That's why it
    works in browsers and in apps like Slack, and why it never starts the Music app by mistake.
  - **Freeze and Zoom:** ScreenCaptureKit captures the big screen and shows the picture in a
    window on top of it. Nothing is saved or sent anywhere.
  - **Sound:** the Mac's own volume keys. **Brightness:** the Mac's own brightness keys.
    The menu has a switch to change both silently instead, without the on-screen indicator.

## Setup

**Requirements (Apple devices only):**

- An **iPhone** with iOS 17 or later (Android phones won't work)
- A **Mac** with macOS 14 or later (Windows and Linux won't work)
- **Xcode** on the Mac, and a free Apple ID

The app isn't on the App Store, so you build and install it yourself with Xcode (steps below).

### 1. Mac app

```bash
./mac/build.sh
```

This builds **Clicker Receiver.app**, installs it in `~/Applications` and opens it.
The first time, macOS asks for three permissions under System Settings → Privacy & Security:

| Permission | Used for |
|---|---|
| Bluetooth | talking to the iPhone |
| Accessibility | key presses and video controls |
| Screen & System Audio Recording | Freeze and Zoom (without it, Freeze shows black and Zoom is off) |

Before a talk, open it with ⌘ Space → "Clicker Receiver". If you'd rather have it always
running, turn on **Start at login** in its menu-bar menu.

### 2. iPhone app

1. Open `ios/Clicker.xcodeproj` in Xcode.
2. Under *Signing & Capabilities*, pick your team and change the bundle identifier to
   something of your own (for example `com.yourname.clicker`).
3. Connect your iPhone, select it, and press Run.
   - On the iPhone, turn on Developer Mode (Settings → Privacy & Security), then trust your
     developer certificate (Settings → General → VPN & Device Management).

With a free Apple ID, apps you install yourself stop opening after 7 days. Press Run again
to renew.

### 3. Pair

Open Clicker on the iPhone with the Mac app running. Accept the pairing request on both
devices. That's it: from then on they find each other automatically.

To pair a different iPhone, choose **Forget paired iPhone** in the Mac app's menu.

## Tips

- Videos are controlled in the app **in front**, so click once on the window with the video.
- The iPhone's volume buttons change slides by default. Tap the button icon at the top right
  to switch that off.
- Brightness only works on the Mac's built-in screen. Projectors and external monitors
  can't be dimmed this way.
- The Mac app keeps a log at `~/Library/Logs/Clicker Receiver.log`, useful if a button
  doesn't do what you expect.

## Project layout

```
ios/            iPhone app (SwiftUI, CoreBluetooth)
mac/            Mac menu-bar app (one Swift file) and its build script
clicker.py      older, no-install alternative: a tiny web page remote over Wi-Fi
                (python3 clicker.py, then scan the URL with your phone)
docs/           icon and screenshot for this page
```

## Known limits

- PowerPoint's video play/pause shortcut (Ctrl+P) hasn't been tested.
- Bluetooth range is about 10 m.
- Apple devices only: iPhone as the remote, Mac as the computer. No Android, Windows or Linux.
- Not on the App Store: you install it from source with Xcode.
