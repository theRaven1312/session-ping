# Session Ping

A small macOS menu bar app that starts your Claude Code usage sessions (the
5-hour windows) on a schedule, so a fresh session is already running when you
sit down to work.

At each time you set, it sends one tiny message ("hi" to Haiku, low effort)
through the Claude Code CLI. If a window is still running, it waits for that
window to end before pinging, so no ping is wasted.

> **Unofficial.** Not made by, affiliated with, or endorsed by Anthropic. It
> uses your own Claude Code sign-in and sends real messages, which count toward
> your usage like any other. Check that automated use like this fits
> [Anthropic's terms](https://www.anthropic.com/legal/consumer-terms) for your plan.

## What it does

- **Pings at your times.** The default is `05:00 10:00 15:00 20:00`, 5 hours apart.
- **Waits for the window to end.** If a window is running when a ping is due, the
  ping goes out when it ends, plus a small margin. After each ping it checks that
  a new window actually started, and tries once more if not.
- **Retries failures.** No internet or an API error: it retries after 1, 2, 4 and
  8 minutes, then every 15 minutes, and right away when the Mac comes back online
  or wakes up. After 3 failures in a row you get a notification.
- **Catches up after sleep.** If the Mac was asleep or off at a ping time, it
  pings as soon as it's back. If that happens often, the menu tells you how to
  wake the Mac at that time.
- **Works in short wakes.** It reacts to every wake, including the screen-off ones
  macOS does on its own, and holds off sleep for up to 25 seconds while a ping is
  running.

The menu shows the last ping and Claude's reply, the next ping, the current
window (when `USAGE_CHECK` is on), and items to ping now, check the window, open
the log and edit the settings.

## Requirements

- macOS 13 or later
- Xcode Command Line Tools, to build it (`xcode-select --install`)
- [Claude Code](https://docs.claude.com/en/docs/claude-code) installed and signed
  in with a Claude subscription (run `claude` once and sign in)

## Install

```bash
git clone https://github.com/theRaven1312/session-ping.git
cd session-ping
./build.sh --login-item
open SessionPing.app
```

`--login-item` also opens the app at login; leave it out if you don't want that.
The app runs the scripts in its own folder, so keep `SessionPing.app` where it was
built. If you move the folder, run `./build.sh` again.

The first build creates `ping.conf` from `ping.conf.example`. Edit it from the
menu (**Edit settings…**), then click **Reload settings**.

## Settings (`ping.conf`)

| Setting | Default | Meaning |
|---|---|---|
| `TIMES` | `05:00 10:00 15:00 20:00` | Local ping times, 24-hour, space separated |
| `MODEL` | `haiku` | Model alias or full id |
| `EFFORT` | `low` | `low`, `medium`, `high`, `xhigh` or `max` |
| `PROMPT` | `hi` | What to send |
| `USAGE_CHECK` | `off` | `on` also asks claude.ai when the window ends (see below) |
| `MARGIN_MINUTES` | `2` | Extra wait after a window ends before pinging |
| `CLAUDE_BIN` | found on its own | Path to `claude`, if it isn't found |

### `USAGE_CHECK`

- **`off`:** the app works out windows from its own pings in `ping.log`. It can't
  see windows you start yourself, so a ping may land inside one of those and
  start nothing new.
- **`on`:** before each ping, and every 15 minutes for the menu, `usage.sh` asks
  claude.ai when the current window ends. This is the data Claude Code's
  `/usage` shows, and it sends no message. Two things to know:
  - It reads your Claude Code sign-in from the macOS Keychain. The first time,
    macOS asks; choose **Always Allow**.
  - It uses `/api/oauth/usage`, an endpoint Anthropic doesn't document, so it
    may change or stop working. When the check fails, the app uses its own
    record instead.

## Waking the Mac for early pings

The app can only ping while the Mac is awake. For a ping while you're asleep,
schedule a daily wake at exactly that time:

```bash
sudo pmset repeat wakeorpoweron MTWRFSU 05:00:00
```

- Use the exact ping time. These wakes last only about 45 seconds, so a wake even
  a minute early ends before the ping is due.
- macOS keeps only one repeating wake, so this covers one ping time.
- Check it with `pmset -g sched`. Remove it with `sudo pmset repeat cancel`.

## Files

| File | What it is |
|---|---|
| `SessionPing.swift` | The menu bar app |
| `ping.sh` | Sends one ping and appends it to `ping.log`; you can run it by hand |
| `usage.sh` | Prints the current window as JSON (used with `USAGE_CHECK="on"`) |
| `find-claude.sh` | Finds the `claude` CLI for both scripts |
| `build.sh` | Builds `SessionPing.app` |
| `ping.conf.example` | Default settings |
| `ping.log` | Every ping, its reply, and the app's decisions (not committed) |

## Stopping it

Quit from the menu. To stop it opening at login, remove **SessionPing** under
System Settings > General > Login Items.

## License

[MIT](LICENSE)
