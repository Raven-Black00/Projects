#Requires -RunAsAdministrator
# Loki's Bifrost - one-shot node startup (v3)
# ErrorActionPreference is Continue on purpose (PS 5.1 turns native stderr into fatal errors under 'Stop').
$ErrorActionPreference = 'Continue'
Set-Location C:\

# ---- EDIT THESE ----
$Distro      = 'Ubuntu'
$WslUser     = 'raven'
$BitcoinD    = 'C:\Program Files\Bitcoin\daemon\bitcoind.exe'
$BitcoinCli  = 'C:\Program Files\Bitcoin\daemon\bitcoin-cli.exe'
$DataDir     = "$env:APPDATA\Bitcoin"
$StratumPort = 3333
$StartDash   = $true
$DashCmd     = 'python3 ~/dash.py'
$LogFile     = "$PSScriptRoot\start_node.log"
# --------------------

function Log($m){ $l="[{0}] {1}" -f (Get-Date -f 'HH:mm:ss'),$m; Write-Host $l; Add-Content $LogFile $l }
function Die($m){ Log "ERROR: $m"; exit 1 }
function Cli { param([string[]]$a) $o = & $BitcoinCli "-datadir=$DataDir" @a 2>&1; $script:cliRc = $LASTEXITCODE; $o }
function WslRun([string]$cmd) { & wsl.exe -d $Distro -u $WslUser -- bash -lc $cmd 2>&1 | Where-Object { $_ -notmatch 'Failed to translate' } }

# 1. Bitcoin Core
$null = Cli @('getblockchaininfo')
if ($cliRc -ne 0) {
    if (-not (Test-Path $DataDir)) { Die "Data dir not found: $DataDir" }
    if (-not (Get-Process bitcoind,bitcoin-qt -ErrorAction SilentlyContinue)) {
        Log 'Starting bitcoind...'
        Start-Process $BitcoinD -ArgumentList "-datadir=$DataDir","-daemon" -WindowStyle Hidden
    } else { Log 'Core process exists but RPC not answering yet' }
} else { Log 'bitcoind already running' }

# 2. Wait for RPC
$deadline = (Get-Date).AddMinutes(30)
do {
    Start-Sleep 5
    $out = Cli @('getblockchaininfo')
    $ready = ($cliRc -eq 0)
    if (-not $ready) { Log "Core warming up: $($out | Select-Object -First 1)" }
} until ($ready -or (Get-Date) -gt $deadline)
if (-not $ready) { Die 'Core never became ready' }
$info = ($out -join "`n") | ConvertFrom-Json
Log ("Core ready. Height {0}, progress {1:P2}" -f $info.blocks, $info.verificationprogress)

# 3. Keep WSL alive and get its IP
Start-Process wsl.exe -ArgumentList "-d $Distro -u $WslUser -- sleep infinity" -WindowStyle Hidden
Start-Sleep 3
$wslIp = ((WslRun 'hostname -I') -join ' ').Trim().Split(' ')[0]
if (-not $wslIp) { Die 'Could not get WSL IP' }
Log "WSL IP: $wslIp"

# 4. Port forward + firewall
netsh interface portproxy delete v4tov4 listenport=$StratumPort listenaddress=0.0.0.0 | Out-Null
netsh interface portproxy add v4tov4 listenport=$StratumPort listenaddress=0.0.0.0 connectport=$StratumPort connectaddress=$wslIp | Out-Null
$rule = 'Stratum 3333'
Remove-NetFirewallRule -DisplayName $rule -ErrorAction SilentlyContinue
New-NetFirewallRule -DisplayName $rule -Direction Inbound -Protocol TCP -LocalPort $StratumPort -Action Allow -Profile Any | Out-Null
if (-not (Get-NetFirewallRule -DisplayName 'Bitcoin RPC WSL' -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -DisplayName 'Bitcoin RPC WSL' -Direction Inbound -Protocol TCP -LocalPort 8332 -RemoteAddress 172.16.0.0/12 -Action Allow -Profile Any | Out-Null
}
Log 'Port forward and firewall set'

# 5. ckpool-solo
$poolOut = WslRun 'pkill -x ckpool 2>/dev/null; sleep 1; ~/start_pool.sh'
Log "start_pool.sh: $($poolOut -join ' ')"
Start-Sleep 4

# 6. Verify
$inside = (WslRun "ss -ltn | grep -c ':$StratumPort '") -join ''
$fwd = (Test-NetConnection 127.0.0.1 -Port $StratumPort -WarningAction SilentlyContinue).TcpTestSucceeded
Log "ckpool listening in WSL: $($inside.Trim() -ne '0') | forward OK: $fwd"
if (-not $fwd) { Log 'Forward failed. Check: wsl tail -n 40 ~/ckpool/ckpool.out' }

# 7. Dashboard
if ($StartDash) {
    Start-Process wsl.exe -ArgumentList "-d $Distro -u $WslUser -- bash -lc `"$DashCmd`"" -WindowStyle Hidden
    Log 'Dashboard launched'
}

$ip = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.InterfaceAlias -notmatch 'vEthernet|Loopback' -and $_.IPAddress -notmatch '^169' } | Select-Object -First 1).IPAddress
Log "Point the miner at stratum+tcp://${ip}:$StratumPort"
