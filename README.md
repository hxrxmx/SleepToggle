# SleepToggle

A small native macOS menu bar app that toggles system-wide sleep prevention.
Keep background agents, terminal sessions, and downloads running with your
MacBook lid closed, including on battery power.

## Use

1. Move **SleepToggle.app** to **Applications** and open it.
2. Click the cup in the menu bar or press **Control + Option + Command + N**.
   A plain cup means Keep Awake is on; a crossed-out cup means normal sleep.
3. Right-click the cup for **Settings**, **Launch at Login**, and **Quit**.

Successful toggles play distinct short sounds: **Tink** for on and **Pop** for
off. Startup, background status checks, canceled authorization, and automatic
cleanup stay silent.

The first toggle after each app launch asks for your administrator password
in a macOS authorization dialog. Later toggles in that app session do not.
The app does not receive or save your password.

**Keep Awake starts off.** If an old command or a power failure left sleep
disabled, the app requests authorization to restore normal sleep at startup.

## Settings

- **Keyboard shortcut:** click the shortcut button, then press a replacement.
  Include at least one of Control, Option, or Command. Escape cancels recording.
  A conflicting shortcut leaves your previous shortcut unchanged.
- **Launch at Login:** requested on the first launch from Applications. The
  menu shows the actual macOS registration status and opens Login Items when
  system approval is needed. Turning it off in macOS is respected.
- **Play Toggle Sounds:** on by default; disable it from Settings or the
  right-click menu to switch silently. Your preference is saved.

Sleep prevention uses `pmset -a disablesleep 1`; disabling it uses
`pmset -a disablesleep 0`. This is a **global** setting, so **Apple menu → Sleep
may be unavailable while Keep Awake is on**. Turn Keep Awake off first when
you want normal sleep.

Background work needs no display. A physical monitor or an HDMI dummy plug
can provide a desktop for graphical agents; that workflow has not been tested.

## Build

Requires Xcode or Command Line Tools with a macOS SDK. Builds an **Apple Silicon
(arm64)** app targeting **macOS 13 or later**. The bundle uses a local ad-hoc
signature; it is not Developer ID signed or notarized.

```sh
zsh Source/build.sh
```

The app is written to `Build/SleepToggle.app`.

## Checks

```sh
Build/SleepToggle.app/Contents/MacOS/SleepToggle --self-test
python3 Source/test-helper.py Build/SleepToggle.app/Contents/MacOS/power-helper
```

The built-in checks cover shortcut defaults and persistence, power-state
parsing, helper responses, and quoting. Helper integration checks use an
**inert file backend**, without changing the real Mac's sleep settings. They
cover ON/OFF, GUI process death, helper termination, malformed requests,
symlink rejection, and rejection of an unauthorized production helper.

The production authorization flow, menu bar interaction, login behavior,
and continued operation with the physical lid closed still require a test
on the user's Mac.

## Implementation and recovery

AppKit UI, Carbon global hotkey, SMAppService login item, and a small C helper.
No network requests, stored passwords, sudoers changes, or persistent root
service are used.

After authorization, a root-owned temporary copy of the helper watches the
original GUI process through kqueue and accepts only fixed 0/1 power requests
through a private channel. It restores normal sleep on GUI exit or a crash.
A surrounding process also requests restoration if the helper exits abnormally.
The temporary root-owned copy is removed when the session ends.

Recovery cannot be guaranteed after power loss or simultaneous termination of
all related processes. The next app launch detects a leftover sleep ban.
To restore sleep manually:

```sh
sudo pmset -a disablesleep 0
```
