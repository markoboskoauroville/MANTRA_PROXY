#!/usr/bin/env python3
"""Mantra Proxy: HD proxies that DaVinci Resolve accepts, on the proxy drive, linked by themselves.

  mantra_proxy.py [--no-link] [--jobs N] FOLDER_OR_FILE ...      make (or finish) the proxies, then link them in the open Resolve project
  mantra_proxy.py --link-only FOLDER_OR_FILE ...                 only link proxies that are already made
  mantra_proxy.py --status                                       what runs now
For the window (app/), one process per clip, JSON lines on stdout:
  --scan FOLDER ...   every clip with its state     --one FILE [--format F]   make one, SIGTERM stops it cleanly
  --stop FILE         stop a clip of a batch run    --delete / --extract DEST FOLDER ...

1920 wide, H.264 8-bit 4:2:0, short GOP and no B-frames (easy to scrub), the source's own frame rate, frame count, sound and colour range.
The start timecode comes from the clip in the open Resolve project (a clip shifted there for sync keeps its shift), else from the file.
Files: <target folder>/<folder>/<clip>.mov (target: MANTRA_PROXY_TARGET, else ProxyMedia on the proxy drive). A proxy is written as .part, checked against the source, and only then gets its name.
"""
import argparse, fcntl, glob, json, os, re, signal, subprocess, sys, time, shutil, hashlib
from concurrent.futures import ThreadPoolExecutor
from threading import Lock, Thread

VIDEO = (".mp4", ".mov", ".mxf", ".m4v", ".mts", ".avi", ".mkv")
STATE = os.path.expanduser("~/Library/Application Support/MantraProxy"); os.makedirs(STATE, exist_ok=True)
STATUS = os.path.join(STATE, "status.json"); LOCK = Lock(); ST = {}
FF = shutil.which("ffmpeg") or "/opt/homebrew/bin/ffmpeg"; FP = os.path.join(os.path.dirname(FF), "ffprobe")
RR = shutil.which("resolve-run") or os.path.expanduser("~/bin/resolve-run")

# name: (width, bits per second for the estimate, encoder options)
FORMATS = {
 "h264half": (960, 5e6, ["-c:v", "h264_videotoolbox", "-profile:v", "high", "-b:v", "5M", "-maxrate", "8M", "-bufsize", "8M", "-g", "5", "-bf", "0"], "yuv420p"),
 "h264": (1920, 18e6, ["-c:v", "h264_videotoolbox", "-profile:v", "high", "-b:v", "16M", "-maxrate", "24M", "-bufsize", "24M", "-g", "5", "-bf", "0"], "yuv420p"),
 "h265": (1920, 12e6, ["-c:v", "hevc_videotoolbox", "-profile:v", "main10", "-b:v", "10M", "-maxrate", "16M", "-bufsize", "16M", "-g", "5", "-bf", "0", "-tag:v", "hvc1"], "p010le"),
 "prores": (1920, 125e6, ["-c:v", "prores_videotoolbox", "-profile:v", "standard"], "p210le"),
}
FORMAT = "h264"; TC = None; APP = False; PROCS = []

def say(key, **kw):
    if APP: ST.setdefault(key, {}).update(kw); print(json.dumps(dict(kw, path=key)), flush=True); return
    with LOCK:
        ST.setdefault(key, {}).update(kw, at=time.time())
        tmp = STATUS + ".tmp"; json.dump({"pid": os.getpid(), "clips": ST}, open(tmp, "w"), indent=1); os.replace(tmp, STATUS)

def notify(text):
    subprocess.run(["osascript", "-e", 'on run a', "-e", 'display notification (item 1 of a) with title "Mantra Proxy"', "-e", "end run", text], capture_output=True)

