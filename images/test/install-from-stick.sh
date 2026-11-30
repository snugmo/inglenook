#!/usr/bin/env bash
# The guided install from the installer stick, end to end in QEMU: build the
# one-partition FAT32 stick (images/installer/stick.sh, with the image as a split
# oci-archive), boot it (USB, under OVMF, with a software TPM and a blank disk),
# run inglenook-install in the initrd's root shell with its questions answered
# through the environment, pull the stick out as soon as it says the stick is
# no longer needed, then boot the installed disk alone and check it.
#
#   images/test/install-from-stick.sh [image-ref]    (default: the newest quay.io/snugmo/inglenook)
#
# Environment: ENCRYPT=tpm2|luks|none (default tpm2: the root is LUKS2 sealed to
# the software TPM; luks: LUKS2 with an empty key, needs the no-tpm image
# variant - the tpm2 installer refuses it; none: plain root; /var is LUKS2 in
# every case - the tpm2 seal when a TPM is attached, an empty key slot when
# not. luks and none boot without a TPM, so the no-tpm case exercises the
# variant's FIDO2/empty-slot root unlock drop-in, docs/encryption.md),
# FIDO2=1 (answer the installer's FIDO2 question with 1; the installer VM has
# no FIDO2 device, so this covers the no-key path: the installer polls briefly,
# warns and continues, and the test checks that no token was enrolled),
# TPM2_PIN=1 (ENCRYPT=tpm2 only: the installer binds the TPM seal to a PIN and
# the installed boot gets the PIN as the cryptsetup.tpm2-pin credential
# (vm.sh's VM_CREDENTIALS), on a forced-measured boot (a real machine's measured
# UKI is what makes cryptsetup read that credential, see the boot phase); the
# test checks the surviving tokens are bound to it),
# RAM (installer VM memory, default 4G), KEY (ssh key to log into
# the installed disk, default build/xfsvar/key; its public half is handed to
# the VM, see vm.sh), STICK_REUSE=1 (keep the stick of the last run), WORK
# (default build/install-from-stick), ROOT_SIZE (default 8G; the rest of the
# disk becomes /var), TARGET_SIZE (default 24G, the target disk; /var doubles
# as the image copy's scratch, so it must fit the image at 1.5x plus 2G, and
# at least 2G), OLD_DATA=0 (a blank target disk; by default it holds an old
# filesystem and partitions, which the install wipes).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
IWORK=${WORK:-$REPO/build/install-from-stick}   # the installer VM; the installed disk is booted from $IWORK-boot
B=$IWORK-boot
export WORK=$IWORK
OVMF=/usr/share/OVMF
ENCRYPT=${ENCRYPT:-tpm2}
[[ $ENCRYPT == tpm2 || $ENCRYPT == luks || $ENCRYPT == none ]] || { echo "ENCRYPT must be tpm2, luks or none (got '$ENCRYPT')" >&2; exit 1; }
[[ ${TPM2_PIN:-0} != 1 || $ENCRYPT == tpm2 ]] || { echo "TPM2_PIN=1 needs ENCRYPT=tpm2 (the PIN protects the TPM seal)" >&2; exit 1; }
TPM2_TESTPIN=test123   # the PIN the test binds (TPM2_PIN=1)
RAM=${RAM:-4G}
KEY=${KEY:-$REPO/build/xfsvar/key}
[[ -f $KEY ]] || { mkdir -p "$(dirname "$KEY")"; ssh-keygen -q -t ed25519 -N '' -C inglenook-test -f "$KEY"; }
ref=${1:-$(podman images --sort created --format '{{.Repository}}:{{.Tag}}' quay.io/snugmo/inglenook | awk 'NR==1')}
mkdir -p "$WORK"
cd "$WORK"

qmp() { printf '{"execute":"qmp_capabilities"}\n%s\n' "$1" | socat - UNIX-CONNECT:qmp.sock; }
run() { "$HERE/serial-run.py" serial.sock "$@"; }   # run <timeout> <command...> in the installer shell
cleanup() {
  if [[ -f qemu.pid ]] && kill -0 "$(cat qemu.pid)" 2>/dev/null; then
    qmp '{"execute":"system_powerdown"}' >/dev/null 2>&1 || true
    for _ in $(seq 20); do kill -0 "$(cat qemu.pid)" 2>/dev/null || break; sleep 1; done
    kill "$(cat qemu.pid)" 2>/dev/null || true
  fi
  WORK=$B "$HERE/vm.sh" stop 2>/dev/null || true
}
trap cleanup EXIT

