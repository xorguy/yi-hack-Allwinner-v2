# mqttv4 r2: MQTT reconnect fix + heartbeat watchdog — build, deploy and debug guide

Status: **built, not yet tested on a device.**
Date: 2026-11-14
Branch: `mqtt-reconnect-fix` (from `master`), commit `565aa3c`
Related: [INVESTIGATION-snapshot-mqtt-hang.md](INVESTIGATION-snapshot-mqtt-hang.md), [BUILD-imggrabber-r1.md](BUILD-imggrabber-r1.md)

Rounds 2 and 3.1 of the "snapshots and MQTT motion messages stop until reboot"
fixes. This round is about MQTT only.

**Interaction with other components**

- **rRTSPServer: none.** Neither the code nor the binaries are touched, and
  mqttv4 does not talk to rRTSPServer. `wd.sh` also watches RTSP, but only its
  `check_mqtt` function changed.
- **Snapshots:** mqttv4 runs `imggrabber` synchronously when the motion image
  topic is enabled. That path is bounded by imggrabber r1 (8 s alarm + 3 s
  wait), so deploy r1 too.

---

## 1. Why

mqttv4 links wolfMQTT 2.1.0. In wolfMQTT, `MqttClient_NetConnect()` skips
opening a socket while the client's `MQTT_CLIENT_FLAG_IS_CONNECTED` flag is set
(`src/mqtt_socket.c:412`). Only `MqttClient_NetDisconnect()` clears that flag
(`:596`).

The old `mqtt_connect()` looped "NetConnect + Connect until success" while
holding `wolf_mtx`. If TCP connected but CONNECT/CONNACK failed (broker
restarting, not ready, Wi-Fi blip during the handshake), every retry reused the
same dead socket and failed forever. The consequences:

- The main thread was stuck in that loop and held the mutex.
- The IPC thread blocked on the mutex at its next publish, so motion events
  stopped; `/ipc_dispatch_1` filled up and `ipc_multiplex` dropped events.
- The process stayed alive, so `wd.sh` (which only checks that the process
  exists) did nothing.

This matches the device data: mqttv4 still held its socket from boot time
(`socket:[2296]`).

## 2. What changed

| # | Where | Change |
|---|-------|--------|
| 2.1 | `mqtt_wolf.c` `mqtt_connect()` | Calls `MqttClient_NetDisconnect()` after a failed NetConnect or CONNECT, so the next attempt opens a fresh socket. |
| 2.2 | `mqtt_wolf.c` `mqtt_connect()` / `mqtt_check_connection()`, `mqttv4.c` `main()` | One attempt per call; the main loop (every 0.5 s + 3 s reconnect delay) retries. The mutex is never held across retries or the delay. At startup a failed first connect no longer exits or blocks: IPC starts anyway and the loop keeps retrying. |
| 2.3 | `mqtt_wolf.c` `net_connect()` / `net_write()` | `SO_SNDTIMEO` = 10 s on the socket, which bounds `send()` and, on Linux, `connect()`. `send(..., MSG_NOSIGNAL)`, so a closed peer gives EPIPE instead of SIGPIPE. The error log now includes errno. |
| 3.1 | `mqtt_wolf.c` + `wd.sh` | mqttv4 writes its uptime in seconds (`CLOCK_BOOTTIME`, the same clock as `/proc/uptime`) to `/tmp/mqttv4.alive`: at start, after each connect, and after each successful ping (about every 30 s). `wd.sh check_mqtt`: if mqttv4 is running and the value is more than **300 s** old, it stops mqttv4, kills it with -9 if needed, removes the file, starts it again, and logs a line to `/tmp/sd/hack_mqttwd.log`. A missing file (old mqttv4, or MQTT disabled) is ignored. |

Cost: no new threads or processes. The only addition is one small tmpfs file
write about every 30 s.

