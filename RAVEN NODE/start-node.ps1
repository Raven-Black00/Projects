<#
 Selene's Hearth - Solo Mining Node Startup (v2)
 Run in an ADMIN PowerShell:  powershell -ExecutionPolicy Bypass -File .\start-node.ps1
#>

# ===================== CONFIG - EDIT THESE =====================
$DataDir     = "D:"
$ConfFile    = "D:\bitcoin.conf"
$BitcoinDir  = "C:\Program Files\Bitcoin\daemon"
$Distro      = "Ubuntu"
$CkpoolDir   = "~/ckpool"
$CkpoolCmd   = "./src/ckpool -B -c ./ckpool.conf"
$TmuxSession = "ckpool"
$RpcPort     = 8332
$StratumPort = 3333
$WslSubnet   = "172.16.0.0/12"
$MinFreeGB   = 5
# ===============================================================

$ErrorActionPreference = "Continue"
$script:fail = 0
function Ok($m)   { Write-Host "[ OK ] $m" -ForegroundColor Green }
function Warn($m) { Write-Host "[WARN] $m" -ForegroundColor Yellow }
function Bad($m)  { Write-Host "[FAIL] $m" -ForegroundColor Red; $script:fail++ }
function Step($m) { Write-Host "`n=== $m ===" -ForegroundColor Cyan }
function Abort($m){ Bad $m; Write-Host "`nStartup halted." -ForegroundColor Red; exit 1 }

function Wsl-Run([string]$cmd) {
    $a = @(); if ($Distro) { $a += @("-d", $Distro) }
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($cmd))
    $out = & wsl.exe @a -- bash -c "echo $b64 | base64 -d | bash -l" 2>&1
    $out | ForEach-Object { ("$_" -replace "`0","").Trim() } | Where-Object { $_ -and $_ -notmatch '^wsl:' }
}
function Btc { & "$BitcoinDir\bitcoin-cli.exe" "-datadir=$DataDir" @args 2>&1 }

Step "0. Privileges"
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if ($isAdmin) { Ok "Running as administrator" } else { Abort "Run this in an ADMIN PowerShell." }

Step "1. Data drive"
$letter = $DataDir.Substring(0,1)
$drive = Get-PSDrive -Name $letter -ErrorAction SilentlyContinue
if (-not $drive) { Abort "Drive ${letter}: not found." }
$freeGB = [math]::Round($drive.Free/1GB,1)
if ($freeGB -lt $MinFreeGB) { Warn "Only $freeGB GB free on ${letter}:" } else { Ok "Drive ${letter}: present, $freeGB GB free" }
if (Test-Path $ConfFile) { Ok "Found $ConfFile" } else { Abort "Missing $ConfFile" }

Step "2. bitcoin.conf"
$conf = Get-Content $ConfFile
function ConfVal($k) { ($conf | Where-Object { $_ -match "^\s*$k\s*=" } | Select-Object -First 1) -replace "^\s*$k\s*=\s*","" }
$rpcUser = ConfVal "rpcuser"; $rpcPass = ConfVal "rpcpassword"
if (-not $rpcUser -or -not $rpcPass) { Abort "rpcuser/rpcpassword not found in conf." }
Ok "RPC credentials found for user '$rpcUser'"
if ((ConfVal "server") -eq "1") { Ok "server=1" } else { Warn "server=1 not set" }
if ((ConfVal "rpcbind") -and (ConfVal "rpcallowip")) { Ok "rpcbind / rpcallowip set" } else { Warn "Add rpcbind=0.0.0.0 and rpcallowip=$WslSubnet" }

Step "3. Bitcoin Core"
$null = Btc getblockcount
if ($LASTEXITCODE -ne 0) {
    if (Get-Process bitcoind, bitcoin-qt -ErrorAction SilentlyContinue) {
        Warn "Bitcoin process running but RPC not ready, waiting..."
    } else {
        Write-Host "Starting bitcoind..."
        Start-Process "$BitcoinDir\bitcoind.exe" -ArgumentList "-datadir=$DataDir" -WindowStyle Minimized
    }
    $ready = $false
    for ($i=0; $i -lt 90; $i++) {
        Start-Sleep 2
        $null = Btc getblockcount
        if ($LASTEXITCODE -eq 0) { $ready = $true; break }
        if ($i % 5 -eq 0) { Write-Host "  waiting for RPC... ($($i*2)s)" }
    }
    if (-not $ready) { Abort "RPC did not come up in 180s. Check $DataDir\debug.log" }
}
Ok "Bitcoin Core RPC responding"
$info = (Btc getblockchaininfo | Out-String) | ConvertFrom-Json
if ($info.chain -eq "main") { Ok "Chain: main" } else { Bad "Chain is $($info.chain)" }
if ($info.initialblockdownload) { Bad "Still in initial block download" } else { Ok "Not in IBD" }
if ($info.blocks -eq $info.headers) { Ok "Synced: block $($info.blocks)" } else { Bad "Behind: $($info.blocks)/$($info.headers)" }
$age = [int]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $info.time)
if ($age -gt 7200) { Warn "Tip block is $([math]::Round($age/3600,1)) h old" } else { Ok "Tip block age: $([math]::Round($age/60)) min" }
$net = (Btc getnetworkinfo | Out-String) | ConvertFrom-Json
if ($net.connections -ge 3) { Ok "Peers: $($net.connections)" } else { Warn "Low peer count: $($net.connections)" }
if ($info.pruned) { Ok "Pruned node (fine for ckpool solo)" }

