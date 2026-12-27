$ErrorActionPreference = 'Stop'
$log = 'C:\build.log'
Start-Transcript -Path $log -Append

# The build media carries the scripts, the build key and the two virtio driver
# directories, so one data CD-ROM is enough. Find it by volume label first; Windows
# may report an empty VolumeName right after a disc change, so fall back to probing
# the usual drive letters for a file the media is known to contain.
function Find-Media {
    $candidates = @()
    $vol = Get-CimInstance Win32_CDROMDrive | Where-Object { $_.VolumeName -eq 'QLEANBUILD' } | Select-Object -First 1
    if ($vol) { $candidates += ($vol.DriveLetter + ':\') }
    $candidates += 'D:\', 'E:\', 'F:\', 'G:\'
    foreach ($c in $candidates) {
        if (Test-Path (Join-Path $c 'setup.ps1')) { return $c }
    }
    throw 'build media (volume label QLEANBUILD) not found'
}
$media  = Find-Media
$virtio = Join-Path $media 'virtio'
Write-Output "media=$media"

# --- virtio drivers for the devices qlean attaches (virtio-blk disk, virtio-net NIC) ---
pnputil /add-driver "$virtio\viostor\w11\amd64\*.inf" /install | Out-Null
pnputil /add-driver "$virtio\NetKVM\w11\amd64\*.inf"  /install | Out-Null
Get-NetAdapter | Where-Object InterfaceDescription -like '*VirtIO*' | ForEach-Object {
    # qlean only dials addresses from the libvirt DHCP lease table: keep the adapter on DHCP.
    netsh interface ipv4 set address name="$($_.Name)" source=dhcp | Out-Null
    netsh interface ipv4 set dnsservers name="$($_.Name)" source=dhcp | Out-Null
}

# --- OpenSSH Server (inbox capability; config lives in C:\ProgramData\ssh) ---
Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0 | Out-Null
New-Item -Path 'HKLM:\SOFTWARE\OpenSSH' -Force | Out-Null
New-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell -Value 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' -PropertyType String -Force | Out-Null
# On current Windows 11 builds Add-WindowsCapability does not create sshd_config
# until the service first starts; write the whole file so the step cannot fail on
# a missing default. firstboot.ps1 rewrites the same file on every first boot.
$sshd = 'C:\ProgramData\ssh\sshd_config'
@'
Port 22
ListenAddress 0.0.0.0
HostKey __PROGRAMDATA__/ssh/ssh_host_ed25519_key
PubkeyAuthentication yes
PasswordAuthentication no
AuthorizedKeysFile .ssh/authorized_keys
Subsystem sftp sftp-server.exe
Match Group administrators
  AuthorizedKeysFile __PROGRAMDATA__/ssh/administrators_authorized_keys
'@ | Set-Content $sshd -Encoding ASCII
# Build-time access for the operator (removed again before sysprep).
$adminKeys = 'C:\ProgramData\ssh\administrators_authorized_keys'
Copy-Item (Join-Path $media 'build_authorized_keys') $adminKeys -Force
icacls.exe $adminKeys /inheritance:r /remove:g qlean /grant:r 'Administrators:F' 'SYSTEM:F' | Out-Null
Set-Service sshd -StartupType Automatic
Start-Service sshd
# The capability's rule is Private-profile only; build (slirp) and qlean (NAT) networks
# are "Unidentified"/Public, so the rule must cover every profile.
if (-not (Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -DisplayName 'OpenSSH Server (sshd)' -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 -Profile Any | Out-Null
} else {
    Set-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -Profile Any -Enabled True
}

# --- toolchain for `run` ---
# Everything is installed from the vendors' own silent installers, not winget:
# running winget as the first user makes the Store update App Installer and
# register the per-user Microsoft.Winget.Source package, and sysprep then refuses
# to generalize ("installed for a user, but not provisioned for all users").
$dl = 'C:\installers'
New-Item -ItemType Directory -Force -Path $dl | Out-Null
function Get-File([string]$Url, [string]$Name) {
    if (-not (Test-Path (Join-Path $dl $Name))) {
        Invoke-WebRequest -UseBasicParsing $Url -OutFile (Join-Path $dl $Name)
    }
    return (Join-Path $dl $Name)
}
# Visual Studio Build Tools with the C++ workload (includes the Windows SDK).
$vs = Get-File 'https://aka.ms/vs/17/release/vs_BuildTools.exe' 'vs_BuildTools.exe'
& $vs --quiet --wait --norestart --nocache --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended | Out-Null
if ($LASTEXITCODE -notin 0, 3010) { throw "VS Build Tools installer exit code $LASTEXITCODE" }
Write-Output 'installed Microsoft.VisualStudio.2022.BuildTools'
# Rust (rustup installs the stable MSVC toolchain and adds %USERPROFILE%\.cargo\bin to the user PATH).
$rustup = Get-File 'https://win.rustup.rs/x86_64' 'rustup-init.exe'
& $rustup -y --default-toolchain stable --profile minimal | Out-Null
if ($LASTEXITCODE -ne 0) { throw "rustup-init exit code $LASTEXITCODE" }
Write-Output 'installed Rustlang.Rustup'
# Git for Windows (adds itself to the system PATH).
$git = Get-File 'https://github.com/git-for-windows/git/releases/download/v2.56.1.windows.2/Git-2.56.1.2-64-bit.exe' 'Git.exe'
& $git /VERYSILENT /NORESTART /NOCANCEL /SP- | Out-Null
if ($LASTEXITCODE -ne 0) { throw "Git installer exit code $LASTEXITCODE" }
Write-Output 'installed Git.Git'
# Prebuilt cargo-nextest, pinned to the version the test script expects.
$nextest = 'C:\cargo-nextest'
New-Item -ItemType Directory -Force -Path "$nextest\bin" | Out-Null
$zip = Get-File 'https://github.com/nextest-rs/nextest/releases/download/cargo-nextest-0.9.143/cargo-nextest-0.9.143-x86_64-pc-windows-msvc.zip' 'nextest.zip'
Expand-Archive -Path $zip -DestinationPath $nextest -Force
Copy-Item "$nextest\cargo-nextest.exe" "$nextest\bin\cargo-nextest.exe" -Force
$machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
[Environment]::SetEnvironmentVariable('Path', "$machinePath;$nextest\bin", 'Machine')
Write-Output 'installed cargo-nextest 0.9.143'
Remove-Item $dl -Recurse -Force -ErrorAction SilentlyContinue

# --- first-boot task that consumes qlean's seed medium on every boot ---
New-Item -ItemType Directory -Force -Path 'C:\ProgramData\qlean' | Out-Null
Copy-Item (Join-Path $media 'firstboot.ps1') 'C:\ProgramData\qlean\firstboot.ps1' -Force
$action  = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '-NoProfile -ExecutionPolicy Bypass -File C:\ProgramData\qlean\firstboot.ps1'
$trigger = New-ScheduledTaskTrigger -AtStartup
$trigger.Delay = 'PT5S'
Register-ScheduledTask -TaskName QleanFirstBoot -Action $action -Trigger $trigger -RunLevel Highest -User SYSTEM -Force | Out-Null

Set-Content -Path 'C:\build.done' -Value (Get-Date -Format o)
Stop-Transcript
