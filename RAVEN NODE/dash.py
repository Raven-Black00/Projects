#!/usr/bin/env python3
"""Raven solo-mining control dashboard  (replaces dash.py, port 8080)

 * High-resolution hashrate graph (2 s samples, 24 h kept, saved to dash_history.json)
 * ON / OFF / REBOOT buttons, LIVE / DEAD status, uptime + downtime tracking
 * REBOOT runs D:\restart_node.ps1 unchanged (it also restarts this dashboard)
 * Session best = Bitaxe bestSessionDiff, all-time best persisted in dash_best.json

Env overrides: CKPOOL_LOGS, BITAXE_IP, DASH_PORT, RPC_HOST, RPC_PORT,
               RESTART_PS, DASH_TOKEN (optional password for the buttons)
Run: cd ~/ckpool && nohup python3 dash.py > dash.out 2>&1 &
"""
import base64, glob, json, math, os, socket, subprocess, threading, time
import urllib.request
from collections import deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

HERE = os.path.dirname(os.path.abspath(__file__))
LOGS = os.environ.get("CKPOOL_LOGS", os.path.join(HERE, "logs"))
BITAXE = os.environ.get("BITAXE_IP", "192.168.2.45")
PORT = int(os.environ.get("DASH_PORT", "8080"))
RPC_PORT = int(os.environ.get("RPC_PORT", "8332"))
RESTART_PS = os.environ.get("RESTART_PS", r"D:\restart_node.ps1")
TOKEN = os.environ.get("DASH_TOKEN", "")
START_POOL = os.path.expanduser("~/start_pool.sh")
BEST_FILE = os.path.join(HERE, "dash_best.json")
HIST_FILE = os.path.join(HERE, "dash_history.json")
UP_FILE = os.path.join(HERE, "dash_uptime.json")
CORE_FILE = os.path.join(HERE, "dash_core.json")
SAMPLE_SEC = 2
HIST = deque(maxlen=43200)
HLOCK = threading.Lock()
SUF = {"K": 1e3, "M": 1e6, "G": 1e9, "T": 1e12, "P": 1e15, "E": 1e18}


def num(v):
    if v is None:
        return 0.0
    if isinstance(v, (int, float)):
        return float(v)
    s = str(v).strip().replace(",", "")
    if not s:
        return 0.0
    mult = 1.0
    if s[-1].upper() in SUF:
        mult = SUF[s[-1].upper()]
        s = s[:-1]
    try:
        return float(s) * mult
    except ValueError:
        return 0.0


def read_json_lines(path):
    out = {}
    try:
        with open(path, "r", encoding="utf-8-sig") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    d = json.loads(line)
                except ValueError:
                    continue
                if isinstance(d, dict):
                    out.update(d)
    except OSError:
        pass
    return out


def read_json_file(path):
    try:
        with open(path, "r", encoding="utf-8-sig") as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def write_json_atomic(path, data):
    tmp = path + ".tmp"
    try:
        with open(tmp, "w") as f:
            json.dump(data, f, separators=(",", ":"))
        os.replace(tmp, path)
    except OSError:
        pass


# ---------------------------------------------------------------- network
_rpc_cache = {"t": 0, "host": ""}


def rpc_host():
    env = os.environ.get("RPC_HOST")
    if env:
        return env
    if time.time() - _rpc_cache["t"] > 30:
        host = "172.31.128.1"
        try:
            out = subprocess.run(["ip", "route", "show", "default"], capture_output=True,
                                 text=True, timeout=3).stdout.split()
            if "via" in out:
                host = out[out.index("via") + 1]
        except Exception:
            pass
        _rpc_cache.update(t=time.time(), host=host)
    return _rpc_cache["host"]


def port_open(host, port, timeout=1.0):
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except OSError:
        return False


def bitaxe_info():
    if not BITAXE:
        return None
    try:
        with urllib.request.urlopen("http://%s/api/system/info" % BITAXE, timeout=1.5) as r:
            return json.load(r)
    except Exception:
        return None


def ckpool_running():
    try:
        return subprocess.run(["pgrep", "-x", "ckpool"], capture_output=True, timeout=3).returncode == 0
    except Exception:
        return False


def run_ps(script, timeout=60):
    enc = base64.b64encode(script.encode("utf-16-le")).decode()
    r = subprocess.run(["powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
                        "-EncodedCommand", enc], capture_output=True, timeout=timeout)
    return r.stdout.decode("utf-8", "replace") + r.stderr.decode("utf-8", "replace")


