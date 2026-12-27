//! qlean-windows-testing: drive a Windows guest under QEMU/KVM through `qlean`.
//!
//! Subcommands:
//! * `doctor`  – check host prerequisites and (optionally) re-verify the image digest.
//! * `smoke`   – boot, deploy, upload, exec, download, shutdown. No project tests.
//! * `run`     – upload a source tree and run the full test script inside the guest.
//!
//! Every guest-facing script ships inside the binary (`include_str!`), so the only
//! external inputs are the Windows image and, for `run`, the source archive.

use std::{
    env, fs,
    path::{Path, PathBuf},
    process::{Command, ExitCode, Output},
    time::{Duration, Instant},
};

use anyhow::{Context, bail};
use qlean::{GuestOs, Image, ImageConfig, Machine, MachineConfig};

const SMOKE_SCRIPT: &str = include_str!("../scripts/smoke.ps1");
const TEST_SCRIPT: &str = include_str!("../scripts/run-tests.ps1");

const REMOTE_WORK_DIR: &str = r"C:\work";
const REMOTE_SMOKE_SCRIPT: &str = r"C:\work\smoke.ps1";
const REMOTE_TEST_SCRIPT: &str = r"C:\work\run-tests.ps1";
const REMOTE_SMOKE_SUMMARY: &str = r"C:\work\smoke-summary.txt";
const REMOTE_SOURCE_TAR: &str = r"C:\work\source.tar.gz";

/// Artifacts pulled back from the guest after `run`.
const RUN_ARTIFACTS: [&str; 3] = [
    r"C:\work\nextest.jsonl",
    r"C:\work\nextest.log",
    r"C:\work\test-summary.txt",
];

/// Tools `smoke --require-toolchain` and `run` need inside the image.
const REQUIRED_GUEST_TOOLS: [&str; 4] = ["cargo", "rustc", "cargo-nextest", "git"];

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    let runtime = match tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    {
        Ok(runtime) => runtime,
        Err(error) => {
            eprintln!("error: failed to start the async runtime: {error}");
            return ExitCode::FAILURE;
        }
    };
    match runtime.block_on(dispatch(args)) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("error: {error:#}");
            ExitCode::FAILURE
        }
    }
}

// ─── CLI parsing ──────────────────────────────────────────────────────────────

/// Minimal `--key value` / `--flag` parser; the last occurrence of a key wins.
#[derive(Debug, Default)]
struct Args {
    values: Vec<(String, String)>,
}

impl Args {
    fn parse(items: &[String]) -> anyhow::Result<Self> {
        let mut values = Vec::new();
        let mut index = 0;
        while index < items.len() {
            let item = &items[index];
            let Some(name) = item.strip_prefix("--") else {
                bail!("unexpected argument `{item}` (expected `--<option> <value>`)");
            };
            index += 1;
            if index < items.len() && !items[index].starts_with("--") {
                values.push((name.to_string(), items[index].clone()));
                index += 1;
            } else {
                values.push((name.to_string(), "true".to_string()));
            }
        }
        Ok(Self { values })
    }

    fn get(&self, name: &str) -> Option<&str> {
        self.values
            .iter()
            .rev()
            .find(|(key, _)| key == name)
            .map(|(_, value)| value.as_str())
    }

    fn flag(&self, name: &str) -> bool {
        self.get(name) == Some("true")
    }

    fn required(&self, name: &str) -> anyhow::Result<&str> {
        self.get(name)
            .with_context(|| format!("`--{name}` is required (see --help)"))
    }

    fn number<T: std::str::FromStr>(&self, name: &str, default: T) -> anyhow::Result<T> {
        match self.get(name) {
            None => Ok(default),
            Some(raw) => raw
                .parse::<T>()
                .map_err(|_| anyhow::anyhow!("`--{name}` must be a number, got `{raw}`")),
        }
    }
}

