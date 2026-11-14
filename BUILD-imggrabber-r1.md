# imggrabber r1: snapshot hang fix — build, deploy and debug guide

Status: **built, not yet tested on a device.**
Date: 2026-11-14
Related: [INVESTIGATION-snapshot-mqtt-hang.md](INVESTIGATION-snapshot-mqtt-hang.md)

This is round 1 of the fixes for "snapshots and MQTT motion messages stop until
reboot". Round 1 only touches `imggrabber` (the snapshot tool). It does **not**
fix the MQTT reconnect problem; that is round 2 (see [Next rounds](#next-rounds)).

---

## 1. Why

Data from a camera in the failed state (see the investigation file):

- `/dev/shm/fshare_frame_buf` was still changing, so the video ring buffer was
  **not** stalled.
- One `imggrabber -m r35gb -r low -w` process was alive and never exited. That
  command line comes from `cgi-bin/snapshot.sh` (web / ONVIF / UniFi Protect /
  Scrypted) or `time_lapse.sh`, not from mqttv4.
- Every later snapshot saw "Process is already running" and returned an empty
  image, so snapshots stayed broken until reboot.

`imggrabber` had no time limit. It walks the ring buffer starting from the
**oldest** frame, which is exactly the area `rmm` overwrites, with no locking.
A torn header can make the walk loop forever, or never find an SPS. It can also
block forever writing to stdout when an HTTP client stalls. Any of these leaves
a stuck process behind.

Design constraint: the cameras have about 60 MB RAM (about 12 MB available) and
a slow CPU. So the fixes add **no extra processes, threads or memory**.

## 2. What changed

Single file: `src/snapshot/snapshot/imggrabber.c` (+31 / −6 lines), one commit:

```
b44a001 imggrabber: bound run time, fix ring wrap and instance check
```

| # | Change | Effect |
|---|--------|--------|
| 1 | `alarm(MAX_RUN_TIME_S)` right after option parsing, `MAX_RUN_TIME_S = 8` | Kernel kills the process with SIGALRM if it is still alive after 8 s, wherever it is stuck (buffer walk, header autodetect, decode, blocked `write()`). Zero runtime cost. Replaces the earlier idea of wrapping callers in `timeout`, which would add a process per snapshot. |
| 2 | `cb_move()`: `buf > addr + buf_size` → `buf >= addr + buf_size` | A frame ending exactly at the buffer end now wraps to the start, so the walk compares correctly with `buf_idx_end` and does not run past it. |
| 3 | Header-size autodetect: `(size < 0) && (size > 40)` → `(size <= 0) \|\| (size > 40)` | The old sanity check could never be true. This matters for r30gb / r35gb / r37gb, which autodetect the header size. |
| 4 | `proc_find()` compares the **basename** of `/proc/<pid>/cmdline`, and skips empty cmdlines | `imggrabber` (CGI, scripts, found via `PATH`) and `/tmp/sd/yi-hack/bin/imggrabber` (mqttv4, full path set by `src/mqtt/dir.patch`) now see each other, so two decoders never run at once (avoids a RAM peak). |
| 5 | If another instance is running, poll every 100 ms for up to 3 s (`WAIT_OTHER_STEPS = 30`), then run. Only after 3 s print "Process is already running" and exit 0 as before | Callers get a real image instead of an empty one when two requests overlap. The wait counts toward the 8 s limit. |

Not changed in this round:

- rRTSPServer: the `h1-low` and `h1-av3` changes are untouched, and so are the
  existing `rRTSPServer.h1-low` / `rRTSPServer.h1-av3` binaries.
- Shell scripts (`snapshot.sh`, `thumb.sh`, `time_lapse.sh`, `wd.sh`) and mqttv4.

### Branches (local, not pushed)

| Branch | Base | Content |
|--------|------|---------|
| `rrtsp-h1-low-snap` | `origin/rrtsp-h1-low` (`783c7d4`) | h1-low commits + `imggrabber` r1 commit |
| `rrtsp-h1-av3-snap` | `origin/rrtsp-h1-av3` (`671f446`) | h1-av3 commits + same commit, cherry-picked (`b44a001`) |

`imggrabber` is the same on both branches, so a single binary serves both
deployments.

## 3. Build

Build host: `172.26.30.167` (Debian 13, toolchain at
`/opt/yi/toolchain-sunxi-musl`). This follows the existing layout:
`~/cross-compile/work/<X>` holds a source copy, and `~/cross-compile/out` holds
the deliverables.

```sh
# on the workstation, from the repo root, on either *-snap branch
ssh 172.26.30.167 'mkdir -p ~/cross-compile/work/S1'
rsync -a src/snapshot/ 172.26.30.167:cross-compile/work/S1/
git diff origin/rrtsp-h1-low..rrtsp-h1-low-snap > imggrabber-r1.patch
scp imggrabber-r1.patch 172.26.30.167:cross-compile/out/

# on the build host
cd ~/cross-compile/work/S1
./init.snapshot    > ../S1-init.log    2>&1
./compile.snapshot > ../S1-compile.log 2>&1   # downloads + builds ffmpeg 8.1.1 and libjpeg-turbo 3.1.4.1 on first run
cp _install/bin/imggrabber ../../out/imggrabber.r1
cd ../../out && sha256sum imggrabber.r1 imggrabber-r1.patch >> SHA256SUMS
```

The build succeeded with exit code 0. The only warnings were the usual
`STAGING_DIR not defined` toolchain messages. `alarm` is present among the
binary's dynamic symbols.

### Artifacts (`~/cross-compile/out/` on 172.26.30.167)

| File | Size | sha256 |
|------|------|--------|
| `imggrabber.r1` | 1,047,244 B (ARM EABI5, musl, stripped) | `aa27c9546470ddc210272df1ec4ab221a64b2a2e66033aa9fb15e43f7fc49e56` |
| `imggrabber-r1.patch` | — | `ee030791b4657c461b57537f00b01c4870b0d7906073d9fc9dd4c6a5a3f3346e` |

## 4. Deploy

> **Camera shell notes:** the camera has no `pidof`, and an ssh session's PATH
> lacks the yi-hack folders. Run this first in every ssh session; the commands
> below rely on it:
>
> ```sh
> export PATH=$PATH:/tmp/sd/yi-hack/bin:/tmp/sd/yi-hack/sbin:/tmp/sd/yi-hack/usr/bin:/tmp/sd/yi-hack/usr/sbin
> pids() { for d in /proc/[0-9]*; do [ "$(cat $d/comm 2>/dev/null)" = "$1" ] && echo ${d#/proc/}; done; }
> ```

**Hot swap, no reboot needed, no service restart.** `imggrabber` is not a
daemon: every caller starts a fresh process per snapshot and it exits right
after. All callers run the same file, `/tmp/sd/yi-hack/bin/imggrabber`:
- the CGI and scripts find it through `PATH` (set in `system.sh`);
- mqttv4 uses that full path (`src/mqtt/dir.patch`).

So once the file is replaced, the next snapshot already uses the new binary.

The one rule: **replace it with `mv` (rename), never `cp` onto it.**
- With `mv`, an `imggrabber` that is running at that moment keeps the old
  file it already opened and finishes normally. Every new start gets the new
  file.
- With `cp` onto a running binary, you get `Text file busy`, or a process
  runs from a half-written file and crashes.

That is why the file is uploaded under a temporary name first, in the same
directory (same filesystem, so `mv` is a rename and not a copy).

Test on **one camera first**, ideally the one that failed before. Then roll out
to the other h1-low cameras and the h1-av3 camera; they all use the same binary.

`CAM` below is the camera IP. Run the copy from the build host, or from any
machine that has the file.

```sh
# 1. Copy the binary to the camera under a temporary name
#    (cat|ssh works even where the camera has no scp)
cat ~/cross-compile/out/imggrabber.r1 | ssh root@$CAM 'cat > /tmp/sd/yi-hack/bin/imggrabber.new'
# (scp also works: scp imggrabber.r1 root@$CAM:/tmp/sd/yi-hack/bin/imggrabber.new)

# 2. On the camera
ssh root@$CAM
cd /tmp/sd/yi-hack/bin
sha256sum imggrabber.new            # must be aa27c954...49e56; if not, upload again
[ -f imggrabber.orig ] || cp imggrabber imggrabber.orig   # keep the stock binary once (cp is fine here: it reads, not overwrites)
chmod 755 imggrabber.new             # harmless no-op if the SD card is FAT
mv imggrabber.new imggrabber         # the actual hot swap
ps | grep imggrabber | grep -v grep  # an old one still alive here was stuck before the swap:
killall imggrabber 2>/dev/null       #   kill it; new runs no longer see it as "already running"
sha256sum imggrabber                 # confirm aa27c954...49e56
sync                                 # flush to the SD card
```

Nothing else needs a restart: rmm, rRTSPServer, mqttv4 and httpd keep running.
- mqttv4 runs imggrabber through `system()` on each motion event, so it picks
  up the new file on the next event. If mqttv4 was blocked on a stuck old
  `imggrabber`, the `killall` above releases it.
- The file is on the SD card, so the swap survives reboots. A firmware / hack
  upgrade that rewrites `/tmp/sd/yi-hack/bin` puts the stock binary back; then
  repeat this section.

### Verify

```sh
MOD=$(cat /tmp/sd/yi-hack/model_suffix)

# a) normal snapshot still works and how long it takes (must be well below 8 s)
time imggrabber -m $MOD -r high -w > /tmp/t_high.jpg; ls -l /tmp/t_high.jpg
time imggrabber -m $MOD -r low  -w > /tmp/t_low.jpg;  ls -l /tmp/t_low.jpg

# b) two at once: the second waits for the first, then both produce an image
imggrabber -m $MOD -r high > /tmp/a.jpg & /tmp/sd/yi-hack/bin/imggrabber -m $MOD -r high > /tmp/b.jpg; wait
ls -l /tmp/a.jpg /tmp/b.jpg          # both non-zero

# c) the web endpoint
#    http://$CAM/cgi-bin/snapshot.sh?res=low&watermark=yes

rm -f /tmp/t_*.jpg /tmp/a.jpg /tmp/b.jpg
```

Also check that UniFi Protect and Scrypted still show snapshots and thumbnails.

If (a) takes more than about 5 s under normal load, report it: `MAX_RUN_TIME_S`
must be raised so valid snapshots are never killed.

### Rollback

```sh
cd /tmp/sd/yi-hack/bin && cp imggrabber.orig imggrabber.tmp && mv imggrabber.tmp imggrabber && sync
```

Same hot swap in reverse: copy to a temporary name, then `mv`. No reboot.

## 5. If it fails again

### Expected behaviour with r1

- No `imggrabber` process should live longer than about 8 s.
- If one gets stuck, at most about 8 s of empty or failed snapshots follow,
  then things recover on their own without a reboot.
- MQTT motion messages may **still** stop: that is the separate round 2 issue.

### Collect this during the failure, before rebooting

Paste the block into the camera's SSH session. Busybox has no `wc`, so the
commands avoid it.

```sh
echo "== date";       date
echo "== procs";      ps | grep -e imggrabber -e mqttv4 -e rmm -e rRTSP | grep -v grep
for P in $(pids imggrabber); do
  echo "== imggrabber $P"
  cat /proc/$P/cmdline | tr '\0' ' '; echo
  grep -e State /proc/$P/status
  echo "wchan: $(cat /proc/$P/wchan)"
  echo "started (jiffies since boot): $(cut -d' ' -f22 /proc/$P/stat)  uptime: $(cut -d' ' -f1 /proc/uptime)"
  ls -l /proc/$P/fd
done
echo "== top";        top -bn1 | head -15
echo "== mqttv4";     P=$(pids mqttv4); grep -e State -e Threads /proc/$P/status
for T in /proc/$P/task/*; do echo "$T wchan: $(cat $T/wchan)"; done
ls -l /proc/$P/fd
echo "== tcp";        netstat -tn 2>/dev/null | grep -e 1883 -e 8883
echo "== buffer";     hexdump -n 32 /dev/shm/fshare_frame_buf; sleep 1; hexdump -n 32 /dev/shm/fshare_frame_buf
echo "== flags";      ls -l /tmp/snapshot.disabled /tmp/snapshot.low 2>&1
echo "== manual";     time imggrabber -m $(cat /tmp/sd/yi-hack/model_suffix) -r low -d > /tmp/dbg.jpg 2>/tmp/dbg.err; ls -l /tmp/dbg.jpg; tail -20 /tmp/dbg.err
echo "== mem";        free
```

Also note:
- whether live RTSP still plays
- whether the MQTT broker (e.g. Home Assistant / mosquitto log) still shows the
  camera's client as connected
- the camera model and whether it runs h1-low or h1-av3

### How to read it

| Observation | Meaning | Next step |
|-------------|---------|-----------|
| An `imggrabber` that lives **longer than 8 s** | `alarm` not active, so the old binary is still in use | Check `sha256sum /tmp/sd/yi-hack/bin/imggrabber` (an upgrade may have restored the stock one); redeploy. |
| `imggrabber` processes appear and die every ≤ 8 s, `dbg.jpg` is 0 bytes, `dbg.err` stops after "Frame header size" or loops | Walk never finds a keyframe even though the buffer moves | Send `dbg.err` + both hexdumps. Next fix: start the walk at the newest frames instead of the oldest (as rRTSPServer does). |
| `imggrabber` State `R` with high CPU in `top` | Buffer walk spinning (bad offset) | Same as above; it is now killed at 8 s. |
| State `S`, `wchan` like `pipe_write` / `sk_wait_data` / `unix_stream` | Blocked writing to a stalled HTTP client | Now killed at 8 s. If frequent, consider a timeout in httpd / the client. |
| "Process is already running" in `dbg.err` | Another instance stayed busy for 3 s | Look at the other instance with the table rows above. |
| `/tmp/snapshot.disabled` exists | Snapshots switched off by config | Not a bug. |
| Snapshots OK, MQTT motion messages missing | Round 2 issue (mqttv4) | The mqttv4 socket fd, thread `wchan` lines and `netstat` state tell us whether it is stuck in the reconnect loop (e.g. `CLOSE_WAIT` or no 1883 connection while the process is alive). |
| Hexdumps identical | `rmm` stopped filling the buffer | Not an imggrabber problem: check `rmm`, privacy / switch-off schedule, `DISABLE_CLOUD`. |
| `free` shows very low available memory | OOM pressure | Send `free` + `top`; check `dmesg | grep -i -e oom -e killed`. |

## 6. Next rounds

The plan is 2–3 fixes per round, tested on a device before the next round.

1. **Round 2 — mqttv4 reconnect** (`src/mqtt/mqttv4/src/mqtt_wolf.c`):
   - call `MqttClient_NetDisconnect()` before retrying a failed
     CONNECT/CONNACK, so a fresh socket is opened;
   - release `wolf_mtx` between retries;
   - set `SO_SNDTIMEO` so a publish on a half-open connection cannot block for
     minutes.

   mqttv4 is an upstream submodule, so this ships as a patch applied in
   `src/mqtt/init.mqtt` after its `git reset --hard`.
2. **Round 3 — watchdog:**
   - mqttv4 touches a heartbeat file in `/tmp` from its main loop, and `wd.sh`
     restarts mqttv4 if the file goes stale;
   - optionally, `ipc_multiplex` stops forwarding when `mq_receive` returns −1.
3. **Open question:** rRTSPServer's `cb_move()` has the same `>` wrap bug as
   item 2 above. It is left untouched on purpose, to keep h1-low / h1-av3
   unchanged, until there is a decision to fix it.

Dropped as too costly for the hardware, because `alarm()` already covers them:

- a snapshot worker thread in mqttv4;
- `timeout` wrappers in every caller;
- a `wd.sh` killer for old imggrabber processes.