def speak(text):
    ps = ("Add-Type -AssemblyName System.Speech;"
          "$s=New-Object System.Speech.Synthesis.SpeechSynthesizer;$s.Speak('%s')" % text.replace("'", "''"))
    try:
        enc = base64.b64encode(ps.encode("utf-16-le")).decode()
        subprocess.Popen(["powershell.exe", "-NoProfile", "-EncodedCommand", enc],
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except Exception:
        pass


def core_start_time():
    try:
        out = run_ps("$p=Get-Process bitcoin-qt,bitcoind -EA SilentlyContinue|Select -First 1;"
                     "if($p){[DateTimeOffset]::new($p.StartTime).ToUnixTimeSeconds()}", timeout=20)
        for tok in out.split():
            if tok.isdigit():
                return int(tok)
    except Exception:
        pass
    return None


# ---------------------------------------------------------------- uptime tracker
class Tracker:
    def __init__(self):
        self.lock = threading.Lock()
        d = read_json_file(UP_FILE)
        if not isinstance(d, dict):
            d = {}
        self.state = d.get("state")
        self.since = d.get("since")
        self.total_up = float(d.get("total_up", 0))
        self.total_down = float(d.get("total_down", 0))
        self.outages = d.get("outages", [])
        self.tracking_since = d.get("tracking_since", time.time())
        self.last_tick = d.get("last_seen")
        self.fails = 0
        self.last_save = 0

    def first_tick(self, is_up, now):
        gap = (now - self.last_tick) if self.last_tick else None
        if self.state and gap is not None and gap > 30:
            start = core_start_time() if is_up else None
            if is_up and start and start > self.last_tick:
                self.close_outage(self.last_tick, start, est=True)
                self.state, self.since = "live", float(start)
            elif is_up and self.state == "dead":
                self.close_outage_open(now)
                self.state, self.since = "live", now
            elif not is_up and self.state == "live":
                self.state, self.since = "dead", float(self.last_tick)
                self.outages.append({"start": float(self.last_tick), "end": None, "dur": None, "est": True})
        elif not self.state:
            self.state = "live" if is_up else "dead"
            start = core_start_time() if is_up else None
            self.since = float(start) if start else now
            if not is_up:
                self.outages.append({"start": now, "end": None, "dur": None})
        self.last_tick = now

    def close_outage(self, a, b, est=False):
        dur = max(0.0, b - a)
        self.outages.append({"start": float(a), "end": float(b), "dur": dur, "est": est})
        self.total_down += dur
        self.outages = self.outages[-200:]

    def close_outage_open(self, now):
        if self.outages and self.outages[-1].get("end") is None:
            o = self.outages[-1]
            o["end"] = now
            o["dur"] = max(0.0, now - o["start"])

    def update(self, is_up, now):
        with self.lock:
            if self.last_tick is None or self.state is None or (now - self.last_tick) > 30:
                self.first_tick(is_up, now)
            dt = now - self.last_tick
            if 0 < dt <= 15:
                if self.state == "live":
                    self.total_up += dt
                elif self.state == "dead":
                    self.total_down += dt
            self.last_tick = now
            if is_up:
                self.fails = 0
                if self.state != "live":
                    self.close_outage_open(now)
                    self.state, self.since = "live", now
                    self.save(True)
            else:
                self.fails += 1
                if self.fails >= 2 and self.state != "dead":
                    self.state, self.since = "dead", now
                    self.outages.append({"start": now, "end": None, "dur": None})
                    self.save(True)
            self.save(False)

    def save(self, force):
        if force or time.time() - self.last_save > 20:
            self.last_save = time.time()
            write_json_atomic(UP_FILE, {
                "state": self.state, "since": self.since, "total_up": self.total_up,
                "total_down": self.total_down, "outages": self.outages[-200:],
                "tracking_since": self.tracking_since, "last_seen": self.last_tick})

    def view(self, now):
        with self.lock:
            tracked = max(1.0, self.total_up + self.total_down)
            cur = max(0.0, now - (self.since or now))
            last = None
            for o in reversed(self.outages):
                if o.get("end") is not None:
                    last = o
                    break
            return {
                "state": self.state or "unknown", "since": self.since, "current_secs": cur,
                "total_up": self.total_up, "total_down": self.total_down,
                "availability": 100.0 * self.total_up / tracked,
                "outage_count": len(self.outages), "tracking_since": self.tracking_since,
                "last_outage": last, "outages": self.outages[-8:][::-1],
            }


TRACK = Tracker()


# ---------------------------------------------------------------- stats
def load_alltime():
    d = read_json_file(BEST_FILE)
    return num(d.get("alltime")) if isinstance(d, dict) else 0.0


def snapshot(bx):
    pool = read_json_lines(os.path.join(LOGS, "pool", "pool.status"))
    users = []
    for p in sorted(glob.glob(os.path.join(LOGS, "users", "*"))):
        d = read_json_file(p)
        if isinstance(d, dict) and d:
            d["_name"] = os.path.basename(p)
            users.append(d)
    workers = []
    ck_best = num(pool.get("bestshare"))
    for u in users:
        ck_best = max(ck_best, num(u.get("bestshare")), num(u.get("bestever")))
        for w in u.get("worker", []) or []:
            if isinstance(w, dict):
                ck_best = max(ck_best, num(w.get("bestshare")), num(w.get("bestever")))
                workers.append({"name": w.get("workername", u["_name"]), "hr1m": w.get("hashrate1m", "0"),
                                "hr1hr": w.get("hashrate1hr", "0"), "shares": num(w.get("shares")),
                                "best": num(w.get("bestshare"))})
    bx_session = num(bx.get("bestSessionDiff")) if bx else None
    session = bx_session if bx_session is not None else num(pool.get("bestshare"))
    stored = load_alltime()
    alltime = max(stored, ck_best, session)
    if alltime > stored:
        write_json_atomic(BEST_FILE, {"alltime": alltime, "updated": int(time.time())})
    return {
        "runtime": num(pool.get("runtime")), "users": pool.get("Users", len(users)),
        "workers_n": pool.get("Workers", len(workers)),
        "hr1m": pool.get("hashrate1m", "0"), "hr5m": pool.get("hashrate5m", "0"),
        "hr1hr": pool.get("hashrate1hr", "0"), "hr1d": pool.get("hashrate1d", "0"),
        "accepted": num(pool.get("accepted")), "rejected": num(pool.get("rejected")),
        "session_best": session, "session_src": "bitaxe" if bx_session is not None else "ckpool",
        "alltime_best": alltime, "workers": workers,
        "bitaxe": None if not bx else {"hashRate": bx.get("hashRate"), "temp": bx.get("temp"),
                                       "power": bx.get("power"), "uptime": bx.get("uptimeSeconds"), "ip": BITAXE},
    }


JOB = {"name": None, "running": False, "log": [], "started": 0, "ok": None}
JLOCK = threading.Lock()
CACHE = {}
CK = {"t": 0, "v": False}


def load_history():
    d = read_json_file(HIST_FILE)
    if isinstance(d, list):
        cutoff = time.time() - 86400
        for p in d:
            if isinstance(p, dict) and p.get("t", 0) >= cutoff:
                HIST.append(p)


def save_history():
    with HLOCK:
        data = list(HIST)
    write_json_atomic(HIST_FILE, data)


def r1(v, n=1):
    return None if v is None else round(v, n)


def sampler():
    last_save = time.time()
    while True:
        t0 = time.time()
        try:
            bx = bitaxe_info()
            snap = snapshot(bx)
            up = port_open(rpc_host(), RPC_PORT, 0.8)
            TRACK.update(up, t0)
            if t0 - CK["t"] > 5:
                CK.update(t=t0, v=ckpool_running())
            b = snap["bitaxe"] or {}
            pt = {"t": round(t0, 1), "hr1m": num(snap["hr1m"]), "hr5m": num(snap["hr5m"]),
                  "hr1hr": num(snap["hr1hr"]),
                  "bx": r1(num(b.get("hashRate")) * 1e9) if b.get("hashRate") is not None else None,
                  "temp": r1(num(b.get("temp"))) if b.get("temp") is not None else None,
                  "power": r1(num(b.get("power")), 2) if b.get("power") is not None else None,
                  "ses": snap["session_best"], "acc": snap["accepted"], "rej": snap["rejected"],
                  "live": 1 if up else 0}
            with HLOCK:
                HIST.append(pt)
            snap.update(now=t0, time=time.strftime("%Y-%m-%d %H:%M:%S"), node_up=up,
                        ckpool_up=CK["v"], bitaxe_up=bool(bx), rpc=rpc_host() + ":" + str(RPC_PORT),
                        uptime=TRACK.view(t0))
            with JLOCK:
                snap["job"] = dict(JOB, log=JOB["log"][-60:])
            CACHE.clear()
            CACHE.update(snap)
            if t0 - last_save > 300:
                save_history()
                last_save = t0
        except Exception as e:
            CACHE["error"] = str(e)
        time.sleep(max(0.2, SAMPLE_SEC - (time.time() - t0)))


def history(seconds, maxpts=4000):
    cutoff = time.time() - seconds
    with HLOCK:
        pts = [p for p in HIST if p["t"] >= cutoff]
    n = len(pts)
    if n <= maxpts:
        return pts
    size = int(math.ceil(n / float(maxpts)))
    out = []
    for i in range(0, n, size):
        ch = pts[i:i + size]
        o = {"t": ch[-1]["t"], "live": min(p["live"] for p in ch), "ses": max(p["ses"] for p in ch),
             "acc": ch[-1]["acc"], "rej": ch[-1]["rej"]}
        for k in ("hr1m", "hr5m", "hr1hr", "bx", "temp", "power"):
            vals = [p[k] for p in ch if p.get(k) is not None]
            o[k] = round(sum(vals) / len(vals), 2) if vals else None
        out.append(o)
    return out


# ---------------------------------------------------------------- control jobs
def jlog(msg):
    with JLOCK:
        JOB["log"].append(time.strftime("%H:%M:%S ") + msg)


def parse_cmd(cl):
    cl = cl.strip()
    if cl.startswith('"'):
        end = cl.find('"', 1)
        return cl[1:end], cl[end + 1:].strip()
    parts = cl.split(" ", 1)
    return parts[0], (parts[1].strip() if len(parts) > 1 else "")


def wait_rpc(timeout):
    t0 = time.time()
    while time.time() - t0 < timeout:
        if port_open(rpc_host(), RPC_PORT, 1.0):
            return True
        time.sleep(3)
    return False


def start_ckpool():
    if not os.path.exists(START_POOL):
        jlog("start_pool.sh not found at " + START_POOL)
        return False
    logf = open(os.path.expanduser("~/start_pool.out"), "ab")
    subprocess.Popen(["bash", "-lc", START_POOL], stdout=logf, stderr=logf, stdin=subprocess.DEVNULL,
                     start_new_session=True)
    time.sleep(6)
    ok = ckpool_running()
    jlog("ckpool " + ("running" if ok else "NOT running - check ~/start_pool.out"))
    return ok


def job_off():
    speak("raven node is shutting down")
    jlog("Stopping ckpool")
    subprocess.run(["pkill", "-x", "ckpool"], timeout=10)
    time.sleep(3)
    jlog("Closing Bitcoin Core (can take a minute or two)")
    out = run_ps(
        "$p=Get-Process bitcoin-qt -EA SilentlyContinue|Select -First 1;"
        "if(-not $p){'STATE=notrunning';exit 0};"
        "$cl=(Get-CimInstance Win32_Process -Filter ('ProcessId='+$p.Id)).CommandLine;"
        "'EXE='+$p.Path;'CMD='+$cl;$null=$p.CloseMainWindow();"
        "if($p.WaitForExit(180000)){'STATE=closed'}else{'STATE=timeout'}", timeout=240)
    exe = cmd = state = ""
    for line in out.splitlines():
        line = line.strip()
        if line.startswith("EXE="):
            exe = line[4:]
        elif line.startswith("CMD="):
            cmd = line[4:]
        elif line.startswith("STATE="):
            state = line[6:]
    if cmd:
        e, a = parse_cmd(cmd)
        write_json_atomic(CORE_FILE, {"exe": exe or e, "args": a})
        jlog("Saved Core launch command for ON")
    if state == "closed":
        jlog("Core closed cleanly")
        return True
    if state == "notrunning":
        jlog("Core was not running")
        return True
    jlog("Core did NOT close in time: " + (out.strip()[:200] or "no output"))
    return False


def job_on():
    if port_open(rpc_host(), RPC_PORT, 1.0):
        jlog("Core already answering on RPC")
    else:
        saved = read_json_file(CORE_FILE)
        exe = saved.get("exe", "") if isinstance(saved, dict) else ""
        args = saved.get("args", "") if isinstance(saved, dict) else ""
        if not args:
            args = "-conf=D:\\bitcoin.conf"
        q = lambda s: s.replace("'", "''")
        jlog("Starting Bitcoin Core")
        out = run_ps(
            "$e='%s';if(-not $e -or -not (Test-Path $e)){"
            "$f=Get-ChildItem 'C:\\Program Files\\Bitcoin','D:\\' -Recurse -Filter bitcoin-qt.exe -EA SilentlyContinue|Select -First 1;"
            "if($f){$e=$f.FullName}};"
            "if($e -and (Test-Path $e)){Start-Process -FilePath $e -ArgumentList '%s';'STARTED='+$e}else{'NOTFOUND'}"
            % (q(exe), q(args)), timeout=120)
        if "STARTED=" not in out:
            jlog("Could not find bitcoin-qt.exe. Run REBOOT once or set the path.")
            return False
        jlog("Waiting for RPC port (up to 5 min)")
        if not wait_rpc(300):
            jlog("RPC port never opened")
            return False
        jlog("RPC open, waiting 45 s for Core to finish loading")
        time.sleep(45)
    if ckpool_running():
        jlog("ckpool already running")
        ok = True
    else:
        jlog("Starting ckpool")
        ok = start_ckpool()
    speak("raven node is back online" if ok else "raven node started with errors")
    return ok


def job_reboot(bitaxe):
    jlog("Launching " + RESTART_PS + (" (with Bitaxe reboot)" if bitaxe else " -SkipBitaxe"))
    jlog("This dashboard will restart as part of the reboot; the page reconnects by itself.")
    args = ["cmd.exe", "/c", "start", "", "powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass",
            "-File", RESTART_PS]
    if not bitaxe:
        args.append("-SkipBitaxe")
    subprocess.Popen(args, cwd="/mnt/c", stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                     stdin=subprocess.DEVNULL, start_new_session=True)
    return True


def run_job(name, fn, *a):
    ok = False
    try:
        ok = bool(fn(*a))
    except Exception as e:
        jlog("ERROR: %s" % e)
    with JLOCK:
        JOB["running"] = False
        JOB["ok"] = ok
    jlog("%s %s" % (name.upper(), "finished" if ok else "FAILED"))


def start_job(name, bitaxe=False):
    with JLOCK:
        if JOB["running"]:
            return False, "another action is still running"
        JOB.update(name=name, running=True, log=[], started=time.time(), ok=None)
    fn = {"on": job_on, "off": job_off, "reboot": job_reboot}[name]
    args = (bitaxe,) if name == "reboot" else ()
    threading.Thread(target=run_job, args=(name, fn) + args, daemon=True).start()
    return True, "started"

PAGE = r"""<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Raven Mining Control</title><style>
:root{--bg:#080b11;--card:#121823;--bd:#243044;--tx:#e8eef5;--mu:#8a96a8;--or:#f7931a;--gr:#35d07f;--bl:#58a6ff;--rd:#ff5d57;--pu:#bc8cff;--ye:#ffd27a}
*{box-sizing:border-box}html{font-size:clamp(14px,0.55vw + 9px,22px)}
body{background:radial-gradient(1400px 700px at 8% -10%,#18233a 0,transparent 60%),radial-gradient(1000px 600px at 100% 0,#2a1a0b 0,transparent 55%),var(--bg);color:var(--tx);font-family:Inter,system-ui,Segoe UI,sans-serif;margin:0;padding:1.4rem;min-height:100vh;-webkit-font-smoothing:antialiased;text-rendering:optimizeLegibility}
.top{display:flex;align-items:center;justify-content:space-between;flex-wrap:wrap;gap:1rem;margin-bottom:1.2rem}
h1{margin:0;font-size:1.8rem;letter-spacing:.01em;background:linear-gradient(90deg,var(--or),var(--ye));-webkit-background-clip:text;background-clip:text;color:transparent}
.sub{color:var(--mu);font-size:.85rem;margin-top:.2rem}
.status{display:flex;align-items:center;gap:.9rem;background:var(--card);border:1px solid var(--bd);border-radius:1rem;padding:.7rem 1.2rem}
.led{width:1.5rem;height:1.5rem;border-radius:50%;background:#555;box-shadow:0 0 0 .25rem #ffffff10}
.live .led{background:var(--gr);box-shadow:0 0 1.2rem var(--gr),0 0 0 .25rem #35d07f30;animation:pulse 1.8s infinite}
.dead .led{background:var(--rd);box-shadow:0 0 1.2rem var(--rd),0 0 0 .25rem #ff5d5730}
@keyframes pulse{50%{opacity:.55}}
.stt{font-size:1.9rem;font-weight:800;letter-spacing:.08em}.live .stt{color:var(--gr)}.dead .stt{color:var(--rd)}
.badges{display:flex;flex-direction:column;gap:.15rem;font-size:.75rem;color:var(--mu)}.badges b{color:var(--tx)}
.ctl{display:flex;gap:.7rem;flex-wrap:wrap;align-items:center}
.btn{border:0;border-radius:.8rem;padding:.8rem 1.6rem;font-size:1.05rem;font-weight:700;letter-spacing:.06em;cursor:pointer;color:#06100a;transition:transform .12s,filter .12s,opacity .12s}
.btn:hover:not(:disabled){transform:translateY(-2px);filter:brightness(1.12)}.btn:disabled{opacity:.28;cursor:not-allowed}
.on{background:var(--gr)}.off{background:var(--rd);color:#1a0505}.rb{background:var(--or);color:#1f1200}
.chk{color:var(--mu);font-size:.8rem;display:flex;gap:.4rem;align-items:center}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(15rem,1fr));gap:1rem}
.card{background:linear-gradient(160deg,#18202e,var(--card));border:1px solid var(--bd);border-radius:1rem;padding:1.1rem;position:relative;overflow:hidden}
.card:before{content:"";position:absolute;left:0;top:0;height:.22rem;width:100%;background:var(--ac,var(--bl))}
.l{color:var(--mu);font-size:.72rem;text-transform:uppercase;letter-spacing:.1em}
.v{font-size:1.9rem;font-weight:750;margin-top:.35rem;font-variant-numeric:tabular-nums}.s{color:var(--mu);font-size:.8rem;margin-top:.25rem}
.panel{background:linear-gradient(160deg,#18202e,var(--card));border:1px solid var(--bd);border-radius:1rem;padding:1.1rem;margin-top:1rem}
.ph{display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:.6rem;margin-bottom:.6rem}
.pt{font-weight:700;font-size:1.1rem}.leg{font-size:.8rem;color:var(--mu)}.leg i{display:inline-block;width:.8rem;height:.8rem;border-radius:.2rem;margin:0 .35rem 0 .9rem;vertical-align:-.1rem}
canvas{width:100%;display:block}#c1{height:30rem}.sm{height:16rem}
.two{display:grid;grid-template-columns:repeat(auto-fit,minmax(28rem,1fr));gap:1rem}
.rng button{background:#0d121b;color:var(--mu);border:1px solid var(--bd);border-radius:.6rem;padding:.4rem .9rem;margin-left:.4rem;cursor:pointer;font-size:.85rem}
.rng button.on2{color:#fff;border-color:var(--or);background:#2a2113}
.stats{display:flex;gap:2rem;flex-wrap:wrap;margin-top:.6rem;font-size:.85rem;color:var(--mu)}.stats b{color:var(--tx);font-variant-numeric:tabular-nums}
table{width:100%;border-collapse:collapse}th,td{padding:.55rem .7rem;text-align:left;border-bottom:1px solid var(--bd);font-size:.85rem}th{color:var(--mu);font-weight:500}
.bar{height:.5rem;border-radius:.3rem;background:#0b0f16;overflow:hidden;margin-top:.6rem}.bar>div{height:100%;background:linear-gradient(90deg,var(--gr),var(--or),var(--rd));transition:width .6s}
#log{font-family:ui-monospace,Consolas,monospace;font-size:.8rem;color:#b6c2d4;background:#080b11;border:1px solid var(--bd);border-radius:.6rem;padding:.7rem;max-height:12rem;overflow:auto;white-space:pre-wrap}
#tip{position:fixed;pointer-events:none;background:#000d;border:1px solid var(--bd);padding:.5rem .7rem;border-radius:.5rem;font-size:.8rem;display:none;z-index:9;font-variant-numeric:tabular-nums}
.warn{color:var(--ye)}
</style></head><body>
<div class="top">
 <div><h1>&#9935; Raven Mining Control</h1><div class="sub" id="t">connecting...</div></div>
 <div class="status dead" id="st"><div class="led"></div><div><div class="stt" id="stt">...</div><div class="badges" id="bd"></div></div></div>
 <div class="ctl">
  <button class="btn on" id="bOn">ON</button><button class="btn off" id="bOff">OFF</button><button class="btn rb" id="bRb">REBOOT</button>
  <label class="chk"><input type="checkbox" id="cbx"> also reboot Bitaxe</label>
 </div>
</div>
<div class="grid" id="up"></div>
<div class="panel"><div class="ph"><span class="pt">Hashrate (live, 2 s resolution)</span>
 <span class="leg"><i style="background:#f7931a"></i>Bitaxe<i style="background:#58a6ff"></i>Pool 1m<i style="background:#35d07f"></i>Pool 1h<i style="background:#ff5d5744"></i>node DEAD</span>
 <span class="rng" id="rng"><button data-r="300">5m</button><button data-r="900" class="on2">15m</button><button data-r="3600">1h</button><button data-r="21600">6h</button><button data-r="86400">24h</button></span></div>
 <canvas id="c1"></canvas><div class="stats" id="hs"></div></div>
<div class="grid" id="g" style="margin-top:1rem"></div>
<div class="two">
 <div class="panel"><div class="ph"><span class="pt">Temperature &amp; power</span><span class="leg"><i style="background:#ff5d57"></i>Temp C<i style="background:#bc8cff"></i>Power W</span></div><canvas id="c2" class="sm"></canvas></div>
 <div class="panel"><div class="ph"><span class="pt">Session best share</span><span class="leg"><i style="background:#f7931a"></i>Difficulty</span></div><canvas id="c3" class="sm"></canvas></div>
 <div class="panel"><div class="ph"><span class="pt">Accepted / rejected</span><span class="leg"><i style="background:#35d07f"></i>Accepted<i style="background:#ff5d57"></i>Rejected</span></div><canvas id="c4" class="sm"></canvas></div>
 <div class="panel"><div class="ph"><span class="pt">Outage history</span></div><table><thead><tr><th>Down since</th><th>Back up</th><th>Duration</th></tr></thead><tbody id="ot"></tbody></table></div>
</div>
<div class="panel"><div class="ph"><span class="pt">Workers</span></div><table><thead><tr><th>Worker</th><th>1m</th><th>1h</th><th>Shares</th><th>Best</th></tr></thead><tbody id="w"></tbody></table></div>
<div class="panel"><div class="ph"><span class="pt">Action log</span><span class="leg" id="jst"></span></div><div id="log">No action run yet.</div></div>
<div id="tip"></div>
<script>
const $=id=>document.getElementById(id);
function f(n){n=Number(n)||0;const u=['','K','M','G','T','P','E'];let i=0;while(Math.abs(n)>=1000&&i<u.length-1){n/=1000;i++}return (i?n.toFixed(2):n.toFixed(0))+u[i]}
function dur(s){s=Math.max(0,Math.floor(s||0));const d=Math.floor(s/86400),h=Math.floor(s%86400/3600),m=Math.floor(s%3600/60),x=s%60;return (d?d+'d ':'')+(d||h?h+'h ':'')+m+'m '+String(x).padStart(2,'0')+'s'}
function tm(t,sec){const d=new Date(t*1000);return sec?d.toLocaleTimeString([], {hour12:false}):d.toLocaleTimeString([], {hour:'2-digit',minute:'2-digit',hour12:false})}
function dt(t){return t?new Date(t*1000).toLocaleString([], {hour12:false}):'-'}
function card(l,v,s,c,extra,id){return '<div class="card" style="--ac:'+(c||'var(--bl)')+'"><div class="l">'+l+'</div><div class="v"'+(id?' id="'+id+'"':'')+'>'+v+'</div><div class="s">'+(s||'')+'</div>'+(extra||'')+'</div>'}
let RANGE=900,HD=[],S=null,OFF=0,HOVER=null;
function nice(mx,n){const r=mx/n,p=Math.pow(10,Math.floor(Math.log10(r))),m=r/p;return (m<=1?1:m<=2?2:m<=5?5:10)*p}
function chart(cv,pts,series,fmt,o){o=o||{};
 const dpr=Math.min(3,Math.max(1,window.devicePixelRatio||1)),W=cv.clientWidth,H=cv.clientHeight;
 if(cv.width!==Math.round(W*dpr)||cv.height!==Math.round(H*dpr)){cv.width=Math.round(W*dpr);cv.height=Math.round(H*dpr)}
 const x=cv.getContext('2d');x.setTransform(dpr,0,0,dpr,0,0);x.clearRect(0,0,W,H);x.lineJoin='round';x.lineCap='round';
 const L=72,R=14,T=12,B=28,pw=W-L-R,ph=H-T-B;
 if(pts.length<2){x.fillStyle='#8a96a8';x.font='14px system-ui';x.fillText('Collecting data...',L,H/2);cv._m=null;return}
 const t0=pts[0].t,t1=pts[pts.length-1].t;let mx=0,mn=1e30;
 series.forEach(s=>pts.forEach(p=>{const v=p[s.k];if(v!=null){if(v>mx)mx=v;if(v<mn)mn=v}}));
 if(o.zero===false&&mx>0){const sp=Math.max(mx-mn,mx*0.02);mn=Math.max(0,mn-sp*.15);mx=mx+sp*.15}else mn=0;if(mx<=mn)mx=mn+1;
 const step=nice(mx-mn,5);const top=Math.ceil(mx/step)*step,bot=Math.floor(mn/step)*step;mx=top;mn=bot;
 const X=t=>L+pw*(t-t0)/Math.max(1,t1-t0),Y=v=>T+ph*(1-(v-mn)/(mx-mn));
 if(o.shade){x.fillStyle='rgba(255,93,87,.16)';let a=null;pts.forEach((p,i)=>{if(p.live===0){if(a===null)a=p.t}else if(a!==null){x.fillRect(X(a),T,X(p.t)-X(a),ph);a=null}});if(a!==null)x.fillRect(X(a),T,X(t1)-X(a),ph)}
 x.strokeStyle='#243044';x.fillStyle='#8a96a8';x.font='12px system-ui';x.lineWidth=1;x.textAlign='right';
 for(let v=mn;v<=mx+step/2;v+=step){const y=Y(v);x.beginPath();x.moveTo(L,y+.5);x.lineTo(W-R,y+.5);x.stroke();x.fillText(fmt(v),L-8,y+4)}
 x.textAlign='center';const nt=Math.max(3,Math.floor(pw/110)),span=t1-t0;
 for(let i=0;i<=nt;i++){const tt=t0+span*i/nt;x.fillText(tm(tt,span<=3600),L+pw*i/nt,H-8)}
 series.forEach(s=>{x.beginPath();let st=false;pts.forEach(p=>{const v=p[s.k];if(v==null){st=false;return}if(!st){x.moveTo(X(p.t),Y(v));st=true}else x.lineTo(X(p.t),Y(v))});
  x.strokeStyle=s.c;x.lineWidth=s.w||1.6;x.stroke();
  if(s.fill){x.lineTo(X(t1),T+ph);x.lineTo(X(t0),T+ph);x.closePath();const g=x.createLinearGradient(0,T,0,T+ph);g.addColorStop(0,s.c+'55');g.addColorStop(1,s.c+'00');x.fillStyle=g;x.fill()}});
 cv._m={pts,series,fmt,L,pw,t0,t1,X,Y,T,ph};
 if(HOVER&&HOVER.cv===cv&&cv._m){const m=cv._m,tt=m.t0+(HOVER.px-m.L)/m.pw*(m.t1-m.t0);let b=null,bd=1e18;m.pts.forEach(p=>{const d=Math.abs(p.t-tt);if(d<bd){bd=d;b=p}});
  if(b){x.strokeStyle='#ffffff55';x.lineWidth=1;x.setLineDash([4,4]);x.beginPath();x.moveTo(X(b.t),T);x.lineTo(X(b.t),T+ph);x.stroke();x.setLineDash([]);
   series.forEach(s=>{if(b[s.k]!=null){x.fillStyle=s.c;x.beginPath();x.arc(X(b.t),Y(b[s.k]),4,0,7);x.fill()}});
   const tip=$('tip');tip.style.display='block';tip.style.left=Math.min(innerWidth-240,HOVER.cx+16)+'px';tip.style.top=(HOVER.cy+16)+'px';
   tip.innerHTML='<b>'+tm(b.t,true)+'</b>'+(b.live===0?' <span style="color:#ff5d57">node DEAD</span>':'')+'<br>'+series.map(s=>'<span style="color:'+s.c+'">'+s.n+'</span>: '+(b[s.k]==null?'-':fmt(b[s.k]))).join('<br>')}}
}
let raf=0;
['c1','c2','c3','c4'].forEach(id=>{const cv=$(id);
 cv.onmousemove=e=>{const r=cv.getBoundingClientRect();HOVER={cv,px:e.clientX-r.left,cx:e.clientX,cy:e.clientY};if(!raf)raf=requestAnimationFrame(()=>{raf=0;draw()})};
 cv.onmouseleave=()=>{HOVER=null;$('tip').style.display='none';draw()}});
function draw(){
 chart($('c1'),HD,[{k:'hr1hr',c:'#35d07f',n:'Pool 1h',w:1.4},{k:'hr1m',c:'#58a6ff',n:'Pool 1m',w:1.6},{k:'bx',c:'#f7931a',n:'Bitaxe',w:1.8,fill:1}],v=>f(v)+'H/s',{shade:1,zero:false});
 chart($('c2'),HD,[{k:'temp',c:'#ff5d57',n:'Temp C'},{k:'power',c:'#bc8cff',n:'Power W'}],v=>(+v).toFixed(1),{shade:1});
 chart($('c3'),HD,[{k:'ses',c:'#f7931a',n:'Session best',fill:1}],v=>f(v),{shade:1});
 chart($('c4'),HD,[{k:'acc',c:'#35d07f',n:'Accepted',fill:1},{k:'rej',c:'#ff5d57',n:'Rejected'}],v=>f(v),{shade:1});
 const a=HD.map(p=>p.bx).filter(v=>v!=null),b=HD.map(p=>p.hr1m).filter(v=>v);
 const st=(arr,n)=>arr.length?'<span>'+n+' min <b>'+f(Math.min(...arr))+'H/s</b></span><span>avg <b>'+f(arr.reduce((x,y)=>x+y,0)/arr.length)+'H/s</b></span><span>max <b>'+f(Math.max(...arr))+'H/s</b></span>':'';
 $('hs').innerHTML=st(a,'Bitaxe')+st(b,'Pool 1m')+'<span>points <b>'+HD.length+'</b></span>';
}
document.querySelectorAll('#rng button').forEach(b=>b.onclick=()=>{document.querySelectorAll('#rng button').forEach(x=>x.classList.remove('on2'));b.classList.add('on2');RANGE=+b.dataset.r;loadHist()});
async function loadHist(){try{HD=await (await fetch('/api/history?range='+RANGE)).json();draw()}catch(e){}}
let token=localStorage.getItem('dtok')||'';
async function act(a){
 const msg={on:'Start Bitcoin Core and ckpool?',off:'Shut down ckpool and Bitcoin Core? The miner will have no pool.',reboot:'Full reboot: restart Core, ckpool and this dashboard?'}[a];
 if(!confirm(msg))return;
 const r=await fetch('/api/action',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({action:a,bitaxe:$('cbx').checked,token})});
 if(r.status===403){token=prompt('Dashboard password (DASH_TOKEN):')||'';localStorage.setItem('dtok',token);return}
 const d=await r.json();if(!d.ok)alert(d.msg);go()}
$('bOn').onclick=()=>act('on');$('bOff').onclick=()=>act('off');$('bRb').onclick=()=>act('reboot');
function render(d){
 S=d;OFF=d.now-Date.now()/1000;const live=d.node_up,u=d.uptime,run=d.job&&d.job.running;
 $('st').className='status '+(live?'live':'dead');$('stt').textContent=live?'LIVE':'DEAD';
 $('bd').innerHTML='<span>node RPC <b>'+d.rpc+'</b></span><span>ckpool <b style="color:'+(d.ckpool_up?'#35d07f':'#ff5d57')+'">'+(d.ckpool_up?'running':'stopped')+'</b></span><span>Bitaxe <b style="color:'+(d.bitaxe_up?'#35d07f':'#ff5d57')+'">'+(d.bitaxe_up?'online':'unreachable')+'</b></span>';
 $('t').textContent='Updated '+d.time+' | tracking since '+dt(u.tracking_since);
 $('bOn').disabled=run||live;$('bOff').disabled=run||!live;$('bRb').disabled=!!run;
 const lo=u.last_outage;
 $('up').innerHTML=card('Uptime',live?dur(u.current_secs):'--','since '+(live?dt(u.since):'node is down'),'var(--gr)',null,'upv')
  +card('Downtime',live?(lo?dur(lo.dur):'none'):dur(u.current_secs),live?(lo?'last outage ended '+dt(lo.end)+(lo.est?' (estimated)':''):'no outages recorded'):'DEAD since '+dt(u.since),'var(--rd)',null,'dnv')
  +card('Total downtime',dur(u.total_down),u.outage_count+' outage(s) recorded','var(--or)')
  +card('Availability',u.availability.toFixed(3)+'%','up '+dur(u.total_up),'var(--bl)','<div class="bar"><div style="width:'+u.availability.toFixed(1)+'%"></div></div>');
 const tot=d.accepted+d.rejected,rej=tot?d.rejected/tot*100:0,pc=d.alltime_best?d.session_best/d.alltime_best*100:0;
 let h=card('Hashrate 1m',d.hr1m,'5m '+d.hr5m,'var(--bl)')+card('Hashrate 1h',d.hr1hr,'1d '+d.hr1d,'var(--gr)')
 +card('Users / Workers',d.users+' / '+d.workers_n,'','var(--pu)')
 +card('Accepted',f(d.accepted),'rejected '+f(d.rejected)+' ('+rej.toFixed(2)+'%)','var(--gr)')
 +card('Session best',f(d.session_best),'source: '+d.session_src,'var(--or)')
 +card('All-time best',f(d.alltime_best),'persisted','#ffd27a','<div class="bar"><div style="width:'+Math.min(100,pc).toFixed(1)+'%"></div></div><div class="s">session = '+pc.toFixed(2)+'% of record</div>');
 if(d.bitaxe){const b=d.bitaxe,tp=Number(b.temp),tc=tp>=70?'var(--rd)':tp>=60?'var(--or)':'var(--gr)';
  h+=card('Bitaxe',(b.hashRate!=null?Number(b.hashRate).toFixed(0)+' GH/s':'-'),(b.power!=null?Number(b.power).toFixed(1)+' W | ':'')+(b.uptime!=null?'up '+dur(b.uptime):''),tc,b.temp!=null?'<div class="bar"><div style="width:'+Math.min(100,tp/80*100).toFixed(0)+'%"></div></div><div class="s">'+tp.toFixed(1)+' C</div>':'')}
 $('g').innerHTML=h;
 $('ot').innerHTML=u.outages.length?u.outages.map(o=>'<tr><td>'+dt(o.start)+'</td><td>'+(o.end?dt(o.end):'<span class="warn">still down</span>')+'</td><td>'+(o.dur!=null?dur(o.dur):dur(d.now-o.start))+(o.est?' <span class="warn">~</span>':'')+'</td></tr>').join(''):'<tr><td colspan="3" style="color:#8a96a8">No outages recorded</td></tr>';
 $('w').innerHTML=d.workers.map(w=>'<tr><td>'+w.name+'</td><td>'+w.hr1m+'</td><td>'+w.hr1hr+'</td><td>'+f(w.shares)+'</td><td>'+f(w.best)+'</td></tr>').join('');
 const j=d.job;if(j&&j.name){$('jst').textContent=j.name.toUpperCase()+(j.running?' running...':(j.ok?' done':' FAILED'));$('log').textContent=j.log.join('\n');$('log').scrollTop=1e9}
}
setInterval(()=>{if(!S)return;const n=Date.now()/1000+OFF,u=S.uptime;
 const el=S.node_up?$('upv'):$('dnv');if(el)el.textContent=dur(n-u.since)},1000);
async function go(){try{const d=await (await fetch('/api/stats')).json();if(d.now)render(d)}catch(e){$('st').className='status dead';$('stt').textContent='...';$('t').textContent='dashboard reconnecting...'}}
go();loadHist();setInterval(go,2000);setInterval(loadHist,5000);addEventListener('resize',draw);
</script></body></html>"""


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _send(self, code, body, ctype="application/json"):
        if isinstance(body, (dict, list)):
            body = json.dumps(body)
        body = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.startswith("/api/history"):
            q = parse_qs(urlparse(self.path).query)
            try:
                rng = int(q.get("range", ["900"])[0])
            except ValueError:
                rng = 900
            self._send(200, history(max(60, min(rng, 86400))))
        elif self.path.startswith("/api/stats"):
            self._send(200, dict(CACHE) if CACHE else {"warming_up": True})
        else:
            self._send(200, PAGE, "text/html; charset=utf-8")

    def do_POST(self):
        if not self.path.startswith("/api/action"):
            return self._send(404, {"ok": False, "msg": "not found"})
        try:
            n = int(self.headers.get("Content-Length", "0"))
            body = json.loads(self.rfile.read(n) or b"{}")
        except Exception:
            return self._send(400, {"ok": False, "msg": "bad request"})
        if TOKEN and body.get("token") != TOKEN:
            return self._send(403, {"ok": False, "msg": "bad token"})
        act = body.get("action")
        if act not in ("on", "off", "reboot"):
            return self._send(400, {"ok": False, "msg": "unknown action"})
        ok, msg = start_job(act, bool(body.get("bitaxe")))
        self._send(200, {"ok": ok, "msg": msg})


class Server(ThreadingHTTPServer):
    daemon_threads = True


if __name__ == "__main__":
    print("Dashboard on :%d logs=%s bitaxe=%s rpc=%s:%d token=%s" %
          (PORT, LOGS, BITAXE or "off", rpc_host(), RPC_PORT, "set" if TOKEN else "none"))
    load_history()
    threading.Thread(target=sampler, daemon=True).start()
    try:
        Server(("0.0.0.0", PORT), H).serve_forever()
    finally:
        save_history()
        TRACK.save(True)
