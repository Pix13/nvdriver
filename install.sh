#!/bin/bash
# Build, sign (when Secure Boot needs it), install and reload nvdriver
# (nvidia_rs.ko + optional UVM/modeset bridge modules).
#
# Order matters: build first, so a build failure leaves the running driver
# untouched; unload only once there is something to install; never report
# success while the old modules are still loaded.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"

KREL=$(uname -r)
SIGN_FILE=/lib/modules/$KREL/build/scripts/sign-file
MOK_PRIV=${MOK_PRIV:-/var/lib/shim-signed/mok/MOK.priv}
MOK_DER=${MOK_DER:-/var/lib/shim-signed/mok/MOK.der}
INSTALL_DIR=/lib/modules/$KREL/updates/nvdriver
BUILD_BRIDGES=${BUILD_BRIDGES:-1}
MODPROBE_ARGS=${MODPROBE_ARGS:-"runtime_engines=1"}

sb_enabled() { mokutil --sb-state 2>/dev/null | grep -q 'SecureBoot enabled'; }
# mokutil exits non-zero when the key IS enrolled; under pipefail a plain pipeline would read as "not enrolled"
mok_enrolled() { local out; out=$(mokutil --test-key "$MOK_DER" 2>/dev/null || true); grep -q 'is already enrolled' <<<"$out"; }

echo "== build =="
make modules
KO_FILES=(kernel-open/nvidia_rs.ko)
if [ "$BUILD_BRIDGES" = "1" ]; then
  make uvm-bridge
  make modeset-bridge
  KO_FILES+=(
    kernel-open/uvm_bridge/nvidia_rs_uvm_bridge.ko
    kernel-open/modeset_bridge/nvidia_rs_modeset_bridge.ko
  )
fi

if sb_enabled; then
  echo "== Secure Boot is enabled: signing =="
  if [ ! -r "$MOK_PRIV" ] && ! sudo test -r "$MOK_PRIV"; then
    echo "ABORT: Secure Boot is on and no MOK private key at $MOK_PRIV." >&2
    echo "       Unsigned modules will not load; the box would come up GPU-less." >&2
    echo "       Create one (e.g. 'sudo update-secureboot-policy --new-key') or set MOK_PRIV/MOK_DER." >&2
    exit 1
  fi
  if ! mok_enrolled; then
    echo "ABORT: $MOK_DER is not enrolled in the firmware; signed modules would still be rejected." >&2
    echo "       Run: sudo mokutil --import $MOK_DER ; reboot ; 'Enroll MOK' in MokManager. Then rerun." >&2
    exit 1
  fi
  for ko in "${KO_FILES[@]}"; do
    sudo "$SIGN_FILE" sha256 "$MOK_PRIV" "$MOK_DER" "$ko"
    modinfo -F signer "$ko" | grep -q . || { echo "ABORT: signing $ko failed" >&2; exit 1; }
  done
fi

echo "== unload =="
sudo systemctl stop nvidia-persistenced 2>/dev/null || true
for f in /dev/nvidia[0-9]* /dev/nvidiactl /dev/nvidia-uvm; do
  if mountpoint -q "$f" 2>/dev/null; then sudo umount "$f" 2>/dev/null || true; fi
done
if [ -d /sys/bus/pci/drivers/nvidia_rs ]; then
  for dev in /sys/bus/pci/drivers/nvidia_rs/0000:*; do
    [ -e "$dev" ] || continue
    echo "$(basename "$dev")" | sudo tee /sys/bus/pci/drivers/nvidia_rs/unbind >/dev/null 2>&1 || true
  done
fi
for m in nvidia_drm nvidia_modeset nvidia_rs_modeset_bridge nvidia_uvm nvidia_rs_uvm_bridge nvidia_rs; do
  if lsmod | grep -q "^$m "; then sudo rmmod "$m"; fi
done
if lsmod | grep -q '^nvidia_rs '; then
  echo "ABORT: nvidia_rs is still loaded (something holds /dev/nvidia*). Stop GPU users and rerun." >&2
  echo "       sudo fuser -v /dev/nvidia*" >&2
  exit 1
fi

echo "== install =="
# The ROM/firmware pack the first open loads (tools/extract_gv100_firmware.py
# writes it under target/firmware): without it PMU bring-up returns
# NOT_SUPPORTED and every CUDA open fails with EOPNOTSUPP.
if [ -d target/firmware/nvidia-rs ]; then
  for fw in target/firmware/nvidia-rs/*/*.fw; do
    [ -e "$fw" ] || continue
    rel=${fw#target/firmware/}
    sudo install -d -m 0755 "/lib/firmware/$(dirname "$rel")"
    sudo install -m 0644 "$fw" "/lib/firmware/$rel"
  done
fi
sudo install -d -m 0755 "$INSTALL_DIR"
for ko in "${KO_FILES[@]}"; do
  sudo install -m 0644 "$ko" "$INSTALL_DIR/"
done
sudo depmod -a "$KREL"

echo "== reload =="
# shellcheck disable=SC2086
sudo modprobe nvidia_rs $MODPROBE_ARGS
if [ "$BUILD_BRIDGES" = "1" ]; then
  sudo modprobe nvidia_rs_uvm_bridge || true
  sudo modprobe nvidia_rs_modeset_bridge || true
fi

echo "== verify =="
loaded=$(modinfo -n nvidia_rs)
built_src=$(modinfo -F srcversion kernel-open/nvidia_rs.ko)
loaded_src=$(cat /sys/module/nvidia_rs/srcversion 2>/dev/null || true)
echo "module file: $loaded"
echo "built srcversion: $built_src, loaded: $loaded_src"
[ -n "$loaded_src" ] && [ "$built_src" = "$loaded_src" ] || {
  echo "ABORT: loaded nvidia_rs srcversion differs from freshly built module" >&2
  exit 1
}
echo "nvdriver installed and verified."