const USAGE: &str = "qlean-windows-testing <doctor|smoke|run> [options]

  doctor [--image PATH --digest sha256:<hex> --verify-digest]
      Check KVM, QEMU/libvirt tooling, OVMF, TPM, the qlean bridge and (when given)
      the Windows image. --verify-digest recomputes the image SHA-256 (slow).

  smoke --image PATH --digest sha256:<hex> --out DIR [--require-toolchain]
        [--core N --mem MIB --disk GIB --ssh-timeout SECS]
      Boot the image, deploy the qlean seed, upload and run scripts/smoke.ps1,
      download its summary and shut down. Passes when the round trip works.

  run --image PATH --digest sha256:<hex> --out DIR (--source-tar PATH | --source-dir DIR)
        [--exec-timeout SECS] [--core N --mem MIB --disk GIB --ssh-timeout SECS]
      Same as smoke, then unpack the source tree and run scripts/run-tests.ps1.
      Artifacts nextest.jsonl, nextest.log and test-summary.txt land in --out.
      --source-dir tars the directory on the host (excluding target/ and .libra/).

Common options:
  --image         Path to a generalized Windows qcow2 built to the qlean image contract.
  --digest        `sha256:<hex>` of that image; qlean verifies it before booting.
  --out           Host directory for logs, manifest.json and downloaded artifacts.
  --ssh-timeout   First-boot deployment budget in seconds (default 1800).
  --exec-timeout  Wall-clock limit for the guest test script in seconds (default 14400).
";

async fn dispatch(items: Vec<String>) -> anyhow::Result<()> {
    if items.is_empty() || items.iter().any(|a| a == "--help" || a == "-h") {
        print!("{USAGE}");
        return Ok(());
    }
    let command = items[0].clone();
    let args = Args::parse(&items[1..])?;

    match command.as_str() {
        "doctor" => doctor(&args).await,
        "smoke" => {
            let options = MachineOptions::from_args(&args).await?;
            let out_dir = out_dir(&args)?;
            let flow = GuestFlow::Smoke {
                require_toolchain: args.flag("require-toolchain"),
            };
            drive_windows(&options, &out_dir, "smoke", flow).await
        }
        "run" => {
            let options = MachineOptions::from_args(&args).await?;
            let out_dir = out_dir(&args)?;
            let source_tar = prepare_source_tar(&args, &out_dir)?;
            let flow = GuestFlow::Test {
                source_tar,
                exec_timeout: Duration::from_secs(args.number("exec-timeout", 14_400_u64)?),
            };
            drive_windows(&options, &out_dir, "run", flow).await
        }
        other => bail!("unknown command `{other}`\n\n{USAGE}"),
    }
}

// ─── doctor ───────────────────────────────────────────────────────────────────

const HOST_TOOLS: [(&str, &str); 6] = [
    ("qemu-system-x86_64", "runs the Windows guest"),
    ("qemu-img", "creates the per-VM disk overlay"),
    ("swtpm", "per-VM TPM 2.0 device"),
    ("xorriso", "builds the first-boot seed medium"),
    ("virsh", "reads the `qlean` NAT network's DHCP leases"),
    ("sha256sum", "digest verification for --verify-digest"),
];

const OVMF_CANDIDATES: [(&str, [&str; 2]); 2] = [
    (
        "OVMF code",
        [
            "/usr/share/edk2/x64/OVMF_CODE.4m.fd",
            "/usr/share/OVMF/OVMF_CODE_4M.fd",
        ],
    ),
    (
        "OVMF vars",
        [
            "/usr/share/edk2/x64/OVMF_VARS.4m.fd",
            "/usr/share/OVMF/OVMF_VARS_4M.fd",
        ],
    ),
];