# --- the stick (stick.sh puts the image on it) ---
if [[ -z ${STICK_REUSE:-} || ! -f stick.img ]]; then
  WORK=$WORK "$REPO/images/installer/stick.sh" "$ref" >/dev/null
fi

# --- the installer VM ---
rm -rf tpm target.img serial.sock qmp.sock tpm.sock qemu.pid phases.txt
truncate -s "${TARGET_SIZE:-24G}" target.img
# Old data to be wiped: a labeled ext4 right where the new ESP will start (1 MiB) and an old
# 'root' partition after it. OLD_DATA=0 for a blank disk.
if [[ ${OLD_DATA:-1} == 1 ]]; then
  printf 'label: gpt\nstart=1MiB, size=1GiB, type=L, name=olddata\nstart=2GiB, size=1GiB, type=L, name=root\n' | sfdisk -q target.img
  mke2fs -q -F -t ext4 -L olddata -E offset=1048576 target.img 1048576
fi
tpm=()
if [[ $ENCRYPT == tpm2 ]]; then
  swtpm=swtpm
  if ! command -v swtpm >/dev/null; then
    swtpm=$REPO/build/swtpm/usr/bin/swtpm
    [[ -x $swtpm ]] || { echo "needs swtpm; run $HERE/tpm-setup.sh" >&2; exit 1; }
    export LD_LIBRARY_PATH=$REPO/build/swtpm/usr/lib64:$REPO/build/swtpm/usr/lib64/swtpm
  fi
  mkdir -p tpm
  "$swtpm" socket --tpm2 --tpmstate dir=tpm --ctrl type=unixio,path=tpm.sock --flags startup-clear --terminate --daemon 2>/dev/null
  for _ in $(seq 20); do [[ -S tpm.sock ]] && break; sleep 0.2; done
  tpm=(-chardev 'socket,id=chrtpm,path=tpm.sock' -tpmdev 'emulator,id=tpm0,chardev=chrtpm' -device 'tpm-tis,tpmdev=tpm0')
fi
cp "$OVMF/OVMF_VARS.fd" vars.fd
qemu-system-x86_64 -accel kvm -machine q35 -cpu host -smp 4 -m "$RAM" -display none -nodefaults -no-reboot "${tpm[@]}" \
  -drive "if=pflash,format=raw,readonly=on,file=$OVMF/OVMF_CODE.fd" -drive "if=pflash,format=raw,file=vars.fd" \
  -device qemu-xhci,id=xhci -drive file=stick.img,format=raw,if=none,id=stick,readonly=on \
  -device usb-storage,bus=xhci.0,drive=stick,id=stickdev,bootindex=0 \
  -drive file=target.img,format=raw,if=virtio,cache=unsafe \
  -serial unix:serial.sock,server,nowait -qmp unix:qmp.sock,server,nowait -daemonize -pidfile qemu.pid

fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

echo "installer VM: waiting for the shell"
run 240 'echo 1 > /proc/sys/kernel/printk; for i in $(seq 60); do blkid -L INGLENOOK && break; sleep 1; done' >/dev/null
# One shell per console: the keyboard console (tty0) always, the serial one
# (ttyS0) when the stick's serial-console addon selects it. Both must be up.
shells_up() { run 20 'a=$(systemctl is-active inglenook-shell); b=$(systemctl is-active inglenook-shell-serial); [ $a = active ] && [ $b = active ] && echo up'; }
shells_up | tail -1 | grep -qx up \
  && ok "the installer has a shell on the keyboard and the serial console" || bad "the installer's per-console shells are not both up"
