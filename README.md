# CleanOverride

![How to hide the blue macOS 27.3 menu bar icon: an arrow points at the Protection Override pill](docs/card-landscape.png)

**Website and guide: [guruhat.com/apps/cleanoverride](https://guruhat.com/apps/cleanoverride/)**

Native Objective-C++ utility for macOS 27.3+ that hides Protection Override Live Activities and the persistent fallback menu bar icon without root, SIP changes, or external dependencies.

<p align="center"><img src="docs/app-window.png" alt="The CleanOverride window with the switch on: The pill is hidden" width="420"></p>

## Install

**No Terminal?** Download the disk image from the [latest release](https://github.com/getguruhat/CleanOverride/releases/latest), open it, and double-click CleanOverride. Click "Install in Applications", then turn the switch on.

**With Homebrew:**

```bash
brew install --cask getguruhat/tap/cleanoverride
cleanoverride enable
```

Not notarized: if macOS blocks the first launch, click Open Anyway in System Settings > Privacy & Security.

## Permission

To hide the menu bar icon, CleanOverride needs to be added under **System Settings > Privacy & Security > System & App Protection Override** (run `cleanoverride grant`, or click **Allow CleanOverride** in the window). Hiding the icon stops the clock from opening Notification Center, and CleanOverride replays your click to open it, which needs this permission. Until it has it, the icon stays visible.

The app is not notarized, so after an update you may need to remove it from that list and add it again.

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
cleanoverride grant      # Allow CleanOverride in System Settings (needed to hide the menu bar icon)
cleanoverride uninstall  # Remove /Applications/CleanOverride.app and CLI symlink
```

## Daemon Options

Pass options to `enable` or `daemon`:

- `--now-playing` — Show a native play icon (`play.circle`) while audio is playing to open Apple's Now Playing popover
- `--live-only` — Only auto-hide Live Activities (do not hide the fallback menu bar icon)
- `--menubar-only` — Only hide the fallback menu bar icon (do not auto-hide new Live Activities)
- `--exclude <BUNDLE_ID>` — Hide an additional app's menu bar icon (repeatable)
- `--allow <BUNDLE_ID>` — Force-keep a background helper's menu bar icon (repeatable)
- `--no-clock-passthrough` — Hide the icon without permission; clicking the clock then no longer opens Notification Center
- `--verbose` — Log daemon events to stderr
