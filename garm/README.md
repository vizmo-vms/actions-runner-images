# GARM runners on Azure Spot

The GARM scale sets for vizmo-vms boot stock Ubuntu 24.04 on Azure Spot VMs in New Zealand North. There is no custom
image: [`bootstrap.sh`](bootstrap.sh) runs on every VM before GARM installs the runner, and installs what jobs expect:

- The ARC image's tools at the same versions: nvm with Node 24.22.1 and pnpm 11.0.0 (`NVM_DIR=/usr/local/nvm`),
  Temporal CLI, DevSpace, Rancher CLI, kubectl and Docker Compose, plus the build and node-canvas packages
- Docker (Docker Hub pulls go through `mirror.gcr.io`), gh, yq, and the packages jobs used to `apt-get install`
  themselves
- bubblewrap with an AppArmor profile that lets it create user namespaces, so Codex in PR AI Quality (argus,
  platform) can run its sandboxed shell
- `NVM_DIR`, `RUNNER_TOOL_CACHE` and `AGENT_TOOLSDIRECTORY=/opt/hostedtoolcache` in every job's environment, and Node 24
  on `PATH`
- `garm-preempt-watch`, which stops the runner as soon as Azure announces a Spot eviction, so the job fails at once
  instead of after GitHub's 10-minute lost-runner timeout. Callers of
  [`retry-evicted.yml`](../.github/workflows/retry-evicted.yml) then re-run it.

The script logs to `/var/log/runner-bootstrap.log`. If any step fails, the VM powers off without registering, and GARM
replaces it once the bootstrap timeout passes.

## Scale sets

Organization `vizmo-vms`, provider `azure`, runner group `Default`, min idle 0. Labels are set only when a scale set
is created (`garm-cli scaleset update` cannot change them), and a scale set without them never receives a job.

| Name | Labels | Flavor | Max | Disk GB |
| --- | --- | --- | --- | --- |
| `small` | `self-hosted`, `small` | `Standard_F2ams_v6` | 20 | 32 |
| `medium` | `self-hosted`, `medium` | `Standard_F4ams_v6` | 28 | 32 |
| `large` | `self-hosted`, `large` | `Standard_F8ams_v6` | 24 | 32 |
| `release-images` | `self-hosted`, `release-images` | `Standard_F8ams_v6` | 2 | 64 |
| `windows` | `self-hosted`, `windows` | `Standard_F8ams_v6` | 4 | 128 |

`release-images` is `large` with a 64 GB disk. Only the job that builds argus's release images uses it: the CUDA analytics
image does not fit on 32 GB.