async fn doctor(args: &Args) -> anyhow::Result<()> {
    let mut gaps = Vec::new();

    report(
        "KVM (/dev/kvm usable)",
        if qlean::is_kvm_available() {
            None
        } else {
            Some("install qemu-full and make /dev/kvm writable for your user".into())
        },
        &mut gaps,
    );

    for (tool, purpose) in HOST_TOOLS {
        let found = Command::new("sh")
            .arg("-c")
            .arg(format!("command -v {tool} >/dev/null 2>&1"))
            .status()
            .map(|status| status.success())
            .unwrap_or(false);
        report(
            &format!("{tool} ({purpose})"),
            if found {
                None
            } else {
                Some("install the qemu/libvirt/edk2 packages for your distribution".into())
            },
            &mut gaps,
        );
    }

    let bridge_ok = fs::read_to_string("/etc/qemu/bridge.conf")
        .map(|content| content.lines().any(|line| line.trim() == "allow qlbr0"))
        .unwrap_or(false);
    report(
        "/etc/qemu/bridge.conf allows qlbr0",
        if bridge_ok {
            None
        } else {
            Some("run `sudo host-setup.sh --fix`".into())
        },
        &mut gaps,
    );

    let env_ovmf =
        env::var_os("QLEAN_OVMF_CODE").is_some() && env::var_os("QLEAN_OVMF_VARS").is_some();
    for (name, candidates) in OVMF_CANDIDATES {
        let found = candidates.iter().any(|path| Path::new(path).is_file());
        report(
            &format!("{name} firmware"),
            if found || env_ovmf {
                None
            } else {
                Some("install edk2-ovmf / ovmf, or set QLEAN_OVMF_CODE and QLEAN_OVMF_VARS".into())
            },
            &mut gaps,
        );
    }

    // A default-deny host firewall silently breaks DHCP on the `qlean` NAT network:
    // guests boot but never get a lease. Rules need root to inspect, so an active
    // ufw/firewalld is reported with the fix command instead of being verified.
    let firewall_active = |unit: &str| {
        Command::new("systemctl")
            .args(["is-active", "--quiet", unit])
            .status()
            .map(|status| status.success())
            .unwrap_or(false)
    };
    let firewall_fix = if firewall_active("ufw") {
        Some("ufw allow in on qlbr0")
    } else if firewall_active("firewalld") {
        Some(
            "firewall-cmd --permanent --zone=trusted --add-interface=qlbr0 && firewall-cmd --reload",
        )
    } else {
        None
    };
    report(
        "host firewall allows qlbr0 traffic (DHCP to 192.168.221.1)",
        firewall_fix.map(|fix| {
            format!("ufw/firewalld is active; run `sudo {fix}` or `sudo host-setup.sh --fix`")
        }),
        &mut gaps,
    );

    if let Some(image) = args.get("image") {
        let path = Path::new(image);
        if !path.is_file() {
            report(
                "--image",
                Some(format!("{} is not a file", path.display())),
                &mut gaps,
            );
        } else if args.flag("verify-digest") {
            verify_digest(path, args.required("digest")?, &mut gaps);
        } else {
            report("--image present", None, &mut gaps);
        }
    }

    if gaps.is_empty() {
        println!("\ndoctor: all checks passed");
        Ok(())
    } else {
        println!("\ndoctor: {} gap(s) found", gaps.len());
        bail!("host is not ready for qlean Windows guests")
    }
}

fn verify_digest(path: &Path, expected: &str, gaps: &mut Vec<String>) {
    let started = Instant::now();
    println!("verifying {} ...", path.display());
    let output = Command::new("sha256sum").arg(path).output();
    match output {
        Ok(output) if output.status.success() => {
            let stdout = String::from_utf8_lossy(&output.stdout);
            let actual = format!(
                "sha256:{}",
                stdout.split_whitespace().next().unwrap_or_default()
            );
            report(
                &format!("image digest is {expected}"),
                if actual.eq_ignore_ascii_case(expected) {
                    None
                } else {
                    Some(format!("actual digest is {actual}"))
                },
                gaps,
            );
            println!("({:.0}s)", started.elapsed().as_secs_f64());
        }
        Ok(output) => report(
            "sha256sum",
            Some(String::from_utf8_lossy(&output.stderr).trim().to_string()),
            gaps,
        ),
        Err(error) => report("sha256sum", Some(error.to_string()), gaps),
    }
}