def probe(path):
    d = json.loads(subprocess.run([FP, "-v", "error", "-show_streams", "-show_format", "-of", "json", path], capture_output=True, text=True).stdout or "{}")
    v = next((s for s in d.get("streams", []) if s["codec_type"] == "video" and not s.get("disposition", {}).get("attached_pic")), None)
    if not v: return None
    tc = next((s["tags"]["timecode"] for s in d["streams"] if s.get("tags", {}).get("timecode")), d["format"].get("tags", {}).get("timecode"))
    n = int(v.get("nb_frames") or 0)
    if not n:
        a, b = v["avg_frame_rate"].split("/"); n = round(float(d["format"]["duration"]) * int(a) / int(b))
    return dict(w=v["width"], h=v["height"], fps=v["r_frame_rate"], avg=v["avg_frame_rate"], frames=n, tc=tc, pix=v.get("pix_fmt"), range=v.get("color_range") or "tv",
                space=v.get("color_space"), trc=v.get("color_transfer"), prim=v.get("color_primaries"), dur=float(d["format"]["duration"]),
                audio=[s["codec_name"] for s in d["streams"] if s["codec_type"] == "audio"])

def resolve(code):
    """run code inside the open Resolve; None when Resolve is not there"""
    try:
        go = lambda: subprocess.run([RR, "--who", "mantra-proxy", "--wait", "60", "-c", code], capture_output=True, text=True, timeout=180)
        p = go()
        if p.returncode == 4 and subprocess.run(["pgrep", "-x", "Resolve"], capture_output=True).returncode == 0:      # Resolve is open, its router is not
            subprocess.run(["open", "-g", "/Applications/DaVinci Resolve Assistant (Mantra).app"], capture_output=True)
            for _ in range(10):
                time.sleep(2); p = go()
                if p.returncode != 4: break
        i = p.stdout.find("{"); return json.loads(p.stdout[i:]) if p.returncode == 0 and i >= 0 else None
    except Exception: return None

WALK = '''
L=[]
def walk(f):
    for c in f.GetClipList(): L.append(c)
    for s in f.GetSubFolderList(): walk(s)
walk(project.GetMediaPool().GetRootFolder())
'''
def project_clips():
    r = resolve(WALK + 'result={"clips":[[c.GetUniqueId(),c.GetClipProperty("File Path"),c.GetClipProperty("Start TC"),c.GetClipProperty("Usage"),c.GetClipProperty("Proxy"),c.GetClipProperty("Proxy Media Path")] for c in L if "Video" in (c.GetClipProperty("Type") or "")]}')
    r = (r or {}).get("result", r) or {}
    return r.get("clips") or []

def drive():
    """the folder the proxies go to: the chosen one (MANTRA_PROXY_TARGET), else the ProxyMedia folder of a connected drive"""
    t = os.environ.get("MANTRA_PROXY_TARGET", "")
    if t: return t if os.path.isdir(t) else None
    return next(iter(sorted(glob.glob("/Volumes/*/ProxyMedia"))), None)

def target(src, root):
    """<target>/<folder>/<clip>.mov, never inside the folder of the original and never over a file this program did not make"""
    d = os.path.dirname(src); folder = os.path.basename(d) or "clips"; stem = os.path.splitext(os.path.basename(src))[0]
    h = hashlib.md5(d.encode()).hexdigest()[:4]
    for name in [folder, folder + "_proxy", folder + "_" + h] + ["%s_%s_%d" % (folder, h, n) for n in range(2, 50)]:
        p = os.path.join(root, name, stem + ".mov"); side = p + ".json"
        if os.path.isdir(os.path.dirname(p)) and os.path.samefile(os.path.dirname(p), d): continue
        if os.path.exists(side):
            try: owner = json.load(open(side)).get("source")
            except Exception: owner = None
            if owner != src and (owner is None or os.path.exists(owner)): continue
        elif os.path.exists(p): continue
        return p
    raise SystemExit("no free name for the proxy of " + src)

def good(p, i, tc):
    q = probe(p) if os.path.exists(p) else None
    return bool(q) and q["frames"] == i["frames"] and q["fps"] == i["fps"] and (not tc or q["tc"] == tc)

