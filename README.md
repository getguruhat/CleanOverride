# CleanOverride

![How to hide the blue macOS 27.3 menu bar icon: an arrow points at the Protection Override pill](docs/card-landscape.png)

Native Objective-C++ utility for macOS 27.3+ that hides Protection Override Live Activities and the persistent fallback menu bar icon without root, SIP changes, or external dependencies.

## Screenshots

The pill CleanOverride hides, a blue stacked-layers icon with a count of apps:

![The Protection Override pill in the macOS 27.3 menu bar, with an arrow pointing at it](docs/pill-with-arrow.webp)

The fallback icon macOS shows when Live Activities are off, and the same menu bar after CleanOverride:

![The fallback Protection Override icon in the menu bar](docs/menubar-fallback-icon.webp)
![The menu bar with CleanOverride running, icon hidden](docs/menubar-after.webp)

Arrow: "Curved Arrow" from NIH BioArt (public domain), via [Wikimedia Commons](https://commons.wikimedia.org/wiki/File:Curved_Arrow_(NIH_BioArt_628596).svg).

## Install

```bash
brew install --cask getguruhat/tap/cleanoverride
cleanoverride enable
```

Not notarized: if macOS blocks the first launch, click Open Anyway in System Settings > Privacy & Security.

## Build from source: Single-Command Enable & Disable

From this directory:

```bash
# Enable (builds if needed, installs /Applications/CleanOverride.app, starts LaunchAgent, hides Live Activities)
./cleanoverride.sh enable

# Disable (stops & removes LaunchAgent, restores Live Activities)
./cleanoverride.sh disable
```

Once installed, you can also run the `cleanoverride` CLI directly from anywhere:

```bash
cleanoverride enable     # Enable hiding (supports daemon flags like --now-playing)
cleanoverride disable    # Disable hiding and restore Live Activities
cleanoverride status     # Check API availability, LaunchAgent state, and detected apps
cleanoverride grant      # Optional: enable Clock -> Notification Center & 1-click Now Playing
cleanoverride uninstall  # Remove /Applications/CleanOverride.app and CLI symlink
```

## Daemon Options

Pass options to `enable` or `daemon`:

- `--now-playing` — Show a native play icon (`play.circle`) while audio is playing to open Apple's Now Playing popover
- `--live-only` — Only auto-hide Live Activities (do not hide the fallback menu bar icon)
- `--menubar-only` — Only hide the fallback menu bar icon (do not auto-hide new Live Activities)
- `--exclude <BUNDLE_ID>` — Hide an additional app's menu bar icon (repeatable)
- `--allow <BUNDLE_ID>` — Force-keep a background helper's menu bar icon (repeatable)
- `--no-clock-passthrough` — Disable clock click to Notification Center replay
- `--verbose` — Log daemon events to stderr
