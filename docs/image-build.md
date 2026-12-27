# Building a Windows test image for qlean

How to build the generalized Windows qcow2 that `qlean-windows-testing` boots. The
result satisfies qlean's
[Windows image contract](https://github.com/buck2hub/qlean#windows-guest-prerequisites):
qlean does not build or specialize images itself, it only creates a per-VM overlay,
a TPM, a seed medium and a NAT network entry on every `init`.

You need a Linux x86_64 host with KVM and the packages from `host-setup.sh`
(QEMU, OVMF, `swtpm`, `xorriso`, `libvirt`). Building takes roughly one hour,
most of it unattended.

```
ISO  ──► unattended install ──► drivers, OpenSSH, toolchain ──► first-boot task ──► sysprep ──► windows11-eval.qcow2
          (autounattend.xml)         (setup.ps1)                 (firstboot.ps1)     (/generalize)     + sha256
```

## 1. Download media

| File | Source | Purpose |
|---|---|---|
| Windows 11 Enterprise Evaluation ISO | Microsoft Evaluation Center (90-day evaluation) | guest OS |
| `virtio-win.iso` | https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/ | viostor/vioscsi, NetKVM, vioserial, qxl-wddm drivers |

Windows 11 requires UEFI + Secure Boot, TPM 2.0, 4 GiB RAM and a 64 GiB disk; give the
build VM 8 GiB RAM, 8 vCPU and a 64 GiB qcow2 so the final image has free space for a
cargo target directory.

> Evaluation media may not be redistributed. Keep the image on the build host or in
> private storage; this repository never ships one (`.gitignore` excludes `*.qcow2`).

## 2. Unattended install (`autounattend.xml`)

Create a flat directory with the answer file; QEMU exposes it to Windows Setup as a
floppy or CD-ROM, which Setup picks up automatically.

`build/autounattend.xml`:

```xml
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend">
  <settings pass="windowsPE">
    <component name="Microsoft-Windows-International-Core-WinPE" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <SetupUILanguage><UILanguage>en-US</UILanguage></SetupUILanguage>
      <InputLocale>0409:00000409</InputLocale>
      <SystemLocale>en-US</SystemLocale>
      <UILanguage>en-US</UILanguage>
      <UserLocale>en-US</UserLocale>
    </component>
    <component name="Microsoft-Windows-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <DiskConfiguration>
        <Disk wcm:action="add" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
          <DiskID>0</DiskID>
          <WillWipeDisk>true</WillWipeDisk>
          <CreatePartitions>
            <CreatePartition wcm:action="add"><Order>1</Order><Type>EFI</Type><Size>300</Size></CreatePartition>
            <CreatePartition wcm:action="add"><Order>2</Order><Type>Primary</Type><Size>500</Size></CreatePartition>
            <CreatePartition wcm:action="add"><Order>3</Order><Type>Primary</Type><Extend>true</Extend></CreatePartition>
          </CreatePartitions>
          <ModifyPartitions>
            <ModifyPartition wcm:action="add"><Order>1</Order><PartitionID>1</PartitionID><Format>FAT32</Format><Label>System</Label></ModifyPartition>
            <ModifyPartition wcm:action="add"><Order>2</Order><PartitionID>2</PartitionID><Format>NTFS</Format><Label>Recovery</Label><TypeID>de94bba4-06d1-4d40-a16a-bfd50179d6ac</TypeID></ModifyPartition>
            <ModifyPartition wcm:action="add"><Order>3</Order><PartitionID>3</PartitionID><Format>NTFS</Format><Label>Windows</Label><Letter>C</Letter></ModifyPartition>
          </ModifyPartitions>
        </Disk>
      </DiskConfiguration>
      <ImageInstall>
        <OSImage>
          <InstallTo><DiskID>0</DiskID><PartitionID>3</PartitionID></InstallTo>
          <InstallToAvailablePartition>false</InstallToAvailablePartition>
        </OSImage>
      </ImageInstall>
      <UserData>
        <!-- The generic evaluation key shown on the Evaluation Center download page. -->
        <Key>EVALUATION-KEY-FROM-DOWNLOAD-PAGE</Key>
        <AcceptEula>true</AcceptEula>
        <FullName>qlean</FullName>
        <Organization>qlean</Organization>
      </UserData>
      <DriverPaths>
        <PathAndCredentials wcm:action="add" key="1" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
          <!-- virtio-win CD-ROM drive letter inside WinPE; adjust if Setup assigns another. -->
          <Path>E:\viostor\w11\amd64</Path>
        </PathAndCredentials>
      </DriverPaths>
    </component>
  </settings>

  <settings pass="specialize">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <ComputerName>QLEANWIN</ComputerName>
      <TimeZone>UTC</TimeZone>
    </component>
  </settings>

  <settings pass="oobeSystem">
    <component name="Microsoft-Windows-International-Core" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <InputLocale>0409:00000409</InputLocale><SystemLocale>en-US</SystemLocale>
      <UILanguage>en-US</UILanguage><UserLocale>en-US</UserLocale>
    </component>
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <OOBE>
        <HideEULAPage>true</HideEULAPage>
        <HideLocalAccountScreen>true</HideLocalAccountScreen>
        <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
        <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
        <ProtectYourPC>3</ProtectYourPC>
        <SkipMachineOOBE>true</SkipMachineOOBE>
        <SkipUserOOBE>true</SkipUserOOBE>
      </OOBE>
      <UserAccounts>
        <LocalAccounts>
          <!-- qlean never uses the password, but it must not be blank: Windows refuses
               network logon for blank-password accounts, which breaks public-key SSH. -->
          <LocalAccount wcm:action="add" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
            <Name>qlean</Name><Group>Administrators</Group><DisplayName>qlean</DisplayName>
            <Password><Value>PASSWORD-PLACEHOLDER</Value><PlainText>true</PlainText></Password>
          </LocalAccount>
        </LocalAccounts>
      </UserAccounts>
      <AutoLogon>
        <Enabled>true</Enabled><LogonCount>1</LogonCount><Username>qlean</Username>
        <Password><Value>PASSWORD-PLACEHOLDER</Value><PlainText>true</PlainText></Password>
      </AutoLogon>
      <FirstLogonCommands>
        <SynchronousCommand wcm:action="add" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
          <Order>1</Order>
          <!-- setup.ps1 is shipped next to this answer file on the same CD-ROM. -->
          <CommandLine>powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell -ArgumentList '-NoProfile -ExecutionPolicy Bypass -File D:\setup.ps1' -Wait"</CommandLine>
        </SynchronousCommand>
      </FirstLogonCommands>
    </component>
  </settings>
</unattend>
```

Replace both placeholders before use. `D:` is assumed to be the media CD-ROM; check the
letter in WinPE (`Get-Volume`) if Setup does not find `setup.ps1`.

Build the media ISO (label matters: Setup scans every removable drive for `autounattend.xml`):

```bash
mkdir -p build/media && cp build/autounattend.xml build/setup.ps1 build/firstboot.ps1 build/media/
xorriso -as mkisofs -V QLEANBUILD -J -R -o build/media.iso build/media
```

## 3. First-logon provisioning (`setup.ps1`)

Runs once as the auto-logged-on `qlean` administrator. It installs the virtio drivers
for the devices qlean attaches (virtio-blk disk, virtio-net NIC), OpenSSH Server, the
toolchain the test run needs, and registers the first-boot task.

```powershell
$ErrorActionPreference = 'Stop'
$log = 'C:\build.log'
Start-Transcript -Path $log -Append

# --- virtio drivers for the running devices (media CD-ROM is D:, virtio ISO is E:) ---
$viostor = 'E:\viostor\w11\amd64'
if (Test-Path $viostor) { pnputil /add-driver "$viostor\*.inf" /install | Out-Null }
$netkvm  = 'E:\NetKVM\w11\amd64'
if (Test-Path $netkvm)  { pnputil /add-driver "$netkvm\*.inf" /install | Out-Null }
Get-NetAdapter | Where-Object InterfaceDescription -like '*VirtIO*' | ForEach-Object {
    # qlean only dials addresses from the libvirt DHCP lease table: the adapter must stay on DHCP.
    netsh interface ipv4 set address name="$($_.Name)" source=dhcp | Out-Null
    netsh interface ipv4 set dnsservers name="$($_.Name)" source=dhcp | Out-Null
}

# --- OpenSSH Server (inbox capability; config lives in C:\ProgramData\ssh) ---
Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0 | Out-Null
New-Item -Path 'HKLM:\SOFTWARE\OpenSSH' -Force | Out-Null
New-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell -Value 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' -PropertyType String -Force | Out-Null
Set-Service sshd -StartupType Automatic
# PasswordAuthentication must stay off: qlean authenticates with public keys only.
$sshd = 'C:\ProgramData\ssh\sshd_config'
(Get-Content $sshd) -replace '^#?PasswordAuthentication .*', 'PasswordAuthentication no' | Set-Content $sshd -Encoding ASCII

# --- toolchain for `run` (winget ships with Windows 11) ---
winget install --silent --accept-package-agreements --accept-source-agreements Microsoft.VisualStudio.2022.BuildTools --override '--wait --passive --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended'
winget install --silent --accept-package-agreements --accept-source-agreements Rustlang.Rustup
winget install --silent --accept-package-agreements --accept-source-agreements Git.Git
$env:PATH = "$env:USERPROFILE\.cargo\bin;$env:PATH"
cargo install --locked cargo-nextest --version 0.9.143

# --- first-boot task that consumes qlean's seed medium on every boot ---
New-Item -ItemType Directory -Force -Path 'C:\ProgramData\qlean' | Out-Null
Copy-Item D:\firstboot.ps1 'C:\ProgramData\qlean\firstboot.ps1' -Force
$action  = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '-NoProfile -ExecutionPolicy Bypass -File C:\ProgramData\qlean\firstboot.ps1'
$trigger = New-ScheduledTaskTrigger -AtStartup
$trigger.Delay = 'PT5S'
Register-ScheduledTask -TaskName QleanFirstBoot -Action $action -Trigger $trigger -RunLevel Highest -User SYSTEM -Force | Out-Null

Stop-Transcript
```

Notes on the pieces that bit the first image:

* **The NIC stays on DHCP.** Do not assign a static address anywhere. qlean creates a
  libvirt NAT network (`192.168.221.0/24`) and only ever dials addresses from its DHCP
  lease table; a guest with a static `192.168.221.100` is reachable by ping but never
  by qlean.
* **Never remove a live DHCP address to "switch" to DHCP.** `Remove-NetIPAddress`
  followed by `Set-NetIPInterface -Dhcp Enabled` leaves Windows in APIPA
  (`169.254.x.x`) with no further DHCP attempts, even after a reboot. Use
  `netsh ... source=dhcp`, and only when DHCP is not already on.
* **The `qlean` password must be non-blank** (blank passwords are refused for network
  logon) and `PasswordAuthentication` must be `no`.

## 4. The first-boot task (`firstboot.ps1`)

qlean attaches a seed ISO labelled `QLEANSEED` on every first boot. The task installs
the public key and host key it carries, rewrites `sshd_config`, restarts `sshd`, and
writes the marker file that tells qlean deployment is complete. It must be safe to run
on every boot (it exits immediately once the marker exists).

```powershell
$ErrorActionPreference = 'Stop'
$log = 'C:\ProgramData\qlean\firstboot.log'
function Log($m) { Add-Content -Path $log -Value "$(Get-Date -Format o) $m" }
try {
    $markerDefault = 'C:\ProgramData\qlean\deployed'
    if (Test-Path $markerDefault) { exit 0 }
    Log 'firstboot starting'

    # Keep the VirtIO adapter on DHCP (see setup.ps1); only act when it is not.
    $adapter = Get-NetAdapter | Where-Object { $_.InterfaceDescription -like '*VirtIO*' } | Select-Object -First 1
    if ($adapter) {
        $ipv4 = Get-NetIPInterface -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
        if ($ipv4 -and $ipv4.Dhcp -ne 'Enabled') {
            netsh interface ipv4 set address name="$($adapter.Name)" source=dhcp | Out-Null
            netsh interface ipv4 set dnsservers name="$($adapter.Name)" source=dhcp | Out-Null
            Log "DHCP enabled on $($adapter.Name)"
        } else {
            Log "DHCP already enabled on $($adapter.Name)"
        }
    } else {
        Log 'no VirtIO adapter found; DHCP configuration skipped'
    }

    $seed = $null
    for ($i = 0; $i -lt 90; $i++) {
        $vol = Get-CimInstance Win32_LogicalDisk | Where-Object { $_.DriveType -eq 5 -and $_.VolumeName -eq 'QLEANSEED' } | Select-Object -First 1
        if ($vol) { $seed = $vol.DeviceID; break }
        Start-Sleep -Seconds 2
    }
    if (-not $seed) { Log 'QLEANSEED volume not found'; exit 1 }
    Log "QLEANSEED at $seed"

    # deploy.json is the machine-readable half of the contract; do not hard-code it.
    $contractPath = Join-Path $seed 'qlean\deploy.json'
    $username = 'qlean'
    $marker = $markerDefault
    if (Test-Path $contractPath) {
        try {
            $contract = Get-Content $contractPath -Raw | ConvertFrom-Json
            if ($contract.username) { $username = $contract.username }
            if ($contract.marker)   { $marker = $contract.marker }
            Log "contract username=$username marker=$marker version=$($contract.version)"
        } catch { Log "deploy.json parse failed: $_" }
    }

    $sshData = 'C:\ProgramData\ssh'
    New-Item -ItemType Directory -Force -Path $sshData | Out-Null
    $adminKeys = Join-Path $sshData 'administrators_authorized_keys'
    Copy-Item (Join-Path $seed 'qlean\authorized_keys') $adminKeys -Force
    & icacls.exe $adminKeys /inheritance:r /remove:g qlean /grant:r 'Administrators:F' 'SYSTEM:F' | Out-Null
    & icacls.exe $adminKeys /setowner 'Administrators' | Out-Null

    $hostKey = Join-Path $sshData 'ssh_host_ed25519_key'
    Copy-Item (Join-Path $seed 'qlean\ssh_host_ed25519_key') $hostKey -Force
    & icacls.exe $hostKey /inheritance:r /remove:g qlean /grant:r 'Administrators:F' 'SYSTEM:F' | Out-Null
    & icacls.exe $hostKey /setowner 'Administrators' | Out-Null
    $keygen = 'C:\Windows\System32\OpenSSH\ssh-keygen.exe'
    if (Test-Path $keygen) { & $keygen -y -f $hostKey | Set-Content -Path "$hostKey.pub" -Encoding ASCII }

    $sshdConfig = @"
Port 22
ListenAddress 0.0.0.0
HostKey C:\ProgramData\ssh\ssh_host_ed25519_key
PubkeyAuthentication yes
PasswordAuthentication no
AuthorizedKeysFile .ssh/authorized_keys
Subsystem sftp C:\Windows\System32\OpenSSH\sftp-server.exe
Match Group administrators
  AuthorizedKeysFile __PROGRAMDATA__/ssh/administrators_authorized_keys
"@
    Set-Content -Path (Join-Path $sshData 'sshd_config') -Value $sshdConfig -Encoding ASCII
    New-Item -Path 'HKLM:\SOFTWARE\OpenSSH' -Force | Out-Null
    New-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell -Value 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' -PropertyType String -Force | Out-Null
    Set-Service -Name sshd -StartupType Automatic
    Restart-Service sshd -Force
    if (-not (Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -DisplayName 'OpenSSH Server (sshd)' -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 | Out-Null
    }
    Log "sshd status: $((Get-Service sshd).Status)"

    $markerDir = Split-Path -Parent $marker
    New-Item -ItemType Directory -Force -Path $markerDir | Out-Null
    Set-Content -Path $marker -Value "deployed $(Get-Date -Format o)" -Encoding ASCII
    Log "marker written: $marker"
} catch {
    Log "ERROR: $_"
    Log $_.ScriptStackTrace
    exit 1
}
```

## 5. Run the installer VM

```bash
qemu-img create -f qcow2 build/windows11.qcow2 64G
cp /usr/share/edk2/x64/OVMF_VARS.4m.fd build/vars.fd
swtpm socket --tpm2 --tpmstate dir=build/tpm --ctrl type=unixio,path=build/swtpm.sock &
qemu-system-x86_64 -machine q35,hpet=off -accel kvm -cpu host -m 8192 -smp 8 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/edk2/x64/OVMF_CODE.4m.fd \
  -drive if=pflash,format=raw,unit=1,file=build/vars.fd \
  -chardev socket,id=chrtpm,path=build/swtpm.sock -tpmdev emulator,id=tpm0,chardev=chrtpm -device tpm-tis,tpmdev=tpm0 \
  -drive file=build/windows11.qcow2,if=virtio,cache=writeback \
  -netdev user,id=n0 -device virtio-net-pci,netdev=n0 \
  -cdrom "$WIN11_ISO" -cdrom build/media.iso -cdrom virtio-win.iso \
  -display gtk -vga virtio
```

Use the same device model qlean will use (q35, OVMF, TPM, virtio-blk, virtio-net) so the
drivers installed during the build cover the devices the image is booted with. The
install, `setup.ps1` and the toolchain downloads run unattended; when the desktop is
idle and `C:\build.log` ends with `Stop-Transcript`, provisioning is done.

## 6. Generalize and shut down

Inside the VM, from an elevated PowerShell:

```powershell
# Leave no deployment state behind: qlean installs per-VM keys on first boot.
Remove-Item C:\ProgramData\qlean\deployed -Force -ErrorAction SilentlyContinue
Remove-Item C:\ProgramData\ssh\administrators_authorized_keys -Force -ErrorAction SilentlyContinue
Remove-Item C:\build.log -Force -ErrorAction SilentlyContinue
# Reset the NIC to DHCP one last time (anything that touched it is persisted in the registry).
Get-NetAdapter | Where-Object InterfaceDescription -like '*VirtIO*' | ForEach-Object {
  netsh interface ipv4 set address name="$($_.Name)" source=dhcp | Out-Null
  netsh interface ipv4 set dnsservers name="$($_.Name)" source=dhcp | Out-Null
}
C:\Windows\System32\Sysprep\sysprep.exe /generalize /oobe /shutdown
```

Do not boot the image directly afterwards: Windows re-specializes on the next boot and
qlean expects to do that itself through `init`. Copy the shut-down disk aside and
record its digest:

```bash
sha256sum build/windows11.qcow2 | tee build/windows11.qcow2.sha256
```

Keep the image **outside** `~/.local/share/qlean/images/`: qlean copies it into that
cache under its digest name and refuses a source that already lives there.

## 7. Verify

```bash
qlean-windows-testing smoke \
  --image ~/images/windows11-eval.qcow2 \
  --digest sha256:<hex from the .sha256 file> \
  --out runs/smoke-$(date +%Y%m%d-%H%M) \
  --require-toolchain
```

Expected on a healthy image: `booted and deployed in 20-60s`, `smoke-summary.txt` lists
`cargo`, `rustc`, `cargo-nextest`, `git`, `msvc` with versions, and `manifest.json`
says `"status": "ok"`. If it fails, the table in the README ("Troubleshooting") maps
the usual errors (host firewall, static IP, APIPA) to their fixes.

## Repairing an existing image

If an image already boots but misbehaves, you do not need to rebuild it:

1. Boot it with a throwaway overlay and your own seed ISO (`qlean/authorized_keys`,
   `qlean/ssh_host_ed25519_key`, `qlean/deploy.json`; label `QLEANSEED`), so the
   first-boot task lets you in.
2. Fix the guest (`C:\ProgramData\qlean\firstboot.ps1`, NIC settings, toolchain).
3. Delete `C:\ProgramData\qlean\deployed` and `C:\ProgramData\ssh\administrators_authorized_keys`
   again, then shut the guest down from inside Windows.
4. `qemu-img commit overlay.img` writes the changes into the base image; recompute the
   digest with `sha256sum`.

Always keep a copy of the base image before committing (`cp --reflink=auto` is instant on
btrfs/XFS) and make the overlay's backing file the exact path you intend to modify.
