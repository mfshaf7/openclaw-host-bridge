param(
  [switch]$Loop,
  [int]$IntervalSeconds = 30
)

$ErrorActionPreference = "Stop"

$runtimeDir = if ($env:OPENCLAW_WINDOWS_HEALTH_RUNTIME_DIR) {
  $env:OPENCLAW_WINDOWS_HEALTH_RUNTIME_DIR
} else {
  Join-Path $PSScriptRoot ".runtime"
}
$snapshotPath = Join-Path $runtimeDir "windows-health.json"
$logPath = Join-Path $runtimeDir "windows-health.log"

function Write-HealthLog {
  param(
    [string]$Message
  )

  New-Item -ItemType Directory -Force -Path $runtimeDir | Out-Null
  Add-Content -LiteralPath $logPath -Value ("[{0}] {1}" -f (Get-Date).ToString("s"), $Message)
}

function Get-DisplayInfo {
  Add-Type -AssemblyName System.Windows.Forms
  $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
  [pscustomobject]@{
    Width  = $bounds.Width
    Height = $bounds.Height
  }
}

function Get-CpuState {
  $cpuKey = "HKLM:\HARDWARE\DESCRIPTION\System\CentralProcessor\0"
  try {
    $cpu = Get-ItemProperty -Path $cpuKey
    return @{
      model    = $cpu.ProcessorNameString
      clockMhz = if ($cpu."~MHz") { [int]$cpu."~MHz" } else { $null }
    }
  } catch {
    return @{
      model    = $env:PROCESSOR_IDENTIFIER
      clockMhz = $null
    }
  }
}

function Get-PublicIpState {
  foreach ($url in @("http://ifconfig.me/ip", "https://api.ipify.org")) {
    try {
      $value = (Invoke-WebRequest -UseBasicParsing -Uri $url -TimeoutSec 3).Content.Trim()
      if ($value) {
        return @{
          ok       = $true
          address  = $value
          provider = "windows:web"
        }
      }
    } catch {
    }
  }
  return @{
    ok = $false
  }
}

function Get-NvidiaGpuState {
  $paths = @(
    (Join-Path $env:ProgramFiles "NVIDIA Corporation\NVSMI\nvidia-smi.exe"),
    (Join-Path $env:SystemRoot "System32\nvidia-smi.exe")
  )
  $exe = $paths | Where-Object { Test-Path $_ } | Select-Object -First 1
  if (-not $exe) {
    return $null
  }

  try {
    $line = & $exe --query-gpu=name,temperature.gpu,utilization.gpu,memory.used,memory.total,clocks.current.graphics --format=csv,noheader,nounits |
      Select-Object -First 1
    if (-not $line) {
      return $null
    }
    $parts = $line.Split(",") | ForEach-Object { $_.Trim() }
    return @{
      name               = $parts[0]
      temperatureC       = [int]$parts[1]
      utilizationPercent = [int]$parts[2]
      vramUsedBytes      = [int64]$parts[3] * 1MB
      vramTotalBytes     = [int64]$parts[4] * 1MB
      clockMhz           = [int]$parts[5]
    }
  } catch {
    return $null
  }
}

function Get-OllamaState {
  try {
    $response = Invoke-WebRequest -UseBasicParsing -Uri "http://127.0.0.1:11434/api/tags" -TimeoutSec 3
    $tags = $response.Content | ConvertFrom-Json
    if ($tags.models -isnot [array]) { throw "Invalid Ollama response" }
    return @{
      ok     = $true
      status = [int]$response.StatusCode
      body   = $tags
    }
  } catch {
    return @{
      ok    = $false
      error = $_.Exception.Message
    }
  }
}

function Get-OllamaExeSignature {
  $candidates = @(
    (Join-Path $env:LOCALAPPDATA "Programs\Ollama\ollama.exe")
  )

  $command = Get-Command "ollama.exe" -ErrorAction SilentlyContinue
  if ($command -and $command.Source) {
    $candidates += $command.Source
  }

  foreach ($candidate in ($candidates | Where-Object { $_ } | Select-Object -Unique)) {
    if (Test-Path -LiteralPath $candidate) {
      $item = Get-Item -LiteralPath $candidate
      return "{0}|{1}|{2}" -f $item.FullName, $item.Length, $item.LastWriteTimeUtc.Ticks
    }
  }

  return ""
}