Note: while the broker is down for more than 5 min, wd restarts mqttv4 about
every 5 min. That is harmless, because the new process reconnects as soon as
the broker is back.

### Files

- `src/mqtt/reconnect.patch`: the mqttv4 changes (mqttv4 is an upstream
  submodule, so the change is a patch).
- `src/mqtt/init.mqtt`: applies `reconnect.patch` right after `dir.patch`.
- `src/static/static/yi-hack/script/wd.sh`: heartbeat check in `check_mqtt`.

## 3. Build

On `172.26.30.167`, in `~/cross-compile/work/M1`:

```sh
# workstation: copy the build dirs (the mqttv4 submodule is cloned on the host)
ssh 172.26.30.167 'mkdir -p ~/cross-compile/work/M1/src'
rsync -a --exclude mqttv4 src/mqtt src/libwolf_01_ssl src/libwolf_02_mqtt 172.26.30.167:cross-compile/work/M1/src/

# build host
export PATH=$PATH:/opt/yi/toolchain-sunxi-musl/toolchain/bin
cd ~/cross-compile/work/M1/src
git clone https://github.com/roleoroleo/mqttv4 mqtt/mqttv4
git -C mqtt/mqttv4 checkout 48cf94fa69d65ad009c6bec1de9319ca5de77ccf
for c in libwolf_01_ssl libwolf_02_mqtt mqtt; do (cd $c && ./init.$c && ./compile.$c); done
cp mqtt/_install/bin/mqttv4 ~/cross-compile/out/mqttv4.r2
```

The build was clean (no warnings apart from `STAGING_DIR`), and the log shows
`reconnect.patch` applied.

### Artifacts (`~/cross-compile/out/`)

| File | Size | sha256 |
|------|------|--------|
| `mqttv4.r2` | 27,932 B (ARM, musl, stripped) | `16aef844bfb0517bc0c6415a8a67969dc8a04f9d666c8f3c4349f26578b62471` |
| `wd.sh.r2` | 10,912 B | `d21a642b1dd16a9e6e1a679880cee1eba36400b7ede8c90ffd82e516e6fbd5b0` |
| `mqttv4-reconnect-r2.patch` | — | `c6feb971a264eeec670e436e9f45e2ee074b61349caf532cc2f20b30d99d6d33` |

`mqttv4.r2` is dynamically linked against **`libwolfmqtt.so.20`** and
**`libwolfssl.so.45`** (plus `libgcc_s.so.1` and musl `libc.so`). The camera
must already have those library versions (see the pre-checks below).

## 4. Deploy (hot swap, no reboot)

> **Camera shell notes:** the camera has no `pidof`, and an ssh session's PATH
> lacks the yi-hack folders. Run this first in every ssh session; the commands
> below rely on it:
>
> ```sh
> export PATH=$PATH:/tmp/sd/yi-hack/bin:/tmp/sd/yi-hack/sbin:/tmp/sd/yi-hack/usr/bin:/tmp/sd/yi-hack/usr/sbin
> pids() { for d in /proc/[0-9]*; do [ "$(cat $d/comm 2>/dev/null)" = "$1" ] && echo ${d#/proc/}; done; }
> ```

Test on one camera first. Deploy imggrabber r1 as well if it is not there yet.

### 4.1 Pre-checks on the camera

```sh
ls /tmp/sd/yi-hack/lib | grep -e wolfmqtt -e wolfssl
#   need libwolfmqtt.so.20 and libwolfssl.so.45 — if the numbers differ, STOP
#   and report: mqttv4.r2 would not start on this firmware.
grep -n "check_mqtt()" -A 12 /tmp/sd/yi-hack/script/wd.sh
```

`wd.sh.r2` is the **whole** `wd.sh` from current `master`. Compare it with the
camera's copy first (from the workstation or build host):

```sh
ssh root@$CAM 'cat /tmp/sd/yi-hack/script/wd.sh' > wd.sh.cam
diff wd.sh.cam ~/cross-compile/out/wd.sh.r2
```

