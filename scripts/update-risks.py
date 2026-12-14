#!/usr/bin/python3 -I
"""Pre-update risk check for the legion server, called by update-all.sh (stdlib only).

  update-risks.py          full check before an update (preconditions, apt simulation,
                           release notes of everything that would change)
  update-risks.py --post   after apt ran: is the NVIDIA driver built for the newest kernel?

Prints lines "BLOCK: / WARN: / INFO: / OK:". Exit 2 if anything BLOCKs (update-all.sh --apply
then aborts unless --force). Settings come from update-all.sh via env:
  EXPECTED (container names), IMAGES (one per line), PYAPPS (venv|pkgs|svc per line), MATTER_PROBE
"""
import json, os, re, shutil, subprocess, sys, glob, urllib.request

HOME = "/home/legion"
UV = f"{HOME}/.local/bin/uv"
TOKEN = open(f"{HOME}/.ha_token").read().strip()
out = {"BLOCK": [], "WARN": [], "INFO": [], "OK": []}


def say(level, msg):
    out[level].append(msg)
    print(f"{level}: {msg}", flush=True)


def run(cmd, timeout=120):
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return p.returncode, p.stdout
    except Exception as e:  # missing tool, timeout
        return 99, str(e)


def gh(path):
    rc, o = run(["gh", "api", path])
    return json.loads(o) if rc == 0 else None


def http(url, headers=None):
    try:
        req = urllib.request.Request(url, headers=headers or {})
        return urllib.request.urlopen(req, timeout=20).read().decode()
    except Exception:
        return None


def ha(path):
    t = http(f"http://localhost:8123/api/{path}", {"Authorization": f"Bearer {TOKEN}"})
    return json.loads(t) if t else None


def ver(s):
    """'v1.2.3-ls4' -> (1, 2, 3); app part only (linuxserver '-lsNN' suffix dropped)."""
    s = re.sub(r"-ls\d+$", "", s or "").split("_")[0]
    return tuple(int(x) for x in re.findall(r"\d+", s)[:4])


def major_jump(a, b):
    va, vb = ver(a), ver(b)
    if not va or not vb:
        return False
    # 0.x: a minor bump counts as major; calendar versions (2026.x): a year change
    i = 1 if va[0] == 0 and len(va) > 1 else 0
    return vb[: i + 1] > va[: i + 1]


BREAK_RE = re.compile(r"(?i)breaking|backward[- ]incompatible|no longer supported|removed support|must migrate|migration required|deprecated")


def gh_breaking(repo, old, new, name):
    """Scan GitHub release notes of repo for releases in (old, new] and report breaking lines."""
    rels = gh(f"repos/{repo}/releases?per_page=100")
    if rels is None:
        say("WARN", f"{name}: could not read release notes of {repo}; read them by hand")
        return
    lo, hi = ver(old), ver(new)
    hits, n = [], 0
    for r in rels:
        per = len(hits)
        if r.get("draft") or r.get("prerelease"):
            continue
        v = ver(r["tag_name"])
        if not (lo < v <= hi):
            continue
        n += 1
        body = r.get("body") or ""
        # whole "Breaking changes" sections: take their bold titles / bullet heads
        for sec in re.findall(r"(?ims)^#+ *[^\n]*breaking[^\n]*\n(.*?)(?=^#+ |\Z)", body):
            for line in sec.splitlines():
                line = line.strip()
                if line.startswith(("- ", "* ")) and len(hits) - per < 3 and len(hits) < 15:
                    hits.append(f"{r['tag_name']}: {line[2:].strip()[:160]}")
        if not re.search(r"(?im)^#+ *[^\n]*breaking", body):
            for line in body.splitlines():
                if BREAK_RE.search(line) and len(hits) - per < 3 and len(hits) < 15:
                    hits.append(f"{r['tag_name']}: {line.strip()[:160]}")
    if hits:
        say("WARN", f"{name} {old} -> {new}: release notes mention breaking changes:\n    " + "\n    ".join(hits))
    else:
        say("OK", f"{name} {old} -> {new}: {n} release(s), no breaking changes in the notes")


# ---------------------------------------------------------------- post-apt check only
def nvidia_for_newest_kernel():
    kernels = sorted(glob.glob("/lib/modules/*-amd64"), key=lambda p: ver(os.path.basename(p)))
    if not kernels:
        return
    k = kernels[-1]
    if glob.glob(f"{k}/updates/dkms/nvidia*.ko*"):
        say("OK", f"NVIDIA driver is built for the newest kernel {os.path.basename(k)}")
    else:
        say("WARN", f"NVIDIA module missing for kernel {os.path.basename(k)}: do NOT reboot "
            "(whisper-gpu would lose CUDA); check `dkms`/nvidia-kernel-dkms first")


if "--post" in sys.argv:
    nvidia_for_newest_kernel()
    sys.exit(0)

