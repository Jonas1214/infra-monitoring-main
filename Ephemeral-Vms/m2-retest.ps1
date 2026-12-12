<#
  Written with the help of Claude (Anthropic); reviewed, adapted and run by the author.
  m2-retest.ps1 - M2 Runner Crash retest (ephemeral GitLab runner fleet)

  Scenario (sec:eval-m1-m2, M2): the fleet's only runner crashes while its target
  is still registered in file_sd.
    T1  hard power-off of runner a, no deregistration        -> up == 0
        EphemeralRunnerFleetEmpty fires  (original run: 2 min 09 s after first down sample)
        EphemeralRunnerZombie fires      (original run: 5 min 09 s after first down sample)
    T2  zombie deregistered from file_sd                      -> Zombie resolves, FleetEmpty keeps firing
    T3  replacement runner b boots, firstboot registers it    -> FleetEmpty resolves

  .\m2-retest.ps1 -Phase Setup     clone a + b from the golden snapshot, boot a, wait for a clean baseline
  .\m2-retest.ps1 -Phase Run       crash sequence T1-T3, then export Prometheus samples + timing summary
  .\m2-retest.ps1 -Phase Cleanup   deregister, stop + delete clones, delete GitLab runner records
                                   (-GitLab http://<gitlab-ip>; the PAT is read from GITLAB_ADMIN_PAT or prompted)

  Output in C:\tmp\m2-<runId>\:
    events.csv   what the script observed (polls every ~2 s; for figure captions and the protocol)
    samples.csv  raw Prometheus samples of up and ALERTS (the source for any timing reported in the thesis)
    summary.txt  timings derived from samples.csv, plus the Grafana time window for the screenshot

  Only one runner is powered on at any time (a is off before b starts), so the host
  needs memory for a single runner. Compatible with Windows PowerShell 5.1.
#>
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Setup', 'Run', 'Cleanup')]
    [string]$Phase,

    [string]$GoldenDir    = '.\Prototype\vmx-ansible\builds\gitlab-runner-ephemeral',
    [string]$Snapshot     = 'm1-base',              # same golden state as the M1 retests
    [string]$CloneRoot    = 'C:\tmp',
    [string]$MonHost      = 'packer@192.168.18.129',
    [string]$Prom         = 'http://192.168.18.129:9090',
    [string]$GitLab       = '',                     # e.g. http://<gitlab-ip>  - used by Cleanup only
    [string]$Pat          = '',  # admin PAT, api scope    - used by Cleanup only
    [int]$MemMB           = 1024,
    [int]$VCpus           = 1,
    [int]$HoldSeconds     = 60,                     # both alerts firing this long before T2 (visible in the figure)
    [int]$GapSeconds      = 60,                     # fleet empty with no target this long before T3
    [int]$TailSeconds     = 30,                     # recording after FleetEmpty resolves
    [int]$BootTimeout     = 300,
    [int]$AlertTimeout    = 900,
    [ValidateSet('linked', 'full')]
    [string]$CloneType    = 'linked',               # 'full' needs ~16 GB per clone and ~3.5 min per copy
    [switch]$Force                                  # skip the host-memory pre-flight check (not the disk check)
)

$vmrun     = 'C:\Program Files (x86)\VMware\VMware Workstation\vmrun.exe'
$stateFile = Join-Path $CloneRoot 'm2-state.json'
$Golden    = (Get-ChildItem $GoldenDir -Filter *.vmx | Select-Object -First 1).FullName
if (-not $Golden) { throw "No .vmx found in $GoldenDir" }
$Inv       = [Globalization.CultureInfo]::InvariantCulture

# ------------------------------------------------------------------ helpers: VMware

function Invoke-Vmrun {
    # vmrun prints errors on stdout, and PS 5.1 wraps native stderr in ErrorRecords,
    # so check both the exit code and the text. Pass dash-arguments quoted ("-snapshot=...").
    $ErrorActionPreference = 'Continue'
    $out = (& $vmrun -T ws @args 2>&1 | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or $out -match '(?m)^\s*Error:') {
        throw "vmrun $($args -join ' ') -> $out"
    }
    return $out
}

