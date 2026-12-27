#!/usr/bin/env bash
# Assemble the QLEANBUILD media from image/ + the two ISOs, then install.
#
#   ./prepare.sh <win11-eval.iso> <virtio-win.iso>
#
# Produces build/media.iso (scripts, virtio drivers, a throwaway build SSH key)
# and prints the command that starts the installer VM. Requires xorriso, qemu-img,
# and the host prerequisites from host-setup.sh.
set -euo pipefail

WIN11=${1:?usage: prepare.sh <win11-eval.iso> <virtio-win.iso>}
VIRTIO=${2:?usage: prepare.sh <win11-eval.iso> <virtio-win.iso>}
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
B="$PWD/build"

command -v xorriso >/dev/null || { echo "install xorriso first" >&2; exit 1; }
[[ -f "$WIN11" && -f "$VIRTIO" ]] || { echo "both ISOs must exist" >&2; exit 1; }

mkdir -p "$B/media"
cp "$HERE/autounattend.xml" "$B/media/"
cp "$HERE/setup.ps1" "$HERE/firstboot.ps1" "$HERE/sysprep.ps1" "$B/media/"
cp "$HERE/partition.txt" "$B/media/"

# A throwaway key pair: setup.ps1 authorizes it for the build only, sysprep.ps1
# removes it again before generalizing. Never reuse this key in a shipped image.
if [[ ! -f "$B/build_key" ]]; then
    ssh-keygen -q -t ed25519 -N "" -f "$B/build_key" -C qlean-build
fi
cp "$B/build_key.pub" "$B/media/build_authorized_keys"

# Only the two drivers qlean needs, from the signed virtio-win ISO. The media CD-ROM
# is also the driver source, so no separate driver disc (and no AHCI boot attempt).
if [[ ! -d "$B/media/virtio/viostor/w11/amd64" ]]; then
    xorriso -osirrox on -indev "$VIRTIO" \
        -extract /viostor "$B/media/virtio/viostor" \
        -extract /NetKVM "$B/media/virtio/NetKVM" 2>/dev/null
    chmod -R u+w "$B/media/virtio"
    rm -rf "$B"/media/virtio/*/{w7,w8,w8.1,xp,2k12,2k12R2,2k16,2k19,2k22}
fi

# The account password (never blank: Windows refuses network logon for blank passwords).
if [[ ! -f "$B/password.txt" ]]; then
    python3 -c 'import secrets; print("Ql" + secrets.token_urlsafe(14) + "!")' > "$B/password.txt"
    chmod 600 "$B/password.txt"
fi
PW=$(<"$B/password.txt")
PW_ESCAPED=${PW//&/&amp;}
PW_ESCAPED=${PW_ESCAPED//</&lt;}
PW_ESCAPED=${PW_ESCAPED//>/&gt;}
sed "s/__PASSWORD__/${PW_ESCAPED}/g" "$HERE/autounattend.xml" > "$B/media/autounattend.xml"
# The specialize/OOBE half is cached into the applied image by the WinPE script.
cp "$B/media/autounattend.xml" "$B/media/unattend.xml"

xorriso -as mkisofs -V QLEANBUILD -J -R -o "$B/media.iso" "$B/media" >/dev/null

# install.sh runs in the working directory: it expects the Windows ISO and the media here.
cp "$HERE/install.sh" "$B/install.sh"
cp "$HERE/sendkey.py" "$B/sendkey.py"
cp "$WIN11" "$B/win11-eval.iso"
chmod +x "$B/install.sh"

cat <<EOF
Media ready. Start the installer VM in this directory:

  nohup build/install.sh > build/qemu.out 2>&1 &

The Windows ISO shows "Press any key to boot from CD or DVD..."; send a few Enters
over the monitor socket during the first 30 seconds:

  python3 build/sendkey.py ret 1 30

Everything afterwards is unattended. Progress:
  ls build/windows11.qcow2                 # disk grows while DISM applies install.wim
  ssh -i build/build_key -p 2222 qlean@127.0.0.1 'Get-Content C:\build.log -Tail 5'
  Test-Path C:\build.done                  # True when setup.ps1 finished
  ssh ... 'powershell -ExecutionPolicy Bypass -File D:\sysprep.ps1'
EOF