# ---------------------------------------------------------------- 1. preconditions
for path, label in (("/", "root disk"), ("/mnt/backup", "backup disk")):
    if path == "/mnt/backup" and run(["mountpoint", "-q", path])[0] != 0:
        say("BLOCK", "/mnt/backup is not mounted (no backup possible)")
        continue
    free = shutil.disk_usage(path).free / 1e9
    say("BLOCK" if free < 10 else "OK", f"{label}: {free:.0f} GB free")

ac = [open(p).read().strip() for p in glob.glob("/sys/class/power_supply/A*/online")]
if ac and "1" not in ac:
    say("BLOCK", "running on battery (power cut?): don't update now")
else:
    say("OK", "on mains power")

rc, o = run(["systemctl", "--user", "show", "backup.service", "-p", "Result", "-p", "ExecMainExitTimestamp"])
res = dict(l.split("=", 1) for l in o.splitlines() if "=" in l)
if res.get("Result") != "success":
    say("WARN", f"last nightly backup result: {res.get('Result')} (--apply takes a fresh backup and aborts if it fails)")
else:
    say("OK", f"last nightly backup OK ({res.get('ExecMainExitTimestamp', '?')})")

rc, o = run(["docker", "exec", "homeassistant", "python", "-m", "homeassistant", "--script",
             "check_config", "-c", "/config"], timeout=600)
if rc == 0:
    say("OK", "HA check_config passes")
else:
    say("BLOCK", "HA check_config fails: fix the config before updating:\n    "
        + "\n    ".join(o.strip().splitlines()[-8:]))

bad = []
for c in os.environ.get("EXPECTED", "").split():
    rc, st = run(["docker", "inspect", "-f", "{{.State.Status}}{{if .State.Health}}/{{.State.Health.Status}}{{end}}", c])
    st = st.strip() if rc == 0 else "missing"
    if st not in ("running", "running/healthy"):
        bad.append(f"{c}={st}")
say("WARN" if bad else "OK", "containers already unhealthy before the update: " + ", ".join(bad) if bad
    else "all expected containers running/healthy")

failed = [l.split()[0] for scope in ([], ["--user"])
          for l in run(["systemctl", *scope, "--failed", "--no-legend", "--plain"])[1].splitlines() if l.strip()]
if failed:
    say("WARN", "failed units before the update: " + ", ".join(failed))

probe = os.environ.get("MATTER_PROBE")
if probe:
    s = (ha(f"states/{probe}") or {}).get("state", "?")
    say("OK" if s in ("on", "off") else "WARN", f"Matter probe {probe} is {s} before the update")

# ---------------------------------------------------------------- 2. apt simulation
RISKY = [
    (r"^linux-image", "new kernel: needs a reboot; NVIDIA module must build for it (re-checked after apt)"),
    (r"^(nvidia|libnvidia|libcuda|firmware-nvidia)", "GPU driver: CUDA (whisper-gpu) can fail until the reboot (kernel module vs. library mismatch)"),
    (r"^(docker-ce|containerd\.io|docker-ce-cli)$", "Docker engine: every container restarts"),
    (r"^(systemd|libc6|dbus|libssl3|openssl)$", "core library: services restart, reboot recommended"),
    (r"^openssh-server$", "SSH server restarts (existing sessions normally survive)"),
    (r"^(network-manager|ufw|iptables|nftables|wpasupplicant)$", "network/firewall: connection may blip, remote session could drop"),
    (r"^(pipewire|wireplumber|libpipewire)", "audio stack: wyoming-satellite mic/speaker may need a restart"),
    (r"^google-chrome", "TV kiosk Chrome keeps the old version until it restarts"),
    (r"^raspotify$", "Spotify Connect restarts"),
]
rc, o = run(["apt-get", "-s", "-o", "Debug::NoLocking=1", "full-upgrade"])
inst = re.findall(r"^Inst (\S+) \[([^\]]+)\] \((\S+)", o, re.M)
remv = re.findall(r"^Remv (\S+)", o, re.M)
new = re.findall(r"^Inst (\S+) \((\S+)", o, re.M)
if remv:
    say("BLOCK", "apt full-upgrade would REMOVE: " + ", ".join(remv) + " (review by hand)")
if new:
    say("INFO", "apt would newly install: " + ", ".join(p for p, _ in new))
for pkg, old, newv in inst:
    for pat, why in RISKY:
        if re.search(pat, pkg):
            say("WARN" if not pkg.startswith(("google-chrome", "raspotify")) else "INFO", f"apt {pkg} {old} -> {newv}: {why}")
            break
    else:
        if major_jump(old.split(":")[-1], newv.split(":")[-1]):
            say("WARN", f"apt {pkg}: major version {old} -> {newv}")
