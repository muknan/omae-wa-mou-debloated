# 9. Quality-of-life extras

> **Easier:** the wizard's step 2 sets up the daily refresh, and its extras step offers the ad-blocking DNS and
> the YouTube-links switch. This page explains each one and how to do or undo it by hand.

All of these were tested on the Xiaomi test TV. Each has a one-line undo.

## Daily refresh

Once a day the TV does what the [refresh button](05-key-mapper.md) does: every background app goes back to sleep
and cached apps are cleared. You never have to remember to press it.

- `scripts/device/tv-daily.sh` is a tiny shell script (about 3 MB of memory) started by `tv-apply.sh`, the same
  way Key Mapper's Expert Mode runs. It survives standby and is restarted by the boot helper after a restart.
- It checks every minute and refreshes on the first check at or after 4:00 each day. When the TV is in
  standby it's asleep too, so in practice the refresh happens within a minute of turning the TV on.
- The same check re-hides helper notifications that came back (see [05](05-key-mapper.md#no-notification-clutter)),
  so it keeps running even with the daily refresh switched off.
- **It never interrupts:** if anything is playing (music, video), it waits for the next check.
- After a cold boot the TV's clock starts at the firmware's build date until it gets the time from the network; the
  refresh waits for the real time, so it doesn't run on the wrong day (and then again on the right one).
- Settings in `tv-apply.conf` (re-read at every check, no restart needed):

  ```sh
  DAILY_REFRESH="1"        # 0 = off; the script then stops by itself
  DAILY_REFRESH_HOUR="4"   # earliest hour of the day to refresh
  ```

- See what it did: `adb shell tail /data/local/tmp/tv-apply.log` shows a `daily refresh` line each day.
- Stop it now: `adb shell 'kill $(cat /data/local/tmp/tv-daily.pid)'`. Undo everything removes it too.

## Streaming apps left in the background

Leave Hotstar for the home screen and it stays in memory; open SonyLIV after it and both do. On a 2 GB TV two
streaming apps take ~300 MB, the system starts swapping the launcher out to zram, and the home screen stutters until
Android gets round to killing them (the test TV's log showed it doing exactly that, minutes later).

The same background helper fixes it: an app from the background-blocked list (your installed apps and the
preinstalled streaming apps, the ones the refresh puts to sleep anyway) that sits unused for 10 minutes is put to
sleep, as at boot.

- **"Unused" is Android's own call.** The helper reads the priority Android gives the app's process (a file read,
  no `dumpsys` every minute): on screen, visible, playing or running a foreground service (music, a VPN) means in
  use. Only "the app you were in last" or "cached" counts, and it has to stay that way the whole 10 minutes.
- Right before stopping one it checks once more that it isn't on screen or playing. Opening it again is a normal
  start, as after a reboot.
- `IDLE_TRIM_MINUTES="10"` in `tv-apply.conf`; `0` switches it off. The log shows each one:
  `put in.startv.hotstar to sleep (unused in the background for 10 min; MemAvailable now ... kB)`.

## Home screen judders after a video until you restart

On MediaTek TVs (the Xiaomi test TV) the video chip retimes the panel to each video's frame rate ("frame sync"): a
25 fps video runs the panel at 50 Hz, which makes the video smooth. But when the video ends nothing switches it back,
so the home screen keeps running at 50 Hz while Android draws for 60 Hz. Moving around stutters (on the test TV 30% of
frames late instead of 6%), standby doesn't clear it, a restart does. 25 fps is common: Indian and European TV
channels, many YouTube uploads.

The background helper puts it back without a restart:

- Every second it reads one file to see whether the home screen is in front. When the home screen comes back from
  behind an app, it asks Android's display service straight away whether the panel is at 50 Hz.
- If it is, it starts the [wallpaper plugin](../scripts/wallhaven-shuffle/projectivy-plugin)'s panel reset: a silent
  black 24 fps clip in a 2-pixel corner for under a second, nothing you can see. 24 fps makes the chip choose 60 Hz,
  and it stays there. The log shows `home screen came back with the panel at 50 Hz ...` and `panel at 60 Hz again`.
- It also catches Android drawing the whole screen below 60 fps (SurfaceFlinger `activeMode=20.00 Hz (60.00 Hz)`),
  which a video's frame-rate request can leave behind, and the same reset clears it. The reset itself asks for the
  full 60 fps before and after its clip, so it can't leave one of its own (an early version did: the home screen ran
  at 20 fps until the next reset).
- It only does this with the plugin installed and the display set to 60 Hz, at most twice each time, and never while
  you're in an app, so videos still get their smooth 50 Hz. A remote press during the reset ends it at once.
- Measured on the test TV: back to 60 Hz 3-5 s after leaving the video app; the helper's CPU use didn't change
  (126 ms a minute before and after).
- `PANEL_60HZ_FIX="1"` in `tv-apply.conf`; `0` switches it off. Check yours:
  `adb shell "dumpsys SurfaceFlinger | grep -m1 'VSYNC period'"` (16666666 ns = 60 Hz, 20000000 ns = stuck at 50 Hz).

## Holding the volume buttons

On a TV where an app filters key presses through Android's accessibility service, holding VOLUME changes the volume
by one step only. Projectivy does that filtering, for its Home button handling. Android normally generates the
"still held" repeats itself, but not while that filter is on. `scripts/device/tv-volhold.sh` brings hold-to-change
back without touching Projectivy:

- **It only listens.** It reads the remote's button events with `getevent` and intercepts nothing, so every
  button, Power included, works exactly as before. A short press is still one step.
- **While you hold.** After 0.4 s it steps the volume about 16 times a second, with the volume bar showing, until
  you let go, and at most 100 steps per hold (a full 0-100 sweep).
- **How it steps.** The steps go straight to Android's audio service, not as extra key presses. Xiaomi's
  volume-down handling tracks the held key itself, and extra presses confuse it: it can end up muting.
- **Firmware check.** The audio service's method numbers depend on the firmware. At start the helper checks them
  with two read-only calls, and stays off if they don't match. It then writes `tv-volhold.unsupported`, which
  stops the boot helper and `tv-daily.sh` from retrying on that firmware.
- **Who runs it.** `tv-apply.sh` starts it at boot, and `tv-daily.sh` restarts it within a minute if it ever
  stops. It also listens again by itself when the remote reconnects.
- **Switching it off.** Set `VOLUME_HOLD_REPEAT="0"` in `tv-apply.conf`. To stop it right now:
  `adb shell 'for p in $(cat /data/local/tmp/tv-volhold.pid 2>/dev/null); do kill $p; pkill -P $p; done 2>/dev/null'` (stopping its children matters, because the helper acts on the signal only once its `getevent` ends). Undo everything
  removes it too.

## Apps that stay off after updates

Switching an app off (`pm disable-user`) doesn't stop updates. When the firmware's updater or the Play Store
updates a switched-off app, Android switches it back on. On the Xiaomi test TV, Xiaomi's updater updated PatchWall
(which switched it on), and PatchWall then updated Mi TV+ (which switched that on too), so the remote's TV+ button
opened Mi TV+ again.

- **The list.** `KEEP_OFF` in `tv-apply.conf`: the wizard fills it with what it switched off plus the catalog's
  junk that was already off. The Home app, the keyboard and accessibility apps are never switched off, whatever it
  says.
- **Who checks.** The boot helper at every start and refresh, and `tv-daily.sh` every 5 minutes (one `pm list`,
  about 0.07 s). Anything found on again is switched off again and logged: `switched <app> off again`.
- **Wanting one back.** Take it out of `KEEP_OFF` first (or re-run the wizard and let it switch it on), then
  `adb shell pm enable --user 0 <package>`. Otherwise it's switched off again within 5 minutes. Undo everything
  stops the checks before switching apps back on.

## The Live TV / TV+ button

On the Xiaomi test TV the remote's TV+ button (`KEY_MEMO`, keycode 352) is caught by the firmware before any app,
so Key Mapper can't record or remap it ("No trigger detected"). The firmware then opens Mi TV+ if PatchWall is on,
or Live TV on the last input used if it's off. `LIVE_TV_BUTTON_INPUT` makes the button open one input instead:

- **Setting it.** `LIVE_TV_BUTTON_INPUT="HDMI 1"` in `tv-apply.conf` (the input's name as the TV lists it), or an
  input id. In an answers file: `"liveTvButtonInput": "HDMI 1"`. Empty = the firmware's own behaviour.
- **How.** `scripts/device/tv-keys.sh` only listens (`getevent`, nothing intercepted). When the button is released
  it waits for the firmware's Live TV screen, then hands it the input the standard Android way (a passthrough-input
  link). Live TV switches in place if it opened another input, and does nothing if it's already on it, so there's
  no flicker. (Starting a second, fresh Live TV screen made Live TV close both: a black flash.) List the inputs with
  `adb shell "dumpsys tv_input | grep mLabel"`.
- **Who runs it.** The boot helper starts it (and restarts it, so a changed setting takes effect), and
  `tv-daily.sh` restarts it within a minute if it stops. Another button name: `LIVE_TV_KEY` (as `getevent -l` shows it).

## The remote's app buttons (YouTube, Prime Video, JioHotstar…)

With Projectivy (or any other launcher) as the home screen, the YouTube, Prime Video, JioHotstar and Sony LIV
buttons can do nothing at all. The firmware hands those buttons to Google TV's own launcher, which then opens the
app; but that launcher now runs in the background, and Android blocks background apps from opening other apps. The
TV's log shows it for every press (`adb shell "logcat -d | grep 'Background activity launch blocked'"`, with
`callingPackage: com.google.android.apps.tv.launcherx`). Netflix's button went another way and kept working.

**The fix (on by default, `APP_BUTTONS_FIX="1"` in `tv-apply.conf`):** the boot helper gives Google TV's launcher
"display over other apps", which Android accepts as leave to open apps from the background. It draws nothing with
it; the buttons open their apps exactly as on a stock TV, links into the app included. By hand:

```powershell
adb shell cmd appops set com.google.android.apps.tv.launcherx SYSTEM_ALERT_WINDOW allow
```

Undo: the same with `default` instead of `allow`, and `APP_BUTTONS_FIX="0"`. (Measured on the Xiaomi test TV,
Android 14: before, every press was `BAL_BLOCK`; after, `BAL_ALLOW_SAW_PERMISSION` and the app opened.)

## Switching to a console when it turns on (no HDMI-CEC)

HDMI-CEC can switch the TV to a console that turns on, but it also couples power (the TV turning on wakes the
console, one turning off turns off the other), and on the Xiaomi test TV it caused a sound bug: after a while the
speakers popped and the volume dropped until a restart. `AUTO_SWITCH_INPUT` does only the input switching, with CEC
left off:

- **Setting it.** `AUTO_SWITCH_INPUT="HDMI 1"` in `tv-apply.conf` (the input's name as the TV lists it), or an
  input id. In an answers file: `"autoSwitchInput": "HDMI 1"`. Empty = off.
- **What it does.** The console turns on while the home screen is in front: the TV switches to its input. It turns
  off while that input is showing: back to the home screen. Anything else in front (an app, another input), or the
  TV asleep: the screen is left as it is. It never wakes the TV, sends nothing to the console and turns nothing off.
- **How.** Even with CEC off, the TV notices the HDMI cable's 5 V line come and go when the device turns on and off,
  and Android logs it (`Hotplug event:[port:1, connected:true]`, tag `HDMI`). `tv-keys.sh` reads that log
  (logcat, about 0.01 s of CPU a minute) and opens the input with the same passthrough link as the Live TV button.
  Xiaomi's own "new source" switch sees the same event but does nothing when another launcher is the home screen.
- **Limits.** A device that keeps its 5 V on while asleep gives no event to react to. If the TV is asleep when the
  console turns on, nothing happens: switch by hand.
- **Who runs it.** The same helper as the Live TV button, started and kept running the same way.

## Ad and tracker blocking for the whole TV (Private DNS)

Android's Private DNS can point at [AdGuard DNS](https://adguard-dns.io/en/public-dns.html), which answers ad and
tracking domains with nothing. That covers every app, the home screen's remaining ad rows and the TV's own
trackers.

```powershell
adb shell settings put global private_dns_specifier dns.adguard-dns.com
adb shell settings put global private_dns_mode hostname
```

- Tested on the test TV: Netflix, Prime Video, YouTube (SmartTube), JioHotstar, Twitch, Nuvio and the Play Store
  all load normally; `doubleclick.net` is blocked, normal sites resolve.
- It can't block ads that come from the same servers as the video (YouTube's own ads, some in-app banners).
- Trade-offs: AdGuard sees which domains the TV looks up, and if their service is down the TV shows "no internet"
  until you switch it off. A rare app may refuse to work; switch it off to check.
- Undo: `adb shell settings put global private_dns_mode opportunistic`

## Open YouTube links in SmartTube

If you use [SmartTube](https://github.com/yuliskov/SmartTube) (ad-free YouTube for TVs), YouTube links from
search, Watch Next rows or other apps can open there directly instead of asking "open with?" every time:

```powershell
adb shell pm set-app-links-user-selection --user 0 --package org.smarttube.stable true youtube.com www.youtube.com m.youtube.com youtu.be
adb shell pm set-app-links-allowed --user 0 --package com.google.android.youtube.tv false
```

The official YouTube app still opens from its icon and the remote's YouTube button, and casting from the YouTube
phone app still uses it. Undo: run both lines again with `false` and `true` swapped.

## Wallpapers: top of the last month, in your TV's resolution

See [06](06-launcher-and-wallpapers.md#rotating-wallpapers-from-wallhaven). `topRange=1M` gives a fresher set
than `6M`; Projectivy re-asks every so often, so the list follows Wallhaven's toplist as it changes. To get a
different 24 every hour and eventually the whole toplist instead of the same top 24, deploy the small
[shuffle helper](06-launcher-and-wallpapers.md#a-fresh-set-every-hour-through-the-whole-toplist-optional).

## Back up your launcher

Projectivy: **Settings > Manage settings > Export > Share with another app > File Manager + > Downloads > Save**.
Copy the `.plbackup` file to your PC (`adb pull /sdcard/Download/<file>`). Restore with **Import**.

Key Mapper can only save backups through Android's "Save as" screen, which many Google TVs don't have. If
**Back up everything** in Key Mapper shows nothing, write your key maps down (trigger + action); rebuilding them
takes a few minutes. Restoring a Key Mapper backup file works with File Manager+ as the picker.

## Wi-Fi that keeps dropping

If the Wi-Fi icon blinks off every few minutes, or videos rebuffer for no reason, check this first:

```powershell
adb shell "dumpsys wifi | grep NETWORK_DISCONNECTION_EVENT"
adb shell "dumpsys wifi | grep -c CMD_IP_REACHABILITY_LOST"
adb shell "logcat -d | grep -m3 'NUD_FAILED'"
```

The first shows when the TV really dropped off Wi-Fi (the wizard's status counts these). Several
`IP_REACHABILITY_LOST` events, with `NUD_FAILED` for `fe80::...`, mean the **router's IPv6 is half-broken**:
it announces itself as the IPv6 gateway (the TV even gets an IPv6 address) but doesn't answer at its own address.
Android checks the gateway, gets no reply for ~18 s, decides IPv6 is lost and resets the whole connection, about a
second each time. The test TV did this every 4-9 minutes on a locked ISP router.

**The TV-side fix (on by default):** Android's network module has switches for exactly this:
`ip_reachability_ignore_incompleted_ipv6_default_router_version` (and `..._dns_server_version`). With them on, a
dead IPv6 gateway is dropped from the checks as long as IPv4 still works, instead of resetting the connection. The
boot helper sets them at every boot and refresh (`WIFI_IPV6_ROUTER_FIX="1"` in `tv-apply.conf`), and because
Google's remote config resets them now and then (the test TV lost them twice in one afternoon), the background
helper checks them every 10 minutes and sets them again. By hand:

```powershell
adb shell device_config put connectivity ip_reachability_ignore_incompleted_ipv6_default_router_version 1
adb shell device_config put connectivity ip_reachability_ignore_incompleted_ipv6_dns_server_version 1
```

It takes effect from the next reconnect. After that, the log shows `remove incomplete IPv6 neighbor fe80::...`
instead of a reset (`adb shell "logcat -d | grep 'remove incomplete'"`), and the wizard's status shows whether the fix is on.
`IP_REACHABILITY_LOST` lines keep coming (hundreds while the TV sleeps), but the connection stays up: count drops,
not those.
Undo: `adb shell device_config delete connectivity <name>` for both, or set `WIFI_IPV6_ROUTER_FIX="0"`.

(Found by reading the TV's own network module: these switches only skip an IPv6 gateway that fails while IPv4 is
fine. `cmd wifi set-ipreach-disconnect disabled` does not help with this.)

If you can change router settings, switching its IPv6 off (or updating its firmware) fixes it for every device in
the house. A TV on a Wi-Fi extender or mesh node (network names ending in `+`, `_EXT` or `_RPT`) can also try the
main router's network or an Ethernet cable.

## Give the TV a fixed IP address

Your router hands out addresses, and they can change (the test TV moved to a different address
overnight). The boot helper doesn't care, but the wizard and any PC commands do. In your router's admin page
(usually `http://192.168.1.1` or `http://192.168.0.1`), find **DHCP reservation** / **Static lease** / **Address
reservation** and reserve the TV's current IP for its MAC address:

```powershell
adb shell "dumpsys wifi | grep -m1 -oE 'MAC: [0-9a-f:]{17}'"
```

Android TVs use a "private" MAC per Wi-Fi network by default. It stays the same for your network, so reserving
it works; it only changes if you forget the network or reset the TV.

## Refresh-rate matching

Android's "match content frame rate", Projectivy's display profiles and SmartTube's auto frame rate all switch the
TV to a 24/50 Hz mode for films. They only work if the TV offers those modes to Android. Check yours:

```powershell
adb shell "dumpsys display | grep -m1 supportedModes"
```

The test TV lists only `3840x2160 @ 60`, so there's nothing to switch to: its own video chip handles film cadence.
On TVs and boxes that list several rates, turn on **Settings > Display & Sound > Advanced display settings >
Match content frame rate** and SmartTube's **auto frame rate**.