function Set-VmxValue([string]$Vmx, [string]$Key, [string]$Value) {
    [string[]]$lines = [IO.File]::ReadAllLines($Vmx)
    $pattern = '^\s*' + [regex]::Escape($Key) + '\s*='
    if ($lines -match $pattern) { [string[]]$lines = $lines -replace ($pattern + '.*'), "$Key = `"$Value`"" }
    else                        { [string[]]$lines = $lines + "$Key = `"$Value`"" }
    [IO.File]::WriteAllLines($Vmx, $lines)   # UTF-8 without BOM
}

function Get-RunnerName([string]$Vmx) {
    # The MAC is written to the vmx at first power-on, so this fails for a clone that never booted.
    $m = Select-String -Path $Vmx -Pattern 'ethernet0\.generatedAddress\s*=\s*"([^"]+)"' | Select-Object -First 1
    if (-not $m) { throw "No generated MAC in $Vmx yet" }
    return 'ephemeral-' + ($m.Matches[0].Groups[1].Value -replace ':', '').ToLower()
}

function Test-VmRunning([string]$Vmx) {
    return ((Invoke-Vmrun list) -match [regex]::Escape($Vmx))
}

# getGuestIPAddress fails immediately while VMware Tools is still starting in the guest,
# so poll until a real IPv4 comes back.
function Wait-GuestIp([string]$Vmx, [int]$TimeoutSec) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        try {
            $ip = Invoke-Vmrun getGuestIPAddress $Vmx
            if ($ip -match '^\d{1,3}(\.\d{1,3}){3}$') { return $ip }
        } catch { }
        Start-Sleep -Seconds 3
    }
    throw "No guest IP from VMware Tools after ${TimeoutSec}s for $Vmx"
}

# ------------------------------------------------------------------ helpers: host resources

function Get-AvailableMB {
    # CIM class names are not localized, unlike Get-Counter paths.
    return [int](Get-CimInstance Win32_PerfFormattedData_PerfOS_Memory).AvailableMBytes
}

$PerVmOverheadMB = 256
$HostHeadroomMB  = 1024

function Show-RunningVmMemory {
    $paths = (Invoke-Vmrun list) -split "`r?`n" | Select-Object -Skip 1 | Where-Object { $_ }
    foreach ($p in $paths) {
        $mem = '?'
        if (Test-Path $p) {
            $m = Select-String -Path $p -Pattern '^\s*memsize\s*=\s*"(\d+)"' | Select-Object -First 1
            if ($m) { $mem = $m.Matches[0].Groups[1].Value }
        }
        Write-Host ('  {0,6} MB  {1}' -f $mem, $p)
    }
}

function Assert-MemoryFor([int]$Count) {
    $need  = $Count * ($MemMB + $PerVmOverheadMB) + $HostHeadroomMB
    $avail = Get-AvailableMB
    if ($avail -lt $need) {
        Write-Host 'Running VMs and their configured memory:'
        Show-RunningVmMemory
        throw "Not enough host memory for $Count runner(s): $avail MB available, ~$need MB needed. Stop a VM listed above, or rerun with -Force."
    }
    Write-Host "Memory check: $avail MB available, ~$need MB needed."
}

function Get-CloneDrive { return (Split-Path -Qualifier $CloneRoot).TrimEnd(':') }

function Assert-DiskFor([int]$Count) {
    # Full clones copy the whole disk; linked clones only hold deltas. A full clone drive does not
    # fail the clone cleanly - the VM pauses later at a hidden nogui dialog.
    $drive  = Get-CloneDrive
    $freeGB = (Get-PSDrive $drive).Free / 1GB
    if ($CloneType -eq 'full') {
        $cloneGB = (Get-ChildItem (Split-Path $Golden) -Filter *.vmdk | Measure-Object Length -Sum).Sum / 1GB
    } else {
        $cloneGB = 1
    }
    $needGB = $Count * ($cloneGB + $MemMB / 1024) + 5
    if ($freeGB -lt $needGB) {
        throw ('Not enough disk on {0}: {1:N1} GB free, ~{2:N1} GB needed for {3} {4} clone(s).' -f $drive, $freeGB, $needGB, $Count, $CloneType)
    }
    Write-Host ('Disk check: {0:N1} GB free on {1}:, ~{2:N1} GB needed.' -f $freeGB, $drive, $needGB)
}