# The state file is evidence only. It never selects a target or authorizes repair.
$ollamaRecoveryStatePath = Join-Path $runtimeDir "ollama-recovery-state.json"
$routeState = @{
  ollamaOk = $false
  ollamaSignature = ""
  lastObservedUtc = ""
  lastCheckedUtc = ""
  lastAttemptUtc = ""
  lastRepairUtc = ""
  lastReason = ""
  routeStatus = "pending"
}
$nextCheck = [DateTime]::MinValue
$attempted = @{}
$pendingRepair = $false
$probeProgram = @'
"""Fixed Windows monitor helper. Read as stdin with /usr/bin/python3 -I -B.
Only the explicit repair mode can write. No shell, path or target from the caller.
"""
import ipaddress
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

HOSTS = Path("/etc/hosts")
ALIASES = {"host.docker.internal", "gateway.docker.internal"}
URL = "http://host.docker.internal:11434/api/tags"
KUBE = ("/usr/local/bin/k3s", "kubectl", "--request-timeout=8s")
ENV = {"PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
       "KUBECONFIG": "/etc/rancher/k3s/k3s.yaml", "HOME": "/nonexistent"}


def run(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True,
                          timeout=12, env=ENV, stdin=subprocess.DEVNULL).stdout


def request(address=None):
    args = ["/usr/bin/curl", "-q", "--noproxy", "*", "-fsS", "--max-time", "4",
            "--max-filesize", "2097152"]
    if address:
        args += ["--resolve", f"host.docker.internal:11434:{address}"]
    try:
        data = json.loads(run(*args, URL))
    except subprocess.CalledProcessError as exc:
        if exc.returncode in (6, 7, 28):  # DNS, connect, transfer timeout
            return False
        raise
    if not isinstance(data.get("models"), list):
        raise ValueError("unexpected response")
    return True


