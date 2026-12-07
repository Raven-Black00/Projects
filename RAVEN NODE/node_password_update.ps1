# node_password_update.ps1 (v5) - ONE file: rotates the Bitcoin Core RPC login for ckpool
# and restarts the whole node chain. Self-elevates to admin. Never prints the password.
# ErrorActionPreference stays 'Continue' on purpose (PS 5.1 treats native stderr as fatal under 'Stop').

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Start-Process powershell -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    exit
}
$ErrorActionPreference = 'Continue'
Set-Location C:\

# ---- EDIT THESE ----
$Distro      = 'Ubuntu'
$WslUser     = 'raven'
$RpcUser     = 'btcminer'
$DataDir     = "$env:APPDATA\Bitcoin"
$BitcoinD    = 'C:\Program Files\Bitcoin\daemon\bitcoind.exe'
$BitcoinCli  = 'C:\Program Files\Bitcoin\daemon\bitcoin-cli.exe'
$Python      = 'python'
$StratumPort = 3333
$StartDash   = $false
$DashCmd     = 'python3 ~/dash.py'
# --------------------

function Step($m){ Write-Host "`n== $m" -ForegroundColor Cyan }
function Die($m){ Write-Host "`nERROR: $m" -ForegroundColor Red; Read-Host 'Press Enter to close'; exit 1 }
function CoreRunning { [bool](Get-Process bitcoind,bitcoin-qt -ErrorAction SilentlyContinue) }
function WaitCoreExit($sec) { $t=0; while ((CoreRunning) -and $t -lt $sec) { Start-Sleep 2; $t += 2 }; -not (CoreRunning) }
# NOTE: 'cli' is a built-in PowerShell alias for Clear-Item, so this function must not be named Cli.
function BtcRpc { param([string[]]$a, [string]$stdin)
    if ($stdin) { $o = $stdin | & $BitcoinCli "-datadir=$DataDir" @a 2>&1 }
    else        { $o = & $BitcoinCli "-datadir=$DataDir" @a 2>&1 }
    $script:cliRc = $LASTEXITCODE; $o
}
function WslRun([string]$cmd) { & wsl.exe -d $Distro -u $WslUser -- bash -lc $cmd 2>&1 | Where-Object { $_ -notmatch 'Failed to translate' } }
function WslWrite([string]$text, [string]$cmd) { $text | & wsl.exe -d $Distro -u $WslUser -- bash -c $cmd 2>&1 | Where-Object { $_ -notmatch 'Failed to translate' } | Out-Null }

$conf  = Join-Path $DataDir 'bitcoin.conf'
$stamp = Get-Date -f 'yyyyMMdd-HHmmss'
if (-not (Test-Path $conf)) { Die "Not found: $conf" }
if (-not (Test-Path $BitcoinCli)) { Die "Not found: $BitcoinCli" }
Write-Host "Node password update v5. Using config: $conf"

Step '1. Back up configs'
Copy-Item $conf "$conf.bak-$stamp" -ErrorAction Stop
WslRun "cp ~/ckpool/ckpool.conf ~/ckpool/ckpool.conf.bak-$stamp 2>/dev/null; cp ~/start_pool.sh ~/start_pool.sh.bak-$stamp 2>/dev/null; cp ~/ckpool/gen_conf.sh ~/ckpool/gen_conf.sh.bak-$stamp 2>/dev/null; true" | Out-Null
Write-Host "Backups tagged $stamp"

Step '2. Generate new credentials (not displayed)'
$tmpPy = Join-Path $env:TEMP 'rpcgen.py'
@'
import os, hmac, json, base64
from hashlib import sha256
from sys import argv
user = argv[1]
pw = base64.urlsafe_b64encode(os.urandom(32)).decode().rstrip('=')
salt = os.urandom(16).hex()
h = hmac.new(salt.encode(), pw.encode(), sha256).hexdigest()
print(json.dumps({"pass": pw, "line": f"rpcauth={user}:{salt}${h}"}))
'@ | Set-Content $tmpPy -Encoding ascii
$cred = & $Python $tmpPy $RpcUser | ConvertFrom-Json
Remove-Item $tmpPy -Force -ErrorAction SilentlyContinue
if (-not $cred.pass) { Die 'Credential generation failed (is python on PATH?)' }
Write-Host 'New credentials generated'

Step '3. Stop ckpool and Core'
WslRun "pkill -x ckpool 2>/dev/null; true" | Out-Null
if (CoreRunning) {
    $null = BtcRpc @('stop')
    if (-not (WaitCoreExit 30)) {
        Write-Host 'Core did not stop (running login probably differs from the config file).' -ForegroundColor Yellow
        $sec = Read-Host "Type the password Core is CURRENTLY running with for '$RpcUser' (hidden), or press Enter to stop Core yourself" -AsSecureString
        $plain = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
        if ($plain) { $null = BtcRpc @("-rpcuser=$RpcUser",'-stdinrpcpass','stop') $plain; $plain = $null }
        if (-not (WaitCoreExit 60)) {
            Read-Host 'Close Core yourself (Bitcoin Core: File > Exit), wait until it is gone, then press Enter'
        }
    }
    if (-not (WaitCoreExit 120)) { Die 'Core is still running. Stop it, then run this script again.' }
}
Write-Host 'Core stopped'