function Get-VmDiagnostics([string]$Vmx) {
    $tools = try { Invoke-Vmrun checkToolsState $Vmx } catch { 'n/a' }
    $free  = (Get-PSDrive (Get-CloneDrive)).Free / 1GB
    Write-Host ('Diagnostics: tools state {0} | free on clone drive {1:N1} GB | host RAM available {2} MB' -f $tools, $free, (Get-AvailableMB))
    $log = Join-Path (Split-Path $Vmx) 'vmware.log'
    if (Test-Path $log) {
        Select-String -Path $log -Pattern 'Msg_Question|outofspace|Not enough|insufficient' |
            Select-Object -Last 10 | ForEach-Object { Write-Host "  $($_.Line)" }
    }
    Write-Host 'If a question is pending, open the .vmx in the Workstation GUI to see the dialog.'
}

# ------------------------------------------------------------------ helpers: Prometheus

function Get-PromVector([string]$Query) {
    $r = Invoke-RestMethod -Uri "$Prom/api/v1/query" -Method Get -Body @{ query = $Query }
    return @($r.data.result)
}

function Test-RunnerUp([string]$Runner) {
    $v = @(Get-PromVector "up{job=`"node-runner-ephemeral`",runner_name=`"$Runner`"}")
    return ($v.Count -gt 0 -and $v[0].value[1] -eq '1')
}

