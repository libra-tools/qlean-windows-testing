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
    # The qlean NAT network is "Unidentified" (Public profile): the rule must cover all profiles.
    if (-not (Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -DisplayName 'OpenSSH Server (sshd)' -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 -Profile Any | Out-Null
    } else {
        Set-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -Profile Any -Enabled True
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