def make(src, root, clips):
    key = src; i = probe(src)
    if not i: say(key, state="skipped", why="no picture"); return None
    mine = sorted([c for c in clips if c[1] == src], key=lambda c: -int(c[3] or 0))
    out = target(src, root); os.makedirs(os.path.dirname(out), exist_ok=True)
    try: noted = json.load(open(out + ".json")).get("tc")
    except Exception: noted = None
    # the clip in the open project, else what the Resolve script said, else what the proxy has already (another project may be open), else the file
    tc = (mine[0][2] if mine else None) or TC or noted or i["tc"]
    if good(out, i, tc): say(key, state="ready", percent=100, proxy=out); return out
    part = out + ".part.mov"; q = probe(out) if os.path.exists(out) else None
    if q and q["frames"] == i["frames"] and q["fps"] == i["fps"]:      # only the timecode differs: rewrite the label, no new encode
        cmd = [FF, "-v", "error", "-y", "-i", out, "-map", "0:v", "-map", "0:a?", "-c", "copy", "-timecode", tc, part]
    else:
        fw, _, enc, pix = FORMATS[FORMAT]; w = min(fw, i["w"]); rg = "pc" if i["range"] == "pc" and FORMAT != "prores" else "tv"; ir = "pc" if i["range"] == "pc" else "tv"
        cmd = [FF, "-v", "error", "-y", "-progress", "pipe:1", "-nostats"]
        # decoding stays in software: the video chip dropped frames twice on two long 4K clips, and it is not faster
        cmd += ["-i", src, "-map", "0:v:0", "-map", "0:a?", "-vf", "scale=%d:-2:flags=bilinear:in_range=%s:out_range=%s,format=%s" % (w, ir, rg, pix),
                "-fps_mode", "passthrough", *enc, "-color_range", rg]
        for f, k in (("-colorspace", "space"), ("-color_trc", "trc"), ("-color_primaries", "prim")):
            if i[k] and i[k] != "unknown": cmd += [f, i[k]]
        cmd += ["-c:a", "copy" if all(a.startswith("pcm") for a in i["audio"]) else "pcm_s16le"]
        if tc: cmd += ["-timecode", tc]
        cmd += ["-write_tmcd", "on", part]
    say(key, state="making", percent=0, proxy=out); t0 = time.time()
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True); PROCS.append(p); last = 0; tail = []
    th = Thread(target=lambda: [(tail.append(l), tail.pop(0) if len(tail) > 40 else 0) for l in p.stderr]); th.start()
    for line in p.stdout:
        m = re.match(r"frame=\s*(\d+)", line)
        if m:
            n = int(m[1]); el = time.time() - t0
            if APP and time.time() - last < .4: continue
            last = time.time(); say(key, fps=round(n / max(el, .1)), percent=round(100 * n / max(1, i["frames"]), 1), left_s=round(el / max(n, 1) * (i["frames"] - n)))
    p.wait(); th.join(); err = "".join(tail)
    if p.returncode or not good(part, i, tc):
        say(key, state="failed", why=(err.strip()[-300:] or "frames, rate or timecode do not match: %s" % probe(part))); return None
    os.replace(part, out); json.dump({"source": src, "size": os.path.getsize(src), "tc": tc, "frames": i["frames"], "fps": i["fps"], "format": FORMAT}, open(out + ".json", "w"))
    say(key, state="ready", percent=100, left_s=0, took_s=round(time.time() - t0)); return out

def link(pairs):
    r = resolve(WALK + 'P=' + repr(pairs) + '\nout=[]\nfor c in L:\n    s=c.GetClipProperty("File Path")\n    if s in P:\n        q=P[s]\n        if c.GetClipProperty("Proxy Media Path")!=q or c.GetClipProperty("Proxy") in ("None","Offline",""):\n            ok=c.LinkProxyMedia(q)\n        else: ok=True\n        out.append([c.GetName(),c.GetClipProperty("Start TC"),ok,c.GetClipProperty("Proxy"),c.GetClipProperty("Proxy Media Path")])\nresult={"linked":out}')
    if r is None: print("Resolve is not open: run --link-only when the project is open."); return []
    out = (r.get("result") or r).get("linked", [])
    for o in out: print("linked " if o[2] else "NOT LINKED", *o)
    return out

