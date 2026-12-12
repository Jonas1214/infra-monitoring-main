# packer-gitlab-runner

Builds a complete GitLab stack as VMware Workstation virtual machines using [Packer](https://www.packer.io/). The pipeline produces five golden images:

| VM | Role |
|---|---|
| `gitlab-server` | GitLab CE instance |
| `gitlab-runner` | Docker-based GitLab Runner (persistent) |
| `gitlab-runner-ephemeral` | Short-lived GitLab Runner clone for lifecycle testing |
| `application-host` | Docker host for deployed applications |
| `monitoring-host` | Monitoring stack (Prometheus / Loki / Grafana / Alertmanager) |

## How it works

The build runs in two sequential stages:

```
iso-autoinstall/          vmx-ansible/
┌─────────────────┐       ┌──────────────────────────┐
│  Ubuntu 24.04   │──────▶│  Ansible provisioning    │
│  autoinstall    │  VMX  │  (common + role-specific) │
│  (base image)   │       │  → final golden image    │
└─────────────────┘       └──────────────────────────┘
```

1. **`iso-autoinstall`** boots Ubuntu 24.04 from ISO via cloud-init/autoinstall and produces a bare base VM (`.vmx`).
2. **`vmx-ansible`** clones the base VM and runs Ansible (`playbook.yml`) to install the role-specific software (GitLab CE, Docker, GitLab Runner, etc.).

---

## Prerequisites

| Tool | version | Notes |
|---|---|---|
| Packer | 1.15.1 |  |
| VMware Workstation Pro | 25H2 | Available via service-catalog |
| Ansible | any recent | Installed automatically **inside the guest** during `vmx-ansible`; not required on the host |

**Windows Firewall:** When running the build for the first time, Windows will prompt to allow the Packer HTTP server through the firewall. Accept it - this is required for the autoinstall seed URL to reach the guest.

---

## Configuration

Sensitive and environment-specific values live in `pkrvars/` files inside each stage directory. Before building, review and update the following in each relevant `.pkrvars.hcl` file:

| Variable | Where | Description |
|---|---|---|
| `build_password` / `ssh_password` | `iso-autoinstall/pkrvars/<target>/` and `vmx-ansible/pkrvars/<target>/` | Password for the `packer` build user - must match between stages, and must be identical on every VM (the ephemeral runner uses it to SSH into the monitoring host at boot - see below) |
| `build_password_hash` | `iso-autoinstall/pkrvars/<target>/` | SHA-512 hash of `build_password` |
| `gitlab_ip` | `vmx-ansible/pkrvars/<target>/` | Static IP of the `gitlab-server` VM |
| `loki_ip` | `vmx-ansible/pkrvars/<target>/` | IP of the `monitoring-host` VM |
| `gitlab_root_password` | `vmx-ansible/pkrvars/<target>/` | GitLab personal access token used by runner registration |
| `iso_url` / `iso_checksum` | `iso-autoinstall/pkrvars/<target>/` | Ubuntu ISO URL and checksum (defaults point to Ubuntu 24.04.3) |

> **Host resolution:** Every VM resolves the others by name through `/etc/hosts` entries baked in by the `common` role (`roles/common/defaults/main.yml`, `hosts_entries`). These are **hardcoded IPs** and are a second, independent source of address truth alongside the `gitlab_ip` / `loki_ip` pkrvars. If DHCP hands a VM a different address than the one baked in, the two disagree: a runner can still register and poll GitLab (that uses the IP from `config.toml`) while every `git fetch` fails, because the clone URL resolves `gitlab-server` through the stale `/etc/hosts` entry. Keep `hosts_entries` and the pkrvars IPs in sync, and rebuild the affected image after changing either.

> **Security:** Do not commit real passwords or tokens to version control. Consider moving secrets into a `.auto.pkrvars.hcl` file that is listed in `.gitignore`, or pass them via environment variables (`PKR_VAR_build_password=…`). The current `pkrvars/` files contain live `glpat-` tokens and a plaintext `ssh_password` - **redact these before publishing or submitting the repository.**

---

## Build procedure

Run all commands from the root of the repository. Each stage must be run from **inside its own directory**.

### Stage 1 - Build base images (`iso-autoinstall`)

Run once per VM type. The resulting `.vmx` files land in `iso-autoinstall/builds/<target>/`.

```powershell
cd iso-autoinstall

# Initialize plugins (first time only)
packer init .

# Build each base image
packer build -force -var-file="./pkrvars/gitlab-server/workstation-amd64.pkrvars.hcl" .
packer build -force -var-file="./pkrvars/gitlab-runner/workstation-amd64.pkrvars.hcl" .
packer build -force -var-file="./pkrvars/application-host/workstation-amd64.pkrvars.hcl" .
packer build -force -var-file="./pkrvars/monitoring-host/workstation-amd64.pkrvars.hcl" .
```

### Stage 2 - Apply Ansible roles (`vmx-ansible`)

Run after Stage 1. Each build clones the base `.vmx`, runs the Ansible playbook, and launches the finished VM in VMware Workstation.

```powershell
cd vmx-ansible

# Initialize plugins (first time only)
packer init .

# Build the GitLab server first (runner registration needs it reachable)
packer build -force -var-file="pkrvars/gitlab-server/workstation-amd64-vmx.pkrvars.hcl" .

# --- Update gitlab_root_password in the runner and application pkrvars files
#     with a GitLab PAT before building those two (see build-order note) ---

packer build -force -var-file="pkrvars/gitlab-runner/workstation-amd64-vmx.pkrvars.hcl" .
packer build -force -var-file="pkrvars/application-host/workstation-amd64-vmx.pkrvars.hcl" .

# --- Add the GitLab alert integration to the monitoring pkrvars (see below) ---

packer build -force -var-file="pkrvars/monitoring-host/workstation-amd64-vmx.pkrvars.hcl" .

# Build the ephemeral runner golden image (clones the gitlab-runner base image)
packer build -force -var-file="pkrvars/gitlab-runner-ephemeral/workstation-amd64-vmx.pkrvars.hcl" .
```

> **Build order matters.** The `vmx-ansible` stage reads the `.vmx` produced by `iso-autoinstall` via `source_path`. Run Stage 1 for a target before running Stage 2 for it. `gitlab-server` must be built and running before `gitlab-runner` so runner registration can reach it. Start `gitlab-server`, SSH in, and read the first root password with `sudo cat /etc/gitlab/initial_root_password`. Then create a Personal access token at `http://gitlab-server/-/user_settings/personal_access_tokens` and copy it into the `gitlab_root_password` variable in the runner and application-host pkrvars.

> **Alert integration.** Before building `monitoring-host`, go to `http://gitlab-server/root/demo-app/-/settings/operations#js-alert-management-settings`, choose Prometheus as the endpoint, and copy the generated URL and authorization key into the Alertmanager configuration in `pkrvars/monitoring-host`, replacing the placeholder URL and key. This wires an Alertmanager receiver that posts alerts to GitLab, which displays them in real time for testing.

The `gitlab-runner-ephemeral` build clones the `gitlab-runner` **base** image (not a fresh iso-autoinstall image) - its `source_path` points to `iso-autoinstall/builds/gitlab-runner/gitlab-runner.vmx`. Run Stage 1 for `gitlab-runner` before building the ephemeral variant.

---

## Ephemeral runner lifecycle

The `gitlab-runner-ephemeral` VM is a golden image designed to be **cloned and destroyed** for each test run. Multiple clones can run simultaneously. Each one is fully independent.

### How identity and registration work

The golden image has **no** runner token or fixed hostname baked in. On every boot, `runner-firstboot.service` (systemd `oneshot`, ordered before `gitlab-runner` and `promtail`) does the following automatically:

1. Reads the primary NIC's MAC address and derives a unique instance name: `ephemeral-<mac>` (e.g. `ephemeral-000c29aabbcc`).
2. Rewrites `/etc/promtail/config.yml` with `host: ephemeral-<mac>`, so logs appear under a unique label in Loki.
3. Calls the GitLab API (`POST /api/v4/user/runners`) to create a fresh runner under that name and registers it via `gitlab-runner register`, writing the token to `/etc/gitlab-runner/config.toml`.
4. Enables the runner metrics endpoint on `:9252` and enforces `concurrent = 1`.
5. **Registers itself with Prometheus.** It SSHes into the monitoring host (`packer@<loki_ip>`, using the shared build password baked in at build time) and runs `runner-lifecycle.sh register`, which writes the clone's `file_sd` target files. Prometheus picks the target up within ~15 s.

All five steps are automatic. No host-side registration command is required for normal operation. The manual `runner-lifecycle.sh` commands documented further below exist only as a **fallback** for the crash-recovery case.

On shutdown, a systemd drop-in (`deregister.conf`) runs two `ExecStopPost` commands:

- `gitlab-runner unregister --all-runners` — detaches the local runner manager from GitLab.
- `runner-deregister.sh` — SSHes back into the monitoring host and runs `runner-lifecycle.sh deregister`, removing the clone's `file_sd` target files.

The golden image also has a blank `/etc/machine-id`. systemd regenerates it on first boot, so each clone gets a unique DHCP lease and therefore a unique IP address.

> **GitLab records are not fully cleaned up.** `gitlab-runner unregister --all-runners` only detaches the local manager. Runners created through `POST /api/v4/user/runners` (which mint `glrt-` tokens) are **not** deleted by it - their records remain in **Admin → CI/CD → Runners** as *offline* runners and accumulate across runs until deleted by hand or via `DELETE /api/v4/runners/:id`. The Prometheus side, by contrast, is cleaned up completely on a clean shutdown. This registration/deregistration asymmetry between the two systems is expected behaviour, not a bug in the scripts.

> **Naming across systems:** GitLab, Loki, and Prometheus all use the same MAC-derived name (`ephemeral-<mac>`), and all three are set automatically by firstboot - including Prometheus (step 5). The `$name` variables shown in the manual fallback section below reproduce the same name from the VMX file; you only need them if you are running the manual commands.

### Clone and run multiple instances

```powershell
$vmrun  = "C:\Program Files (x86)\VMware\VMware Workstation\vmrun.exe"
$golden = ".\vmx-ansible\builds\gitlab-runner-ephemeral\gitlab-runner-ephemeral.vmx"

# The golden VM must be powered off before cloning
& $vmrun -T ws stop $golden soft   # skip if already off

# Clone (choose unique destination paths for each instance).
# Use 'linked' if the golden's snapshot state causes 'full' to fail with
# "The snapshot already exists"; linked clones boot fine for runners.
& $vmrun -T ws clone $golden C:\tmp\ephemeral-1\ephemeral-1.vmx linked
& $vmrun -T ws clone $golden C:\tmp\ephemeral-2\ephemeral-2.vmx linked

# Start both - they run headless (no VMware window)
& $vmrun -T ws start C:\tmp\ephemeral-1\ephemeral-1.vmx nogui
& $vmrun -T ws start C:\tmp\ephemeral-2\ephemeral-2.vmx nogui
```

That is the entire procedure. Within ~30-45 s of `start`, each clone completes firstboot and registers itself in **all three** systems on its own. It appears in **GitLab → Admin → CI/CD → Runners**, in **Prometheus targets**, and in the Grafana **Ephemeral Runner Monitoring** dashboard dropdown, all as `ephemeral-<mac>`.

> **Use a unique destination path per concurrent clone.** VMware derives the MAC from the clone's file path, and the MAC is the identity across all three systems. Two clones sharing a path collide on identity; reusing a path across sequential runs merges their Loki history under one `host` label.

To open a console for a headless VM: **VMware Workstation → File → Open** → select the `.vmx` file.

### View logs in Grafana

Promtail is configured automatically by firstboot - no manual steps. In Grafana → Explore, query:

```
{host=~"ephemeral-.*"}
```

Each clone streams logs under its own `ephemeral-<mac>` `host` label - the same name used in GitLab and Prometheus - so a single identifier selects a clone across all three systems.

### Shutdown

```powershell
& $vmrun -T ws stop C:\tmp\ephemeral-1\ephemeral-1.vmx soft
& $vmrun -T ws stop C:\tmp\ephemeral-2\ephemeral-2.vmx soft
```

A **`soft`** (clean) stop triggers the `ExecStopPost` drop-in, which deregisters the clone from Prometheus automatically and detaches the manager from GitLab. No manual step is needed for a clean shutdown. Clean up the clone directories afterwards if no longer needed:

```powershell
Remove-Item -Recurse -Force C:\tmp\ephemeral-1
Remove-Item -Recurse -Force C:\tmp\ephemeral-2
```

### Behaviour by shutdown type

| Shutdown type | GitLab runner record | Prometheus target | Zombie alert |
|---|---|---|---|
| Clean (`soft` stop) | Manager detached via `ExecStopPost`; the API-created runner record remains as an **offline** entry (delete manually) | Removed automatically via `ExecStopPost` → `runner-deregister.sh`, within one scrape (~15 s) | No |
| Ungraceful (power off / crash) | Record remains as an **offline** entry (delete manually) | `ExecStopPost` never runs - `file_sd` entry lingers, target flips to `up == 0` at next scrape (~15 s) | `EphemeralRunnerZombie` fires after 5 min; clear with the manual deregister below |

### Manual fallback: register / deregister with Prometheus

**Not needed in normal operation** - firstboot and `ExecStopPost` handle both directions automatically. Use these only to recover from a crash (an ungraceful stop leaves a zombie Prometheus target), or when driving clones from a host-side test harness that hard-stops them without a clean shutdown.

Derive the name from the clone's VMX file and call the lifecycle script over SSH:

```powershell
# Derive the MAC-based instance name from a clone's VMX file
$mac1  = ((Select-String -Path C:\tmp\ephemeral-1\ephemeral-1.vmx `
             -Pattern 'ethernet0\.generatedAddress\s*=\s*"([^"]+)"').Matches[0].Groups[1].Value) -replace ':',''