fn report(label: &str, problem: Option<String>, gaps: &mut Vec<String>) {
    match problem {
        None => println!("ok       {label}"),
        Some(problem) => {
            println!("MISSING  {label}: {problem}");
            gaps.push(format!("{label}: {problem}"));
        }
    }
}

// ─── machine options and source archive ───────────────────────────────────────

struct MachineOptions {
    image_path: PathBuf,
    digest: String,
    image: Image,
    config: MachineConfig,
}

impl MachineOptions {
    async fn from_args(args: &Args) -> anyhow::Result<Self> {
        let image_path = PathBuf::from(args.required("image")?);
        if !image_path.is_file() {
            bail!("--image {} is not a file", image_path.display());
        }
        let digest = args.required("digest")?.to_string();
        if !(digest.starts_with("sha256:") || digest.starts_with("sha512:")) {
            bail!("--digest must look like `sha256:<hex>`, got `{digest}`");
        }
        let image = Image::new(
            ImageConfig::default()
                .with_guest_os(GuestOs::Windows)
                .with_source(image_path.to_string_lossy().into_owned())
                .with_digest(digest.clone()),
        )
        .await
        .context("failed to register the Windows image with qlean")?;

        let config = MachineConfig::default()
            .with_core(args.number("core", 8_u32)?)
            .with_mem(args.number("mem", 12_288_u32)?)
            .with_disk(args.number("disk", 80_u32)?)
            .with_timeout(args.number("ssh-timeout", 1800_u64)?);
        Ok(Self {
            image_path,
            digest,
            image,
            config,
        })
    }
}

fn out_dir(args: &Args) -> anyhow::Result<PathBuf> {
    let path = PathBuf::from(args.required("out")?);
    fs::create_dir_all(&path)
        .with_context(|| format!("failed to create --out {}", path.display()))?;
    Ok(path)
}

/// Resolves the source archive for `run`, tarring `--source-dir` on the host when asked.
fn prepare_source_tar(args: &Args, out_dir: &Path) -> anyhow::Result<PathBuf> {
    if let Some(tar) = args.get("source-tar") {
        let path = PathBuf::from(tar);
        if !path.is_file() {
            bail!("--source-tar {} is not a file", path.display());
        }
        return Ok(path);
    }
    let Some(dir) = args.get("source-dir") else {
        bail!("`run` needs either --source-tar or --source-dir");
    };
    let source = Path::new(dir);
    if !source.join("Cargo.toml").is_file() {
        bail!(
            "--source-dir {} does not look like a Cargo project (no Cargo.toml)",
            source.display()
        );
    }
    let tar_path = out_dir.join("source.tar.gz");
    let status = Command::new("tar")
        .arg("-czf")
        .arg(&tar_path)
        .args([
            "--exclude=target",
            "--exclude=target-*",
            "--exclude=.libra",
            "--exclude=.git",
            "--exclude=tools",
        ])
        .arg("-C")
        .arg(source)
        .arg(".")
        .status()
        .context("failed to start `tar` to pack the source directory")?;
    if !status.success() {
        bail!(
            "tar exited with {status} while packing {}",
            source.display()
        );
    }
    Ok(tar_path)
}

// ─── guest flow ───────────────────────────────────────────────────────────────

enum GuestFlow {
    Smoke {
        require_toolchain: bool,
    },
    Test {
        source_tar: PathBuf,
        exec_timeout: Duration,
    },
}

