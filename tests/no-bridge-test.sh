#!/bin/sh
# Image-level check that nothing listens on the retired bridge's port 8765.
# Usage: no-bridge-test.sh <image> [extra docker run args...]
# Sets the bridge's old env vars, as a deployment that hasn't dropped them yet
# would: the server must come up healthy and ignore them.
set -eu
IMG=$1; shift
NAME=ot-no-bridge-test-$$
trap 'docker rm -f "$NAME" >/dev/null 2>&1 || true' EXIT
docker run -d --name "$NAME" --memory 1g -e OPEN_TERMINAL_API_KEY=x -e OPEN_TERMINAL_MULTI_USER=true \
    -e BRIDGE_TOKEN=t -e BRIDGE_PORT=8765 -e BIBLE_ROOT=/home/user/fiction "$@" "$IMG" >/dev/null
UP=no
for _ in $(seq 1 40); do
    if docker exec "$NAME" curl -sf localhost:8000/health >/dev/null 2>&1; then UP=yes; break; fi
    sleep 1
done
[ "$UP" = yes ] || { docker logs "$NAME" 2>&1 | tail -20; echo "NO-BRIDGE-FAIL: server not healthy on 8000"; exit 1; }
# Give a background start time to bind. curl exit 7 = connection refused; any
# other result means something answered, or the probe itself failed.
sleep 3
rc=0
docker exec "$NAME" curl -s -o /dev/null --max-time 5 localhost:8765/health || rc=$?
[ "$rc" -eq 7 ] || { echo "NO-BRIDGE-FAIL: port 8765 not refused (curl exit $rc)"; exit 1; }
echo "NO-BRIDGE-OK: 8000 healthy, 8765 refused"
