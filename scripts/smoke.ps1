# Smoke probe for a qlean-managed Windows guest.
#
# Writes key=value lines to C:\work\smoke-summary.txt describing the guest and
# the toolchain the full test run depends on. Always exits 0: the host decides
# whether a missing tool is fatal (`smoke --require-toolchain` or `run`).

$ErrorActionPreference = "Continue"
$work = "C:\work"
$summary = Join-Path $work "smoke-summary.txt"
$lines = New-Object System.Collections.Generic.List[string]

function Add-Line([string]$Key, [string]$Value) {
    $lines.Add("$Key=$Value")
}

function Version-Of([string]$Exe, [string[]]$ArgList) {
    $cmd = Get-Command $Exe -ErrorAction SilentlyContinue
    if (-not $cmd) { return "missing" }
    try {
        # Capture everything first: `Select-Object -First 1` inline would stop the
        # pipeline early and kill a still-running native process (exit -1).
        $out = & $cmd.Source @ArgList 2>&1
        $code = $LASTEXITCODE
        if ($code -ne 0) { return "error:$code" }
        $first = @($out)[0]
        return (($first -join " ") -replace "\s+", " ").Trim()
    } catch {
        return "error:$($_.Exception.Message)"
    }
}

$os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
Add-Line "os" ($(if ($os) { "$($os.Caption) $($os.Version)" } else { "unknown" }))
Add-Line "hostname" $env:COMPUTERNAME
Add-Line "username" $env:USERNAME
Add-Line "powershell" $PSVersionTable.PSVersion.ToString()
Add-Line "architecture" $env:PROCESSOR_ARCHITECTURE
Add-Line "cores" $env:NUMBER_OF_PROCESSORS

$mem = (Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).TotalPhysicalMemory
Add-Line "memory_gib" ($(if ($mem) { [math]::Round($mem / 1GB, 1) } else { "unknown" }))
$disk = Get-PSDrive C -ErrorAction SilentlyContinue
Add-Line "cfree_gib" ($(if ($disk) { [math]::Round($disk.Free / 1GB, 1) } else { "unknown" }))

Add-Line "cargo" (Version-Of "cargo" @("--version"))
Add-Line "rustc" (Version-Of "rustc" @("--version"))
Add-Line "cargo-nextest" (Version-Of "cargo-nextest" @("--version"))
Add-Line "rustup" (Version-Of "rustup" @("--version"))
Add-Line "git" (Version-Of "git" @("--version"))
Add-Line "tar" (Version-Of "tar" @("--version"))
Add-Line "python" (Version-Of "python" @("--version"))

# MSVC: locate the Visual C++ build tools through vswhere.
$vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
if (Test-Path $vswhere) {
    $msvc = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationVersion 2>$null
    Add-Line "msvc" ($(if ($msvc) { "Visual C++ build tools $msvc" } else { "missing" }))
} else {
    Add-Line "msvc" "missing"
}

# The full run unpacks the source with tar and needs a writable scratch tree.
try {
    New-Item -ItemType Directory -Force -Path (Join-Path $work "scratch") | Out-Null
    $probe = Join-Path $work "scratch\probe.txt"
    Set-Content -Path $probe -Value "ok"
    Add-Line "workdir_writable" ($(if (Get-Content $probe -ErrorAction SilentlyContinue) { "yes" } else { "no" }))
    Remove-Item $probe -ErrorAction SilentlyContinue
} catch {
    Add-Line "workdir_writable" "no:$($_.Exception.Message)"
}

Set-Content -Path $summary -Value $lines -Encoding ASCII
$lines | ForEach-Object { Write-Output $_ }
exit 0
