#!/system/bin/sh
# tv-behaviour.sh - on-TV checks of what the helpers do, by doing it: each one failed on the code before its fix.
#
# It uses the screen (opens YouTube, switches to an HDMI input and back, moves the home screen's focus one step and
# back), so run it only while the TV sits idle on the home screen, nothing playing; it returns to the home screen.
#   adb push tests/tv-behaviour.sh /data/local/tmp/ && adb shell sh /data/local/tmp/tv-behaviour.sh
# Prints PASS / FAIL / SKIP per check; the exit code is the number of FAILs.
D=/data/local/tmp
fails=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; fails=$((fails + 1)); }
skip() { echo "SKIP  $*"; }
front() { dumpsys activity activities 2>/dev/null | grep -m1 topResumedActivity | sed 's/.* u0 //; s/ t[0-9]*}//'; }
HOME_APP=$(cmd role get-role-holders android.app.role.HOME 2>/dev/null)
HACT=$(cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME -p "$HOME_APP" 2>/dev/null | tail -n 1 | grep /)
go_home() { am start -a android.intent.action.MAIN -c android.intent.category.HOME -n "$HACT" -f 0x10200000 >/dev/null 2>&1; sleep 2; }

case "$(front)" in "$HOME_APP"/*) ;; *) echo "The home screen isn't in front ($(front)): run this while the TV is idle on it."; exit 99 ;; esac
if dumpsys media_session 2>/dev/null | grep -qE 'state=PlaybackState \{state=(PLAYING|3[,)])'; then echo "Something is playing: not now."; exit 99; fi

# 1. A remote app button opens its app with another home screen in front (2026-12-06: Android blocked Google TV's
#    launcher, which those buttons go through: BAL_BLOCK, nothing opened). KEYCODE_190 = the YouTube button.
if pm path com.google.android.apps.tv.launcherx >/dev/null 2>&1; then
    input keyevent 190; sleep 5
    f=$(front)
    case "$f" in com.google.android.youtube.tv/*) pass "YouTube button opens YouTube" ;; *) fail "YouTube button: $f in front instead of YouTube" ;; esac
    go_home
else
    skip "app button: no Google TV launcher on this TV"
fi

# 2. A remote press while the panel reset plays reaches the home screen (2026-12-05: the reset screen took it and only
#    closed, so the first press after coming home did nothing). Focus is read as the focused tile's name.
foc() { uiautomator dump $D/tvb-ui.xml >/dev/null 2>&1; grep -o '<node [^>]*focused="true"[^>]*>' $D/tvb-ui.xml | grep -o 'content-desc="[^"]*"' | head -1; }
if cmd package resolve-activity --brief --components -n io.github.muknan.wallhavenshuffle/.PanelResetActivity 2>/dev/null | grep -q PanelResetActivity; then
    b0=$(foc)
    am start -n io.github.muknan.wallhavenshuffle/.PanelResetActivity --ei ms 2500 >/dev/null 2>&1
    sleep 1
    input keyevent KEYCODE_DPAD_RIGHT &
    sleep 4
    b1=$(foc)
    if [ -z "$b0" ]; then skip "press during the panel reset: can't read the home screen's focus ($HOME_APP)"
    elif [ "$b0" != "$b1" ]; then pass "a press during the panel reset reaches the home screen ($b0 -> $b1)"
    else fail "a press during the panel reset was lost (focus stayed on $b0)"; fi
    [ -n "$b0" ] && [ "$b0" != "$b1" ] && { input keyevent KEYCODE_DPAD_LEFT; sleep 1; }
    rm -f $D/tvb-ui.xml
else
    skip "panel reset: the wallpaper plugin isn't installed"
fi

# 3. A console turning off goes straight back to the home app, without Google TV's launcher in front first
#    (2026-12-05: the Home key showed Google TV's home for ~1.7 s). A copy of tv-keys.sh with its own pid file and
#    log reads a fake plug event from the main log; the real helper keeps running untouched.
AUTO=; [ -f $D/tv-apply.conf ] && AUTO=$(sed -n 's/^AUTO_SWITCH_INPUT="\(.*\)"$/\1/p' $D/tv-apply.conf)
if [ -n "$AUTO" ] && [ -f $D/tv-keys.sh ]; then
    sed -e 's#\$DIR/tv-keys\.pid#$DIR/tv-keys-test.pid#g' -e 's#^LOG=\$DIR/tv-apply\.log#LOG=$DIR/tv-keys-test.log#' \
        -e 's#logcat -b system -v brief -s HDMI:D#logcat -b main -v brief -s HDMI:D#' \
        -e 's#^\(\[ -f \$DIR/tv-apply\.conf \] && \. \$DIR/tv-apply\.conf\)$#\1; LIVE_TV_BUTTON_INPUT=#' \
        $D/tv-keys.sh > $D/tv-keys-test.sh
    rm -f $D/tv-keys-test.log $D/tv-keys-test.pid
    setsid nohup sh $D/tv-keys-test.sh </dev/null >/dev/null 2>&1 &
    sleep 4
    port=$(sed -n 's/.*(HDMI port \([0-9]*\)).*/\1/p' $D/tv-keys-test.log | tail -1)
    id=$(dumpsys tv_input 2>/dev/null | sed -n "s/.*TvInputInfo{id=\([^,]*\),.* mLabel=$AUTO,.*/\1/p" | head -1)
    case "$AUTO" in */*) id=$AUTO ;; esac
    if [ -z "$port" ] || [ -z "$id" ]; then
        skip "console off: test helper didn't start ($(tail -1 $D/tv-keys-test.log 2>/dev/null))"
    else
        am start -a android.intent.action.VIEW -d "content://android.media.tv/passthrough/$(echo "$id" | sed 's#/#%2F#g')" >/dev/null 2>&1
        sleep 4
        mark=$(date '+%m-%d %H:%M:%S.000')
        log -p d -t HDMI "Hotplug event:[port:$port, connected:false]"
        sleep 4
        seq=$(logcat -d -b events -v brief -T "$mark" -s wm_set_resumed_activity 2>/dev/null | grep -oE '\[0,[^,]+' | sed 's/\[0,//' | tr '\n' ' ')
        case "$seq" in
            *launcherx*) fail "console off: Google TV's launcher came to the front first ($seq)" ;;
            *"$HOME_APP"/*) pass "console off goes straight back to the home app" ;;
            *) fail "console off: the home app never came back ($seq)" ;;
        esac
    fi
    p=$(cat $D/tv-keys-test.pid 2>/dev/null); [ -n "$p" ] && kill "$p" 2>/dev/null
    sleep 1; rm -f $D/tv-keys-test.sh $D/tv-keys-test.log $D/tv-keys-test.pid
else
    skip "console off: AUTO_SWITCH_INPUT isn't set"
fi

case "$(front)" in "$HOME_APP"/*) ;; *) go_home ;; esac
echo "$fails failed"
exit $fails
