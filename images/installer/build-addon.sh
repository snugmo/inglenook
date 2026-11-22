#!/usr/bin/env bash
# Build the installer UKI addon:
#
#   images/installer/build-addon.sh <out.addon.efi>
#
# The addon has two sections. .cmdline makes the initrd's systemd boot
# inglenook-installer.target (rd.systemd.unit=) instead of initrd.target, so it
# never switches root: the installer is a root shell in the initrd. .initrd is
# a cpio overlay that the kernel unpacks over the boot initrd: the packages
# listed in images/installer/mkosi.conf (minus the files the boot initrd already
# has, see overlay.py; needs the boot initrd from images/build.sh) plus the
# hand-written tree images/installer/rootfs. It is userspace only, so it has no .uname and works with any
# kernel; modules the installer needs beyond the boot initrd's would be a
# separate addon with a .uname. systemd-stub loads addons from
# \loader\addons\ on the partition it booted from. Secure Boot must be off
# (unsigned addon, like the image's UKI).
# Environment: VARIANT (tpm2|no-tpm, default tpm2): written into the overlay
# as /usr/installer/variant, which inglenook-install reads to pick its
# encryption options. The no-tpm image's initrd (which this addon is layered
# over) carries the matching root-unlock drop-in, so the two must agree:
# stick.sh passes the variant it read from the image's label.
#
# The .cmdline also disables gpt-auto (rd.systemd.gpt_auto=0). The installer
# runs in the initrd as a root shell (rd.systemd.unit=), but the initrd's
# gpt-auto generator would still see a previously-installed LUKS root on the
# disk and generate a systemd-cryptsetup@root.service (Before=cryptsetup.
# target), which sits in the dependency chain of inglenook-installer.target
# (Requires=basic.target -> sysinit.target -> Wants=cryptsetup.target). That
# unit tries to unlock the old LUKS root and hangs (its TPM seal belongs to a
# different UKI), so cryptsetup.target never reaches active and the installer
# shells never start. Disabling gpt-auto wholesale also skips its /sysroot
# mount and its early ESP mount (/sysefi/); the installer never uses either
# (it opens its own LUKS volumes and mounts the ESP itself, see inglenook-
# install). The karg only appears on a stick boot (the addon is on the stick's
# FAT32), so an installed system's normal boot keeps gpt-auto on.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
out=${1:?usage: build-addon.sh <out.addon.efi>}
VARIANT=${VARIANT:-tpm2}
[[ $VARIANT == tpm2 || $VARIANT == no-tpm ]] || { echo "VARIANT must be tpm2 or no-tpm (got '$VARIANT')" >&2; exit 1; }
tmp=$(mktemp -d)
# the unpacked boot initrd has read-only directories
trap 'chmod -R u+w "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT

# The packages (mkosi.conf) minus what the boot initrd has, plus rootfs/. The
# boot initrd comes from images/build.sh.
REPO=$(cd "$HERE/../.." && pwd)
INITRD=${INITRD:-$REPO/build/initrd/out/initrd.cpio.zst}
[[ -f $INITRD ]] || { echo "no boot initrd at $INITRD; run images/build.sh first (or set INITRD)" >&2; exit 1; }
mkdir -p "$tmp/initrd"
# Regular files and symlinks are enough to compare against (no device nodes).
(cd "$tmp/initrd" && zstd -dc "$INITRD" | cpio -id --quiet --no-absolute-filenames 'usr/*' 2>/dev/null) || true
# Pin bootc to the version the boot initrd carries. The initrd's copy comes
# from the pre image (images/build.sh), while the fresh dnf resolve in this
# mkosi picks the newest from the repos, so without the pin overlay.py would
# reject the addon: the overlay unpacks over the initrd, and a file present
# in both must be identical. The mkosi cpio has no rpm db (mkosi strips it),
# so the version is read from the build note rpm embeds in the binary.
bootc_ver=$(strings -n 3 "$tmp/initrd/usr/lib/bootc/initramfs-setup" 2>/dev/null \
  | grep -oE '"name":"bootc","version":"[^"]+"' | head -1 \
  | sed -E 's/.*"version":"([^"]+)"/\1/')
[[ -n $bootc_ver ]] || { echo "error: no bootc version note in the initrd's initramfs-setup" >&2; exit 1; }
echo "pinning the overlay's bootc to the initrd's $bootc_ver"
mkosi --directory "$HERE" --force --package "bootc-$bootc_ver" --output-directory "$tmp/mkosi" >"$tmp/mkosi.log" 2>&1 \
  || { cat "$tmp/mkosi.log" >&2; exit 1; }
# Files of the packages in exclude-packages.txt (dependencies the installer never runs).
grep -vE '^(#|$)' "$HERE/exclude-packages.txt" | while read -r pkg; do
  rpm --root "$tmp/mkosi/installer" --dbpath /usr/lib/sysimage/rpm -ql "$pkg" | sed 's#^/##'
done > "$tmp/excluded"
python3 -I "$HERE/overlay.py" "$tmp/mkosi/installer" "$tmp/initrd" "$HERE/rootfs" "$tmp/overlay" "$tmp/excluded"
# The variant marker (a build decision, so written here rather than in rootfs/).
printf '%s\n' "$VARIANT" > "$tmp/overlay/usr/installer/variant"

# Stable order, root ownership regardless of who builds.
[[ -n ${LIST_OVERLAY:-} ]] && (cd "$tmp/overlay" && find . -type f -o -type l | sort) >&2
(cd "$tmp/overlay" && find . -mindepth 1 -print0 | sort -z \
  | cpio --null -o -H newc --reproducible --owner=0:0 --quiet) | zstd -q -19 -o "$tmp/installer.cpio.zst"

mkdir -p "$(dirname "$out")"
ukify build --stub /usr/lib/systemd/boot/efi/addonx64.efi.stub \
  --cmdline 'rd.systemd.unit=inglenook-installer.target rd.systemd.gpt_auto=0' \
  --initrd "$tmp/installer.cpio.zst" --output "$out"
