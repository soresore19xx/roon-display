# RoonDisplay

macOS app that displays the [Roon](https://roon.app/) Display page in a dedicated full-screen window with burn-in prevention.

![RoonDisplay](docs/roon-display-screenshot.png)

## Features

A minimal macOS wrapper for Roon's web display — no frills, just the display and burn-in prevention.

- **Burn-in prevention**: black overlay after configurable idle timeout (default: 300 s), with smooth fade in/out
  - Multi-zone safe: only the displayed zone's activity resets the timer; background zones are ignored
  - Zone ID persisted across restarts — filtering works immediately even if the zone is already paused
- Full-screen support (`F` key)
- Reload (`⌘R`)
- Automatic retry every 5 s when the page fails to load or its WebSocket is refused (e.g. the app starts before Roon Server is fully up); a black "connecting" screen is shown until it loads
- Restores the display's identity and zone if the page's stored data is lost, so it does not stay on the Roon logo
- Reloads (up to 15 times, every 20 s or so) while connected but still on the Roon logo — after a restart Roon Server may not announce a paused track that it loads late
- Stays connected while covered by other windows or a locked screen (macOS 14+); fades are skipped while covered so the track, not the logo, is there when it is uncovered

## Requirements

- macOS 10.15+ (Intel) / macOS 11+ (Apple Silicon)
- Xcode Command Line Tools (`xcode-select --install`)

## Build & Install

```sh
git clone https://github.com/soresore19xx/roon-display.git
cd roon-display
bash ./build.sh
```

This produces:
- `RoonDisplay.app` — installed to `/Applications/`
- `RoonDisplay.dmg` — distributable image

## Configuration

> **First-time setup required**: The default Display URL is a placeholder. You must change it to your Roon Server's IP address before use.

Launch the app and open **Preferences…** (`⌘,`):

| Setting | Default | Description |
|---|---|---|
| Display URL | `http://192.168.1.100:9330/display/` | **Change to your Roon Server IP** |
| Idle timeout (s) | `300` | Seconds before burn-in overlay appears |

**Finding the URL**: open Roon → **Settings** → **Displays** → copy the **Web display URL** shown at the bottom of the page.

![Roon Settings → Displays](docs/roon-displays.png)

Settings are saved to `UserDefaults` and persist across restarts.

## Burn-in Prevention — Technical Notes

Roon's WebSocket uses the **MOO/1** binary protocol (Blob frames, UTF-8 decodable).

| Message | While displayed zone is paused | Handling |
|---|---|---|
| `zones_seek_changed` | Stops | Activity heartbeat — ping only if displayed zone ID matches |
| `zones_changed` | Continues for all zones | Ignored — multi-zone payloads make it unreliable for zone-specific filtering |
| `WaveformChanged` / `LyricsChanged` | Continues for all zones | Ignored |

The injected `monitorJS` script runs at `atDocumentStart` and:

1. Replaces `window.WebSocket` with a patched constructor that intercepts all incoming messages
2. Intercepts `console.log` to capture `display zone callback: <zone_id>` — Roon's own zone identification output — and saves it via `roonZoneId` to `UserDefaults`
3. On each `zones_seek_changed` message, pings Swift (`roonActivity`) only if the message contains the stored zone ID

**Zone ID**: Restored from `UserDefaults` at launch, so multi-zone filtering is active immediately even when the zone is already paused. On the very first launch (no stored ID), all seek events are treated as activity until the first `display zone callback` is received.

**Display identity**: Roon's page keeps its display ID (`zone_key`) and zone (`active_zone`) in `localStorage`. If they are lost, Roon registers a new display with no zone and the page stays on the logo. The app keeps a copy in `UserDefaults` and restores it before the page loads. When the display ID is unchanged nothing is restored, so clearing the zone in Roon is respected.

**WKWebView compatibility**: Two scripts are injected at document start:
- `visibilityState` / `hidden` overrides — WKWebView may report `hidden`, causing Roon's JS to skip WebSocket initialization
- Chrome user agent with hostname suffix (`... RoonDisplay/<hostname>`) — ensures Roon serves the standard display page, and allows multiple instances to be distinguished in Roon Server's connection list
