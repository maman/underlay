#!/bin/sh
# Run in a disposable Fedora guest with sharing enabled but no app streaming.
# The Rust agent must have reported the camera ready. A local CID must not
# impersonate the host or disrupt the running agent and its video device.
set -eu
test "$(getenforce)" = Enforcing
systemctl is-active --quiet underlay-agent.service
test -c /dev/video63
python3 - <<'PY'
import socket

with socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM) as peer:
    peer.settimeout(3)
    peer.connect((1, 1005))
    if peer.recv(1):
        raise SystemExit("unexpected camera data for a local CID")
PY
systemctl is-active --quiet underlay-agent.service
test -c /dev/video63
! systemctl is-active --quiet underlay-webcam.socket
