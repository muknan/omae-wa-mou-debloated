#!/system/bin/sh
# tv-apply.sh - re-applies tweaks the firmware forgets on cold boot and keeps background apps asleep.
#
# Runs as the ADB shell user from /data/local/tmp/tv-apply.sh. Called by:
#   - the Termux boot agent at every cold boot (scripts/termux/10-tv-agent.sh)
#   - tv-refresh.sh (e.g. from a Key Mapper button)
#   - you, any time:  adb shell sh /data/local/tmp/tv-apply.sh
#
# Settings come from the CONFIG block below, and /data/local/tmp/tv-apply.conf overrides them if it exists
# (the setup wizard writes that file, so re-running the wizard never needs you to edit this script).

# ============================== CONFIG ==============================
# Animation speed (1.0 = stock, 0.5 = twice as fast, 0 = off). Feels snappier; it doesn't make the CPU faster.
ANIM_SCALE=0.5

# 1 = every app YOU installed is treated as "background-blocked" automatically (new installs included).
INCLUDE_USER_APPS=1

# Preinstalled apps that are just streaming apps on your TV (system apps aren't covered by INCLUDE_USER_APPS).
PREINSTALLED_APPS="com.amazon.amazonvideo.livingroom com.netflix.ninja com.google.android.youtube.tv"

# Apps that should be stopped at boot/refresh but may run in the background once YOU start them
# (music players, VPNs). They get no permanent background block.
STOP_ONLY="com.spotify.tv.android com.surfshark.vpnclient.android"

# Apps never touched (besides the launcher, keyboard and accessibility apps, which are protected automatically).
# Keep the boot agent and adb-auto-enable here: force-stopping them breaks the next boot.
EXTRA_PROTECT="com.termux com.termux.boot com.tpn.adbautoenable"

# Xiaomi firmware only: it restores animation scales from this hidden key at boot. Harmless elsewhere.
XIAOMI_ANIM_KEY=1

# 1 = remove Netflix's power-management exemption (some firmwares whitelist it). 0 = leave it.
UNWHITELIST_NETFLIX=1

# 1 = keep Wi-Fi connected when the router's IPv6 gateway stops answering. Many home routers announce IPv6 but
# don't reply at their own address; Android then resets the whole connection every few minutes ("Wi-Fi goes off
# and on"). With this, Android ignores that dead IPv6 gateway as long as IPv4 still works, which is what the
# network module's own ip_reachability_ignore_incompleted_* switches are for (Android 14+; harmless elsewhere).
# 0 = leave Android's default. See docs/09.
WIFI_IPV6_ROUTER_FIX=1

# 1 = the remote's app buttons (YouTube, Prime Video, JioHotstar, Sony LIV) keep working with another home screen.
# The firmware hands those buttons to Google TV's launcher, which opens the app; with another home screen in front
# that launcher runs in the background, and Android 10+ blocks apps in the background from opening other apps, so
# the button did nothing. This lets that one launcher open apps ("display over other apps", which Android accepts
# for that). 0 = leave it. See docs/09.
APP_BUTTONS_FIX=1

# 1 = holding a volume button keeps changing the volume. Android doesn't repeat held keys while an accessibility
# service filters key events (Projectivy's does, for its Home button), so holding VOLUME moves it one step only.
# tv-volhold.sh listens to the remote (read-only: no button is intercepted) and steps the volume about 16 times a
# second while a volume button is held. It checks the firmware's audio service first and stays off if it doesn't
# match. 0 = off. See docs/09.
VOLUME_HOLD_REPEAT=1

# Helper apps whose permanent notifications get hidden (they'd show up as a badge on the home screen).
# They're snoozed for 30 days, re-done every run and checked every minute by tv-daily.sh (apps re-post them when
# they restart, which undoes the snooze); the apps themselves keep working normally.
QUIET_APPS="io.github.sds100.keymapper com.tpn.adbautoenable"

# 1 = refresh once a day (like pressing the refresh button), from this hour on. Never while something plays.
DAILY_REFRESH=1
DAILY_REFRESH_HOUR=4

