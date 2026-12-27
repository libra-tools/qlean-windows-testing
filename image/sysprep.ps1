$ErrorActionPreference = 'Continue'
Start-Transcript -Path 'C:\sysprep.log' -Append
# Leave no build or deployment state behind: qlean installs per-VM keys on first boot.
Remove-Item C:\ProgramData\qlean\deployed -Force -ErrorAction SilentlyContinue
Remove-Item C:\ProgramData\ssh\administrators_authorized_keys -Force -ErrorAction SilentlyContinue
Remove-Item C:\build.log, C:\build.done, C:\fixappx.log -Force -ErrorAction SilentlyContinue
Remove-Item C:\installers -Recurse -Force -ErrorAction SilentlyContinue
Get-AppxPackage -AllUsers Microsoft.Winget.Source*, Microsoft.Windows.Source* -ErrorAction SilentlyContinue | ForEach-Object { Remove-AppxPackage -Package $_.PackageFullName -AllUsers -ErrorAction SilentlyContinue }
Get-NetAdapter | Where-Object InterfaceDescription -like '*VirtIO*' | ForEach-Object {
    netsh interface ipv4 set address name="$($_.Name)" source=dhcp | Out-Null
    netsh interface ipv4 set dnsservers name="$($_.Name)" source=dhcp | Out-Null
}
Set-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' AutoAdminLogon '0'
Remove-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' DefaultPassword -ErrorAction SilentlyContinue
powercfg /h off
powercfg /change standby-timeout-ac 0
powercfg /change monitor-timeout-ac 0
"--- appx installed for a user but not provisioned (must be empty for sysprep) ---"
$prov = (Get-AppxProvisionedPackage -Online).DisplayName
Get-AppxPackage -AllUsers | Where-Object { $_.PackageUserInformation -match 'Installed' -and $prov -notcontains $_.Name } | Select-Object Name, Version | Format-Table -AutoSize | Out-String
"--- sysprep ---"
$p = Start-Process C:\Windows\System32\Sysprep\sysprep.exe -ArgumentList '/generalize /oobe /shutdown' -Wait -PassThru
"sysprep exit code: $($p.ExitCode)"
Get-Content C:\Windows\System32\Sysprep\Panther\setupact.log -Tail 5 | Out-String
Stop-Transcript