run 20 "(INSTALL_DISK=/dev/vda INSTALL_ROOT_SIZE=${ROOT_SIZE:-8G} INSTALL_ENCRYPT=$ENCRYPT INSTALL_RECOVERY_KEY=0 INSTALL_USER=alice INSTALL_REALNAME='Alice Example' INSTALL_USER_PASSWORD='correct horse battery' INSTALL_YES=1 INSTALL_NO_REBOOT=1${TPM2_PIN:+ INSTALL_TPM2_PIN=yes INSTALL_TPM2_PIN_VALUE=$TPM2_TESTPIN}${FIDO2:+ INSTALL_FIDO2=1}${INSTALL_DEBUG:+ INSTALL_DEBUG=1} setsid inglenook-install > /tmp/install.log 2>&1 &)" >/dev/null
# The FIDO2 section runs on the console the user is on: the PIN prompt is a
# direct TTY read by cryptenroll, and while the LUKS setup runs the
# ask-password agent is stopped so it cannot swallow the keystrokes - but the
# console shells keep running the whole time, so both are active at all times
# here. The serial command below only needs them up before the long wait.
if [[ ${FIDO2:-0} == 1 ]]; then
  for _ in $(seq 40); do
    out=$(shells_up 2>&1) || true
    grep -qx up <<<"$out" && break
    sleep 1
  done
fi
run 3600 'until grep -q "no longer needed" /tmp/install.log; do sleep 1; if grep -q "^ERROR:" /tmp/install.log; then break; fi; done; grep -c "no longer needed" /tmp/install.log' | tail -1 | grep -q '^1' \
  && ok "the image was extracted from the stick" || bad "the install never got past the image extraction"

echo "pulling the stick (QMP device_del)"
qmp '{"execute":"device_del","arguments":{"id":"stickdev"}}' >/dev/null
sleep 3
n=$(run 30 'udevadm settle; lsblk -dno TRAN | grep -c usb || true' | tail -1)
[[ $n == 0 ]] && ok "the stick is gone from the installer" || bad "the stick is still there ($n)"

run 3600 'until grep -qE "^==> Installation complete[.]|^ERROR:" /tmp/install.log; do sleep 2; done; grep -E "^==>|^ERROR:|^WARNING:|^    record:|Installation complete[.]" /tmp/install.log' | tee phases.txt
grep -q "^==> Installation complete[.]" phases.txt && ok "inglenook-install finished without the stick" || { bad "the install did not finish"; run 30 'tail -40 /tmp/install.log' ; }
# the FIDO2 section may have stopped the ask-password agent (it restores it
# on its way out); the shells must have stayed up and must still be up.
shells_up | tail -1 | grep -qx up \
  && ok "the console shells are still up after the FIDO2 section" || bad "a console shell went down during the FIDO2 section"
# (ACPI powerdown does nothing here: the initrd has no logind to handle the button)
run 20 '(setsid systemctl poweroff >/dev/null 2>&1 &)' >/dev/null || true
for _ in $(seq 120); do kill -0 "$(cat qemu.pid)" 2>/dev/null || break; sleep 1; done
if kill -0 "$(cat qemu.pid)" 2>/dev/null; then
  bad "the installer VM did not power off"
  # what was the console last saying? (the socket serves one client at a time)
  socat /dev/null UNIX-CONNECT:serial.sock -t 2 2>/dev/null | tail -c 2000 | cat -v
  echo
fi
[[ $fail == 0 ]] || exit 1

# --- the installed disk, alone ---
vm=$HERE/vm.sh
export WORK=$B
if [[ $ENCRYPT == tpm2 ]]; then
  export TPM=1
else
  export TPM=0
fi
rm -rf "$B"; mkdir -p "$B"
mv "$IWORK/target.img" "$B/target.img"
[[ $ENCRYPT == tpm2 ]] && cp -r "$IWORK/tpm" "$B/tpm"
cp "$KEY" "$B/key"; ssh-keygen -y -f "$B/key" > "$B/key.pub"; chmod 600 "$B/key"
# The first user was created at install time (the signed record on /var), so the homed
# wizard auto-skips on this first boot (its ExecCondition): a plain boot, with
# systemd.firstboot=no (the disk-encryption wizard is a no-op on an installed system).
VM_CMDLINE=
# A PIN-bound volume asks for the PIN at boot; on this unattended boot only the
# credential can answer (the console agent would hang), so the boot reaching
# ssh is itself the check that the PIN path works end to end.
# A real machine boots the measured UKI (sd-stub measures it into PCR 11), so
# efi_measured_os() is true there and the boot takes the explicit TPM2 path
# (gpt-auto-generator adds tpm2-device=auto only when measured; otherwise
# cryptsetup falls back to the generic LUKS2 token scan, which reads a
# different credential, cryptsetup.luks2-pin). The test VM's OVMF has Secure
# Boot off, so sd-stub does not measure; systemd.tpm2_measured_os= is the
# explicit override that forces the measured path the credential speaks.
if [[ ${TPM2_PIN:-0} == 1 ]]; then
  export VM_CREDENTIALS="cryptsetup.tpm2-pin=$TPM2_TESTPIN"
  VM_CMDLINE="$VM_CMDLINE systemd.tpm2_measured_os=1"
