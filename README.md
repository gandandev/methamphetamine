<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Assets/logo-dark.png" />
    <img src="Assets/logo.png" width="112" height="112" alt="Methamphetamine icon" />
  </picture>
</p>

<h1 align="center">Methamphetamine</h1>

<p align="center">
  Close the lid. Keep your Mac awake with the screen off.<br/>
  Tiny native Swift menu bar app built for Apple Silicon, background jobs, and GUI agents.
</p>

<p align="center">
  <img src="Assets/demo.gif" width="840" alt="Methamphetamine demo" />
</p>

<p align="center">
  <a href="https://meth.gandan.dev">meth.gandan.dev</a> · <a href="Assets/demo.mp4">Watch full 1080p60 video</a>
</p>

---

~160 KB of native Swift. 0% idle CPU. Event-driven IOKit. Crash-safe root helper.

- **Screen off, still awake:** Keeps your MacBook awake with the lid closed (no external monitor needed), drops built-in backlight to `0.0`, and restores brightness when you open the lid.
- **Lock on Close:** Keeps your Mac awake with backlight off and locks immediately (`SACLockScreenImmediate`) for SSH, servers, and headless CLI jobs.
- **Lock on Open (CUA):** Stays unlocked and pitch-black while closed so Accessibility, ScreenCaptureKit, and GUI agents keep working, then locks the screen before restoring brightness on open.
- **Dynamic rules:** Apply only on AC power, set a timed override (`30m` to `Indefinitely`), auto-sleep below 10% battery, and auto-detect [T3 Code](https://t3.codes) to stay awake until running turns finish.
- **Crash-safe root helper:** `methamphetamined` listens on `/var/run/methamphetamine.sock` (`root:staff 0660`, verified against the active console user). If the app quits or crashes, the socket closes and `pmset -a disablesleep 0` restores immediately.

## Requirements

- macOS 14 or later (Apple Silicon; Liquid Glass icon on macOS 26+)
- Xcode / Swift 6 command line tools (`xcrun swiftc`)

## Install with a coding agent

Copy and paste this prompt into Claude Code, Codex, Cursor, or any coding agent on your Mac:

```text
Install Methamphetamine from https://github.com/gandandev/methamphetamine on this Mac:
1. Verify this Mac is running macOS 14+ with `xcrun swiftc` available.
2. Clone https://github.com/gandandev/methamphetamine into a local folder (e.g. ~/Applications/methamphetamine-src or ~/methamphetamine).
3. Run `./install.sh` to build in Swift 6, install `/Applications/Methamphetamine.app`, set up the login LaunchAgent, and install the crash-safe root LaunchDaemon (`sudo` once).
4. Confirm `Methamphetamine` is running in the menu bar and connected to `/var/run/methamphetamine.sock`.
```

## Manual install

```bash
git clone https://github.com/gandandev/methamphetamine.git
cd methamphetamine
./install.sh
```

To install into `~/Applications` instead of `/Applications`:

```bash
./install.sh --user
```

## Uninstall

Stops the app and LaunchAgent, removes the root LaunchDaemon, and restores `pmset -a disablesleep 0`:

```bash
./uninstall.sh
```

## License

MIT
