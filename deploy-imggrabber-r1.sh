#!/bin/bash
# Hot-swap imggrabber.r1 onto a Yi camera (yi-hack Allwinner-v2) without reboot.
set -euo pipefail

# Validate arguments: exactly one IPv4 address
if [ "$#" -ne 1 ] || ! [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    echo "Usage: $0 <camera-ipv4>" >&2
    exit 1
fi
IP="$1"

# Binary lives next to this script, not in the current directory
DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$DIR/imggrabber.r1"
[ -f "$BIN" ] || { echo "ERROR: $BIN not found" >&2; exit 1; }

REMOTE=/tmp/sd/yi-hack/bin
SSH=(ssh -o ConnectTimeout=10 "root@$IP")

TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT

# 1. Upload (camera may lack scp/sftp)
echo "Uploading $BIN to $IP ..."
"${SSH[@]}" "cat > $REMOTE/imggrabber.new" < "$BIN"

# 2. Verify upload: read back and compare locally (no hash tools on camera)
"${SSH[@]}" "cat $REMOTE/imggrabber.new" > "$TMP"
if ! cmp -s "$TMP" "$BIN"; then
    echo "ERROR: uploaded file differs from local file, removing it" >&2
    "${SSH[@]}" "rm -f $REMOTE/imggrabber.new"
    exit 1
fi
echo "Upload verified."

# 3. Keep stock binary once, atomic swap, clear stuck instance, flush
"${SSH[@]}" "cd $REMOTE && \
    { [ -f imggrabber.orig ] || cp imggrabber imggrabber.orig; } && \
    chmod 755 imggrabber.new && \
    mv imggrabber.new imggrabber && \
    { killall imggrabber 2>/dev/null || true; } && \
    sync"

# 4. Verify installed binary the same way
"${SSH[@]}" "cat $REMOTE/imggrabber" > "$TMP"
if cmp -s "$TMP" "$BIN"; then
    echo "OK: installed binary matches local file."
else
    echo "FAIL: installed binary differs from local file!" >&2
    exit 1
fi

# 5. Functional test: grab a low-res snapshot, show size, clean up
"${SSH[@]}" "$REMOTE/imggrabber -m \$(cat /tmp/sd/yi-hack/model_suffix) -r low > /tmp/deploy_test.jpg; \
    ls -l /tmp/deploy_test.jpg; \
    if [ ! -s /tmp/deploy_test.jpg ]; then echo 'WARNING: test image is 0 bytes (snapshot failed; check manually)'; fi; \
    rm -f /tmp/deploy_test.jpg" || echo "WARNING: functional test returned an error; check manually" >&2

# 6. Rollback instructions
echo
echo "Rollback with:"
echo "ssh root@$IP 'cd $REMOTE && cp imggrabber.orig imggrabber.tmp && mv imggrabber.tmp imggrabber && sync'"