function Test-RunnerKnown([string]$Runner) {
    return (@(Get-PromVector "up{job=`"node-runner-ephemeral`",runner_name=`"$Runner`"}").Count -gt 0)
}

function Get-FleetSize {
    $v = @(Get-PromVector 'count(up{job="node-runner-ephemeral"} == 1)')
    if ($v.Count -eq 0) { return 0 }
    return [int]$v[0].value[1]
}

function Get-AlertStates([string]$Name) {
    # '' when the alert is inactive (no ALERTS series), else e.g. 'pending' or 'firing'
    $v = @(Get-PromVector "ALERTS{alertname=`"$Name`"}")
    return (($v | ForEach-Object { $_.metric.alertstate }) | Sort-Object -Unique) -join ','
}

function Show-State([string]$S) { if ($S) { return $S } else { return 'inactive' } }

function Wait-Until([scriptblock]$Condition, [int]$TimeoutSec, [string]$What) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        if (& $Condition) { return $true }
        Start-Sleep -Seconds 2
    }
    Write-Warning "Timed out after ${TimeoutSec}s: $What"
    return $false
}

function Wait-Alert([string]$Name, [ValidateSet('firing', 'resolved')][string]$Want, [int]$TimeoutSec) {
    # Logs every state change on the way (inactive -> pending -> firing -> inactive).
    $script:seen = $null
    return (Wait-Until {
        $s = Get-AlertStates $Name
        if ($s -ne $script:seen) {
            Add-RunEvent ('{0}: {1}' -f $Name, (Show-State $s))
            $script:seen = $s
        }
        if ($Want -eq 'firing') { $s -match 'firing' } else { -not $s }
    } $TimeoutSec "$Name $Want")
}

# Raw samples via a range selector at a fixed evaluation time: real scrape / rule-evaluation
# timestamps, no query_range step interpolation.
function Get-PromSamples([string]$Name, [string]$Selector, [double]$From, [double]$To) {
    $range = [int][math]::Ceiling($To - $From)
    $r = Invoke-RestMethod -Uri "$Prom/api/v1/query" -Method Get -Body @{
        query = $Selector + "[$($range)s]"
        time  = $To.ToString('F3', $Inv)
    }
    foreach ($s in @($r.data.result)) {
        $props = @($s.metric.PSObject.Properties | Where-Object { $_.Name -notin '__name__', 'alertstate' } | Sort-Object Name)
        $key   = ($props | ForEach-Object { '{0}={1}' -f $_.Name, $_.Value }) -join ','
        foreach ($v in @($s.values)) {
            [pscustomobject]@{
                query       = $Name
                time        = Format-Local ([double]$v[0])
                ts          = [double]$v[0]
                value       = [string]$v[1]
                alertname   = $s.metric.alertname
                alertstate  = $s.metric.alertstate
                runner_name = $s.metric.runner_name
                labels      = $key
            }
        }
    }
}

# ------------------------------------------------------------------ helpers: time, state, log

function Get-UnixNow { return [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0 }

function Format-Local([double]$Unix) {
    return [DateTimeOffset]::FromUnixTimeMilliseconds([long][math]::Round($Unix * 1000)).ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss.fff', $Inv)
}

function Format-Dur([double]$Sec) {
    $s    = [int][math]::Round($Sec)
    $sign = if ($s -lt 0) { '-' } else { '' }
    $s    = [math]::Abs($s)
    return ('{0}{1} min {2:00} s' -f $sign, [math]::Floor($s / 60), ($s % 60))
}

function Read-State {
    if (-not (Test-Path $stateFile)) { throw "No state file ($stateFile) - run -Phase Setup first." }
    $s = Get-Content $stateFile -Raw | ConvertFrom-Json
    $s.Runners = @($s.Runners)
    return $s
}

function Save-State { $script:State | ConvertTo-Json -Depth 4 | Set-Content $stateFile -Encoding UTF8 }

function Get-Runner([string]$Label) {
    return ($script:State.Runners | Where-Object { $_.Label -eq $Label } | Select-Object -First 1)
}

function Add-RunEvent([string]$What, [string]$Runner = '') {
    $ts = Get-Date -Format o
    [pscustomobject]@{ timestamp = $ts; event = $What; runner = $Runner } |
        Export-Csv -Path $script:State.EventsCsv -Append -NoTypeInformation -Encoding UTF8
    Write-Host ('{0}  {1,-44} {2}' -f $ts, $What, $Runner)
}

# ------------------------------------------------------------------ helpers: runners

function New-Clone([string]$Label) {
    # Unique path per run -> unique UUID -> unique MAC -> unique ephemeral-<mac> identity (M5)
    $name = "m2-$($script:State.RunId)-$Label"
    $vmx  = Join-Path $CloneRoot "$name\$name.vmx"
    Invoke-Vmrun clone $Golden $vmx $CloneType "-snapshot=$Snapshot" "-cloneName=$name" | Out-Null
    Set-VmxValue $vmx 'memsize'  "$MemMB"
    Set-VmxValue $vmx 'numvcpus' "$VCpus"
    $entry = [pscustomobject]@{ Label = $Label; Vmx = $vmx; Runner = ''; Ip = '' }
    $script:State.Runners = @($script:State.Runners) + $entry
    Save-State
    Add-RunEvent "clone created ($Label, $CloneType)"
    return $entry
}

function Start-Runner($r) {
    # Returns $true once the runner is up==1 in Prometheus. No manual registration:
    # the automatic firstboot -> file_sd path registers it.
    if (-not $Force) { Assert-MemoryFor 1 }
    try {
        Invoke-Vmrun start $r.Vmx nogui | Out-Null
    } catch {
        Write-Host 'Running VMs and their configured memory:'
        Show-RunningVmMemory
        throw "Start of runner $($r.Label) failed: $_  ('The operation was canceled' under nogui usually means host memory.)"
    }
    Add-RunEvent "vm started ($($r.Label))"

    try { $ip = Wait-GuestIp $r.Vmx $BootTimeout } catch { Get-VmDiagnostics $r.Vmx; throw }
    $r.Runner = Get-RunnerName $r.Vmx
    $r.Ip     = $ip
    Save-State
    Add-RunEvent "guest ip $ip ($($r.Label))" $r.Runner

    if (Wait-Until { Test-RunnerUp $r.Runner } $BootTimeout "$($r.Runner) up==1 in Prometheus") {
        Add-RunEvent "visible in Prometheus ($($r.Label))" $r.Runner
        return $true
    }
    Write-Warning "firstboot did not register $($r.Runner). Check: ssh packer@$ip `"sudo journalctl -u runner-firstboot -b --no-pager`""
    return $false
}

# ------------------------------------------------------------------ evidence summary

function Write-Summary($Samples, $T, [string]$RunDir) {
    $a = Get-Runner 'a'; $b = Get-Runner 'b'
    $upA    = @($Samples | Where-Object { $_.query -eq 'up' -and $_.runner_name -eq $a.Runner } | Sort-Object ts)
    $upB    = @($Samples | Where-Object { $_.query -eq 'up' -and $b.Runner -and $_.runner_name -eq $b.Runner } | Sort-Object ts)
    # Alert samples from before T1 (FleetEmpty firing while the fleet was empty before Setup) must not
    # count as reactions to the crash, so only samples from T1 on are used.
    $fe     = @($Samples | Where-Object { $_.alertname -eq 'EphemeralRunnerFleetEmpty' -and $_.ts -ge $T.T1 } | Sort-Object ts)
    $zo     = @($Samples | Where-Object { $_.alertname -eq 'EphemeralRunnerZombie' -and $_.ts -ge $T.T1 } | Sort-Object ts)
    $nd     = @($Samples | Where-Object { $_.query -eq 'nodeexporterdown' })
    $feFire = @($fe | Where-Object { $_.alertstate -eq 'firing' })
    $zoFire = @($zo | Where-Object { $_.alertstate -eq 'firing' })
    $down   = $upA | Where-Object { $_.value -eq '0' } | Select-Object -First 1
    $bUp    = $upB | Where-Object { $_.value -eq '1' } | Select-Object -First 1

    $L = New-Object System.Collections.Generic.List[string]
    $L.Add("M2 retest $($script:State.RunId)   crashed: $($a.Runner)   replacement: $($b.Runner)")
    $L.Add('')
    $L.Add('T1 hard stop issued              : ' + (Format-Local $T.T1))
    if ($down) {
        $L.Add(('first up==0 sample               : {0}   (T1 + {1})' -f (Format-Local $down.ts), (Format-Dur ($down.ts - $T.T1))))
    } else {
        $L.Add('first up==0 sample               : NONE FOUND')
    }
    if ($down -and $feFire.Count) {
        $L.Add(('FleetEmpty first firing sample   : {0}   (down + {1}; original run 2 min 09 s)' -f (Format-Local $feFire[0].ts), (Format-Dur ($feFire[0].ts - $down.ts))))
    } else {
        $L.Add('FleetEmpty first firing sample   : NONE FOUND')
    }
    if ($down -and $zoFire.Count) {
        $L.Add(('Zombie first firing sample       : {0}   (down + {1}; original run 5 min 09 s)' -f (Format-Local $zoFire[0].ts), (Format-Dur ($zoFire[0].ts - $down.ts))))
    } else {
        $L.Add('Zombie first firing sample       : NONE FOUND')
    }
    $L.Add('')
    if ($T.T2) {
        $L.Add('T2 zombie deregistered           : ' + (Format-Local $T.T2))
        if ($zoFire.Count) {
            $last = $zoFire[$zoFire.Count - 1]
            $L.Add(('Zombie last firing sample        : {0}   (T2 + {1})' -f (Format-Local $last.ts), (Format-Dur ($last.ts - $T.T2))))
        }
        if ($T.ZoResolved) { $L.Add('Zombie resolved (script poll)    : ' + (Format-Local $T.ZoResolved)) }
        if ($T.T3) {
            $gap = @($feFire | Where-Object { $_.ts -gt $T.T2 -and $_.ts -lt $T.T3 })
            $L.Add(('FleetEmpty firing between T2/T3  : {0}' -f $(if ($gap.Count) { "yes ($($gap.Count) samples)" } else { 'NO' })))
        }
    }
    $sets = @($fe | Select-Object -ExpandProperty labels -Unique).Count
    $repend = @($fe | Where-Object { $feFire.Count -and $_.alertstate -eq 'pending' -and $_.ts -gt $feFire[0].ts })
    $L.Add(('FleetEmpty label sets            : {0}   re-entered pending after firing: {1}' -f $sets, $(if ($repend.Count) { 'YES' } else { 'no' })))
    if ($sets -gt 1 -or $repend.Count) {
        $L.Add('  -> the alert instance changed during the run (likely at T2, up==0 branch -> absent() branch);')
        $L.Add('     the claim "FleetEmpty kept firing" does not hold as written. Check the rule''s labels.')
    }
    $L.Add('')
    if ($T.T3) {
        $L.Add('T3 replacement start issued      : ' + (Format-Local $T.T3))
        if ($bUp) { $L.Add('replacement first up==1 sample   : ' + (Format-Local $bUp.ts)) }
        if ($feFire.Count) {
            $last = $feFire[$feFire.Count - 1]
            $L.Add('FleetEmpty last firing sample    : ' + (Format-Local $last.ts))
        }
        if ($T.FeResolved) { $L.Add('FleetEmpty resolved (script poll): ' + (Format-Local $T.FeResolved)) }
    }
    $L.Add(('NodeExporterDown on ephemeral job: {0} samples (expected 0 after the scoping fix;' -f $nd.Count))
    $L.Add('  only meaningful if the rule keeps the job label - otherwise 0 proves nothing)')
    $L.Add('')
    $L.Add('Precision: up samples are quantised by the scrape interval, ALERTS samples by the rule')
    $L.Add('evaluation interval. An alert resolves at the first evaluation after its last firing sample.')
    $L.Add('')
    $from = [long](($T.T1 - 60) * 1000); $to = [long]($T.End * 1000)
    $L.Add("Grafana screenshot window (append to the dashboard URL): ?from=$from&to=$to")
    $L.Add(('  = {0} to {1}' -f (Format-Local ($T.T1 - 60)), (Format-Local $T.End)))

    $L | ForEach-Object { Write-Host $_ }
    $L | Set-Content (Join-Path $RunDir 'summary.txt') -Encoding UTF8
}

# ------------------------------------------------------------------ phases

switch ($Phase) {

'Setup' {
    if (Test-Path $stateFile) { throw "State file exists ($stateFile) - run -Phase Cleanup first." }
    if (Test-VmRunning $Golden) { throw 'Golden image is running - power it off first.' }

    # M2 must start from an empty registry: any leftover target would keep the fleet non-empty
    # or raise its own zombie alert.
    $left = @(Get-PromVector 'up{job="node-runner-ephemeral"}')
    if ($left.Count -gt 0) {
        $names = ($left | ForEach-Object { $_.metric.runner_name }) -join ' '
        throw "Prometheus still has ephemeral targets: $names. Clean up the previous run (e.g. .\m1-retest.ps1 -Phase Cleanup) or run 'sudo runner-lifecycle.sh deregister <name>' on the monitoring host."
    }

    Assert-DiskFor 2                          # a + pre-cloned replacement b
    if (-not $Force) { Assert-MemoryFor 1 }   # only one runner is ever powered on

    $snaps = (Invoke-Vmrun listSnapshots $Golden) -split "`r?`n" | ForEach-Object { $_.Trim() }
    if ($snaps -notcontains $Snapshot) {
        Invoke-Vmrun snapshot $Golden $Snapshot | Out-Null
        Write-Host "Created snapshot '$Snapshot' on the golden image."
    }

    $runId  = Get-Date -Format 'yyyyMMdd-HHmm'
    $runDir = Join-Path $CloneRoot "m2-$runId"
    New-Item -ItemType Directory -Path $runDir -Force | Out-Null
    $script:State = [pscustomobject]@{
        RunId = $runId; EventsCsv = "$runDir\events.csv"
        CloneType = $CloneType; MemMB = $MemMB; VCpus = $VCpus; Runners = @()
    }
    Save-State

    # Clone the replacement now, so T3 is a plain power-on and not a multi-minute copy mid-incident.
    $a = New-Clone 'a'
    $b = New-Clone 'b'

    if (-not (Start-Runner $a)) { throw "Runner a did not register - fix firstboot before -Phase Run." }

    # FleetEmpty was firing while the fleet was empty; the crash has to start from a resolved state.
    if (-not (Wait-Alert 'EphemeralRunnerFleetEmpty' 'resolved' $AlertTimeout)) {
        Write-Warning 'EphemeralRunnerFleetEmpty did not resolve with runner a up - check the rule before -Phase Run.'
    }
    $z = Get-AlertStates 'EphemeralRunnerZombie'
    if ($z) { Write-Warning "EphemeralRunnerZombie is $z - a stale target? Fix before -Phase Run." }

    Add-RunEvent ('T0 fleet size = {0}' -f (Get-FleetSize))
    Write-Host 'Setup complete. Open the dashboard (fleet size 1, one green row), then run -Phase Run.'
    Write-Host 'Have the SSH/sudo password for the monitoring host ready: T2 prompts for it.'
}

'Run' {
    $script:State = Read-State
    $a = Get-Runner 'a'; $b = Get-Runner 'b'
    $T = @{}

    # ---- T0: clean baseline
    $n     = Get-FleetSize
    $known = @(Get-PromVector 'up{job="node-runner-ephemeral"}').Count
    Add-RunEvent "T0 fleet size = $n, targets = $known"
    if ($n -ne 1 -or $known -ne 1 -or -not (Test-RunnerUp $a.Runner)) {
        throw "Baseline not clean: expected exactly runner a ($($a.Runner)) up and registered. Run Cleanup + Setup again."
    }
    foreach ($al in 'EphemeralRunnerFleetEmpty', 'EphemeralRunnerZombie') {
        $s = Get-AlertStates $al
        if ($s) { throw "$al is $s before the crash - baseline not clean." }
    }
    if (Test-VmRunning $b.Vmx) { throw 'Replacement b is already running - run Cleanup and Setup again.' }

    # ---- T1: crash. Hard power-off, no deregistration -> target stays in file_sd.
    Invoke-Vmrun stop $a.Vmx hard | Out-Null
    $T.T1 = Get-UnixNow
    Add-RunEvent 'T1 hard stop, target still registered (a)' $a.Runner
    if (Wait-Until { (Test-RunnerKnown $a.Runner) -and -not (Test-RunnerUp $a.Runner) } 90 "$($a.Runner) up==0") {
        Add-RunEvent 'up==0 observed (a)' $a.Runner
    }

    Wait-Alert 'EphemeralRunnerFleetEmpty' 'firing' $AlertTimeout | Out-Null
    Wait-Alert 'EphemeralRunnerZombie'     'firing' $AlertTimeout | Out-Null
    Add-RunEvent "holding ${HoldSeconds}s"
    Start-Sleep -Seconds $HoldSeconds

    # ---- T2: remove the corpse. Zombie should resolve, FleetEmpty must keep firing.
    ssh -t $MonHost "sudo runner-lifecycle.sh deregister $($a.Runner)"
    $T.T2 = Get-UnixNow
    Add-RunEvent 'T2 zombie deregistered (a)' $a.Runner
    if (Wait-Alert 'EphemeralRunnerZombie' 'resolved' $AlertTimeout) { $T.ZoResolved = Get-UnixNow }
    Start-Sleep -Seconds $GapSeconds
    Add-RunEvent ('FleetEmpty {0}s after T2: {1}' -f $GapSeconds, (Show-State (Get-AlertStates 'EphemeralRunnerFleetEmpty')))

    # ---- T3: replacement. Its first successful scrape should resolve FleetEmpty.
    $T.T3 = Get-UnixNow
    Add-RunEvent 'T3 replacement start (b)'
    $bUp = $false
    try { $bUp = Start-Runner $b } catch { Write-Warning "Replacement failed: $_" }
    if ($bUp) {
        if (Wait-Alert 'EphemeralRunnerFleetEmpty' 'resolved' $AlertTimeout) { $T.FeResolved = Get-UnixNow }
    }
    Start-Sleep -Seconds $TailSeconds
    $T.End = Get-UnixNow

    # ---- Evidence: raw samples from Prometheus, independent of the script's polling
    $from    = $T.T1 - 60
    $samples = @(Get-PromSamples 'up' 'up{job="node-runner-ephemeral"}' $from $T.End) +
               @(Get-PromSamples 'alerts' 'ALERTS{alertname=~"EphemeralRunnerFleetEmpty|EphemeralRunnerZombie"}' $from $T.End) +
               @(Get-PromSamples 'nodeexporterdown' 'ALERTS{alertname="NodeExporterDown",job="node-runner-ephemeral"}' $from $T.End)
    $runDir = Split-Path $script:State.EventsCsv
    $samples | Select-Object query, time, value, alertname, alertstate, runner_name, labels |
        Export-Csv (Join-Path $runDir 'samples.csv') -NoTypeInformation -Encoding UTF8

    Write-Host ''
    Write-Summary $samples $T $runDir
    Write-Host ''
    Write-Host "Run complete. Take the screenshot, then run -Phase Cleanup. Files: $runDir"
}

'Cleanup' {
    # Find clones on disk rather than trusting the state file, so an aborted Setup/Run is cleaned up too.
    if (Test-Path $stateFile) {
        $script:State = Read-State
        $filter = "m2-$($script:State.RunId)-*"
    } else {
        $script:State = $null
        $filter = 'm2-*-*-*'          # every M2 clone dir (m2-<date>-<time>-<label>)
        Write-Warning "No state file - cleaning up every M2 clone under $CloneRoot."
    }
    $clones = @(Get-ChildItem $CloneRoot -Directory -Filter $filter |
                ForEach-Object { Get-ChildItem $_.FullName -Filter *.vmx } |
                ForEach-Object { $_.FullName })
    $runnerNames = @()
    foreach ($vmx in $clones) {
        try { $runnerNames += Get-RunnerName $vmx } catch { }   # a clone that never booted has no MAC
    }

    # Deregister first, so stopping the replacement leaves no up==0 sample and raises no alert.
    if ($runnerNames.Count -gt 0) {
        $names = $runnerNames -join ' '
        ssh -t $MonHost "for n in $names; do sudo runner-lifecycle.sh deregister `$n; done"
        Wait-Until { @($runnerNames | Where-Object { Test-RunnerKnown $_ }).Count -eq 0 } 60 'targets dropped from Prometheus' | Out-Null
    }

    foreach ($vmx in $clones) {
        if (Test-VmRunning $vmx) {
            try   { Invoke-Vmrun stop $vmx soft | Out-Null }
            catch { Invoke-Vmrun stop $vmx hard | Out-Null }
            Wait-Until { -not (Test-VmRunning $vmx) } 120 "$vmx powered off" | Out-Null
        }
        try { Invoke-Vmrun deleteVM $vmx | Out-Null } catch { Write-Warning "deleteVM failed for $vmx ($_) - removing files" }
        Remove-Item (Split-Path $vmx) -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "deleted clone $vmx"
    }

    # GitLab keeps the API-created runner records (offline) even after a clean stop.
    if ($GitLab) {
        if (-not $Pat) {
            $sec = Read-Host 'GitLab admin PAT (api scope)' -AsSecureString
            $Pat = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
        }
        $hdr = @{ 'PRIVATE-TOKEN' = $Pat }
        $all = @(); $page = 1
        do {
            $batch = @(Invoke-RestMethod -Headers $hdr -Uri "$GitLab/api/v4/runners/all?per_page=100&page=$page")
            $all += $batch; $page++
        } while ($batch.Count -eq 100)
        foreach ($rn in $runnerNames) {
            $mac = $rn -replace '^ephemeral-', ''
            $all | Where-Object { $_.description -like "*$mac*" } | ForEach-Object {
                Invoke-RestMethod -Method Delete -Headers $hdr -Uri "$GitLab/api/v4/runners/$($_.id)" | Out-Null
                Write-Host "deleted GitLab runner #$($_.id)  $($_.description)"
            }
        }
    } else {
        Write-Warning 'GitLab runner records not deleted - pass -GitLab <url>, or delete them in Admin > CI/CD > Runners.'
    }

    if ($script:State) {
        Move-Item $stateFile (Join-Path (Split-Path $script:State.EventsCsv) 'state.json') -Force
        Write-Host "Cleanup complete. Run record kept in $(Split-Path $script:State.EventsCsv)"
    } else {
        Write-Host "Cleanup complete ($($clones.Count) clone(s) removed)."
    }
}
}
