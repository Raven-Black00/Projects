<#
 restart_node.ps1 (v2) - full restart package for Raven solo-mining stack.
 Order: preflight -> announce -> stop dashboard + ckpool (WSL) -> close Bitcoin Core cleanly
        -> start Core (same arguments) -> wait for RPC ready -> start ckpool + dashboard (WSL)
        -> restart Bitaxe (resets its session best) -> verify -> announce.
 Nothing is deleted. All-time best (dash_best.json) and ckpool logs are kept.
 Usage: powershell -ExecutionPolicy Bypass -File D:\restart_node.ps1 [-SkipBitaxe] [-NoVoice] [-DryRun]
#>
param(
    [switch]$SkipBitaxe,
    [switch]$NoVoice,
    [switch]$DryRun,
    [string]$Distro      = "Ubuntu",
    [string]$BitaxeIP    = "192.168.2.45",
    [string]$Conf        = "D:\bitcoin.conf",
    [string]$CoreExe     = "",
    [int]$RpcPort        = 8332,
    [int]$DashPort       = 8080,
    [int]$CoreTimeoutSec = 300,
    [int]$CoreCloseSec   = 180,
    [int]$LogMaxMB       = 5
)

$ErrorActionPreference = "Continue"
$LogPath = "D:\restart_node.log"
if ((Test-Path $LogPath) -and ((Get-Item $LogPath).Length -gt ($LogMaxMB * 1MB))) {
    Move-Item $LogPath ($LogPath + ".old") -Force -ErrorAction SilentlyContinue
}
Start-Transcript -Path $LogPath -Append | Out-Null

$script:problems = @()
$mutex = New-Object System.Threading.Mutex($false, "Global\RavenNodeRestart")
$hasLock = $false
$exitCode = 0

Add-Type -AssemblyName System.Speech
$synth = New-Object System.Speech.Synthesis.SpeechSynthesizer
function Say([string]$t) {
    Write-Host ("[say] " + $t)
    if (-not $NoVoice) { try { $synth.Speak($t) } catch { } }
}
function Step([string]$t) { Write-Host ("`n== " + $t + " ==") }
function Wsl([string]$cmd) {
    $o = & wsl.exe -d $Distro -- bash -lc $cmd 2>$null
    if ($o) { return (@($o) | ForEach-Object { "$_".Trim([char]0, ' ', "`r", "`n") } | Where-Object { $_ -ne "" }) }
    return @()
}
function WslLast([string]$cmd) { $r = @(Wsl $cmd); if ($r.Count) { return $r[-1] } else { return "" } }
function Test-Port([string]$h, [int]$port, [int]$ms = 500) {
    $c = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $c.BeginConnect($h, $port, $null, $null)
        if ($iar.AsyncWaitHandle.WaitOne($ms) -and $c.Connected) { return $true }
        return $false
    } catch { return $false } finally { $c.Close() }
}
function Wait-Until([scriptblock]$test, [int]$timeoutSec, [int]$pollSec = 2) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $timeoutSec) {
        if (& $test) { return $true }
        Start-Sleep $pollSec
    }
    return $false
}
function Fail([string]$msg, [string]$voice) {
    Write-Host $msg
    Say $voice
    $script:exitCode = 1
}

