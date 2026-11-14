#!/bin/bash
# Hot-swap mqttv4.r2 + wd.sh.r2 onto a Yi camera (yi-hack Allwinner-v2) without reboot.
# All checks run before any change on the camera; any surprise aborts with no change.
set -euo pipefail

# ---- 1. Arguments: camera IPv4, optional --check (read-only, change nothing)
usage() { echo "Usage: $0 <camera-ipv4> [--check]" >&2; exit 1; }
[ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage
[[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || usage
IP="$1"
CHECK_ONLY=0
if [ "$#" -eq 2 ]; then [ "$2" = "--check" ] || usage; CHECK_ONLY=1; fi

DIR="$(cd "$(dirname "$0")" && pwd)"
L_MQTT="$DIR/mqttv4.r2"
L_WD="$DIR/wd.sh.r2"
L_WDBASE="$DIR/wd.sh.base"

SHA_MQTT=16aef844bfb0517bc0c6415a8a67969dc8a04f9d666c8f3c4349f26578b62471
SHA_WD=d21a642b1dd16a9e6e1a679880cee1eba36400b7ede8c90ffd82e516e6fbd5b0
SHA_WDBASE=9fa328970ed563142fdf0cbfde4c2a7e7da823cd17c57b2536928d23cb80efa1

BIN=/tmp/sd/yi-hack/bin
SCR=/tmp/sd/yi-hack/script
LIB=/tmp/sd/yi-hack/lib
# Commands the remote steps use; all must be in the camera PATH
CAM_TOOLS="cat cp mv rm chmod sync sleep killall ps grep cut"
SSH=(ssh -o ConnectTimeout=10 "root@$IP")

# Every remote command starts with RENV. The camera runs a minimal BusyBox
# ash: no pidof, no which, and no "command" builtin (CONFIG_ASH_CMDCMD off),
# so only core shell features are used:
#  - PATH / LD_LIBRARY_PATH: the ones yi-hack's system.sh exports, so
#    daemons get the same environment as at boot. ssh sessions lack
#    /tmp/sd/yi-hack/bin, and service.sh starts "mqttv4" by bare name.
#  - Daemons started from ssh MUST have stdin/stdout/stderr redirected:
#    service.sh only redirects stdout, and a mqttv4 whose stderr is the ssh
#    channel dies as soon as the session closes (verified on a camera).
#  - have NAME:    is NAME an executable in PATH ([ -x ] per PATH entry).
#  - running NAME: is a process called NAME alive (reads /proc/*/comm).
# shellcheck disable=SC2016  # expands on the camera, not here
RENV='export PATH=/usr/bin:/usr/sbin:/bin:/sbin:/home/base/tools:/home/app/localbin:/home/base:/tmp/sd/yi-hack/bin:/tmp/sd/yi-hack/sbin:/tmp/sd/yi-hack/usr/bin:/tmp/sd/yi-hack/usr/sbin;
export LD_LIBRARY_PATH=/lib:/usr/lib:/home/lib:/home/qigan/lib:/home/app/locallib:/tmp/sd:/tmp/sd/gdb:/tmp/sd/yi-hack/lib;
have() { ( IFS=:; for d in $PATH; do [ -x "$d/$1" ] && exit 0; done; exit 1 ); };
running() { for c in /proc/[0-9]*/comm; do [ "$(cat "$c" 2>/dev/null)" = "$1" ] && return 0; done; return 1; };
'

TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT

die() { echo "ABORT: $*" >&2; exit 1; }

sha() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
    else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

# ---- 2. Local files present and with expected hashes
check_local() { # file expected
    [ -f "$1" ] || die "$1 not found"
    [ "$(sha "$1")" = "$2" ] || die "$1 sha256 mismatch (expected $2)"
}
check_local "$L_MQTT" "$SHA_MQTT"
check_local "$L_WD" "$SHA_WD"
check_local "$L_WDBASE" "$SHA_WDBASE"
echo "Local files verified."

# ---- 3. Read-only remote checks (files, libraries, tools, /proc, mqttv4 alive)
# Output is one "TAG item" per line; the decision is made here, locally.
OUT="$("${SSH[@]}" "$RENV
for p in $BIN/mqttv4 $SCR/wd.sh $SCR/service.sh; do
    [ -e \"\$p\" ] && echo \"FILE_OK \$p\" || echo \"FILE_MISSING \$p\"
done
for p in $LIB/libwolfmqtt.so.20 $LIB/libwolfssl.so.45; do
    [ -e \"\$p\" ] && echo \"LIB_OK \$p\" || echo \"LIB_MISSING \$p\"
done
for t in $CAM_TOOLS; do
    have \$t && echo \"TOOL_OK \$t\" || echo \"TOOL_MISSING \$t\"
done
[ -r /proc/1/comm ] && echo 'PROC_OK' || echo 'PROC_MISSING'
running mqttv4 && echo 'MQTT_RUNNING' || echo 'MQTT_NOT_RUNNING'
echo 'END'")" || die "cannot run checks on camera $IP over ssh; nothing changed"

field() { printf '%s\n' "$OUT" | sed -n "s/^$1 //p"; }
count() { printf '%s\n' "$OUT" | grep -c "^$1" || true; }

# The remote script must have run to the end, else its output can't be trusted
printf '%s\n' "$OUT" | grep -qx 'END' || { printf '%s\n' "$OUT" >&2; die "incomplete check output; nothing changed"; }

FAIL=0
if [ -n "$(field FILE_MISSING)" ]; then
    echo "Missing yi-hack files on camera (is this an Allwinner-v2 yi-hack?):" >&2
    field FILE_MISSING | sed 's/^/  /' >&2; FAIL=1
fi
if [ -n "$(field LIB_MISSING)" ]; then
    echo "Missing libraries (mqttv4.r2 is linked against these; it would not start):" >&2
    field LIB_MISSING | sed 's/^/  /' >&2
    echo "  present in $LIB:" >&2
    "${SSH[@]}" "$RENV ls $LIB 2>/dev/null | grep -e wolfmqtt -e wolfssl" 2>/dev/null | sed 's/^/    /' >&2 || true
    FAIL=1
fi
if [ -n "$(field TOOL_MISSING)" ]; then
    echo "Commands not found in camera PATH:" >&2
    field TOOL_MISSING | sed 's/^/  /' >&2; FAIL=1
fi
if [ "$(count PROC_OK)" -ne 1 ]; then
    echo "/proc/<pid>/comm not readable on camera (needed to see running processes)" >&2; FAIL=1
fi
[ "$FAIL" -eq 0 ] || die "camera does not match expectations; nothing changed"

# Sanity: every expected positive line is there exactly once
[ "$(count FILE_OK)" -eq 3 ] && [ "$(count LIB_OK)" -eq 2 ] && \
    [ "$(count TOOL_OK)" -eq "$(echo "$CAM_TOOLS" | tr ' ' '\n' | grep -c .)" ] \
    || { printf '%s\n' "$OUT" >&2; die "unexpected check output; nothing changed"; }

[ "$(count MQTT_RUNNING)" -eq 1 ] \
    || die "mqttv4 is not running on the camera now; fix that first (wd.sh restarts it within ~10 s); nothing changed"
echo "Camera checks passed (files, libraries, tools, mqttv4 running)."

# ---- 4. Fetch camera files and decide state of each
"${SSH[@]}" "$RENV cat $BIN/mqttv4" > "$TMPD/cam.mqttv4" || die "cannot read camera mqttv4"
"${SSH[@]}" "$RENV cat $SCR/wd.sh" > "$TMPD/cam.wd.sh" || die "cannot read camera wd.sh"

UPD_MQTT=0
UPD_WD=0
if cmp -s "$TMPD/cam.mqttv4" "$L_MQTT"; then echo "mqttv4: already r2"; else echo "mqttv4: to update"; UPD_MQTT=1; fi
if cmp -s "$TMPD/cam.wd.sh" "$L_WD"; then
    echo "wd.sh:  already r2"
elif cmp -s "$TMPD/cam.wd.sh" "$L_WDBASE"; then
    echo "wd.sh:  to update"; UPD_WD=1
else
    echo "Camera wd.sh is neither r2 nor the stock base. Diff (base vs camera):" >&2
    diff -u "$L_WDBASE" "$TMPD/cam.wd.sh" >&2 || true
    die "merge the check_mqtt changes into the camera's wd.sh by hand (see BUILD-mqttv4-r2.md section 4.1); nothing changed"
fi

if [ "$UPD_MQTT" -eq 0 ] && [ "$UPD_WD" -eq 0 ]; then
    echo "Already deployed on $IP; nothing to do."
    exit 0
fi
if [ "$CHECK_ONLY" -eq 1 ]; then
    echo "--check: all checks passed; nothing changed."
    exit 0
fi

# ---- 5. Summary
echo
echo "Checks passed. Will change on $IP:"
[ "$UPD_MQTT" -eq 1 ] && echo "  - $BIN/mqttv4 -> r2 (backup mqttv4.orig, service restart)"
[ "$UPD_WD" -eq 1 ] && echo "  - $SCR/wd.sh -> r2 (backup wd.sh.orig, watchdog restart)"
echo

# ---- 6. Phase B: upload to .new files and verify (no replacement yet)
cleanup_new() { "${SSH[@]}" "$RENV rm -f $BIN/mqttv4.new $SCR/wd.sh.new" || true; }

upload() { # local remote
    echo "Uploading $(basename "$1") -> $2"
    "${SSH[@]}" "$RENV cat > $2" < "$1" || { cleanup_new; die "upload of $1 failed; .new files removed"; }
    "${SSH[@]}" "$RENV cat $2" > "$TMPD/readback" || { cleanup_new; die "readback of $2 failed; .new files removed"; }
    cmp -s "$TMPD/readback" "$1" || { cleanup_new; die "uploaded $2 differs from local; .new files removed"; }
}
[ "$UPD_MQTT" -eq 1 ] && upload "$L_MQTT" "$BIN/mqttv4.new"
[ "$UPD_WD" -eq 1 ] && upload "$L_WD" "$SCR/wd.sh.new"
echo "Uploads verified."

# ---- 7. Phase C: swap mqttv4 (mv is atomic; stop/kill failures are tolerated)
if [ "$UPD_MQTT" -eq 1 ]; then
    echo "Swapping mqttv4 ..."
    "${SSH[@]}" "$RENV cd $BIN && \
        { [ -f mqttv4.orig ] || cp mqttv4 mqttv4.orig; } && \
        chmod 755 mqttv4.new && \
        mv mqttv4.new mqttv4 && \
        { $SCR/service.sh mqtt stop </dev/null >/dev/null 2>&1 || true; sleep 2; killall -9 mqttv4 2>/dev/null || true; \
          $SCR/service.sh mqtt start </dev/null >/dev/null 2>&1 || true; sync; }" \
        || die "mqttv4 swap failed (check camera state manually; wd.sh untouched)"

    # ---- 8. Is it running? Otherwise roll back and stop
    sleep 5
    if ! "${SSH[@]}" "$RENV running mqttv4"; then
        echo "mqttv4 r2 is NOT running; rolling back to mqttv4.orig ..." >&2
        "${SSH[@]}" "$RENV cd $BIN && cp mqttv4.orig mqttv4.tmp && mv mqttv4.tmp mqttv4 && \
            { $SCR/service.sh mqtt stop </dev/null >/dev/null 2>&1 || true; sleep 2; killall -9 mqttv4 2>/dev/null || true; \
              $SCR/service.sh mqtt start </dev/null >/dev/null 2>&1 || true; sync; }" \
            || echo "ROLLBACK FAILED, check camera manually" >&2
        cleanup_new   # drop the unused wd.sh.new
        echo "Likely cause: shared library mismatch. wd.sh was not touched." >&2
        exit 1
    fi
    echo "mqttv4 r2 running."
fi

# ---- 9. Swap wd.sh and restart the watchdog (all fds redirected so ssh returns)
if [ "$UPD_WD" -eq 1 ]; then
    echo "Swapping wd.sh ..."
    "${SSH[@]}" "$RENV cd $SCR && \
        { [ -f wd.sh.orig ] || cp wd.sh wd.sh.orig; } && \
        chmod 755 wd.sh.new && \
        mv wd.sh.new wd.sh && \
        sync" || die "wd.sh swap failed (check camera state manually)"
    # Restart the watchdog loop detached (like service.sh does): HUP ignored,
    # all fds redirected so ssh returns. No nohup needed.
    "${SSH[@]}" "$RENV killall wd.sh 2>/dev/null; ( trap '' HUP; exec $SCR/wd.sh ) >/dev/null 2>&1 </dev/null &" </dev/null \
        || echo "WARNING: watchdog restart returned an error; check manually" >&2
    sleep 2
    "${SSH[@]}" "$RENV running wd.sh" \
        || echo "WARNING: wd.sh is NOT running; start it: ssh root@$IP '( trap \"\" HUP; exec $SCR/wd.sh ) >/dev/null 2>&1 </dev/null &'" >&2
fi

# ---- 10. Phase D: verify installed files
verify() { # remote local label
    "${SSH[@]}" "$RENV cat $2" > "$TMPD/verify" || { echo "FAIL: cannot read $2" >&2; return 1; }
    if cmp -s "$TMPD/verify" "$3"; then echo "OK: $1 matches r2."; else echo "FAIL: $1 differs from r2!" >&2; return 1; fi
}
RC=0
if [ "$UPD_MQTT" -eq 1 ]; then verify mqttv4 "$BIN/mqttv4" "$L_MQTT" || RC=1; fi
if [ "$UPD_WD" -eq 1 ]; then verify wd.sh "$SCR/wd.sh" "$L_WD" || RC=1; fi

# ---- 11. Runtime state
sleep 3
"${SSH[@]}" "$RENV ps | grep -e mqttv4 -e wd.sh | grep -v grep; \
    echo -n 'heartbeat: '; cat /tmp/mqttv4.alive 2>/dev/null || echo 'WARNING: /tmp/mqttv4.alive missing (may appear in a few s)'; \
    echo -n 'uptime s: '; cut -d. -f1 /proc/uptime" || echo "WARNING: status query failed" >&2

# ---- 12. Rollback instructions
echo
echo "Rollback with:"
echo "mqttv4: ssh root@$IP 'export PATH=\$PATH:/tmp/sd/yi-hack/bin:/tmp/sd/yi-hack/sbin; cd /tmp/sd/yi-hack/bin && cp mqttv4.orig mqttv4.tmp && mv mqttv4.tmp mqttv4 && /tmp/sd/yi-hack/script/service.sh mqtt stop; sleep 2; /tmp/sd/yi-hack/script/service.sh mqtt start </dev/null >/dev/null 2>&1'"
echo "wd.sh:  ssh root@$IP 'export PATH=\$PATH:/tmp/sd/yi-hack/bin:/tmp/sd/yi-hack/sbin; cd /tmp/sd/yi-hack/script && cp wd.sh.orig wd.sh.tmp && mv wd.sh.tmp wd.sh && killall wd.sh; ( trap \"\" HUP; exec /tmp/sd/yi-hack/script/wd.sh ) >/dev/null 2>&1 </dev/null &'"
exit "$RC"