- **Only differences are the new `LOGMQTT_FILE` / `MQTT_HEARTBEAT*` lines and
  the `check_mqtt` block:** deploy `wd.sh.r2` as is.
- **Other differences** (the camera runs an older or newer release): don't
  overwrite it. Add the same lines by hand to the camera's `wd.sh`: the three
  variables near the top, and the block after `$START_STOP_SCRIPT mqtt start`
  in `check_mqtt`.

### 4.2 mqttv4

```sh
# upload under a temporary name (cat|ssh works without scp)
cat ~/cross-compile/out/mqttv4.r2 | ssh root@$CAM 'cat > /tmp/sd/yi-hack/bin/mqttv4.new'
# verify without hash tools on the camera: read back and compare locally
ssh root@$CAM 'cat /tmp/sd/yi-hack/bin/mqttv4.new' | cmp - ~/cross-compile/out/mqttv4.r2 && echo upload-ok

# on the camera
cd /tmp/sd/yi-hack/bin
[ -f mqttv4.orig ] || cp mqttv4 mqttv4.orig     # keep the stock binary once
chmod 755 mqttv4.new
mv mqttv4.new mqttv4                            # atomic swap (never cp onto the running binary)
/tmp/sd/yi-hack/script/service.sh mqtt stop     # old process sends its will message and exits
sleep 2; killall -9 mqttv4 2>/dev/null          # in case the old one was stuck
/tmp/sd/yi-hack/script/service.sh mqtt start </dev/null >/dev/null 2>&1   # redirect ALL fds, see note
sync
```

**Note:** when you start mqttv4 from an ssh session, always redirect stdin,
stdout and stderr. `service.sh` only redirects stdout, and a mqttv4 whose
stderr is the ssh channel dies as soon as the session closes. This was
verified on a camera.

If you skip the manual start, `wd.sh` starts mqttv4 again within about 10 s
because the process is missing.

### 4.3 wd.sh

```sh
cat ~/cross-compile/out/wd.sh.r2 | ssh root@$CAM 'cat > /tmp/sd/yi-hack/script/wd.sh.new'
ssh root@$CAM 'cat /tmp/sd/yi-hack/script/wd.sh.new' | cmp - ~/cross-compile/out/wd.sh.r2 && echo upload-ok

# on the camera
cd /tmp/sd/yi-hack/script
[ -f wd.sh.orig ] || cp wd.sh wd.sh.orig
chmod 755 wd.sh.new
mv wd.sh.new wd.sh
# restart the watchdog loop (the running one still executes the old file)
killall wd.sh
( trap '' HUP; exec /tmp/sd/yi-hack/script/wd.sh ) > /dev/null 2>&1 < /dev/null &
sync
```

Restarting `wd.sh` doesn't restart rRTSPServer, rmm or anything else. It only
restarts the check loop. Without the restart, the new `wd.sh` takes effect at
the next reboot.

### 4.4 Verify

```sh
ps | grep -e mqttv4 -e wd.sh | grep -v grep          # one of each
cat /tmp/mqttv4.alive; cut -d. -f1 /proc/uptime      # values within ~30 s of each other
sleep 35; cat /tmp/mqttv4.alive                      # value advanced (successful ping)
```

- The broker shows the camera as `online` (birth message) and motion events
  arrive.
- **Reconnect test:** restart the broker (e.g. the Home Assistant Mosquitto
  add-on), or block it briefly. Within a few seconds of the broker coming back,
  the camera publishes `online` again. `ls -l /proc/$(pids mqttv4)/fd` shows a
  **new** `socket:[...]` number.
- **Watchdog test (optional):**
  ```sh
  echo 1 > /tmp/mqttv4.alive
  ```
  Within about 10 s, `wd.sh` restarts mqttv4 (new PID in `ps`), and
  `/tmp/sd/hack_mqttwd.log` gets a line.

