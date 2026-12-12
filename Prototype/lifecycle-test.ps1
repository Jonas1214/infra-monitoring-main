# ╔═══════════════════════════════════════════════════════════════════════════════╗
# ║  lifecycle-test.ps1                                                           ║
# ║                                                                               ║
# ║  Boot an ephemeral runner clone, hard-stop after a target lifetime            ║
# ║  (simulates a job-and-exit without a clean deregister), then check            ║
# ║  whether Prometheus and Loki captured any data.                               ║
# ║                                                                               ║
# ║  Usage:                                                                       ║
# ║    . .\lifecycle-test.ps1                  # dot-source to load helpers       ║
# ║    Invoke-Trial -LifetimeSeconds 10        # run one trial                   ║
# ║    Invoke-Trial -LifetimeSeconds 15                                           ║
# ║    Invoke-Trial -LifetimeSeconds 20                                           ║
# ║    Invoke-Trial -LifetimeSeconds 30                                           ║
# ║    Invoke-Trial -LifetimeSeconds 60                                           ║
# ║    Invoke-Trial -LifetimeSeconds 120                                          ║
# ║    Invoke-Trial -LifetimeSeconds 300                                          ║
# ║                                                                               ║
# ║  Or: run all five in sequence                                                 ║
# ║    .\lifecycle-test.ps1 -RunAll                                               ║
# ╚═══════════════════════════════════════════════════════════════════════════════╝

#Written with the help of Claude; reviewed, adapted and run by the author.
param(
    [switch]$RunAll
)

# ── Machine-specific settings (update if IPs change) ──────────────────────────
$vmrun       = "C:\Program Files (x86)\VMware\VMware Workstation\vmrun.exe"
$golden = Join-Path $PSScriptRoot 'vmx-ansible\builds\gitlab-runner-ephemeral\gitlab-runner-ephemeral.vmx'
$monitorIp   = "192.168.133.140"    # monitoring-host  (Prometheus :9090, Loki :3100)
$gitlabIp    = "192.168.133.135"    # gitlab-server
$gitlabToken = "glpat-..."          # REPLACE
$projectId   = 1                    
$cloneRoot   = "C:\tmp"

# ── Boot grace period ──────────────────────────────────────────────────────────
# How long to poll for the guest IP before giving up on Prometheus registration.
# Ubuntu 24.04 + firstboot typically finishes in 35-45 s.
# Trials shorter than this value will not get a Prometheus registration.
$bootGracePeriod = 45   # seconds


# ══════════════════════════════════════════════════════════════════════════════
#  HELPERS
# ══════════════════════════════════════════════════════════════════════════════

function Assert-Config {
    # Fail fast if the placeholder token was never replaced.
    if ($gitlabToken -match '^glpat-\.\.\.') {
        throw "lifecycle-test.ps1: \$gitlabToken is still the placeholder value. " +
              "Set it to your real GitLab PAT before dot-sourcing, e.g.:\n" +
              "  \$gitlabToken = 'glpat-xxxxxxxxxxxxxxxxxxxx'\n" +
              "  . .\\lifecycle-test.ps1"
    }
}