def gateway():
    routes = json.loads(run("/usr/sbin/ip", "-j", "-4", "route", "show", "default"))
    if len(routes) != 1 or routes[0]["dev"] != "eth0":
        raise ValueError("ambiguous route")
    addr = ipaddress.IPv4Address(routes[0]["gateway"])
    if not any(addr in ipaddress.ip_network(cidr) for cidr in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")):
        raise ValueError("unexpected gateway")
    return str(addr)


def remap(text, addr):
    """Preserve every unrelated name and comment, including mixed alias lines."""
    kept, found = [], []
    for line in text.splitlines(keepends=True):
        record, separator, comment = line.partition("#")
        fields = record.split()
        matching = [name for name in fields[1:] if name.lower() in ALIASES]
        if not matching:
            kept.append(line)
            continue
        ipaddress.ip_address(fields[0])
        found.extend((fields[0], name.lower()) for name in matching)
        others = [name for name in fields[1:] if name.lower() not in ALIASES]
        if others:
            kept.append(" ".join([fields[0], *others]) + (" #" + comment if separator else "\n"))
        elif separator:
            kept.append("#" + comment)
    if sorted(found) == sorted((addr, name) for name in ALIASES):
        return text
    return "".join(kept).rstrip("\n") + f"\n{addr} host.docker.internal gateway.docker.internal\n"


def trusted_hosts():
    return (not HOSTS.is_symlink() and HOSTS.is_file() and HOSTS.stat().st_uid == 0
            and HOSTS.stat().st_nlink == 1 and not HOSTS.stat().st_mode & 0o022)


def restore_hosts(addr, reachable):
    if not trusted_hosts():
        raise ValueError("untrusted hosts file")
    original = HOSTS.read_text()
    updated = remap(original, addr)
    if not original.strip():
        raise ValueError("empty hosts file")
    if original == updated and reachable:
        return "unresolved"
    # Use a same-directory rename. Never truncate a busy or bind-mounted file.
    def replace(expected, contents):
        with tempfile.NamedTemporaryFile(dir=HOSTS.parent, mode="w", delete=False) as f:
            path = Path(f.name)
            try:
                f.write(contents)
                f.flush()
                os.fchmod(f.fileno(), HOSTS.stat().st_mode & 0o644)
                os.fsync(f.fileno())
                if not trusted_hosts() or HOSTS.read_text() != expected:
                    raise ValueError("hosts changed")
                os.replace(path, HOSTS)
            finally:
                path.unlink(missing_ok=True)
    if original != updated:
        replace(original, updated)
    try:
        answers = run("/usr/bin/getent", "ahostsv4", "host.docker.internal")
        if {line.split()[0] for line in answers.splitlines()} != {addr}:
            raise ValueError("unexpected lookup")
        if not reachable:
            return "forward-down"
        if not request():
            raise ValueError("route still down")
    except Exception:
        if original != updated:
            replace(updated, original)
        raise
    return "hosts-updated"


def gateway_reachable():
    healthy = True
    for ns in ("openclaw-stage", "openclaw"):
        args = (*KUBE, "-n", ns)
        raw = run(*args, "get", "deploy/openclaw-gateway", "--ignore-not-found", "-o", "json")
        if not raw.strip():
            continue
        deploy = json.loads(raw)
        replicas = deploy["spec"]["replicas"]
        if replicas == 0:
            continue
        if replicas != 1 or deploy["status"].get("readyReplicas") != replicas:
            raise ValueError("deployment not ready")
        # An exec failure cannot masquerade as a negative HTTP result.
        result = run(*args, "exec", "deploy/openclaw-gateway", "-c", "gateway", "--",
                     "sh", "-c", 'curl -q -fsS --noproxy "*" --max-time 4 -o /dev/null '
                     '-w "%{http_code}" http://host.docker.internal:11434/api/tags; '
                     'case $? in 0) echo ok;; 6|7|28) echo down;; *) exit 1;; esac').strip()
        if result == "000down":
            healthy = False
        elif result != "200ok":
            raise ValueError("inconclusive gateway probe")
    return healthy


def restore_dns(addr):
    args = (*KUBE, "-n", "kube-system")
    current = json.loads(run(*args, "get", "configmap/coredns", "-o", "json"))
    hosts = current["data"]["NodeHosts"]
    if not hosts.strip():
        raise ValueError("empty NodeHosts")
    mapped = remap(hosts, addr)
    if mapped == hosts:
        return "unresolved"
    patch = {"metadata": {"resourceVersion": current["metadata"]["resourceVersion"]},
             "data": {"NodeHosts": mapped}}
    run(*args, "patch", "configmap/coredns", "--type=merge", "-p", json.dumps(patch))
    return "dns-updated"


def check(mode, expected=None):
    if not request():
        if mode != "repair-wsl":
            return "wsl-down"
        addr = gateway()
        if addr != expected:
            return "unresolved"
        return restore_hosts(addr, request(addr))
    if mode == "repair-wsl":
        return "recheck"
    if gateway_reachable():
        return "healthy"
    if mode != "repair-dns":
        return "gateway-down"
    addr = gateway()
    if addr != expected or not request(addr):
        return "unresolved"
    return restore_dns(addr)


if __name__ == "__main__":
    if sys.argv[1:] != ["probe"] and (len(sys.argv) != 3 or sys.argv[1] not in ("repair-wsl", "repair-dns")):
        sys.exit(2)
    if (os.geteuid() == 0) != (sys.argv[1] == "repair-wsl"):
        sys.exit(2)
    try:
        print(check(*sys.argv[1:]))
    except Exception:
        # Transport errors, missing tools, bad responses and races are inconclusive.
        sys.exit(1)
'@

function Invoke-RouteProcess {
  param([ValidateSet("probe", "repair-wsl", "repair-dns", "running")][string]$Mode)
  $arguments = "--list --running --quiet"
  if ($Mode -ne "running") {
    $arguments = "-d Platform-Core"
    if ($Mode -eq "repair-wsl") { $arguments += " -u root" }
    $arguments += " --exec /usr/bin/python3 -ISB - $Mode"
    if ($Mode -ne "probe") {
      $address = Get-WSLAddress
      if ($address -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { throw "Invalid WSL address" }
      $arguments += " $address"
    }
  }
  $process = New-Object System.Diagnostics.Process
  $start = $process.StartInfo
  $start.FileName = Join-Path $env:SystemRoot "System32\wsl.exe"
  $start.Arguments = $arguments
  $start.UseShellExecute = $false
  $start.RedirectStandardInput = $true
  $start.RedirectStandardOutput = $true
  $start.RedirectStandardError = $true
  $start.CreateNoWindow = $true
  try {
    [void]$process.Start()
    $output = $process.StandardOutput.ReadToEndAsync()
    $errors = $process.StandardError.ReadToEndAsync()
    if ($Mode -ne "running") {
      $scriptInput = $process.StandardInput.WriteAsync($probeProgram)
      if (-not $scriptInput.Wait(5000)) { throw "Input timeout" }
    }
    $process.StandardInput.Close()
    if (-not $process.WaitForExit(20000)) { throw "Route timeout" }
    if ($process.ExitCode -ne 0 -or -not $output.Wait(1000) -or -not $errors.Wait(1000)) {
      throw "Inconclusive command"
    }
    if ($Mode -eq "running") {
      $names = ($output.Result -replace "\x00","") -split "\r?\n"
      if ($names -contains "Platform-Core") { return "running" }
      return "inactive"
    }
    return $output.Result.Trim()
  } catch {
    try { if (-not $process.HasExited) { $process.Kill() } } catch {}
    return "unknown"
  } finally {
    $process.Dispose()
  }
}

function Get-WSLAddress {
  $addresses = @(Get-NetIPAddress -AddressFamily IPv4 -AddressState Preferred -ErrorAction Stop |
    Where-Object { $_.InterfaceAlias -eq 'vEthernet (WSL)' })
  if ($addresses.Count -ne 1) { throw "Ambiguous WSL adapter" }
  return $addresses[0].IPAddress
}

function Invoke-RouteCheck {
  param([ValidateSet("probe", "repair-wsl", "repair-dns")][string]$Mode = "probe")
  $running = Invoke-RouteProcess running
  if ($running -ne "running") {
    if ($running -eq "inactive") { return "inactive" }
    return "unknown"
  }
  $value = Invoke-RouteProcess $Mode
  if ($Mode -eq "probe" -and $value -in @("healthy","gateway-down","wsl-down")) { return $value }
  if ($Mode -eq "repair-wsl" -and $value -in @("hosts-updated","forward-down","recheck","unresolved")) { return $value }
  if ($Mode -eq "repair-dns" -and $value -in @("dns-updated","healthy","unresolved")) { return $value }
  return "unknown"
}

function Get-StackTask {
  $task = Get-ScheduledTask -TaskName PlatformCoreHostStack -TaskPath '\' -ErrorAction Stop
  return $task.State
}

function Save-RouteState {
  $json = $routeState | ConvertTo-Json
  $encoding = New-Object System.Text.UTF8Encoding($false)
  [System.IO.File]::WriteAllText($ollamaRecoveryStatePath, $json, $encoding)
}

function Update-OllamaRoute {
  param([hashtable]$OllamaState, [datetime]$Now = [datetime]::UtcNow)
  $signature = Get-OllamaExeSignature
  $changed = $signature -and ($signature -ne $routeState.ollamaSignature)
  $returned = -not $routeState.ollamaOk
  $routeState.ollamaSignature = $signature
  $routeState.ollamaOk = [bool]$OllamaState.ok
  $routeState.lastObservedUtc = $Now.ToString("o")
  if (-not $routeState.ollamaOk) {
    $routeState.routeStatus = "offline"
    $routeState.lastReason = "windows-offline"
    Save-RouteState
    return
  }
  if ($Now -lt $script:nextCheck -and -not ($returned -or $changed)) {
    Save-RouteState
    return
  }

  $previous = $routeState.routeStatus
  $routeState.lastReason = if (-not $routeState.lastCheckedUtc) { "first-check" }
    elseif ($returned) { "api-recovered" } elseif ($changed) { "binary-changed" }
    elseif ($previous -eq "healthy") { "periodic" } else { "retry" }
  $script:nextCheck = $Now.AddSeconds(90)
  $routeState.lastCheckedUtc = $Now.ToString("o")
  $routeState.routeStatus = "unknown"
  try {
    $result = Invoke-RouteCheck
    $routeState.routeStatus = $result
    if ($result -eq "healthy") {
      if ($script:pendingRepair) {
        $routeState.lastRepairUtc = $Now.ToString("o")
        Write-HealthLog "Ollama route verified after recovery."
      }
      $script:attempted = @{}
      $script:pendingRepair = $false
      $script:nextCheck = $Now.AddMinutes(10)
    } elseif ($result -eq "inactive") {
      $script:nextCheck = $Now.AddMinutes(10)
    } elseif ($result -in @("wsl-down", "gateway-down") -and $previous -eq $result -and
              -not $script:attempted[$result] -and (Get-StackTask) -eq "Ready" -and (Get-OllamaState).ok) {
      # Two matching failures plus another check inside the repair helper.
      $script:attempted[$result] = $true
      $routeState.lastAttemptUtc = $Now.ToString("o")
      $routeState.routeStatus = "checking-repair"
      Save-RouteState
      $mode = if ($result -eq "wsl-down") { "repair-wsl" } else { "repair-dns" }
      $outcome = Invoke-RouteCheck $mode
      if ($outcome -eq "forward-down") {
        if ((Get-StackTask) -ne "Ready" -or -not (Get-OllamaState).ok) {
          throw "Host stack busy or Ollama offline"
        }
        Start-ScheduledTask -TaskName PlatformCoreHostStack -TaskPath '\' -ErrorAction Stop
        $outcome = "forward-requested"
      }
      $routeState.routeStatus = $outcome
      $script:pendingRepair = $script:pendingRepair -or $outcome -in @("hosts-updated","dns-updated","forward-requested")
      Write-HealthLog "Ollama route check after two failures ($result) returned $outcome."
    }
    if ($routeState.routeStatus -ne $previous) {
      Write-HealthLog "Ollama route state $($routeState.routeStatus), $($routeState.lastReason)."
    }
  } catch {
    $routeState.routeStatus = "unknown"
    Write-HealthLog "Ollama route check inconclusive. Check WSL, the adapter and host task."
  }
  Save-RouteState
}

function New-Snapshot {
  $cpu = Get-CpuState
  $displayInfo = Get-DisplayInfo
  $gpu = Get-NvidiaGpuState

  return @{
    generatedAt = (Get-Date).ToUniversalTime().ToString("o")
    panel       = @{
      cpu      = @{
        model    = $cpu.model
        clockMhz = $cpu.clockMhz
      }
      gpu      = $gpu
      ram      = @{
        clockMhz = $null
      }
      display  = @{
        width     = [int]$displayInfo.Width
        height    = [int]$displayInfo.Height
        refreshHz = $null
      }
      publicIp = Get-PublicIpState
    }
    ollama      = Get-OllamaState
  }
}

function Write-Snapshot {
  New-Item -ItemType Directory -Force -Path $runtimeDir | Out-Null
  $snapshot = New-Snapshot
  $json = $snapshot | ConvertTo-Json -Depth 10
  $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
  [System.IO.File]::WriteAllText($snapshotPath, $json, $utf8NoBom)
  return $snapshot
}

if ($MyInvocation.InvocationName -eq '.') { return }

do {
  try {
    $snapshot = Write-Snapshot
    if ($Loop) { Update-OllamaRoute $snapshot.ollama }
  } catch {
    Write-HealthLog $_
    if (-not $Loop) {
      throw
    }
  }

  if (-not $Loop) {
    break
  }

  Start-Sleep -Seconds ([Math]::Max(5, $IntervalSeconds))
} while ($true)
