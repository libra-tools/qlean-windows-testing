#!/bin/bash
# Build VM: same device model qlean uses (q35, OVMF, TPM 2.0, virtio-blk), plus the
# three CD-ROMs Windows Setup needs. Networking is QEMU user-mode so winget works
# during the build; port 2222 on the host forwards to the guest's sshd.
set -euo pipefail
B="$PWD"
cd "$B"
qemu-img create -f qcow2 build/windows11.qcow2 64G >/dev/null
cp /usr/share/edk2/x64/OVMF_VARS.4m.fd build/vars.fd
rm -rf build/tpm && mkdir -p build/tpm
swtpm socket --tpm2 --tpmstate dir=build/tpm --ctrl type=unixio,path=build/swtpm.sock --log file=build/swtpm.log &
sleep 2
exec qemu-system-x86_64 -machine q35,hpet=off -accel kvm -cpu host -m 8192 -smp 8 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/edk2/x64/OVMF_CODE.secboot.4m.fd \
  -drive if=pflash,format=raw,unit=1,file=build/vars.fd \
  -chardev socket,id=chrtpm,path=build/swtpm.sock -tpmdev emulator,id=tpm0,chardev=chrtpm -device tpm-tis,tpmdev=tpm0 \
  -drive file=build/windows11.qcow2,if=virtio,cache=writeback \
  -netdev user,id=n0,hostfwd=tcp:127.0.0.1:2222-:22 -device virtio-net-pci,netdev=n0 \
  -device ahci,id=ahci0 \
  -cdrom win11-eval.iso \
  -drive if=none,id=cd1,media=cdrom,file=build/media.iso -device ide-cd,bus=ahci0.0,drive=cd1 \
  -device virtio-vga -display none -vnc 127.0.0.1:9 \
  -monitor unix:build/monitor.sock,server=on,wait=off -serial file:build/serial.log
