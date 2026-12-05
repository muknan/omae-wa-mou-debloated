#!/system/bin/sh
# tv-check.sh - checks that everything the boot helper sets up is still in place, and says what isn't.
#
# It changes nothing on the TV (it only keeps tv-check.seen, its own note of what it already reported). One line per
# check, "ok" or "PROBLEM", and the exit code is the number of problems.
#   adb shell sh /data/local/tmp/tv-check.sh
# tv-refresh.sh runs it after every refresh (so at least daily) and writes each problem to tv-apply.log as
# "check: ...", so something that quietly stopped working (a helper that died, a setting an update reset, a remote
# button the system blocked) shows up in the log instead of being found by accident.
DIR=/data/local/tmp
# The same settings tv-apply.sh uses: its CONFIG block, then tv-apply.conf.
eval "$(sed -n '/^# =* CONFIG =*$/,/^# =*$/p' $DIR/tv-apply.sh 2>/dev/null)"
# shellcheck source=/dev/null
[ -f $DIR/tv-apply.conf ] && . $DIR/tv-apply.conf

n=0
ok() { echo "ok       $*"; }
bad() { echo "PROBLEM  $*"; n=$((n + 1)); }
alive() { p=$(cat $DIR/"$1".pid 2>/dev/null); [ -n "$p" ] && grep -q "$1" /proc/"$p"/cmdline 2>/dev/null; }
installed() { pm path "$1" >/dev/null 2>&1; }

# Helpers.
if alive tv-daily; then ok "background helper running"; else bad "background helper (tv-daily) isn't running: press the refresh button"; fi
if [ "$VOLUME_HOLD_REPEAT" = "1" ] && [ "$(cat $DIR/tv-volhold.unsupported 2>/dev/null)" != "$(getprop ro.build.fingerprint)" ]; then
    if alive tv-volhold; then ok "volume hold-to-repeat running"; else bad "volume hold-to-repeat (tv-volhold) isn't running"; fi
fi
if [ -n "$LIVE_TV_BUTTON_INPUT$AUTO_SWITCH_INPUT" ]; then
    if alive tv-keys; then ok "input helper running (Live TV button / auto switch)"; else bad "input helper (tv-keys) isn't running"; fi
fi
if [ "$START_KEYMAPPER_EXPERT_MODE" = "1" ] && installed io.github.sds100.keymapper; then
    if ps -A -o NAME | grep -qx keymapper_sysbridge; then ok "Key Mapper Expert Mode running"; else bad "Key Mapper Expert Mode isn't running (its ADB actions won't work): press the refresh button"; fi
fi

# Settings an update or the firmware can reset.
for k in window_animation_scale transition_animation_scale animator_duration_scale; do
    v=$(settings get global $k)
    [ "$v" = "$ANIM_SCALE" ] || bad "animation: $k is $v, not $ANIM_SCALE"
done
# Not Xiaomi's mitv_fast_cur_anim_scale: the firmware writes 1.0 back into it whenever an app opens while the three
# scales above stay put (watched 2026-12-06), so it says nothing about the speed you see.
ok "animation scales checked ($ANIM_SCALE)"
if [ "$WIFI_IPV6_ROUTER_FIX" = "1" ] && [ "$(getprop ro.build.version.sdk)" -ge 29 ]; then
    for k in ip_reachability_ignore_incompleted_ipv6_default_router_version ip_reachability_ignore_incompleted_ipv6_dns_server_version; do
        v=$(device_config get connectivity $k 2>/dev/null)
        [ "$v" = "1" ] || bad "Wi-Fi IPv6 router fix: $k is $v (the background helper sets it again within 10 minutes)"
    done
    ok "Wi-Fi IPv6 router fix checked"
fi
GTV=com.google.android.apps.tv.launcherx
if [ "$APP_BUTTONS_FIX" = "1" ] && installed $GTV; then
    case "$(cmd appops get $GTV SYSTEM_ALERT_WINDOW 2>/dev/null)" in
        *": allow"*) ok "remote app buttons allowed (Google TV's launcher may open apps)" ;;
        *) bad "remote app buttons: Google TV's launcher may not open apps, so YouTube / Prime Video... buttons do nothing" ;;
    esac
fi
# Any app a remote button (through Google TV's launcher) tried to open and Android blocked, in the recent log.
gu=$(pm list packages -U $GTV 2>/dev/null | sed -n 's/.*uid:\([0-9]*\).*/\1/p' | head -1)
if [ -n "$gu" ]; then
    blk=$(logcat -d -b system -s ActivityTaskManager:I 2>/dev/null | grep "from uid $gu (BAL_BLOCK)" | tail -1 | sed 's/^\([0-9-]* [0-9:]*\).*pkg=\([^ ]*\).*/\2 at \1/')
    # Each block is reported once (the log keeps old lines for hours): the last one reported is in tv-check.seen.
    seen=$(cat $DIR/tv-check.seen 2>/dev/null)
    if [ -n "$blk" ] && [ "$blk" != "$seen" ]; then
        bad "a remote button was blocked: $blk"
        echo "$blk" > $DIR/tv-check.seen
    else
        ok "no newly blocked remote buttons in the recent log"
    fi
fi

# Apps that stay off.
keep=$(cat $DIR/tv-apply.keepoff 2>/dev/null)
if [ -n "$keep" ]; then
    on=" $(pm list packages -e 2>/dev/null | sed 's/package://' | tr '\n' ' ') "
    k=0; for p in $keep; do case "$on" in *" $p "*) bad "$p is on again (it's on KEEP_OFF; the background helper switches it off within 5 minutes)"; k=1 ;; esac; done
    [ "$k" = 0 ] && ok "apps kept off: all $(echo $keep | wc -w) still off"
fi

# The panel fix: the plugin's reset screen is there, and the home screen isn't juddering at 50 Hz right now.
if [ "$PANEL_60HZ_FIX" = "1" ]; then
    if cmd package resolve-activity --brief --components -n io.github.muknan.wallhavenshuffle/.PanelResetActivity 2>/dev/null | grep -q PanelResetActivity; then
        ok "panel reset available (wallpaper plugin)"
        home=$(cmd role get-role-holders android.app.role.HOME 2>/dev/null)
        top=$(dumpsys activity activities 2>/dev/null | grep -m1 -E 'topResumedActivity|mResumedActivity' | sed 's/.* u0 //; s#/.*##')
        if [ -n "$home" ] && [ "$top" = "$home" ]; then
            case "$(dumpsys SurfaceFlinger 2>/dev/null | grep -m1 'VSYNC period')" in
                *" 16666666 ns"*) ok "panel at 60 Hz on the home screen" ;;
                *"VSYNC period"*) bad "panel not at 60 Hz on the home screen (the background helper should reset it within seconds)" ;;
            esac
        fi
    else
        bad "panel reset: the wallpaper plugin's PanelResetActivity isn't installed, so the 50 Hz judder fix can't run"
    fi
fi

# The boot helper ran at this boot (Termux:Boot agent).
if installed com.termux.boot; then
    if cmp -s $DIR/tv-apply.boot /proc/sys/kernel/random/boot_id; then ok "boot helper ran at this boot"; else bad "boot helper didn't run at this boot (Termux:Boot): settings were set by a refresh, not at start-up"; fi
fi

echo "$n problem(s)"
exit $n