Step "4. WSL2"
$null = Wsl-Run "echo up"
if ($LASTEXITCODE -ne 0) { Abort "WSL distro '$Distro' failed to start." } else { Ok "WSL distro '$Distro' is running" }
$ipRx = '^\d{1,3}(\.\d{1,3}){3}$'
$hostIp = @(Wsl-Run "ip route | grep default | awk '{print `$3}'" | Where-Object { $_ -match $ipRx })[0]
$wslIp  = @(Wsl-Run "hostname -I | awk '{print `$1}'" | Where-Object { $_ -match $ipRx })[0]
if ($hostIp -and $wslIp) { Ok "Windows host (from WSL): $hostIp | WSL IP: $wslIp" } else { Abort "Could not read WSL IPs." }

Step "5. Firewall"
if (-not (Get-NetFirewallRule -DisplayName "Bitcoin RPC WSL" -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -DisplayName "Bitcoin RPC WSL" -Direction Inbound -Protocol TCP -LocalPort $RpcPort -RemoteAddress $WslSubnet -Action Allow | Out-Null
    Ok "Created rule: RPC $RpcPort from $WslSubnet only"
} else { Ok "RPC firewall rule exists" }
if (-not (Get-NetFirewallRule -DisplayName "Stratum ckpool" -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -DisplayName "Stratum ckpool" -Direction Inbound -Protocol TCP -LocalPort $StratumPort -RemoteAddress LocalSubnet -Action Allow | Out-Null
    Ok "Created rule: stratum $StratumPort from LAN only"
} else { Ok "Stratum firewall rule exists" }

Step "6. RPC bridge (WSL -> Windows)"
$body = '{"jsonrpc":"1.0","method":"getblockcount","params":[]}'
$curl = "curl -s -m 8 --user '${rpcUser}:${rpcPass}' --data-binary '$body' http://${hostIp}:${RpcPort}/"
$resp = (Wsl-Run $curl) -join ""
if ($resp -match '"result":(\d+)') { Ok "WSL reached RPC, block height $($Matches[1])" }
else { Abort "WSL cannot reach RPC at ${hostIp}:$RpcPort. Response: '$resp'" }

Step "7. ckpool"
$null = Wsl-Run "command -v tmux"
if ($LASTEXITCODE -ne 0) { Warn "tmux missing. In WSL: sudo apt install -y tmux" }
$null = Wsl-Run "cd $CkpoolDir && test -f ckpool.conf"
if ($LASTEXITCODE -ne 0) { Abort "ckpool.conf not found in $CkpoolDir" }
$confChk = (Wsl-Run "cd $CkpoolDir && grep -E 'url|btcaddress' ckpool.conf") -join " "
if ($confChk -match [regex]::Escape($hostIp)) { Ok "ckpool.conf url matches current host IP" }
else { Warn "ckpool.conf btcd url does not contain $hostIp - update it if ckpool cannot connect." }
if ($confChk -match "btcaddress") { Ok "btcaddress present" } else { Warn "No btcaddress in ckpool.conf" }
$running = (Wsl-Run "pgrep -x ckpool | head -1") -join ""
if ($running -match '^\d+$') { Ok "ckpool already running (PID $running)" }
else {
    Write-Host "Starting ckpool in tmux session '$TmuxSession'..."
    $null = Wsl-Run "tmux kill-session -t $TmuxSession 2>/dev/null; cd $CkpoolDir && tmux new-session -d -s $TmuxSession '$CkpoolCmd'"
    Start-Sleep 5
    $running = (Wsl-Run "pgrep -x ckpool | head -1") -join ""
    if ($running -match '^\d+$') { Ok "ckpool started (PID $running)" }
    else { Bad "ckpool did not stay up. Run: wsl -d $Distro -- tmux attach -t $TmuxSession" }
}
$listen = (Wsl-Run "ss -ltn | grep ':$StratumPort '") -join ""
if ($listen) { Ok "ckpool listening on $StratumPort inside WSL" } else { Bad "Nothing listening on $StratumPort in WSL" }

Step "8. LAN port forward"
& netsh interface portproxy delete v4tov4 listenport=$StratumPort listenaddress=0.0.0.0 2>&1 | Out-Null
& netsh interface portproxy add v4tov4 listenport=$StratumPort listenaddress=0.0.0.0 connectport=$StratumPort connectaddress=$wslIp | Out-Null
Ok "Forwarding 0.0.0.0:$StratumPort -> ${wslIp}:$StratumPort"
$lanIp = (Get-NetIPConfiguration | Where-Object { $_.IPv4DefaultGateway -and $_.NetAdapter.Status -eq "Up" } | Select-Object -First 1).IPv4Address.IPAddress
$t = Test-NetConnection -ComputerName $lanIp -Port $StratumPort -WarningAction SilentlyContinue
if ($t.TcpTestSucceeded) { Ok "Stratum reachable at ${lanIp}:$StratumPort" } else { Bad "Stratum not reachable at ${lanIp}:$StratumPort" }

Step "Summary"
Write-Host "Block height : $($info.blocks)"
Write-Host "Miner URL    : stratum+tcp://${lanIp}:$StratumPort"
Write-Host "Miner user   : YOUR_BTC_ADDRESS.workername   Password: x"
if ($script:fail -eq 0) { Write-Host "`nAll checks passed. May the blocks fall in your favor." -ForegroundColor Green }
else { Write-Host "`n$($script:fail) check(s) failed. Review the red lines above." -ForegroundColor Red }