# Minutes a background-blocked app (a streaming app) may sit unused in the background before it's put to sleep.
# On a 2 GB TV, two streaming apps left in memory take ~300 MB and push the launcher into swap, which makes the
# home screen stutter. Never the app on screen, never one playing or running a foreground service (music, VPN);
# opening it again is a normal cold start. Checked every minute by tv-daily.sh. 0 = off.
IDLE_TRIM_MINUTES=10

# 1 = put the panel back to 60 Hz when the home screen comes back at 50 Hz. On MediaTek TVs a 25 fps video leaves the
# panel at 50 Hz after it ends and the home screen judders until a restart; tv-daily.sh notices within seconds and
# starts the wallpaper plugin's silent reset (only if that plugin is installed). 0 = off.
PANEL_60HZ_FIX=1

# 1 = start Key Mapper's Expert Mode if it isn't running (needed for Key Mapper "Execute with ADB" actions on
# TVs where its own auto-start can't pair). 0 = don't.
START_KEYMAPPER_EXPERT_MODE=1

# Apps that stay switched off, even after an update. A firmware or app update can switch a disabled app back on
# (on the Xiaomi test TV, Xiaomi's updater updated PatchWall, which switched it on, and PatchWall then updated Mi TV+,
# which switched that on too). Any of these found on again is switched off again: here, and every 5 minutes by
# tv-daily.sh. The launcher, keyboard and accessibility apps are never switched off, whatever this says. The setup
# wizard fills it with what it switched off plus the junk that was already off. Empty = off.
KEEP_OFF=""

# The remote's Live TV button (Xiaomi: "TV+") opens this input, e.g. "HDMI 1" (its name in the TV's input list) or an
# input id. The firmware catches that button before any app can (Key Mapper never sees it), so tv-keys.sh listens
# for it (read-only, like tv-volhold.sh) and opens the input right after the firmware's own action. Empty = off.
LIVE_TV_BUTTON_INPUT=""

# Switch to this HDMI input when the device on it turns on (a console), while the home screen is in front; back to the
# home screen when it turns off, while that input is showing. E.g. "HDMI 1". Without HDMI-CEC: tv-keys.sh reads the
# plug event Android logs when the device's 5 V comes and goes. It never wakes the TV or turns anything off. Empty = off.
AUTO_SWITCH_INPUT=""
# ====================================================================
CONF=/data/local/tmp/tv-apply.conf
# shellcheck source=/dev/null
[ -f "$CONF" ] && . "$CONF"

LOG=/data/local/tmp/tv-apply.log
log() { echo "$(date '+%F %T') $*" >> "$LOG"; }
[ -f "$LOG" ] && tail -n 300 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"

PROTECT="$EXTRA_PROTECT"
SDK=$(getprop ro.build.version.sdk)
HOME_APP=$(cmd role get-role-holders android.app.role.HOME 2>/dev/null)
[ -z "$HOME_APP" ] && HOME_APP=$(cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME 2>/dev/null | tail -n 1 | sed 's/\/.*//')
PROTECT="$PROTECT $HOME_APP"
PROTECT="$PROTECT $(settings get secure default_input_method | sed 's/\/.*//')"
PROTECT="$PROTECT $(settings get secure enabled_accessibility_services | tr ':' '\n' | sed 's/\/.*//')"
# Launcher wallpaper plugins (e.g. Projectivy's Booru/Wallhaven provider) - the launcher calls them in the background.
PROTECT="$PROTECT $(cmd package query-services --brief -a tv.projectivy.plugin.WALLPAPER_PROVIDER 2>/dev/null | grep -oE '^ *[a-z0-9_.]+/' | tr -d ' /')"
# shellcheck disable=SC2086,SC2116  # deliberate: collapses newlines into single spaces for the matching below
PROTECT=$(echo $PROTECT)

listed() { case " $2 " in *" $1 "*) return 0;; esac; return 1; }

