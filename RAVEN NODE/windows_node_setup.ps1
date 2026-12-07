#Requires -RunAsAdministrator
# windows_node_setup.ps1 - prepares existing Windows Bitcoin Core for WSL2 ckpool
param(
  [string]$RpcUser = "btcminer",
  [int]$RpcPort = 8332,
  [int]$StratumPort = 3333,
  [string]$Distro = "Ubuntu"
)
$ErrorActionPreference = "Stop"

$confDir = Join-Path $env:APPDATA "Bitcoin"
$conf = Join-Path $confDir "bitcoin.conf"
New-Item -ItemType Directory -Force -Path $confDir | Out-Null
if (Test-Path $conf) { Copy-Item $conf "$conf.bak" -Force }
$existing = if (Test-Path $conf) { Get-Content $conf } else { @() }

$bytes = New-Object byte[] 24
[Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$RpcPass = ($bytes | ForEach-Object { $_.ToString("x2") }) -join ""

# Drop old values for keys we manage, then append
$keys = "server","rpcuser","rpcpassword","rpcbind","rpcallowip","rpcport"
$kept = $existing | Where-Object { $l = $_; -not ($keys | Where-Object { $l -match "^\s*$_\s*=" }) }
$new = @($kept) + @(
  "server=1",
  "rpcuser=$RpcUser",
  "rpcpassword=$RpcPass",
  "rpcport=$RpcPort",
  "rpcbind=0.0.0.0",
  "rpcallowip=127.0.0.1",
  "rpcallowip=172.16.0.0/12"
)
Set-Content -Path $conf -Value $new -Encoding ascii
Write-Host "bitcoin.conf updated (backup: bitcoin.conf.bak)"

# Firewall: RPC only from WSL subnet
Remove-NetFirewallRule -DisplayName "Bitcoin RPC for WSL" -ErrorAction SilentlyContinue
New-NetFirewallRule -DisplayName "Bitcoin RPC for WSL" -Direction Inbound -Protocol TCP `
  -LocalPort $RpcPort -Action Allow -RemoteAddress 172.16.0.0/12 | Out-Null

# Firewall: stratum from LAN
Remove-NetFirewallRule -DisplayName "Stratum $StratumPort" -ErrorAction SilentlyContinue
New-NetFirewallRule -DisplayName "Stratum $StratumPort" -Direction Inbound -Protocol TCP `
  -LocalPort $StratumPort -Action Allow -Profile Private | Out-Null

# Port-forward stratum to WSL (NAT mode)
$wslIp = ((wsl -d $Distro hostname -I) -split "\s+")[0]
if ($wslIp) {
  netsh interface portproxy delete v4tov4 listenport=$StratumPort listenaddress=0.0.0.0 2>$null | Out-Null
  netsh interface portproxy add v4tov4 listenport=$StratumPort listenaddress=0.0.0.0 `
    connectport=$StratumPort connectaddress=$wslIp
  Write-Host "Port proxy: 0.0.0.0:$StratumPort -> ${wslIp}:$StratumPort"
} else { Write-Warning "Could not read WSL IP. Start WSL and re-run." }

Write-Host ""
Write-Host "RPC user: $RpcUser"
Write-Host "RPC pass: $RpcPass"
Write-Host "RPC port: $RpcPort"
Write-Host "Restart Bitcoin Core now. Then in WSL:"
Write-Host "  ./setup_ckpool_wsl2.sh <BTC_ADDRESS> $RpcUser $RpcPass $RpcPort"
Write-Host "NOTE: re-run this script after a reboot (WSL IP changes in NAT mode)."