fi
export VM_CMDLINE
echo "boot: the installed disk alone"
"$vm" start net
"$vm" wait
check() { # description command expected (as root)
  local got; got=$(SSH_USER=root "$vm" ssh "$2" 2>&1 || true)
  if [[ $got == "$3" ]]; then ok "$1"; else echo "FAIL $1: got '$got', want '$3'"; fail=1; fi
}
check "the old data is gone" 'lsblk -rno LABEL,PARTLABEL /dev/vda | grep -cE "olddata"' 0
check "running from the disk" 'lsblk -srno NAME "$(findmnt -no SOURCE /sysroot)" | grep -cx vda' 1
case "$ENCRYPT" in
  tpm2)
    check "the root is LUKS2" 'cryptsetup status root | sed -n "s/^ *type: *//p"' LUKS2
    # cryptsetup prints the token details to stderr; merge the streams so the
    # token counts do not depend on which side of that boundary the line falls.
    check "the root has one key slot, a TPM2 token" 'cryptsetup luksDump /dev/disk/by-partlabel/root 2>&1 | grep -cE "^  [0-9]+: (luks2|systemd-tpm2)"' 2
    check "the var volume has a TPM2 token" 'cryptsetup luksDump /dev/disk/by-partlabel/var 2>&1 | grep -cE "^  [0-9]+: systemd-tpm2"' 1 ;;
  luks|none)
    [[ $ENCRYPT == luks ]] && {
      check "the root is LUKS2" 'cryptsetup status root | sed -n "s/^ *type: *//p"' LUKS2
      check "the root has one key slot and no tokens (empty key)" 'cryptsetup luksDump /dev/disk/by-partlabel/root 2>&1 | grep -cE "^  [0-9]+: (luks2|systemd-tpm2)"' 1
    }
    # no TPM is attached in this case, so the installer gave /var an empty key slot too
    check "the var volume has one key slot and no tokens (empty key)" 'cryptsetup luksDump /dev/disk/by-partlabel/var 2>&1 | grep -cE "^  [0-9]+: (luks2|systemd-tpm2)"' 1 ;;
esac
if [[ ${FIDO2:-0} == 1 ]]; then
  # The installer VM has no FIDO2 device: the enrolment waited (a short poll
  # under INSTALL_YES=1), warned, and continued without touching the volumes.
  # (phases.txt is local, not on the installed disk: a plain grep, not check.)
  [[ $(grep -c "No FIDO2 key present" phases.txt) == 1 ]] && ok "the installer warned and continued without a FIDO2 key" || bad "no 'No FIDO2 key present' warning in the installer log"
  case "$ENCRYPT" in
    tpm2|luks)
      # cryptsetup prints the token details to stderr; 2>/dev/null would make this
  # check pass even if a token were present.
  check "no FIDO2 token in the root (no key was enrolled)" 'cryptsetup luksDump /dev/disk/by-partlabel/root 2>&1 | grep -c systemd-fido2' 0 ;;
  esac
  check "no FIDO2 token in /var (no key was enrolled)" 'cryptsetup luksDump /dev/disk/by-partlabel/var 2>&1 | grep -c systemd-fido2' 0
fi
if [[ ${TPM2_PIN:-0} == 1 ]]; then
  # The installer re-issued each TPM2 seal bound to the PIN and wiped the
  # PIN-less token (cryptenroll --wipe-slot=tpm2): the tpm2-pin flag of the
  # surviving token says so, and the boot above could only have succeeded with
  # the PIN from the credential.
  check "the root's TPM2 token is bound to a PIN" 'cryptsetup luksDump /dev/disk/by-partlabel/root 2>&1 | grep -c "tpm2-pin: *true"' 1
  check "the var volume's TPM2 token is bound to a PIN" 'cryptsetup luksDump /dev/disk/by-partlabel/var 2>&1 | grep -c "tpm2-pin: *true"' 1
