# Full test run inside a qlean-managed Windows guest.
#
# Expects C:\work\source.tar.gz (uploaded by the host) containing a Cargo
# workspace with cargo-nextest configuration. Produces in C:\work:
#   nextest.jsonl      libtest-json-plus event stream (machine readable)
#   nextest.log        cargo/nextest stderr incl. the human Summary line
#   test-summary.txt   key=value facts about this run
# Exit code is the cargo-nextest exit code.

$ErrorActionPreference = "Continue"
$work = "C:\work"
$src = Join-Path $work "src"
$home = Join-Path $work "home"

$summary = Join-Path $work "test-summary.txt"
$lines = New-Object System.Collections.Generic.List[string]
function Add-Line([string]$Key, [string]$Value) { $lines.Add("$Key=$Value") }

# rustup lives under the real profile; pin CARGO_HOME/RUSTUP_HOME before the
# tests get an isolated HOME so the toolchain keeps resolving.
if (-not $env:CARGO_HOME) { $env:CARGO_HOME = Join-Path $env:USERPROFILE ".cargo" }
if (-not $env:RUSTUP_HOME) { $env:RUSTUP_HOME = Join-Path $env:USERPROFILE ".rustup" }

New-Item -ItemType Directory -Force -Path $home, "$home\AppData\Local", "$home\AppData\Roaming" | Out-Null
$env:HOME = $home
$env:USERPROFILE = $home
$env:HOMEDRIVE = "C:"
$env:HOMEPATH = $home.Substring(2)
$env:LIBRA_TEST_SCRATCH_DIR = Join-Path $work "scratch"
New-Item -ItemType Directory -Force -Path $env:LIBRA_TEST_SCRATCH_DIR | Out-Null

Add-Line "started_utc" (Get-Date).ToUniversalTime().ToString("o")
Add-Line "cargo" (& cargo --version 2>&1 | Select-Object -First 1)
Add-Line "cargo_nextest" (& cargo nextest --version 2>&1 | Select-Object -First 1)

if (Test-Path $src) { Remove-Item -Recurse -Force $src -ErrorAction SilentlyContinue }
New-Item -ItemType Directory -Force -Path $src | Out-Null

$sw = [System.Diagnostics.Stopwatch]::StartNew()
& tar -xzf (Join-Path $work "source.tar.gz") -C $src --no-same-owner 2> (Join-Path $work "untar.log")
$untarExit = $LASTEXITCODE
Add-Line "untar_exit" $untarExit
if (-not (Test-Path (Join-Path $src "Cargo.toml"))) {
    Add-Line "status" "source-missing"
    Set-Content -Path $summary -Value $lines -Encoding ASCII
    Write-Output "source archive did not unpack to a Cargo workspace; see untar.log"
    exit 2
}

Set-Location $src
Write-Output "running cargo nextest in $src (this can take hours on a cold cargo cache)"

# cmd.exe does the redirection so native stderr is not re-wrapped by PowerShell.
$jsonl = Join-Path $work "nextest.jsonl"
$log = Join-Path $work "nextest.log"
& cmd.exe /c "cargo nextest run --all --no-fail-fast --retries 2 --message-format libtest-json-plus 1> `"$jsonl`" 2> `"$log`""
$testExit = $LASTEXITCODE
$sw.Stop()

Add-Line "nextest_exit" $testExit
Add-Line "duration_seconds" [math]::Round($sw.Elapsed.TotalSeconds)
Add-Line "finished_utc" (Get-Date).ToUniversalTime().ToString("o")
$summaryLine = Select-String -Path $log -Pattern "Summary \[" | Select-Object -Last 1
if ($summaryLine) { Add-Line "nextest_summary" $summaryLine.Line.Trim() }
Add-Line "status" ($(if ($testExit -eq 0) { "passed" } else { "failed" }))
Set-Content -Path $summary -Value $lines -Encoding ASCII
$lines | ForEach-Object { Write-Output $_ }
exit $testExit