try {
    if (-not $mutex.WaitOne(0)) {
        Write-Host "Another restart is already running. Exiting."
        $exitCode = 2
        return
    }
    $hasLock = $true

    # 0. Preflight (before anything is stopped)
    Step "Preflight"
    $null = & wsl.exe -l -q 2>$null
    $distros = @(& wsl.exe -l -q 2>$null | ForEach-Object { ("$_" -replace [char]0, '').Trim() } | Where-Object { $_ })
    if ($distros -and ($distros -notcontains $Distro)) {
        Fail ("WSL distro '" + $Distro + "' not found. Available: " + ($distros -join ", ")) "restart cancelled. distro not found"
        return
    }
    $p = Get-Process bitcoin-qt -ErrorAction SilentlyContinue | Select-Object -First 1
    $d = Get-Process bitcoind -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($d) {
        Fail "bitcoind (no GUI) is running. Stop it with bitcoin-cli stop, then run this script again." "restart cancelled. bitcoin d needs a manual stop"
        return
    }
    $exe = $CoreExe
    $argStr = ""
    if ($p) {
        $exe = $p.Path
        $cl = (Get-CimInstance Win32_Process -Filter ("ProcessId=" + $p.Id)).CommandLine
        if ($cl) {
            $cl = $cl.Trim()
            if ($cl.StartsWith('"')) {
                $end = $cl.IndexOf('"', 1)
                $argStr = $cl.Substring($end + 1).Trim()
            } else {
                $m = [regex]::Match($cl, '^.*?\.exe\s*', 'IgnoreCase')
                if ($m.Success) { $argStr = $cl.Substring($m.Length).Trim() }
            }
        }
    }
    if (-not $exe) {
        foreach ($dir in @("C:\Program Files\Bitcoin", "C:\Program Files (x86)\Bitcoin", "D:\Bitcoin", "D:\Program Files\Bitcoin")) {
            $cand = Join-Path $dir "bitcoin-qt.exe"
            if (Test-Path $cand) { $exe = $cand; break }
            $cand = Join-Path $dir "daemon\bitcoin-qt.exe"
            if (Test-Path $cand) { $exe = $cand; break }
        }
    }
    if (-not $exe -or -not (Test-Path $exe)) {
        Fail "Cannot find bitcoin-qt.exe. Re-run with -CoreExe 'C:\path\bitcoin-qt.exe'" "cannot find bitcoin core. restart stopped"
        return
    }
    if (-not $argStr) { $argStr = "-conf=$Conf" }
    $cli = Join-Path (Split-Path $exe) "bitcoin-cli.exe"
    if (-not (Test-Path $cli)) { $cli = Join-Path (Split-Path $exe) "daemon\bitcoin-cli.exe" }
    $hasCli = Test-Path $cli
    Write-Host ("Core exe : " + $exe)
    Write-Host ("Core args: " + $argStr)
    Write-Host ("CLI      : " + $(if ($hasCli) { $cli } else { "not found (port check only)" }))
    if ($DryRun) { Write-Host "DryRun: nothing was changed."; return }

    Say "raven node is shutting down for restart"

    # 1. Stop dashboard and pool inside WSL
    Step "Stopping dashboard and ckpool"
    $null = Wsl 'pkill -f "python3 dash.py"; pkill -x ckpool; pkill -f "^sleep 2147483647$"; true'
    $stopped = Wait-Until { (WslLast 'pgrep -x ckpool >/dev/null && echo yes || echo no') -eq "no" } 20 1
    if (-not $stopped) {
        Write-Host "ckpool did not stop in 20s, sending SIGKILL."
        $null = Wsl 'pkill -9 -x ckpool; true'
        Start-Sleep 2
    }
    Write-Host "ckpool stopped"

    # 2. Close Bitcoin Core cleanly
    Step "Closing Bitcoin Core"
    $coreOk = $true
    if ($p) {
        $null = $p.CloseMainWindow()
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while (-not $p.HasExited -and $sw.Elapsed.TotalSeconds -lt $CoreCloseSec) {
            Write-Host -NoNewline "."
            Start-Sleep 5
            $p.Refresh()
        }
        Write-Host ""
        if (-not $p.HasExited) {
            Write-Host "Core did not close within the timeout. Close it manually. Restarting pool against the running Core."
            $coreOk = $false
            $script:problems += "Core did not close"
        } else {
            Write-Host "Core closed cleanly."
        }
    } else {
        Write-Host "Core was not running."
    }

    # 3. Start Core
    if ($coreOk) {
        Step "Starting Bitcoin Core"
        Write-Host ("Launching: " + $exe + " " + $argStr)
        Start-Process -FilePath $exe -ArgumentList $argStr
    }

    # 4. Wait for RPC to be ready
    Step "Waiting for Core RPC"
    $ready = Wait-Until {
        if (-not (Test-Port "127.0.0.1" $RpcPort)) { return $false }
        if ($hasCli) {
            $null = & $cli "-conf=$Conf" getblockchaininfo 2>&1
            return ($LASTEXITCODE -eq 0)
        }
        return $true
    } $CoreTimeoutSec 3
    if ($ready) {
        Write-Host "Core RPC is ready."
        if (-not $hasCli) { Start-Sleep 45 }
    } else {
        $script:problems += "Core RPC did not become ready"
        Write-Host "Core RPC never became ready."
    }

    # 5. Start ckpool and dashboard (kept alive by a minimized WSL window)
    Step "Starting ckpool and dashboard"
    $inner = @'
nohup ~/start_pool.sh >> ~/start_pool.out 2>&1 &
sleep 6
cd ~/ckpool
nohup python3 dash.py > dash.out 2>&1 &
exec sleep 2147483647
'@
    $inner = $inner -replace "`r", ""
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($inner))
    $wslArgs = "-d $Distro -- bash -lc `"echo $b64 | base64 -d > /tmp/rn_start.sh; exec bash /tmp/rn_start.sh`""
    Start-Process -FilePath "wsl.exe" -ArgumentList $wslArgs -WindowStyle Minimized
    $null = Wait-Until { (WslLast ('curl -s -m 3 -o /dev/null -w "%{http_code}" http://127.0.0.1:' + $DashPort + '/')) -eq "200" } 60 2

    # 6. Restart Bitaxe
    if (-not $SkipBitaxe) {
        Step "Restarting Bitaxe at $BitaxeIP"
        try {
            Invoke-RestMethod -Method Post -Uri ("http://" + $BitaxeIP + "/api/system/restart") -TimeoutSec 8 | Out-Null
            Write-Host "Bitaxe restart sent. Its session best is now reset."
            Start-Sleep 5
            $back = Wait-Until {
                try { $null = Invoke-RestMethod -Uri ("http://" + $BitaxeIP + "/api/system/info") -TimeoutSec 3; $true } catch { $false }
            } 60 3
            if ($back) { Write-Host "Bitaxe is back online." } else { $script:problems += "Bitaxe did not come back" }
        } catch {
            $script:problems += "Bitaxe restart failed"
            Write-Host ("Bitaxe restart failed: " + $_.Exception.Message)
        }
    }

    # 7. Verify
    Step "Verifying"
    $ck = WslLast 'pgrep -x ckpool > /dev/null && echo yes || echo no'
    $ds = WslLast ('curl -s -m 5 -o /dev/null -w "%{http_code}" http://127.0.0.1:' + $DashPort + '/')
    Write-Host ("ckpool running: " + $ck)
    Write-Host ("dashboard HTTP: " + $ds)
    if ($ck -ne "yes") { $script:problems += "ckpool is not running" }
    if ($ds -ne "200") { $script:problems += "dashboard not answering" }

    if ($script:problems.Count -eq 0) {
        Say "raven node is back online"
    } else {
        Write-Host ("Problems: " + ($script:problems -join "; "))
        Say "raven node restarted with errors. check the log"
        $exitCode = 1
    }
}
catch {
    Write-Host ("Unhandled error: " + $_.Exception.Message)
    $exitCode = 1
}
finally {
    if ($hasLock) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
    Stop-Transcript | Out-Null
    exit $exitCode
}