$name1 = "ephemeral-$mac1"

# Get the IP (waits for VMware Tools to report it)
$ip1 = & $vmrun -T ws getGuestIPAddress C:\tmp\ephemeral-1\ephemeral-1.vmx -wait

# Register (idempotent - safe even if firstboot already registered it)
ssh -t packer@<monitoring-host-ip> "sudo runner-lifecycle.sh register $name1 ${ip1}:9100"

# Deregister (idempotent - clears a stale/zombie target)
ssh -t packer@<monitoring-host-ip> "sudo runner-lifecycle.sh deregister $name1"
```

`runner-lifecycle.sh` is idempotent and writes byte-identical `file_sd` entries to those firstboot writes, so calling it by hand never conflicts with the automatic path.

---

## VM resource allocation

| VM | CPUs | RAM | Disk |
|---|---|---|---|
| `gitlab-server` | 4 | 8 GB | 80 GB |
| `gitlab-runner` | 2 | 4 GB | 30 GB |
| `gitlab-runner-ephemeral` | 2 | 4 GB | 30 GB |
| `application-host` | 2 | 4 GB | 40 GB |
| `monitoring-host` | 2 | 4 GB | 40 GB |

---

## Troubleshooting

**Autoinstall seed URL times out / VM does not start installing**
- Allow the Packer HTTP server through the Windows Firewall (a dialog appears on first run).
- Check that VMware's NAT network (`vmnet8` by default) is active.

**`vmx-ansible` cannot SSH into the VM**
- Verify `ssh_password` in the `vmx-ansible` pkrvars file matches `build_password` used in Stage 1.
- The base VM takes a moment to boot; increase `ssh_timeout` if needed.

**Ansible task fails with "GitLab not reachable"**
- Ensure `gitlab-server` is fully provisioned and its IP matches `gitlab_ip` in the runner / application-host pkrvars files.
- The IP is assigned by VMware DHCP; check it inside the running VM with `ip addr`.

**Cloning fails with "The snapshot already exists"**
- The golden carries a leftover snapshot from a prior clone attempt. Use a `linked` clone, or clone to a fresh destination path. If needed, open the golden once in the Workstation GUI so `vmrun listSnapshots` sees it, then `vmrun deleteSnapshot`.

**Ephemeral clone registers and polls GitLab, but every job fails at `git fetch` with "Couldn't connect to server"**
- The runner's poll URL (from `config.toml`) and the git clone URL (GitLab's `external_url`, resolved via `/etc/hosts`) point at different addresses. Check `getent hosts gitlab-server` on the clone against GitLab's actual current IP. Fix the `hosts_entries` in `roles/common/defaults/main.yml` and rebuild the ephemeral golden, or set `clone_url` in the runner config to GitLab's IP. See the host-resolution note under Configuration.

**Firstboot log shows "Could not register with monitoring host"**
- The clone could not SSH into the monitoring host at boot. Confirm the monitoring host is up and reachable at `loki_ip`, and that the shared `packer` password matches across VMs. Check `journalctl -u runner-firstboot -b` on the clone. As a stopgap, register manually with the fallback commands above.