/// Boots the guest, runs the flow, then always collects artifacts and shuts down.
///
/// Flow errors are returned only after the download and shutdown steps ran, so a
/// failed test run still leaves its logs and `manifest.json` in `out_dir`.
async fn drive_windows(
    options: &MachineOptions,
    out_dir: &Path,
    label: &str,
    flow: GuestFlow,
) -> anyhow::Result<()> {
    let started = Instant::now();
    let mut vm = Machine::new(&options.image, &options.config)
        .await
        .context("failed to create the Windows machine")?;
    let boot = Instant::now();
    vm.init()
        .await
        .context("failed to boot Windows and deploy the qlean seed")?;
    let boot_secs = boot.elapsed().as_secs_f64();
    println!("[{label}] booted and deployed in {boot_secs:.0}s");

    let mut outcome = run_flow(&mut vm, &flow, out_dir).await;
    let collected = collect_artifacts(&mut vm, out_dir, &flow).await;
    if collected.is_ok()
        && outcome.is_ok()
        && let GuestFlow::Smoke {
            require_toolchain: true,
        } = flow
    {
        outcome = read_summary(out_dir).and_then(|summary| require_toolchain(&summary));
    }
    let shutdown = vm.shutdown().await;

    write_manifest(
        out_dir,
        label,
        options,
        boot_secs,
        started.elapsed(),
        &outcome,
    )?;

    if let Err(download) = collected {
        eprintln!("warning: {download:#}");
    }
    shutdown.context("failed to shut down the Windows VM")?;
    outcome
}

async fn run_flow(vm: &mut Machine, flow: &GuestFlow, out_dir: &Path) -> anyhow::Result<()> {
    vm.exec(format!(
        "New-Item -ItemType Directory -Force -Path {REMOTE_WORK_DIR} | Out-Null"
    ))
    .await
    .context("failed to create C:\\work in the guest")?;

    match flow {
        GuestFlow::Smoke { .. } => {
            vm.write(Path::new(REMOTE_SMOKE_SCRIPT), SMOKE_SCRIPT)
                .await
                .context("failed to upload smoke.ps1")?;
            let output = exec_logged(
                vm,
                "smoke",
                &format!(
                    "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File {REMOTE_SMOKE_SCRIPT}"
                ),
                out_dir,
            )
            .await?;
            if !output.status.success() {
                bail!("smoke.ps1 exited with {:?}", output.status.code());
            }
            Ok(())
        }
        GuestFlow::Test {
            source_tar,
            exec_timeout,
        } => {
            let upload = Instant::now();
            vm.upload(source_tar, Path::new(REMOTE_SOURCE_TAR))
                .await
                .context("failed to upload the source archive")?;
            println!(
                "[run] uploaded {} in {:.0}s",
                source_tar.display(),
                upload.elapsed().as_secs_f64()
            );
            vm.write(Path::new(REMOTE_TEST_SCRIPT), TEST_SCRIPT)
                .await
                .context("failed to upload run-tests.ps1")?;

            let command = format!(
                "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File {REMOTE_TEST_SCRIPT}"
            );
            println!(
                "[run] executing guest test script (limit {}s)",
                exec_timeout.as_secs()
            );
            let output = match tokio::time::timeout(*exec_timeout, vm.exec(&command)).await {
                Ok(output) => output.with_context(|| format!("failed to run `{command}`"))?,
                Err(_) => bail!(
                    "guest test script exceeded --exec-timeout {}s; artifacts are still collected in {}",
                    exec_timeout.as_secs(),
                    out_dir.display()
                ),
            };
            let log = format!(
                "--- stdout ---\n{}\n--- stderr ---\n{}\n--- exit {:?} ---\n",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr),
                output.status.code()
            );
            fs::write(out_dir.join("guest-run.log"), log)
                .context("failed to write guest-run.log")?;
            if !output.status.success() {
                bail!(
                    "guest test script exited with {:?}; see {}",
                    output.status.code(),
                    out_dir.join("guest-run.log").display()
                );
            }
            Ok(())
        }
    }
}