if inst and not remv:
    say("OK", f"apt: {len(inst)} upgrade(s), nothing removed")
nvidia_for_newest_kernel()

# ---------------------------------------------------------------- 3. Home Assistant
cfg = ha("config") or {}
ha_now = cfg.get("version", "?")
ha_new = (gh("repos/home-assistant/core/releases/latest") or {}).get("tag_name", "?")
if "?" in (ha_now, ha_new) or ver(ha_new) <= ver(ha_now):
    say("OK", f"Home Assistant {ha_now}: no update")
else:
    loaded = {c.split(".")[-1] for c in cfg.get("components", [])}
    (y0, m0), (y1, m1) = ver(ha_now)[:2], ver(ha_new)[:2]
    months, y, m = [], y0, m0
    while (y, m) < (y1, m1):
        m += 1
        if m > 12:
            y, m = y + 1, 1
        months.append((y, m))
    if not months:
        say("OK", f"Home Assistant {ha_now} -> {ha_new}: patch release")
    tree = gh("repos/home-assistant/home-assistant.io/git/trees/current:source/_posts") if months else None
    names = [t["path"] for t in (tree or {}).get("tree", [])]
    for y, m in months:
        post = next((n for n in names if n.endswith(f"-release-{y}{m}.markdown")), None)
        md = post and http(f"https://raw.githubusercontent.com/home-assistant/home-assistant.io/current/source/_posts/{post}")
        if not md:
            say("WARN", f"HA {y}.{m}: release post not found; read the breaking changes by hand")
            continue
        sec = re.search(r"(?ms)^## Backward-incompatible changes\n(.*?)(?=^## )", md)
        blocks = re.findall(r'(?ms)\{% details "([^"]+)" %\}(.*?)\{% enddetails %\}', sec.group(1) if sec else "")
        mine, general = [], []
        for title, body in blocks:
            doms = set(re.findall(r"\]: /integrations/([a-z0-9_]+)/", body))
            first = next((l.strip() for l in body.splitlines() if l.strip()), "")[:200]
            if doms & loaded:
                mine.append(f"{title} ({', '.join(sorted(doms & loaded))}): {first}")
            elif not doms:
                general.append(title)
        if mine:
            say("WARN", f"HA {y}.{m} breaking changes in integrations you use:\n    " + "\n    ".join(mine))
        else:
            say("OK", f"HA {y}.{m}: {len(blocks)} breaking changes, none in integrations you use")
        if general:
            say("INFO", f"HA {y}.{m} general breaking changes (no single integration): {', '.join(general)}")
    cc = sorted(os.listdir(f"{HOME}/homeassistant/custom_components")) if os.path.isdir(f"{HOME}/homeassistant/custom_components") else []
    if cc:
        say("WARN", "custom integrations may not support the new HA yet: " + ", ".join(cc))

# ---------------------------------------------------------------- 4. Immich / matterjs-server
rc, o = run(["docker", "exec", "immich_server", "cat", "/usr/src/app/server/package.json"])
im_now = json.loads(o)["version"] if rc == 0 else "?"
im_new = (gh("repos/immich-app/immich/releases/latest") or {}).get("tag_name", "?")
if "?" not in (im_now, im_new) and ver(im_new) > ver(im_now):
    if ver(im_new)[0] > ver(im_now)[0]:
        say("INFO", f"Immich {im_new} is a new major: compose stays on v{ver(im_now)[0]} until you change IMMICH_VERSION")
    else:
        gh_breaking("immich-app/immich", im_now, im_new, "Immich")
else:
    say("OK", f"Immich {im_now}: no update")

mj_now = run(["docker", "inspect", "-f", "{{.Config.Image}}", "matter-server"])[1].strip().rsplit(":", 1)[-1]
mj_new = (gh("repos/matter-js/matterjs-server/releases/latest") or {}).get("tag_name", "?")
if "?" not in (mj_now, mj_new) and ver(mj_new) > ver(mj_now):
    log = http("https://raw.githubusercontent.com/matter-js/matterjs-server/main/CHANGELOG.md") or ""
    secs = re.findall(r"(?ms)^## (\d[\d.]*)[^\n]*\n(.*?)(?=^## |\Z)", log)
    adj = [f"{v}: {l.strip()[2:160]}" for v, b in secs if ver(mj_now) < ver(v) <= ver(mj_new)
           for l in b.splitlines() if re.match(r"\s*- (Breaking|Adjustment)", l)]
    say("INFO", f"matterjs-server (pinned) {mj_now} -> {mj_new} available (manual tag bump)"
        + (":\n    " + "\n    ".join(adj) if adj else ", no breaking/adjustment entries"))