Image `Canonical:ubuntu-24_04-lts:server:latest`. Since October 2026 it boots the `7.0.0-*-azure` kernel. (`windows` boots
its own image: see [Windows](#windows).)

MongoDB 8.0 refuses to start on Linux 6.19 and newer ("Linux kernel versions 6.19 and newer has a known
incompatibility", [SERVER-121912](https://jira.mongodb.org/browse/SERVER-121912)), Ubuntu's 7.0 kernels included: they
carry the upstream fix, but the check ignores Ubuntu's patch level
([SERVER-136848](https://jira.mongodb.org/browse/SERVER-136848)). The check only applies while glibc's rseq is off,
which the Percona image sets (`GLIBC_TUNABLES=glibc.pthread.rseq=0`). A job that starts MongoDB 8 sets
`GLIBC_TUNABLES=glibc.pthread.rseq=1` on the mongod container, as platform's dev stack does
([platform#345](https://github.com/vizmo-vms/platform/pull/345)).

If a new image breaks jobs, pin a known-good version (`Canonical:ubuntu-24_04-lts:server:24.04.<version>`). Check it
with `az vm image show --location newzealandnorth --urn <image>` first: some listed versions do not resolve (for
example 24.04.202607280 and 24.04.202610090), and GARM then retries the VM creation without end.

Extra specs (`disk_size_gb` 64 for `release-images`):

```json
{
  "spot": true,
  "storage_account_type": "Premium_LRS",
  "disk_size_gb": 32,
  "allocate_public_ip": false,
  "disable_updates": true,
  "pre_install_scripts": {"bootstrap": "<base64 of bootstrap.sh>"},
  "extra_tags": {"purpose": "github-runner"}
}
```

`disable_updates` stops GARM's cloud-config from upgrading every package on each boot. After changing
`bootstrap.sh`, put the new version into each scale set's extra specs:

```bash
base64 -w0 garm/bootstrap.sh   # macOS: base64 -i garm/bootstrap.sh
```

Existing idle runners keep the old version until they are replaced.

## Windows

The `windows` scale set (`self-hosted`, `windows`) runs Windows Server 2025 on `Standard_F8ams_v6` Spot VMs. GARM's
Azure provider does not run `pre_install_scripts` on Windows, so there is no boot-time setup: the VMs boot a prebuilt
image from an Azure Compute Gallery, and GARM only installs and registers the runner (as the local administrator
`runner`). [`windows/windows.pkr.hcl`](windows/windows.pkr.hcl) builds that image from the latest patched marketplace
image with [`windows/provision.ps1`](windows/provision.ps1), checks it with [`windows/verify.ps1`](windows/verify.ps1),
and publishes a new gallery version. [`windows-image.yml`](../.github/workflows/windows-image.yml) runs it monthly
after Patch Tuesday, on a change under `garm/windows`, or by hand (about 1.5 hours).

The image has PowerShell 7, Git (with Git Bash and GNU tar), Python 3.14, Strawberry Perl, Visual Studio 2022 Build Tools (MSVC x64
and the Windows 11 SDK, with Clang and `LIBCLANG_PATH` for bindgen), the .NET 10 SDK,
rustup (`RUSTUP_HOME`/`CARGO_HOME` under `C:\Rust`; jobs install the
toolchain their `rust-toolchain.toml` pins), and vcpkg at `C:\vcpkg` (`VCPKG_INSTALLATION_ROOT`, as on GitHub's
images) with engage-terminal's FFmpeg ports already built. Defender skips the directories builds write to (the runner
directory, the `runner` profile, `C:\Rust`, `C:\vcpkg`) and automatic Windows updates are off: a VM lives for one job,
and the monthly rebuild brings the patches. Every root certificate Microsoft trusts is in the machine's Root store from the
start, so Python and other tools that read the store verify sites whose root Windows would otherwise fetch on demand.

The Visual Studio Build Tools are licensed like Visual Studio: building our private code with them needs a Visual
Studio licence that covers it (Community only qualifies for small organisations).

`garm-preempt-watch` is Linux-only, so an evicted Windows job fails after GitHub's 10-minute lost-runner timeout with
"lost communication with the server"; [`retry-evicted.yml`](../.github/workflows/retry-evicted.yml) re-runs it.

### Azure resources

The image lives in the existing resource group `rg-runner-images` (New Zealand North), gallery `vizmo_runners`, image
definition `windows-2025-runner`, created once with:

```bash
# Both disk controllers: the image is built on a SCSI size, and the v6 sizes the scale set uses are NVMe-only.
az sig image-definition create --resource-group rg-runner-images --gallery-name vizmo_runners \
  --gallery-image-definition windows-2025-runner --publisher vizmo --offer github-runner --sku windows-2025 \
  --os-type Windows --os-state Generalized --hyper-v-generation V2 \
  --features "DiskControllerTypes=SCSI,NVMe SecurityType=TrustedLaunchSupported IsAcceleratedNetworkSupported=true"
```

The workflow signs in with GitHub's OIDC token as the managed identity `id-runner-image-builder` (repository variables
`AZURE_CLIENT_ID`, `AZURE_TENANT_ID` and `AZURE_SUBSCRIPTION_ID`). It trusts
`repo:vizmo-vms/actions-runner-images:ref:refs/heads/main` and has `Contributor` on `rg-runner-images` only: Packer
creates its build VM, key vault and network there and removes them afterwards. GARM's app (`garm-vizmo`, custom role
`GARM Runner Operator` on the subscription) can already read the gallery to boot the image.

### Scale set

After the first image is published:

```bash
garm-cli scaleset add --org <vizmo-vms org id> --provider-name azure --name windows \
  --image /subscriptions/<subscription>/resourceGroups/rg-runner-images/providers/Microsoft.Compute/galleries/vizmo_runners/images/windows-2025-runner \
  --flavor Standard_F8ams_v6 --os-type windows --os-arch amd64 --labels self-hosted,windows --runner-prefix garm-win \
  --max-runners 4 --min-idle-runners 0 --runner-bootstrap-timeout 30 --runner-group Default --enabled \
  --extra-specs '{"spot": true, "storage_account_type": "Premium_LRS", "disk_size_gb": 128, "allocate_public_ip": false, "extra_tags": {"purpose": "github-runner"}}'
```

The image path has no version, so each VM boots the gallery's latest. `disk_size_gb` must be at least 128, the image's OS disk (GARM's default, 127, fails).
A Windows VM boots and registers in about 5 minutes, hence the longer bootstrap timeout.