/// Runs `command`, mirroring stdout/stderr into `<name>.stdout.log` / `<name>.stderr.log`.
async fn exec_logged(
    vm: &mut Machine,
    name: &str,
    command: &str,
    out_dir: &Path,
) -> anyhow::Result<Output> {
    let output = vm
        .exec(command)
        .await
        .with_context(|| format!("failed to run `{command}`"))?;
    fs::write(out_dir.join(format!("{name}.stdout.log")), &output.stdout)
        .with_context(|| format!("failed to write {name}.stdout.log"))?;
    fs::write(out_dir.join(format!("{name}.stderr.log")), &output.stderr)
        .with_context(|| format!("failed to write {name}.stderr.log"))?;
    Ok(output)
}

async fn collect_artifacts(
    vm: &mut Machine,
    out_dir: &Path,
    flow: &GuestFlow,
) -> anyhow::Result<()> {
    let remotes: &[&str] = match flow {
        GuestFlow::Smoke { .. } => &[REMOTE_SMOKE_SUMMARY],
        GuestFlow::Test { .. } => &RUN_ARTIFACTS,
    };
    let mut failures = Vec::new();
    for remote in remotes {
        // Guest paths are Windows-style; take the name after the last `/` or `\` so the
        // host-side file is not literally called `C:\work\...` on Linux.
        let local = out_dir.join(
            remote
                .rsplit(['/', '\\'])
                .next()
                .filter(|name| !name.is_empty())
                .unwrap_or("artifact"),
        );
        match vm.download(Path::new(remote), &local).await {
            Ok(()) => println!("[artifacts] {remote} -> {}", local.display()),
            Err(error) => failures.push(format!("{remote}: {error}")),
        }
    }
    if failures.is_empty() {
        Ok(())
    } else {
        bail!("could not download some artifacts: {}", failures.join("; "))
    }
}

fn write_manifest(
    out_dir: &Path,
    label: &str,
    options: &MachineOptions,
    boot_secs: f64,
    total: Duration,
    outcome: &anyhow::Result<()>,
) -> anyhow::Result<()> {
    let status = match outcome {
        Ok(()) => "ok".to_string(),
        Err(error) => format!("{error:#}"),
    };
    let manifest = format!(
        "{{\n  \"command\": {},\n  \"image\": {},\n  \"digest\": {},\n  \"boot_seconds\": {boot_secs:.1},\n  \"total_seconds\": {:.1},\n  \"status\": {}\n}}\n",
        json_string(label),
        json_string(&options.image_path.display().to_string()),
        json_string(&options.digest),
        total.as_secs_f64(),
        json_string(&status),
    );
    fs::write(out_dir.join("manifest.json"), manifest).context("failed to write manifest.json")
}

fn json_string(value: &str) -> String {
    let mut out = String::from("\"");
    for ch in value.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            control if control.is_control() => {
                out.push_str(&format!("\\u{:04x}", control as u32));
            }
            other => out.push(other),
        }
    }
    out.push('"');
    out
}

// ─── smoke summary ────────────────────────────────────────────────────────────

/// Reads `key=value` lines from the downloaded smoke summary.
fn read_summary(out_dir: &Path) -> anyhow::Result<Vec<(String, String)>> {
    let text = fs::read_to_string(out_dir.join("smoke-summary.txt"))
        .context("smoke-summary.txt was not downloaded; the smoke round trip is incomplete")?;
    Ok(text
        .lines()
        .filter_map(|line| line.split_once('='))
        .map(|(key, value)| (key.trim().to_string(), value.trim().to_string()))
        .collect())
}

fn require_toolchain(summary: &[(String, String)]) -> anyhow::Result<()> {
    let missing: Vec<&str> = REQUIRED_GUEST_TOOLS
        .iter()
        .copied()
        .filter(|tool| {
            !summary
                .iter()
                .any(|(key, value)| key == tool && value != "missing")
        })
        .collect();
    if missing.is_empty() {
        Ok(())
    } else {
        bail!(
            "guest toolchain incomplete; missing in the Windows image: {}",
            missing.join(", ")
        )
    }
}