# ---------------------------------------------------------------- 5. container images
for img in filter(None, os.environ.get("IMAGES", "").split("\n")):
    img = img.strip()
    if "@sha256:" in img:
        continue  # pinned by digest
    rc, cur = run(["docker", "image", "inspect", "-f", "{{index .RepoDigests 0}}", img])
    rc2, new = run(["docker", "buildx", "imagetools", "inspect", img, "--format", "{{json .Manifest.Digest}}"])
    if rc or rc2 or cur.strip().split("@")[-1] == new.strip().strip('"'):
        continue
    rc, old_l = run(["docker", "image", "inspect", "-f", "{{json .Config.Labels}}", img])
    old_l = json.loads(old_l or "null") or {}
    rc, j = run(["docker", "buildx", "imagetools", "inspect", img, "--format", "{{json .Image}}"])
    try:
        j = json.loads(j)
        j = j.get("linux/amd64", j)
        new_l = j["config"].get("Labels") or {}
    except Exception:
        new_l = {}
    ov, nv = old_l.get("org.opencontainers.image.version", "?"), new_l.get("org.opencontainers.image.version", "?")
    src = new_l.get("org.opencontainers.image.source", "")
    name = img.split("/")[-1]
    if "?" in (ov, nv):
        say("WARN", f"image {img}: changed, version unknown; check its release notes")
    elif ver(ov) == ver(nv):
        say("OK", f"image {name}: rebuild of the same app version ({ov} -> {nv})")
    else:
        if major_jump(ov, nv):
            say("WARN", f"image {name}: MAJOR version {ov} -> {nv}")
        m = re.match(r"https://github.com/([^/]+/[^/#]+)", src)
        if m and "linuxserver/docker-" not in src:
            gh_breaking(m.group(1).removesuffix(".git"), ov, nv, f"image {name}")
        else:
            say("INFO", f"image {name} {ov} -> {nv} (no app release notes linked; source {src or '?'})")

# ---------------------------------------------------------------- 6. Python apps, uv, Ollama
for line in filter(None, os.environ.get("PYAPPS", "").split("\n")):
    venv, pkgs, svc = (line.split("|") + ["", ""])[:3]
    args = []
    for p in pkgs.split():
        args += ["--upgrade-package", p]
    rc, o = run([UV, "pip", "install", "-q", "--python", f"{HOME}/.local/share/{venv}/bin/python",
                 *args, *pkgs.split(), "--dry-run"], timeout=300)
    old = dict(re.findall(r"^ - ([\w.-]+)==(\S+)", o, re.M))
    for p, v in re.findall(r"^ \+ ([\w.-]+)==(\S+)", o, re.M):
        if p in old and major_jump(old[p], v):
            say("WARN", f"{venv}: {p} major {old[p]} -> {v}" + (f" (restarts {svc})" if svc else ""))
        elif p in old:
            say("OK", f"{venv}: {p} {old[p]} -> {v}")

rc, o = run([UV, "--version"])
uv_now = o.split()[1] if rc == 0 else "?"
uv_new = (gh("repos/astral-sh/uv/releases/latest") or {}).get("tag_name", "?")
if "?" not in (uv_now, uv_new) and ver(uv_new) > ver(uv_now):
    gh_breaking("astral-sh/uv", uv_now, uv_new, "uv")
    say("INFO", "uv's breaking changes mostly affect new projects/Python downloads; existing venvs keep their Python")

rc, o = run(["python3", "-m", "pip", "show", "glances"])
gl_now = (re.search(r"^Version: (\S+)", o, re.M) or [None, "?"])[1]
gl_new = (json.loads(http("https://pypi.org/pypi/glances/json") or '{"info":{"version":"?"}}'))["info"]["version"]
if "?" not in (gl_now, gl_new) and ver(gl_new) > ver(gl_now):
    if major_jump(gl_now, gl_new):  # update-all.sh only installs within GLANCES_MAJOR, so this is never applied
        say("INFO", f"glances {gl_now} -> {gl_new}: new major, not applied (update-all.sh GLANCES_MAJOR; Homepage glances widget needs API v4)")
    else:
        say("OK", f"glances {gl_now} -> {gl_new}")

rc, o = run(["ollama", "--version"])
ol_now = o.split()[-1] if rc == 0 else "?"
ol_new = (gh("repos/ollama/ollama/releases/latest") or {}).get("tag_name", "?")
if "?" not in (ol_now, ol_new) and ver(ol_new) > ver(ol_now):
    say("INFO", f"Ollama {ol_now} -> {ol_new} (manual, no models installed: low impact)")

# ---------------------------------------------------------------- 7. reboot
if os.path.exists("/var/run/reboot-required"):
    say("INFO", "a reboot is pending: it drops the claude-rc session for a few minutes; "
        "enable post-reboot-check first and ask before rebooting")

print(f"\n== Risk summary: {len(out['BLOCK'])} block, {len(out['WARN'])} warn, {len(out['INFO'])} info")
sys.exit(2 if out["BLOCK"] else 0)