def videos(paths):
    ours = lambda f: f.endswith(".part.mov") or os.path.exists(f + ".json")      # a proxy is never a source
    files = []
    for p in map(os.path.abspath, paths):
        if os.path.isdir(p):
            for d, ds, fs in os.walk(p):
                ds[:] = sorted(x for x in ds if x.lower() not in ("proxy", "proxymedia") and not x.startswith("."))
                files += [os.path.join(d, f) for f in sorted(fs) if f.lower().endswith(VIDEO) and not f.startswith(".") and not ours(os.path.join(d, f))]
        elif p.lower().endswith(VIDEO) and os.path.exists(p) and not ours(p): files.append(p)
    return files

def batch():
    """clips of a batch run from the command line that is alive now"""
    try:
        d = json.load(open(STATUS)); c = subprocess.run(["ps", "-p", str(d["pid"]), "-o", "command="], capture_output=True, text=True).stdout
        return d["clips"] if "mantra_proxy" in c else {}
    except Exception: return {}

def scan(paths, root):
    cf = os.path.join(STATE, "durations.json"); out = []; ext = batch()
    try: cache = json.load(open(cf))
    except Exception: cache = {}
    old = len(cache)
    for p in paths:
        clips = []
        for f in videos([p]):
            st = os.stat(f); copying = time.time() - st.st_mtime < 10; k = "%s|%d" % (f, st.st_size)
            if k not in cache and not copying: cache[k] = (probe(f) or {"dur": 0})["dur"]
            c = {"path": f, "state": "copying" if copying else "waiting", "dur": cache.get(k, 0)}
            t = target(f, root) if root else None
            if t and os.path.exists(t) and os.path.exists(t + ".json"): c.update(state="ready", percent=100, proxy=t)
            e = ext.get(f)
            if e and e["state"] in ("making", "waiting") and c["state"] != "ready": c.update(state=e["state"], percent=e.get("percent", 0), left_s=e.get("left_s", 0), batch=True)
            clips.append(c)
        out.append({"folder": p, "exists": os.path.exists(p), "clips": clips})
    if len(cache) != old: json.dump(cache, open(cf, "w"))
    print(json.dumps({"drive": root, "free": shutil.disk_usage(root).free if root else 0, "rates": {k: v[1] + 1.6e6 for k, v in FORMATS.items()}, "folders": out}))