function Push-SleepJob {
    <#
    .SYNOPSIS
    Overwrites .gitlab-ci.yml on master with a single job that sleeps for
    $Seconds.  Queued immediately; the runner picks it up once firstboot
    completes.  Use a value longer than the longest trial so the job is still
    running when we hard-stop.
    #>
    param([int]$Seconds = 600)

    $ci = @"
lifecycle-test:
  script:
    - sleep $Seconds
"@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($ci))

    try {
        Invoke-RestMethod `
          -Uri         "http://$gitlabIp/api/v4/projects/$projectId/repository/files/.gitlab-ci.yml" `
          -Method      PUT `
          -Headers     @{ "PRIVATE-TOKEN" = $gitlabToken } `
          -ContentType "application/json" `
          -Body (ConvertTo-Json @{
              branch         = "master"
              content        = $encoded
              encoding       = "base64"
              commit_message = "lifecycle-test: sleep $Seconds"
          }) | Out-Null
        Write-Host "  [CI ] sleep $Seconds job queued on master."
    } catch {
        Write-Warning "  [CI ] Failed to push CI job: $_"
    }
}

function Get-GuestIP {
    <#
    .SYNOPSIS
    Polls vmrun getGuestIPAddress every 5 s until an IP is returned or the
    deadline is reached.  Returns $null on timeout.
    #>
    param(
        [string]   $Vmx,
        [DateTime] $Deadline
    )

    while ((Get-Date) -lt $Deadline) {
        $result = & $vmrun -T ws getGuestIPAddress $Vmx 2>$null
        if ($result -match '^\d{1,3}(\.\d{1,3}){3}$') {
            return $result.Trim()
        }
        Start-Sleep -Seconds 5
    }
    return $null
}

function Query-Prometheus {
    param([string]$Name)

    Write-Host "`n═══ Prometheus  ($Name) ═══════════════════════════════"

    # 1. Did at least one scrape ever land?
    $q = [Uri]::EscapeDataString("node_boot_time_seconds{runner_name=`"$Name`"}")
    try {
        $r = (Invoke-RestMethod "http://$monitorIp`:9090/api/v1/query?query=$q").data.result
        if ($r.Count -gt 0) {
            Write-Host "  [YES] node_boot_time_seconds scraped:  $($r[0].value[1])"
        } else {
            Write-Host "  [NO ] node_boot_time_seconds: <no data — never scraped by Prometheus>"
        }
    } catch { Write-Warning "  Prometheus query error: $_" }

    # 2. How many scrape samples arrived?
    $q2 = [Uri]::EscapeDataString("count_over_time(up{runner_name=`"$Name`"}[30m])")
    try {
        $r2 = (Invoke-RestMethod "http://$monitorIp`:9090/api/v1/query?query=$q2").data.result
        if ($r2.Count -gt 0) {
            Write-Host "  [YES] Scrape count in last 30 min:     $($r2[0].value[1])"
        } else {
            Write-Host "  [NO ] Scrape count in last 30 min:     <no data>"
        }
    } catch { Write-Warning "  Prometheus count query error: $_" }
}

function Query-Loki {
    param([string]$Name)

    Write-Host "`n═══ Loki  ($Name) ══════════════════════════════════════"

    # Epoch nanoseconds for a 30-min window
    $nowMs  = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $fromMs = $nowMs - (30 * 60 * 1000)
    $startNs = "${fromMs}000000"
    $endNs   = "${nowMs}000000"

    # 1. Did any log entries arrive at all?
    $encQ = [Uri]::EscapeDataString("{host=`"$Name`"}")
    try {
        $r = Invoke-RestMethod ("http://$monitorIp`:3100/loki/api/v1/query_range" +
            "?query=$encQ&limit=5&start=$startNs&end=$endNs")
        if ($r.data.result.Count -gt 0) {
            $firstTs = $r.data.result[0].values[-1][0]   # most-recent value in first stream
            Write-Host "  [YES] Log entries found in Loki."
            Write-Host "        Sample timestamp (ns): $firstTs"
        } else {
            Write-Host "  [NO ] No log entries in Loki within the last 30 min."
        }
    } catch { Write-Warning "  Loki query_range error: $_" }

    # 2. Count of log lines [30m] — sum across all streams (job, unit, etc.)
    #    count_over_time alone returns one value per stream; without sum() only
    #    the first stream is read, giving an artificially low number.
    $encCount = [Uri]::EscapeDataString("sum(count_over_time({host=`"$Name`"}[30m]))")
    try {
        $r2 = (Invoke-RestMethod "http://$monitorIp`:3100/loki/api/v1/query?query=$encCount").data.result
        if ($r2.Count -gt 0) {
            Write-Host "  [YES] count_over_time [30m]:           $($r2[0].value[1]) lines"
        } else {
            Write-Host "  [NO ] count_over_time [30m]:           <no data>"
        }
    } catch { Write-Warning "  Loki count query error: $_" }
}


# ══════════════════════════════════════════════════════════════════════════════
#  MAIN TRIAL FUNCTION
# ══════════════════════════════════════════════════════════════════════════════