fi
check "/var is the unlocked var volume" 'findmnt -rno SOURCE -t xfs /var' /dev/mapper/var
check "/var is xfs" 'stat -f -c %T /var' xfs
check "bootc knows the registry image" "bootc status --format=json | grep -o '\"image\":\"[^\"]*\"' | head -1" "\"image\":\"$ref\""
# /boot is not a mount point in this layout (no fstab): the boot files live on
# the ESP, and bootc finds the ESP by device scan at install and upgrade time.
# So the file is checked on the ESP itself.
check "fwupd's EFI is on the ESP (copied at install)" 'mkdir -p /run/esp && mount /dev/disk/by-partlabel/ESP /run/esp && cmp -s /usr/libexec/fwupd/efi/fwupdx64.efi /run/esp/EFI/BOOT/fwupdx64.efi && umount /run/esp && echo same' same
# The installer's console question is auto-answered by INSTALL_YES=1, so the
# stick's addon (with its console= cmdline) is on the installed ESP.
check "the serial-console addon is on the installed ESP" 'mkdir -p /run/esp && mount /dev/disk/by-partlabel/ESP /run/esp && grep -qa "console=tty0 console=ttyS0,115200n8" /run/esp/loader/addons/serial-console.addon.efi && umount /run/esp && echo present' present
# /var doubled as the image copy's scratch: the only partitions are ESP, root and var
check "there is exactly one of each partition (ESP, root, var)" 'lsblk -rno PARTLABEL /dev/vda | grep -cE "ESP|root|var"' 3
check "the first user was created" 'homectl list --no-legend | awk "{print \$1}"' alice
check "the user is in wheel and the password works" 'PASSWORD="correct horse battery" homectl with alice -- id alice | grep -o "10(wheel)"' '10(wheel)'
check "getent group wheel lists the user (merged sources)" 'getent group wheel' 'wheel:x:10:alice'
check "the installer left the signed record and the registered key on /var" 'ls /var/lib/systemd/home/ | tr "\n" " "' 'alice.identity alice.public local.private local.public '
check "the user has subordinate ids for rootless podman" 'grep -c "^alice:" /etc/subuid /etc/subgid | tr "\n" " "' '/etc/subuid:1 /etc/subgid:1 '
check "no first-user credential in /etc/credstore (the password was never written)" 'ls /etc/credstore | wc -l' 0
[[ $ENCRYPT != none ]] && check "the home is a plain directory (the root is encrypted)" 'homectl inspect alice | sed -n "s/^ *Storage: //p"' 'directory (no encryption)'
# The forced-measured boot (TPM2_PIN=1) sets up NvPCR indices; swtpm cannot
# create them and answers "Device not a stream" (ENXIO), a code
# systemd-tpm2-setup-early treats as a hard failure (its SuccessExitStatus only
# covers EOPNOTSUPP/ENOBUFS/ENOKEY). A real TPM2 chip creates the indices and
# the unit succeeds, so this is a software-TPM artifact, not an image bug —
# ignore the NvPCR errors and the one unit they fail (docs/encryption.md).
check "no failed units" 'systemctl --failed --no-legend | grep -av systemd-tpm2-setup-early | wc -l' 0
check "no journal errors" 'journalctl -b -p err --no-pager -q | grep -avE "virt/tdx|tpm tpm0: A TPM error \(256\)|NvPCR|systemd-tpm2-setup-early" | cut -c1-200 | head -5' ''
"$vm" new-avc || fail=1
# last: a failed password makes homed ask again, which starts the ask-password agents and logs
# (plymouth is not in the image: 'systemd-ask-password-plymouth.path not loaded', one net_admin denial)
# homectl answers a wrong password with this message and then waits for another try: cap it
check "a wrong password is refused" 'timeout 15 env PASSWORD=wrong homectl --no-ask-password with alice -- true </dev/null 2>&1 | grep -o "Password incorrect"' 'Password incorrect'
exit $fail