def one(src, root):
    global APP; APP = True
    def bye(*_): raise SystemExit(143)
    signal.signal(signal.SIGTERM, bye); signal.signal(signal.SIGINT, bye); out = target(src, root); part = out + ".part.mov"; mine = False
    try:
        g = open(os.path.join(STATE, "lock"), "a")
        try: fcntl.flock(g, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except OSError: say(src, state="queued", why="after the run that is going now"); fcntl.flock(g, fcntl.LOCK_SH)
        c = open(os.path.join(STATE, "clip_" + hashlib.md5(out.encode()).hexdigest()), "w")
        try: fcntl.flock(c, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError: say(src, state="failed", why="this clip is already being made"); return 1
        mine = True; say(src, state="checking"); i = probe(src)
        if i and not os.path.exists(out) and shutil.disk_usage(root).free < i["dur"] * (FORMATS[FORMAT][1] + 1.6e6) / 8 * 1.1:
            say(src, state="failed", why="not enough room on " + root); return 1
        clips = project_clips(); o = make(src, root, clips)
        if o:
            l = link({src: o}) if any(c[1] == src for c in project_clips()) else []; done = bool(l) and all(x[2] for x in l); more = {}
            if not done: more["attach"] = os.path.basename(src) + (": the proxy is made, but Resolve did not attach it" if l else ": the proxy is made; to attach it, open its project and press Play")
            say(src, state="ready", percent=100, linked=done, **more)
        return 0 if o else 1
    finally:
        for p in PROCS:
            if p.poll() is None: p.kill(); p.wait()
        if mine and os.path.exists(part): os.remove(part)

def made(paths, root):
    """(source, proxy) only for files this program made: the note beside the proxy names the source"""
    for f in videos(paths):
        t = target(f, root)
        try:
            if os.path.exists(t) and json.load(open(t + ".json"))["source"] == f: yield f, t
        except Exception: pass

def delete(paths, root):
    M = dict(made(paths, root))
    if M: resolve(WALK + "P=" + repr(M) + '\nfor c in L:\n    if P.get(c.GetClipProperty("File Path"))==c.GetClipProperty("Proxy Media Path"): c.UnlinkProxyMedia()\nresult=1')
    for t in M.values():
        os.remove(t); os.remove(t + ".json")
        try: os.rmdir(os.path.dirname(t))
        except OSError: pass
    print(json.dumps({"deleted": len(M)}))

def extract(paths, root, dest):
    n = 0
    for f, t in made(paths, root):
        q = os.path.join(dest, os.path.basename(os.path.dirname(t)), os.path.basename(t)); os.makedirs(os.path.dirname(q), exist_ok=True)
        if not os.path.exists(q): shutil.copy2(t, q); n += 1
    print(json.dumps({"copied": n}))

def stop(src):
    for l in subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout.splitlines():
        pid, _, cmd = l.strip().partition(" ")
        if "ffmpeg" in cmd.split(" ")[0] and " -i " + src + " " in cmd and ".part.mov" in cmd: os.kill(int(pid), signal.SIGTERM)

def main():
    global FORMAT, TC
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("paths", nargs="*"); ap.add_argument("--no-link", action="store_true"); ap.add_argument("--link-only", action="store_true")
    ap.add_argument("--jobs", type=int, default=2); ap.add_argument("--status", action="store_true"); 
    for o in ("--scan", "--one", "--stop", "--delete"): ap.add_argument(o, action="store_true")
    ap.add_argument("--extract", metavar="DEST"); ap.add_argument("--format", choices=FORMATS, default="h264"); ap.add_argument("--tc", help="start timecode, with --one")
    a = ap.parse_args(); FORMAT = a.format; TC = a.tc
    if a.status: print(open(STATUS).read() if os.path.exists(STATUS) else "nothing yet"); return
    root = drive()
    if a.scan: return scan(a.paths, root)
    if a.stop: return stop(a.paths[0])
    if not root: sys.exit("The proxy drive is not connected (or the target folder is missing).")
    if a.one: sys.exit(one(os.path.abspath(a.paths[0]), root))
    if a.delete: return delete(a.paths, root)
    if a.extract: return extract(a.paths, root, a.extract)
    files = videos(a.paths)
    if not files: sys.exit("No video files there.")
    if a.link_only:
        link({s: target(s, root) for s in files if os.path.exists(target(s, root))}); return
    need = sum((probe(f) or {"dur": 0})["dur"] for f in files) * (FORMATS[FORMAT][1] + 1.6e6) / 8
    if shutil.disk_usage(root).free < need * 1.1: sys.exit("Not enough room on %s: about %.0f GB needed." % (root, need / 1e9))
    lk = open(os.path.join(STATE, "lock"), "w")
    try: fcntl.flock(lk, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError: notify("Waiting: other proxies are being made first"); fcntl.flock(lk, fcntl.LOCK_EX)
    clips = [] if a.no_link else project_clips()
    for f in files: say(f, state="waiting", percent=0)
    notify("%d clips, about %.0f GB, to %s" % (len(files), need / 1e9, root))
    def job(f):
        o = make(f, root, clips)
        if o and not a.no_link: link({f: o})
        print(ST[f]["state"], f, ST[f].get("why", ""), flush=True); return bool(o)
    with ThreadPoolExecutor(max(1, a.jobs)) as ex: res = list(ex.map(job, files))
    notify("%d of %d proxies ready" % (sum(res), len(res))); sys.exit(0 if all(res) else 1)

if __name__ == "__main__": main()
