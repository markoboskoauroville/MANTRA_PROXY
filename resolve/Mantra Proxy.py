#!/usr/bin/env python3
# Mantra Proxy in DaVinci Resolve: Workspace > Scripts > Mantra Proxy (a shortcut: Keyboard Customization, search "Mantra Proxy").
# Clips selected in the media pool, or, with none selected, every clip of the open bin and the bins in it, go to Mantra Proxy and
# start. A proxy is saved as <target>/<folder of the original>/<name of the original>.mov and attached by itself.
# Installed and kept up to date by Mantra Proxy.app.
import json, os, subprocess, sys, time, urllib.request

APP = "/Applications/Mantra Proxy.app"
WEB = urllib.request.build_opener(urllib.request.ProxyHandler({}))

def door():
    """the address of the running app, or None"""
    try:
        u = json.load(open(os.path.expanduser("~/.config/mantra-ports.json")))["mantra-proxy"]["url"]
        return u if json.load(WEB.open(u + "/health", timeout=2)).get("app") == "mantra-proxy" else None
    except Exception: return None

def say(text):
    print(text)
    subprocess.run(["osascript", "-e", "on run a", "-e", 'display notification (item 1 of a) with title "Mantra Proxy"', "-e", "end run", text], capture_output=True)

def walk(folder):
    for c in folder.GetClipList() or []: yield c
    for f in folder.GetSubFolderList() or []: yield from walk(f)

def main():
    project = resolve.GetProjectManager().GetCurrentProject()
    pool = project.GetMediaPool(); picked = pool.GetSelectedClips() or []; bin_ = pool.GetCurrentFolder()
    clips, seen = [], set()
    for c in picked or walk(bin_):
        path = c.GetClipProperty("File Path") or ""
        if "Video" not in (c.GetClipProperty("Type") or "") or not os.path.isfile(path) or path in seen: continue      # timelines, multicams, sound, offline
        seen.add(path); clips.append({"path": path, "tc": c.GetClipProperty("Start TC") or ""})
    where = "the selection" if picked else "the bin " + bin_.GetName()
    if not clips: return say("No video files in " + where + ".")
    u = door()
    if not u:
        subprocess.run(["open", "-g", APP])
        for _ in range(40):
            time.sleep(.5); u = door()
            if u: break
    if not u: return say("Mantra Proxy did not start.")
    q = urllib.request.Request(u + "/api/add", json.dumps({"clips": clips, "play": True, "show": True}).encode(), {"Content-Type": "application/json"})
    r = json.load(WEB.open(q, timeout=10))
    if not r.get("ok"): return say(r.get("error", "Mantra Proxy did not take the clips."))
    r = r["result"]; n = len(r["added"]); s = len(r["skipped"])
    say("%d %s from %s" % (n, "clip" if n == 1 else "clips", where) + (", %d of a kind it cannot read" % s if s else ""))

main()
