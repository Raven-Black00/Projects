#!/usr/bin/env bash
# setup_ckpool_wsl2.sh - ckpool-solo in WSL2, using Bitcoin Core already running on Windows
# Usage: ./setup_ckpool_wsl2.sh <BTC_PAYOUT_ADDRESS> <RPC_USER> <RPC_PASS> [RPC_PORT]
set -euo pipefail

ADDR="${1:-}"; RPCUSER="${2:-}"; RPCPASS="${3:-}"; RPCPORT="${4:-8332}"
STRATUM_PORT=3333
[ -z "$ADDR" ] || [ -z "$RPCUSER" ] || [ -z "$RPCPASS" ] && {
  echo "Usage: $0 <BTC_ADDRESS> <RPC_USER> <RPC_PASS> [RPC_PORT]"; exit 1; }
[ "$(id -u)" -eq 0 ] && { echo "Run as a normal user."; exit 1; }
case "$PWD" in /mnt/*) echo "Run from the Linux filesystem (~)."; exit 1;; esac

echo "[1/5] Dependencies"
sudo apt-get update
sudo apt-get install -y build-essential autoconf automake libtool pkg-config \
  git curl yasm libzmq3-dev

echo "[2/5] Build ckpool-solo"
WORK="$HOME/btc-setup"; mkdir -p "$WORK"; cd "$WORK"
[ -d ckpool-solo ] || git clone https://bitbucket.org/ckolivas/ckpool-solo
cd ckpool-solo
./autogen.sh && ./configure && make -j"$(nproc)"
sudo make install || sudo install -m 0755 src/ckpool /usr/local/bin/

echo "[3/5] Write helper scripts"
mkdir -p "$HOME/ckpool/logs"

# Resolves the Windows host each run (NAT IP changes on reboot; mirrored mode uses loopback)
cat > "$HOME/ckpool/gen_conf.sh" <<EOF
#!/usr/bin/env bash
if grep -qi 'networkingMode *= *mirrored' /mnt/c/Users/*/.wslconfig 2>/dev/null; then
  HOST=127.0.0.1
else
  HOST=\$(ip route show default | awk '{print \$3}')
fi
cat > "\$HOME/ckpool/ckpool.conf" <<CONF
{
"btcd" : [{
    "url" : "\$HOST:${RPCPORT}",
    "auth" : "${RPCUSER}",
    "pass" : "${RPCPASS}",
    "notify" : false
}],
"btcaddress" : "${ADDR}",
"btcsig" : "/wsl2-solo/",
"blockpoll" : 100,
"update_interval" : 30,
"serverurl" : ["0.0.0.0:${STRATUM_PORT}"],
"mindiff" : 1,
"startdiff" : 42,
"maxdiff" : 0,
"version_mask" : "1fffe000",
"logdir" : "\$HOME/ckpool/logs"
}
CONF
chmod 600 "\$HOME/ckpool/ckpool.conf"
echo "Windows host: \$HOST"
EOF

cat > "$HOME/start_pool.sh" <<EOF
#!/usr/bin/env bash
"\$HOME/ckpool/gen_conf.sh"
HOST=\$(grep -o '"url" : "[^"]*' "\$HOME/ckpool/ckpool.conf" | cut -d'"' -f4)
RESP=\$(curl -s --max-time 10 --user '${RPCUSER}:${RPCPASS}' \\
  --data-binary '{"jsonrpc":"1.0","id":"t","method":"getblockchaininfo","params":[]}' \\
  -H 'content-type: text/plain;' "http://\$HOST/" || true)
[ -z "\$RESP" ] && { echo "Cannot reach Windows node at \$HOST. Run the Windows setup script and check firewall/bitcoin.conf."; exit 1; }
echo "\$RESP" | grep -q '"initialblockdownload":true' && { echo "Windows node still syncing. Wait."; exit 1; }
pgrep -x ckpool >/dev/null && { echo "ckpool already running"; exit 0; }
nohup ckpool -B -c "\$HOME/ckpool/ckpool.conf" > "\$HOME/ckpool/ckpool.out" 2>&1 &
echo "ckpool-solo listening on port ${STRATUM_PORT}"
EOF

cat > "$HOME/stop_pool.sh" <<'EOF'
#!/usr/bin/env bash
pkill -x ckpool && echo stopped || echo "not running"
EOF

cat > "$HOME/status.sh" <<'EOF'
#!/usr/bin/env bash
pgrep -x ckpool >/dev/null && echo "ckpool: running" || echo "ckpool: stopped"
ss -ltn | grep 3333 || echo "stratum not listening"
echo "WSL IP: $(hostname -I | awk '{print $1}')"
tail -n 15 "$HOME/ckpool/ckpool.out" 2>/dev/null
EOF
chmod +x "$HOME"/ckpool/gen_conf.sh "$HOME"/start_pool.sh "$HOME"/stop_pool.sh "$HOME"/status.sh

echo "[4/5] Generate initial config"
"$HOME/ckpool/gen_conf.sh"

echo "[5/5] Done"
cat <<EOF

1. On Windows, run windows_node_setup.ps1 as Administrator (RPC + firewall + port forward).
2. Restart Bitcoin Core on Windows, let it finish syncing.
3. In WSL: ~/start_pool.sh
4. ASIC pool URL: stratum+tcp://<WINDOWS_LAN_IP>:${STRATUM_PORT}  user: ${ADDR}  pass: x
EOF
