#!/bin/bash
# Present nvdriver's misc device nodes under the names unmodified libcuda/NVML
# expect (/dev/nvidiactl, /dev/nvidiaN, /dev/nvidia-uvm, /dev/char/195:*), with
# readable /sys/module/{nvidia,nvidia_uvm}/initstate and a masked nvidia-modprobe.
# Idempotent; re-run after every module reload.
set -u
# Take the GPU back if the stock module grabbed it first (udev loads nvidia-drm
# and nvidia as a dependency before systemd-modules-load runs nvidia_rs).
if [ "$(basename "$(readlink -f /sys/bus/pci/devices/0000:01:00.0/driver 2>/dev/null)")" != "nvidia_rs" ]; then
  umount -R /sys/module 2>/dev/null || true
  for m in nvidia_drm nvidia_modeset nvidia; do modprobe -r "$m" 2>/dev/null || true; done
  modprobe -r nvidia_rs 2>/dev/null || true
  modprobe nvidia_rs
  echo 0000:01:00.0 > /sys/bus/pci/drivers/nvidia_rs/bind 2>/dev/null || true
fi
CTL=/dev/nvidia-rs-rmapi-ctl
UVM=/dev/nvidia-rs-uvm
for _ in $(seq 1 100); do [ -e "$CTL" ] && break; sleep 0.1; done
[ -e "$CTL" ] || { echo "nvidia-rs-rmapi-ctl absent" >&2; exit 0; }

chmod 0666 "$CTL" 2>/dev/null || true
[ -e "$UVM" ] && chmod 0666 "$UVM"
ln -sfn nvidia-rs-rmapi-ctl /dev/nvidiactl
[ -e "$UVM" ] && ln -sfn nvidia-rs-uvm /dev/nvidia-uvm

rm -f /dev/nvidia[0-9]* /dev/char/195:[0-9]*
mkdir -p /dev/char
i=0
for n in /dev/nvidia-rs-rmapi-gpu*; do
  [ -e "$n" ] || continue
  chmod 0666 "$n" 2>/dev/null || true
  ln -sfn "$(basename "$n")" "/dev/nvidia$i"
  ln -sfn "../nvidia$i" "/dev/char/195:$i"
  i=$((i+1))
done
ln -sfn ../nvidiactl /dev/char/195:255

# libcuda tests access(/sys/module/{nvidia,nvidia_uvm}/initstate). sysfs cannot
# mkdir, so cover /sys/module with a staged tree. A plain reference bind of the
# real sysfs (sysmodule-orig) lets every run refresh the per-entry binds, whose
# source dentry changes on every module reload.
stage=/run/nvdriver-stage/sysmodule
origroot=/run/nvdriver-stage/sysfs
mkdir -p "$origroot"
mountpoint -q "$origroot" || mount -t sysfs sysfs "$origroot"
orig="$origroot/module"
if [ ! -e /sys/module/.nvdriver-cover ]; then
  mkdir -p "$stage"
  touch "$stage/.nvdriver-cover"
  mount --rbind "$stage" /sys/module
fi
for e in "$orig"/*; do
  b=$(basename "$e")
  case "$b" in nvidia|nvidia_uvm) continue;; esac
  while mountpoint -q "$stage/$b"; do umount "$stage/$b" 2>/dev/null || break; done
  mkdir -p "$stage/$b"
  mount --bind "$e" "$stage/$b" 2>/dev/null || true
done
for m in nvidia nvidia_uvm; do
  mkdir -p "$stage/$m"
  printf 'live\n' > "$stage/$m/initstate"
  chmod 0444 "$stage/$m/initstate"
done

mountpoint -q /usr/bin/nvidia-modprobe || mount --bind /etc/nvdriver/nvidia-modprobe.mask /usr/bin/nvidia-modprobe

restorecon -F /dev/nvidia-rs-rmapi-ctl /dev/nvidia-rs-uvm /dev/nvidia-rs-rmapi-gpu* \
  /dev/nvidiactl /dev/nvidia-uvm /dev/nvidia[0-9]* /dev/char/195:* 2>/dev/null || true