USER_APPS=""
[ "$INCLUDE_USER_APPS" = "1" ] && USER_APPS=$(pm list packages -3 | sed 's/package://')
BG_BLOCK=""
for p in $USER_APPS $PREINSTALLED_APPS; do
    pm path "$p" >/dev/null 2>&1 || continue
    listed "$p" "$PROTECT" && continue
    listed "$p" "$STOP_ONLY" && continue
    listed "$p" "$BG_BLOCK" && continue
    BG_BLOCK="$BG_BLOCK $p"
done
# tv-daily.sh puts these to sleep when they sit unused in the background (IDLE_TRIM_MINUTES).
echo $BG_BLOCK > /data/local/tmp/tv-apply.blocked

# Apps that stay off (KEEP_OFF), minus anything protected; tv-daily.sh re-checks this list every 5 minutes.
KEEP=""
for p in $KEEP_OFF; do
    listed "$p" "$PROTECT" || KEEP="$KEEP $p"
done
# shellcheck disable=SC2086,SC2116  # deliberate: one line, single spaces
echo $KEEP > /data/local/tmp/tv-apply.keepoff
if [ -n "$KEEP" ]; then
    ON=" $(pm list packages -e 2>/dev/null | sed 's/package://' | tr '\n' ' ') "
    for p in $KEEP; do
        listed "$p" "$ON" || continue
        pm disable-user --user 0 "$p" >/dev/null 2>&1 && log "switched $p off again (an update had switched it back on)"
    done
fi