### Rollback

```sh
cd /tmp/sd/yi-hack/bin && cp mqttv4.orig mqttv4.tmp && mv mqttv4.tmp mqttv4
/tmp/sd/yi-hack/script/service.sh mqtt stop; sleep 2; /tmp/sd/yi-hack/script/service.sh mqtt start </dev/null >/dev/null 2>&1
cd /tmp/sd/yi-hack/script && cp wd.sh.orig wd.sh.tmp && mv wd.sh.tmp wd.sh
killall wd.sh; ( trap '' HUP; exec /tmp/sd/yi-hack/script/wd.sh ) > /dev/null 2>&1 < /dev/null &
rm -f /tmp/mqttv4.alive; sync
```

## 5. If MQTT fails again

Collect this during the failure, before rebooting:

```sh
echo "== date/uptime"; date; cat /proc/uptime
echo "== procs";  ps | grep -e mqttv4 -e wd.sh -e imggrabber -e dispatch | grep -v grep
P=$(pids mqttv4)
echo "== mqttv4 $P"; grep -e State -e Threads /proc/$P/status
for T in /proc/$P/task/*; do echo "$T $(cat $T/comm) wchan=$(cat $T/wchan)"; done
ls -l /proc/$P/fd
echo "== heartbeat"; cat /tmp/mqttv4.alive
echo "== tcp";   netstat -tn 2>/dev/null | grep -e 1883 -e 8883
echo "== wd log"; tail -20 /tmp/sd/hack_mqttwd.log 2>/dev/null
echo "== mem";   free
```

Also note: whether the broker lists the camera's client as connected, the
broker's log around the failure time, and whether snapshots still work.

For a live trace, run mqttv4 in the foreground with its stderr visible (stop
the service first):

```sh
/tmp/sd/yi-hack/script/service.sh mqtt stop
mqttv4                   # add "-t local" if service.sh uses it on this model; prints connect/ping/publish errors
```

| Observation | Meaning | Next step |
|-------------|---------|-----------|
| Heartbeat recent, `netstat` shows ESTABLISHED, but no motion messages | Broker link fine; events not reaching mqttv4 | Check the IPC side: is `dispatch` alive, does `ipc2file` (ONVIF events) still get events? This points at `ipc_multiplex` / `/ipc_dispatch_1` (the parked item 3.2). |
| Heartbeat old, and `hack_mqttwd.log` shows restarts | Watchdog did its job; something kept breaking the link | Broker log + foreground trace to see the connect/CONNACK error (e.g. auth refused, client id clash). |
| Heartbeat old, no restart lines | `wd.sh` not running or not the new one | `ps | grep wd.sh`, `grep MQTT_HEARTBEAT /tmp/sd/yi-hack/script/wd.sh`. |
| No `/tmp/mqttv4.alive` at all | Old mqttv4, or MQTT disabled | Check the binary: `ls -l /tmp/sd/yi-hack/bin/mqttv4` (27,932 bytes for r2). |
| Restart about every 5 min while the broker is up | Pings fail although TCP is up | Foreground trace; check `keepalive` in `mqttv4.conf` and the broker's limits. |
| A thread `wchan` in `pipe_wait`/`do_wait` and an `imggrabber` running | Motion-image snapshot in progress | Normal for ≤ about 11 s with imggrabber r1; longer means r1 isn't deployed. |
| mqttv4 does not start after deploy (`Error loading shared library`) | Library version mismatch | Roll back; report `ls /tmp/sd/yi-hack/lib`. |

## 6. Still open

- 3.2: the `ipc_multiplex` guard for `mq_receive` returning -1 is parked until
  data points at the IPC path.
- The rRTSPServer `cb_move` wrap bug (same as the one fixed in imggrabber r1)
  is left untouched to keep h1-low / h1-av3 unchanged.
- Upstream: the mqttv4 fix could be offered as a PR to `roleoroleo/mqttv4`.