Step '4. Update bitcoin.conf'
$lines = Get-Content $conf | Where-Object {
    $_ -notmatch '^\s*rpcuser\s*=' -and
    $_ -notmatch '^\s*rpcpassword\s*=' -and
    $_ -notmatch "^\s*rpcauth\s*=\s*$([regex]::Escape($RpcUser)):"
}
$lines += $cred.line
Set-Content -Path $conf -Value $lines -Encoding ascii -ErrorAction Stop
Write-Host 'Old rpcuser/rpcpassword/rpcauth removed, new rpcauth added'

Step '5. Write private rpc.env and new start_pool.sh in WSL'
WslWrite "RPC_USER=$RpcUser`nRPC_PASS='$($cred.pass)'`n" "tr -d '\015' > ~/ckpool/rpc.env; chmod 600 ~/ckpool/rpc.env"
$pool = @'
#!/usr/bin/env bash
source "$HOME/ckpool/rpc.env"
"$HOME/ckpool/gen_conf.sh"
CONF="$HOME/ckpool/ckpool.conf"
sed -i -E "/\"auth\"/s|: *\"[^\"]*\"|: \"$RPC_USER\"|; /\"pass\"/s|: *\"[^\"]*\"|: \"$RPC_PASS\"|" "$CONF"
HOST=$(grep -o '"url" : "[^"]*' "$CONF" | cut -d'"' -f4)
CODE=$(curl -s --max-time 10 -o /tmp/rpc.out -w '%{http_code}' \
  --user "$RPC_USER:$RPC_PASS" \
  --data-binary '{"jsonrpc":"1.0","id":"t","method":"getblockchaininfo","params":[]}' \
  -H 'content-type: text/plain;' "http://$HOST/")
case "$CODE" in
  200) ;;
  401) echo "Bad RPC login (401). rpc.env does not match the rpcauth line."; exit 1;;
  403) echo "Rejected (403). Check rpcallowip in bitcoin.conf."; exit 1;;
  000) echo "Cannot reach $HOST. Is Core running?"; exit 1;;
  *)   echo "Core replied HTTP $CODE (may still be loading)."; exit 1;;
esac
grep -q '"initialblockdownload":true' /tmp/rpc.out && { echo "Node still syncing."; exit 1; }
pgrep -x ckpool >/dev/null && { echo "ckpool already running"; exit 0; }
nohup ckpool -B -c "$CONF" > "$HOME/ckpool/ckpool.out" 2>&1 &
echo "ckpool-solo launched, port 3333"
'@
WslWrite $pool "tr -d '\015' > ~/start_pool.sh; chmod +x ~/start_pool.sh"
Write-Host 'rpc.env (chmod 600) and start_pool.sh written'

Step '6. Start Core and wait for RPC'
Start-Process $BitcoinD -ArgumentList "-datadir=$DataDir","-daemon" -WindowStyle Hidden
$deadline = (Get-Date).AddMinutes(30)
do {
    Start-Sleep 5
    $out = BtcRpc @('getblockchaininfo')
    $ready = ($cliRc -eq 0)
    if (-not $ready) { Write-Host "  warming up: $($out | Select-Object -First 1)" }
} until ($ready -or (Get-Date) -gt $deadline)
if (-not $ready) { Die "Core never became ready. Read $DataDir\debug.log" }
$info = ($out -join "`n") | ConvertFrom-Json
Write-Host ("Core ready. Height {0}, progress {1:P2}" -f $info.blocks, $info.verificationprogress)

Step '7. WSL, port forward, firewall'
Start-Process wsl.exe -ArgumentList "-d $Distro -u $WslUser -- sleep infinity" -WindowStyle Hidden
Start-Sleep 3
$wslIp = ((WslRun 'hostname -I') -join ' ').Trim().Split(' ')[0]
if (-not $wslIp) { Die 'Could not get WSL IP' }
netsh interface portproxy delete v4tov4 listenport=$StratumPort listenaddress=0.0.0.0 | Out-Null
netsh interface portproxy add v4tov4 listenport=$StratumPort listenaddress=0.0.0.0 connectport=$StratumPort connectaddress=$wslIp | Out-Null
Remove-NetFirewallRule -DisplayName 'Stratum 3333' -ErrorAction SilentlyContinue
New-NetFirewallRule -DisplayName 'Stratum 3333' -Direction Inbound -Protocol TCP -LocalPort $StratumPort -Action Allow -Profile Any | Out-Null
if (-not (Get-NetFirewallRule -DisplayName 'Bitcoin RPC WSL' -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -DisplayName 'Bitcoin RPC WSL' -Direction Inbound -Protocol TCP -LocalPort 8332 -RemoteAddress 172.16.0.0/12 -Action Allow -Profile Any | Out-Null
}
Write-Host "WSL IP $wslIp forwarded on port $StratumPort; firewall rules set"

Step '8. Start ckpool'
$poolOut = WslRun 'pkill -x ckpool 2>/dev/null; sleep 1; ~/start_pool.sh'
$poolOut | ForEach-Object { Write-Host "  $_" }
Start-Sleep 6
WslRun "tail -n 8 ~/ckpool/ckpool.out | cut -c1-160" | ForEach-Object { Write-Host "  $_" }
$fwd = (Test-NetConnection 127.0.0.1 -Port $StratumPort -WarningAction SilentlyContinue).TcpTestSucceeded
Write-Host "Stratum forward on port $StratumPort OK: $fwd"
if ($StartDash) { Start-Process wsl.exe -ArgumentList "-d $Distro -u $WslUser -- bash -lc `"$DashCmd`"" -WindowStyle Hidden }

$cred = $null
Write-Host "`nDone. Look for 'Server alive' above. Rollback files end in .bak-$stamp" -ForegroundColor Green
Read-Host 'Press Enter to close'
