# qlean-windows-testing

Boot a generalized Windows image on a Linux KVM host with [qlean](https://crates.io/crates/qlean) 0.5, run scripts or a full `cargo nextest` suite inside the guest, and pull the artifacts back to the host.

Use case: reproduce a Rust project's test suite on native Windows (MSVC, PowerShell, Windows paths) from a Linux machine, without a Windows CI runner.

## What runs where

```
Linux host (x86_64, KVM)                          Windows guest (qlean-managed, amd64)
┌──────────────────────────────┐   SSH/SFTP   ┌────────────────────────────────────┐
│ qlean-windows-testing        │─────────────▶│ C:\work\smoke.ps1 / run-tests.ps1  │
│  doctor | smoke | run        │◀─────────────│ C:\work\smoke-summary.txt          │
│  QEMU + OVMF + swtpm + NAT   │              │ C:\work\nextest.jsonl|.log         │
└──────────────────────────────┘              │ C:\work\test-summary.txt           │
        │ out_dir/manifest.json               └────────────────────────────────────┘
```

Windows guests are KVM-only and amd64-only in qlean; macOS hosts (OrbStack) refuse Windows images. The host must be Linux x86_64 with `/dev/kvm`.

## Install

```bash
cargo install --locked --path .
# or build in place:
cargo build --release && ./target/release/qlean-windows-testing --help
```

## Host setup

```bash
./host-setup.sh          # check only
sudo ./host-setup.sh --fix   # Arch or Debian/Ubuntu: packages, cap_net_admin on qemu-bridge-helper, /etc/qemu/bridge.conf, firewall
./target/release/qlean-windows-testing doctor
```

### Host firewall (the silent failure)

Windows guests are reached over libvirt's `qlean` NAT network (`qlbr0`, `192.168.221.0/24`);
the host's dnsmasq answers DHCP on `192.168.221.1`. With a default-deny inbound policy
(`ufw` or `firewalld`) those DHCP requests are dropped: the guest boots to its lock screen,
`ping 192.168.221.1` from inside works (ICMP is allowed), but no lease ever appears and
qlean fails after the whole first-boot budget with
`no DHCP lease for MAC ... on the 'qlean' network`. Both checks report an active firewall
with the fix:

```bash
sudo ufw allow in on qlbr0
# or, with firewalld:
sudo firewall-cmd --permanent --zone=trusted --add-interface=qlbr0 && sudo firewall-cmd --reload
```

## Windows image

qlean does not build Windows images. You need a qcow2 that satisfies the
[Windows image contract](https://github.com/buck2hub/qlean#windows-guest-prerequisites);
[`docs/image-build.md`](docs/image-build.md) walks through building one from the
evaluation ISO (unattended install, virtio drivers, OpenSSH, toolchain, first-boot task,
sysprep). The requirements:

- virtio drivers (`viostor`/`vioscsi`, `NetKVM`, `vioserial`), OpenSSH Server enabled, default shell = PowerShell;
- local account `qlean` (non-blank password, `PasswordAuthentication no`);
- a first-boot scheduled task that finds the volume labelled `QLEANSEED`, installs
  `qlean/authorized_keys`, `qlean/ssh_host_ed25519_key` and an `sshd_config`, writes
  `C:\ProgramData\qlean\deployed`;
- toolchain for the full run: Rust stable, Visual Studio Build Tools (MSVC), Git for Windows, `cargo-nextest`;
- generalized with `sysprep /generalize /oobe /shutdown`.

Record the digest once:

```bash
sha256sum windows11-eval.qcow2     # -> --digest sha256:<hex>
```

## Usage

### Smoke: prove the round trip (no project tests)

```bash
qlean-windows-testing smoke \
  --image ~/images/windows11-eval.qcow2 \
  --digest sha256:<hex> \
  --out runs/smoke-$(date +%Y%m%d-%H%M) \
  --require-toolchain
```

Boots the guest, deploys the qlean seed, uploads and runs `scripts/smoke.ps1`, downloads
`smoke-summary.txt`, writes `manifest.json`, shuts down. Without `--require-toolchain` the
command passes as soon as upload/exec/download work; with it, `cargo`, `rustc`,
`cargo-nextest` and `git` must also be present in the image.

### Run: full test suite inside the guest

```bash
qlean-windows-testing run \
  --image ~/images/windows11-eval.qcow2 \
  --digest sha256:<hex> \
  --source-dir ~/src/my-project \
  --out runs/my-project-$(date +%Y%m%d-%H%M)
```

`--source-dir` tars the project on the host (excluding `target*`, `.libra`, `.git`, `tools`)
and uploads it; `--source-tar` accepts a ready-made `.tar.gz`. In the guest,
`scripts/run-tests.ps1` unpacks to `C:\work\src`, pins `CARGO_HOME`/`RUSTUP_HOME` to the real
profile, isolates `HOME`/`USERPROFILE`/`LIBRA_TEST_SCRATCH_DIR` under `C:\work`, and runs:

```
cargo nextest run --all --no-fail-fast --retries 2 --message-format libtest-json-plus
```

Artifacts in `--out`:

| file | content |
|---|---|
| `manifest.json` | command, image, digest, boot/total seconds, `ok` or the error |
| `nextest.jsonl` | libtest-json-plus event stream (`event: failed` rows are the final failures) |
| `nextest.log` | cargo/nextest stderr including the human `Summary [...]` line |
| `test-summary.txt` | `nextest_exit`, `duration_seconds`, `nextest_summary`, `status` |
| `guest-run.log` | stdout/stderr of the script invocation |
| `source.tar.gz` | the uploaded archive (when `--source-dir` was used) |

The exit code is the guest's nextest exit code. Artifacts are collected before the VM is
destroyed even when the run fails; `--exec-timeout` (default 14400 s) bounds the script.

### Machine sizing

`--core` (8), `--mem` (12288 MiB), `--disk` (80 GiB overlay), `--ssh-timeout` (1800 s first-boot
deployment budget). A sysprep-generalized image spends several minutes in specialize on its
first boot; raise `--ssh-timeout` rather than retrying if the first boot is slow.

## Repository layout

```
Cargo.toml, Cargo.lock, src/main.rs   the driver (anyhow + qlean + tokio only)
scripts/smoke.ps1                     guest probe; embedded into the binary
scripts/run-tests.ps1                 guest test runner; embedded into the binary
host-setup.sh                         host prerequisite check / fix
```

The scripts are embedded with `include_str!`, so the binary is self-contained; edit the
`.ps1` files and rebuild to change guest behaviour.

## Troubleshooting

| symptom | cause | fix |
|---|---|---|
| `no DHCP lease for MAC ... within Ns (leases seen: [])` | host firewall drops DHCP on `qlbr0` (ufw/firewalld default deny) | `sudo ufw allow in on qlbr0` |
| guest answers ping on a fixed address (e.g. `192.168.221.100`) but the lease table stays empty, then `answered SSH with a host key that is not the one Qlean deployed` | the image's first-boot task (`C:\ProgramData\qlean\firstboot.ps1`) assigns a static IP to the VirtIO adapter; qlean only dials addresses from the libvirt lease table | make the task leave the adapter on DHCP: `netsh interface ipv4 set address name="<adapter>" source=dhcp` / `... set dnsservers ... source=dhcp`, and only when `Get-NetIPInterface ... .Dhcp` is not already `Enabled` |
| guest gets a lease (`DHCPACK` in `journalctl`), then drops to `169.254.x.x` and never retries DHCP, even after reboot | the first-boot task removed the live DHCP address (`Remove-NetIPAddress`) and re-enabled the client in the same step; Windows then stays in APIPA | same fix as above: never remove a DHCP-assigned address; switch with `netsh ... source=dhcp` only when DHCP is off |

## Licensing note

Windows evaluation media cannot be redistributed. Build the image yourself per the qlean
contract and keep it on the host or in private storage; this repository ships no image.