# shellcheck disable=SC2086  # deliberate word splitting: counts the words in $1
count() { set -- $1; echo $#; }
log "apply start (uptime $(cut -d' ' -f1 /proc/uptime)s, $(count "$BG_BLOCK") blocked + $(count "$STOP_ONLY") stop-only)"
# Remember which boot the start-up run belonged to (the wizard's status check compares it with the current one).
[ "$(cut -d. -f1 /proc/uptime)" -le 600 ] && cat /proc/sys/kernel/random/boot_id > /data/local/tmp/tv-apply.boot 2>/dev/null

for k in window_animation_scale transition_animation_scale animator_duration_scale; do
    settings put global "$k" "$ANIM_SCALE"
done
[ "$XIAOMI_ANIM_KEY" = "1" ] && settings put global mitv_fast_cur_anim_scale "$ANIM_SCALE"
[ "$UNWHITELIST_NETFLIX" = "1" ] && cmd deviceidle sys-whitelist -com.netflix.ninja >/dev/null 2>&1
# Termux:Boot starts this script at boot through a scheduled job, which Android never runs for an app it rates
# "never used"; whitelisted, it's "exempted" (setups made before the wizard did this get it here).
pm path com.termux.boot >/dev/null 2>&1 && cmd deviceidle whitelist +com.termux.boot >/dev/null 2>&1
if [ "$WIFI_IPV6_ROUTER_FIX" = "1" ] && [ "${SDK:-0}" -ge 29 ]; then
    for k in ip_reachability_ignore_incompleted_ipv6_default_router_version ip_reachability_ignore_incompleted_ipv6_dns_server_version; do
        [ "$(device_config get connectivity $k 2>/dev/null)" = "1" ] || { device_config put connectivity $k 1 >/dev/null 2>&1 && log "Wi-Fi IPv6 router fix: set $k"; }
    done
fi
GTV=com.google.android.apps.tv.launcherx
if [ "$APP_BUTTONS_FIX" = "1" ] && [ "${SDK:-0}" -ge 29 ] && pm path $GTV >/dev/null 2>&1 &&
   ! cmd appops get $GTV SYSTEM_ALERT_WINDOW 2>/dev/null | grep -q ': allow'; then
    cmd appops set $GTV SYSTEM_ALERT_WINDOW allow && log "app buttons: Google TV's launcher may open apps again (YouTube, Prime Video... buttons)"
fi

# "restricted" standby bucket exists from Android 11; older versions get the strictest one they have.
BUCKET=restricted; [ "${SDK:-0}" -lt 30 ] && BUCKET=rare
if [ "${SDK:-0}" -ge 28 ]; then
    for p in $BG_BLOCK; do
        cmd appops set "$p" RUN_ANY_IN_BACKGROUND ignore
        am set-standby-bucket "$p" $BUCKET
    done
    for p in $STOP_ONLY; do
        pm path "$p" >/dev/null 2>&1 && am set-standby-bucket "$p" $BUCKET
    done
else
    log "Android older than 9: background limits not supported, only stopping apps"
fi

# Force-stop = fully asleep (no jobs, alarms or broadcasts) until opened. Never the app on screen.
TOP=$(dumpsys activity activities 2>/dev/null | grep -m1 -E 'topResumedActivity|mResumedActivity' | sed 's/.* u0 //; s/\/.*//')
# After start-up (refresh button, daily refresh), also leave apps alone that are busy: playing something, or
# running a foreground service (music in the background, a connected VPN). At boot everything listed is stopped.
BUSY=""
if [ "$(cut -d. -f1 /proc/uptime)" -gt 600 ]; then
    BUSY=$( { dumpsys activity services 2>/dev/null |
                awk '/\* ServiceRecord\{/ { s = $0; sub(/.* u0 /, "", s); sub(/\/.*/, "", s); pkg = s } /isForeground=true/ { print pkg }'
              dumpsys media_session 2>/dev/null |
                awk '/^ *package=/ { pkg = $0; sub(/.*package=/, "", pkg) } /state=PlaybackState \{state=(PLAYING|3[,)])/ { print pkg }'
            } | sort -u | tr '\n' ' ')
fi
for p in $BG_BLOCK $STOP_ONLY; do
    if [ "$p" = "$TOP" ] || ! pm path "$p" >/dev/null 2>&1; then continue; fi
    if listed "$p" "$BUSY"; then log "left $p running (busy: playing or a foreground service)"; continue; fi
    was=$(pidof "$p")
    am force-stop "$p"
    [ -n "$was" ] && log "force-stopped running $p"
done

# Key Mapper Expert Mode. Same steps as Key Mapper's own start.sh, but paths are read fresh (survives app
# updates), it runs under setsid (the starter kills its caller's session otherwise) and it never wipes
# /data/local/tmp (start.sh's fallback does).
KM=io.github.sds100.keymapper
if [ "$START_KEYMAPPER_EXPERT_MODE" = "1" ] && pm path $KM >/dev/null 2>&1 && ! ps -A -o NAME | grep -qx keymapper_sysbridge; then
    SRC=/storage/emulated/0/Android/data/$KM/starter
    DST=/data/local/tmp/keymapper_sysbridge_starter
    APK=$(pm path $KM | head -1 | sed 's/package://')
    VER=$(dumpsys package $KM 2>/dev/null | grep -m1 -oE 'versionCode=[0-9]+' | cut -d= -f2)
    ABI=$(getprop ro.product.cpu.abi | sed 's/armeabi-v7a/arm/; s/arm64-v8a/arm64/')
    if [ -f "$SRC" ] && cp "$SRC" "$DST" && chmod 700 "$DST"; then
        setsid "$DST" --apk="$APK" --lib="$(dirname "$APK")/lib/$ABI" --package="$KM" --version="$VER" </dev/null >/dev/null 2>&1
        sleep 2
        if ps -A -o NAME | grep -qx keymapper_sysbridge; then log "started Key Mapper Expert Mode"; else log "Key Mapper Expert Mode failed to start"; fi
    else
        log "Key Mapper Expert Mode: starter missing - open Key Mapper > Expert Mode once"
    fi
fi

# Daily refresh, idle trim, re-hiding helper notifications, re-checking the Wi-Fi fix, keeping the volume and button
# helpers running, the panel fix, keeping apps off: start the tiny background helper (tv-daily.sh) if it isn't
# running yet.
if { [ "$DAILY_REFRESH" = "1" ] || [ -n "$QUIET_APPS" ] || [ "${IDLE_TRIM_MINUTES:-0}" -gt 0 ] ||
     [ "$WIFI_IPV6_ROUTER_FIX" = "1" ] || [ "$VOLUME_HOLD_REPEAT" = "1" ] || [ "$PANEL_60HZ_FIX" = "1" ] ||
     [ -n "$KEEP" ] || [ -n "$LIVE_TV_BUTTON_INPUT$AUTO_SWITCH_INPUT" ]; } && [ -f /data/local/tmp/tv-daily.sh ]; then
    dp=$(cat /data/local/tmp/tv-daily.pid 2>/dev/null)
    if [ -z "$dp" ] || ! grep -q tv-daily /proc/"$dp"/cmdline 2>/dev/null; then
        setsid nohup sh /data/local/tmp/tv-daily.sh </dev/null >/dev/null 2>&1 &
        if [ "$DAILY_REFRESH" = "1" ]; then log "started background helper (daily refresh from ${DAILY_REFRESH_HOUR}:00)"; else log "started background helper"; fi
    fi
fi

# Hold-to-repeat for the volume buttons (tv-volhold.sh): start it if it isn't running (and this firmware wasn't
# found unsupported); switched off, stop it.
if [ "$VOLUME_HOLD_REPEAT" = "1" ] && [ -f /data/local/tmp/tv-volhold.sh ]; then
    vp=$(cat /data/local/tmp/tv-volhold.pid 2>/dev/null)
    if ! grep -q tv-volhold /proc/"$vp"/cmdline 2>/dev/null &&
        [ "$(cat /data/local/tmp/tv-volhold.unsupported 2>/dev/null)" != "$(getprop ro.build.fingerprint)" ]; then
        setsid nohup sh /data/local/tmp/tv-volhold.sh </dev/null >/dev/null 2>&1 &
        log "started volume hold-to-repeat helper"
    fi
elif [ "$VOLUME_HOLD_REPEAT" != "1" ]; then
    # Stop the shell and its children: it acts on the signal only once its getevent ends, which ending the children does.
    # By its pid file, not pgrep -f (that also matches a shell that merely mentions the script; see tv-keys below).
    vh=$(cat /data/local/tmp/tv-volhold.pid 2>/dev/null)
    if [ -n "$vh" ] && grep -q tv-volhold /proc/"$vh"/cmdline 2>/dev/null; then
        kill "$vh" 2>/dev/null; pkill -P "$vh" 2>/dev/null; log "stopped volume hold-to-repeat helper"
    fi
    rm -f /data/local/tmp/tv-volhold.pid /data/local/tmp/tv-volhold.held
fi

# The input helper (tv-keys.sh: Live TV button, auto switch): restarted here so a changed LIVE_TV_BUTTON_INPUT or
# AUTO_SWITCH_INPUT takes effect; both off, stopped. Found by its pid file: matching command lines (pgrep -f) also finds any shell whose command merely
# mentions the script, such as the adb shell deploying it, and would stop that one (and this script with it).
kh=$(cat /data/local/tmp/tv-keys.pid 2>/dev/null)
if [ -n "$kh" ] && grep -q tv-keys /proc/"$kh"/cmdline 2>/dev/null; then
    kill "$kh" 2>/dev/null; pkill -P "$kh" 2>/dev/null   # it stops its listeners; an older copy needs its children ended
else
    kh=
fi
rm -f /data/local/tmp/tv-keys.pid
if [ -n "$LIVE_TV_BUTTON_INPUT$AUTO_SWITCH_INPUT" ] && [ -f /data/local/tmp/tv-keys.sh ]; then
    setsid nohup sh /data/local/tmp/tv-keys.sh </dev/null >/dev/null 2>&1 &
    [ -z "$kh" ] && log "started input helper (Live TV button: ${LIVE_TV_BUTTON_INPUT:-off}; auto switch: ${AUTO_SWITCH_INPUT:-off})"
elif [ -n "$kh" ]; then
    log "stopped input helper"
fi

# Hide helper apps' permanent notifications (after Expert Mode starts, since Key Mapper posts when it connects).
for k in $(cmd notification list 2>/dev/null); do
    for p in $QUIET_APPS; do
        case "$k" in *"|$p|"*) cmd notification snooze --for 2592000000 "$k" >/dev/null 2>&1 && log "hid a notification from $p" ;; esac
    done
done

log "apply done (on screen: ${TOP:-none}; anim $(settings get global animator_duration_scale))"