function Invoke-Trial {
    <#
    .SYNOPSIS
    Clone the golden ephemeral-runner image, boot it, hard-stop after
    $LifetimeSeconds, then query Prometheus and Loki.

    .PARAMETER LifetimeSeconds
    How many seconds the VM should stay alive from the moment it starts.

    .PARAMETER KeepClone
    Do not delete the clone directory after the trial (useful for inspection).
    #>
    param(
        [Parameter(Mandatory)][int]$LifetimeSeconds,
        [switch]$KeepClone
    )

    Assert-Config

    $label    = "${LifetimeSeconds}s"
    $cloneDir = "$cloneRoot\trial-$label"
    $vmx      = "$cloneDir\trial.vmx"

    Write-Host ""
    Write-Host "╔══════════════════════════════════════════════════════╗"
    Write-Host "║  TRIAL: $label lifetime$(if ($LifetimeSeconds -lt 100) {'  '} else {''})                              ║"
    Write-Host "╚══════════════════════════════════════════════════════╝"

    # ── 1. Clone ──────────────────────────────────────────────────────────────
    if (Test-Path $cloneDir) {
        Write-Host "  Removing previous clone at $cloneDir ..."

        # Stop the VM if it is still running (holds file locks on the VMDKs).
        # vmrun stop returns non-zero if the VM is not registered/running — ignore that.
        if (Test-Path $vmx) {
            Write-Host "  Stopping any running VM at $vmx ..."
            & $vmrun -T ws stop $vmx hard 2>$null
            # Give VMware a moment to release all file handles before we delete.
            Start-Sleep -Seconds 5
        }

        # Retry loop: VMware sometimes holds scoreboard/nvram files briefly after stop.
        $retries = 6
        for ($i = 0; $i -lt $retries; $i++) {
            Remove-Item -Recurse -Force $cloneDir -ErrorAction SilentlyContinue
            if (-not (Test-Path $cloneDir)) { break }
            Write-Host "  Files still locked, waiting 5 s ($($i+1)/$retries) ..."
            Start-Sleep -Seconds 5
        }
        if (Test-Path $cloneDir) {
            Write-Error "Could not remove $cloneDir after $retries retries — is another process using it?"
            return
        }
    }
    Write-Host "  Cloning golden image → $vmx ..."
    & $vmrun -T ws clone $golden $vmx full
    if ($LASTEXITCODE -ne 0) { Write-Error "Clone failed"; return }

    # ── 2. Boot ───────────────────────────────────────────────────────────────
    # Must start the VM first — VMware only writes ethernet0.generatedAddress
    # into the VMX file at power-on.
    $t0 = Get-Date
    Write-Host "  Starting VM at $($t0.ToString('HH:mm:ss')) ..."
    & $vmrun -T ws start $vmx nogui
    if ($LASTEXITCODE -ne 0) { Write-Error "Start failed"; return }

    # ── 3. Read the MAC address from the VMX file (poll until written) ────────
    # VMware writes ethernet0.generatedAddress to the VMX within a few seconds
    # of power-on.  Poll up to 15 s before giving up.
    $mac  = $null
    $name = $null
    $macDeadline = (Get-Date).AddSeconds(15)
    Write-Host "  Waiting for MAC address to appear in VMX ..."
    while ((Get-Date) -lt $macDeadline) {
        $macLine = Select-String -Path $vmx -Pattern 'ethernet0\.generatedAddress\s*=\s*"([^"]+)"'
        if ($macLine) {
            $mac  = ($macLine.Matches[0].Groups[1].Value) -replace ':',''
            $name = "ephemeral-$mac"
            break
        }
        Start-Sleep -Milliseconds 500
    }
    if (-not $name) {
        Write-Warning "  MAC not found in VMX after 15 s — using fallback name from VM UUID."
        $name = "ephemeral-unknown-$(Get-Date -Format 'HHmmss')"
    }
    Write-Host "  Instance name  : $name"
    Write-Host "  Target lifetime: $LifetimeSeconds s (hard-stop, no deregister)"

    # ── 4. Queue a CI job so the runner has work when it comes up ─────────────
    # Push a job that sleeps longer than the trial so it is still running when
    # we kill the VM.  Skip for the 10 s trial (runner will never boot in time).
    if ($LifetimeSeconds -ge 30) {
        Push-SleepJob -Seconds ([Math]::Max($LifetimeSeconds + 300, 600))
    }

    # ── 5. Wait for guest IP (only for trials long enough to plausibly boot) ──
    $ip                  = $null
    $prometheusRegistered = $false

    if ($LifetimeSeconds -gt $bootGracePeriod) {
        # Poll until IP appears or we hit the grace-period deadline
        $ipDeadline = $t0.AddSeconds($bootGracePeriod)
        Write-Host "  Polling for guest IP (deadline: +$bootGracePeriod s) ..."
        $ip = Get-GuestIP -Vmx $vmx -Deadline $ipDeadline

        if ($ip) {
            $elapsed2 = [int]((Get-Date) - $t0).TotalSeconds
            Write-Host "  IP obtained: $ip  (+$elapsed2 s)"

            # ── 6. Register with Prometheus ────────────────────────────────
            Write-Host "  Registering with Prometheus ..."
            ssh packer@$monitorIp "sudo runner-lifecycle.sh register $name ${ip}:9100"
            $prometheusRegistered = $true
        } else {
            Write-Host "  WARNING: IP not obtained within ${bootGracePeriod}s — skipping Prometheus registration."
        }
    } else {
        # Trials at or below the boot grace period are "never booted" scenarios:
        # the VM cannot complete firstboot in time so it is never registered with
        # Prometheus at all.  "No Prometheus data" here means the runner never
        # appeared, not that it appeared but was too short-lived to be scraped.
        Write-Host "  Lifetime ($LifetimeSeconds s) <= boot grace ($bootGracePeriod s) — VM will not complete firstboot; skipping IP/Prometheus."
    }

    # ── 7. Sleep until the lifetime mark ─────────────────────────────────────
    $elapsed   = ((Get-Date) - $t0).TotalSeconds
    $remaining = [Math]::Max(0, $LifetimeSeconds - $elapsed)
    if ($remaining -gt 0) {
        Write-Host "  Sleeping $([Math]::Round($remaining,1)) s to reach the $LifetimeSeconds s mark ..."
        Start-Sleep -Seconds ([int][Math]::Ceiling($remaining))
    }

    # ── 8. Hard-stop (no -soft / no deregister) ───────────────────────────────
    $aliveFor = [int]((Get-Date) - $t0).TotalSeconds
    Write-Host "  Hard-stopping VM (alive ~${aliveFor}s) ..."
    & $vmrun -T ws stop $vmx hard

    # ── 9. Let Prometheus finish any in-flight scrape and Loki flush buffers ──
    Write-Host "  Waiting 20 s for observability data to settle ..."
    Start-Sleep -Seconds 20

    # ── 10. Query Prometheus and Loki ─────────────────────────────────────────
    Query-Prometheus $name
    Query-Loki       $name

    # ── 10b. Remove the stale Prometheus target ──────────────────────────────
    # Always deregister by name.  There are two independent registration paths:
    #   (a) this script calls runner-lifecycle.sh register when it obtains the IP
    #   (b) runner-firstboot.sh inside the VM self-registers once it boots
    # The script's $prometheusRegistered flag only tracks path (a).  Path (b)
    # happens even when the 45 s IP-poll deadline is missed, so gating on
    # $prometheusRegistered leaves those registrations permanently stale (red).
    # runner-lifecycle.sh deregister is idempotent — safe to call even if the
    # runner never appeared in Prometheus (e.g. 10 s / 30 s trials).
    Write-Host "  Deregistering $name from Prometheus (removing stale target) ..."
    ssh packer@$monitorIp "sudo runner-lifecycle.sh deregister $name"

    # ── 11. Summary ───────────────────────────────────────────────────────────
    Write-Host ""
    Write-Host "── Summary ─────────────────────────────────────────────"
    Write-Host "  Name                 : $name"
    Write-Host "  IP                   : $(if ($ip) { $ip } else { 'n/a (VM died before boot)' })"
    Write-Host "  Prometheus registered: $prometheusRegistered"
    Write-Host "  Approx VM lifetime   : ${aliveFor} s"
    Write-Host "  Scrape interval      : 15 s  →  expected scrapes ≈ $(if ($prometheusRegistered) { [Math]::Max(0, [int](($aliveFor - 45) / 15)) } else { 0 })"
    Write-Host "────────────────────────────────────────────────────────"

    # Save name for re-querying later
    $Script:LastTrialName = $name
    $Script:LastCloneDir  = $cloneDir

    if (-not $KeepClone) {
        Write-Host "  Cleaning up clone ..."
        # Give VMware a moment to release file handles after the hard stop.
        Start-Sleep -Seconds 5
        $retries = 6
        for ($i = 0; $i -lt $retries; $i++) {
            Remove-Item -Recurse -Force $cloneDir -ErrorAction SilentlyContinue
            if (-not (Test-Path $cloneDir)) { break }
            Write-Host "  Files still locked, waiting 5 s ($($i+1)/$retries) ..."
            Start-Sleep -Seconds 5
        }
        if (Test-Path $cloneDir) {
            Write-Warning "  Could not fully remove $cloneDir — delete manually when VMware releases the files."
        }
    }

    Write-Host "  Done."
}


# ══════════════════════════════════════════════════════════════════════════════
#  RE-QUERY HELPER  (use after a trial if you want to re-check later)
# ══════════════════════════════════════════════════════════════════════════════

function Invoke-Query {
    <#
    .SYNOPSIS
    Re-query Prometheus and Loki for a named runner without running a new trial.
    Use $Script:LastTrialName automatically, or supply a name explicitly.
    #>
    param([string]$Name = $Script:LastTrialName)

    if (-not $Name) { Write-Error "No name supplied and no previous trial found."; return }
    Query-Prometheus $Name
    Query-Loki       $Name
}


# ══════════════════════════════════════════════════════════════════════════════
#  RUN ALL FIVE TRIALS  (only if -RunAll was passed)
# ══════════════════════════════════════════════════════════════════════════════

if ($RunAll) {
    Write-Host "Ensuring golden image is powered off ..."
    & $vmrun -T ws stop $golden soft 2>$null

    foreach ($lifetime in 10, 15, 20, 30, 60, 120, 300) {
        Invoke-Trial -LifetimeSeconds $lifetime
        Write-Host "  Pausing 30 s between trials ..."
        Start-Sleep -Seconds 30
    }
}
