#!/usr/bin/env python3
"""
Control panel for the demo environment.

Lists every project under BASE, shows its state and current public tunnel URL,
and starts / stops / updates / provisions / removes projects from a browser.

Standard library only: no framework, no dependencies to keep patched.

Design notes
  * Long operations (image builds take minutes) run on background threads and
    stream subprocess output line by line into a per-project log the page polls.
    The first version ran them inside the request on a single-threaded server,
    which froze the whole panel with no feedback.
  * Provisioning generates a per-project read-only deploy key: GitHub rejects
    reusing one deploy key across repositories, so each project gets its own
    key and its own `Host github-<project>` alias in ~/.ssh/config.
  * The repository's docker-compose.yml is never edited. A
    docker-compose.override.yml (merged automatically by Compose) swaps the
    production tunnel for an ephemeral one, so `git pull` never conflicts.
  * This process can start, stop and delete containers. It has no login of its
    own: access is enforced by the host firewall (admin workstation and VPN
    subnet only). Never publish it through a tunnel or a public proxy.
"""
import html
import json
import os
import re
import shutil
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

BASE, PORT, SSH = "/opt/demos", 8080, "/root/.ssh"
URL_RE = re.compile(r"https://[a-z0-9-]+\.trycloudflare\.com")
COMPOSE = ("docker-compose.yml", "docker-compose.yaml", "compose.yml", "compose.yaml")
OK_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,40}$")
OK_REPO = re.compile(r"^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$")
TASKS, LOCK = {}, threading.Lock()

CSS = """<style>
:root{color-scheme:dark}*{box-sizing:border-box}
body{margin:0;background:#111513;color:#e8ece9;font:15px/1.5 system-ui,sans-serif;padding:24px 16px}
.w{max-width:660px;margin:0 auto}
h1{font-size:22px;margin:0 0 4px;font-weight:600}h2{font-size:18px;margin:0 0 14px;font-weight:600}
.sub{color:#8d9995;font-size:13px;margin:0 0 20px}
.c{background:#191f1d;border:1px solid #2a312f;border-left:4px solid #555;border-radius:10px;padding:14px;margin-bottom:11px}
.c.on{border-left-color:#56d2ab}.c.work{border-left-color:#e3af52}.c.err{border-left-color:#f08478}
.r{display:flex;align-items:center;gap:10px;flex-wrap:wrap}
.n{font-weight:600;font-size:16px;flex:1;word-break:break-all}
.p{font-size:11px;font-weight:700;padding:2px 9px;border-radius:99px;background:#2a312f;color:#9aa5a1}
.p.on{background:#15302a;color:#56d2ab}.p.work{background:#352a16;color:#e3af52}.p.err{background:#3a1f1c;color:#f08478}
.u{display:flex;gap:8px;margin-top:10px}
.u input{flex:1;background:#11201c;border:1px solid #2a4a40;border-radius:7px;color:#56d2ab;padding:9px 11px;font:13.5px monospace}
label{display:block;font-size:11px;letter-spacing:.05em;text-transform:uppercase;color:#8d9995;margin:12px 0 4px}
input,textarea{width:100%;background:#111614;border:1px solid #2a312f;border-radius:7px;color:#e8ece9;padding:9px 11px;font:14px system-ui,sans-serif}
textarea{font:13px/1.5 monospace;min-height:340px;resize:vertical}
input:focus,textarea:focus{outline:2px solid #0f6b58;border-color:#0f6b58}
button,.btn{font:inherit;font-weight:600;font-size:14px;padding:8px 15px;border-radius:7px;cursor:pointer;border:1px solid;text-decoration:none;display:inline-block}
.go{background:#0f6b58;border-color:#0f6b58;color:#fff}
.st{background:transparent;border-color:#4a3030;color:#f08478}
.q{background:transparent;border-color:#2a312f;color:#9aa5a1}
.key,.log{background:#0d1110;border:1px solid #2a312f;border-radius:7px;padding:10px;font:12px/1.5 monospace;white-space:pre-wrap;word-break:break-all;margin:10px 0 0;color:#9aa5a1;max-height:260px;overflow:auto}
.key{color:#e3af52}
.e{color:#8d9995;font-size:13.5px}
.bar{display:flex;gap:8px;margin-top:18px;flex-wrap:wrap}
form.i{display:inline;margin:0}
</style>"""

# execCommand is deprecated, but navigator.clipboard requires a secure context
# and this panel is served over plain HTTP on the LAN.
JS = """<script>
function cp(b){var i=b.previousElementSibling;i.select();i.setSelectionRange(0,99999);
try{document.execCommand('copy');var t=b.textContent;b.textContent='copied';
setTimeout(function(){b.textContent=t},1500)}catch(e){}}
var l=document.querySelectorAll('.log');for(var i=0;i<l.length;i++)l[i].scrollTop=l[i].scrollHeight;
</script>"""

h = html.escape


def page(title, body, refresh=0):
    meta = "<meta http-equiv=refresh content=" + str(refresh) + ">" if refresh else ""
    return ("<!DOCTYPE html><html lang=en><head><meta charset=utf-8>"
            "<meta name=viewport content='width=device-width,initial-scale=1'>" + meta +
            "<title>" + title + "</title>" + CSS + "</head><body><div class=w>" +
            body + "</div>" + JS + "</body></html>").encode()


def projects():
    if not os.path.isdir(BASE):
        return []
    return sorted(n for n in os.listdir(BASE)
                  if os.path.isdir(os.path.join(BASE, n))
                  and any(os.path.exists(os.path.join(BASE, n, f)) for f in COMPOSE))


def compose(project, *args, timeout=120):
    try:
        return subprocess.run(["docker", "compose", *args], cwd=os.path.join(BASE, project),
                              capture_output=True, text=True, timeout=timeout)
    except Exception as exc:
        return subprocess.CompletedProcess(args, 1, "", str(exc))


def state(project):
    """Return ("running", url) or ("stopped", "")."""
    out, running = compose(project, "ps", "--format", "json", timeout=30), False
    for line in out.stdout.strip().splitlines():
        try:
            o = json.loads(line)
        except Exception:
            continue
        # Older Compose prints a JSON array, newer prints one object per line.
        if isinstance(o, list):
            running = running or any(x.get("State") == "running" for x in o)
        elif o.get("State") == "running":
            running = True
    if not running:
        return "stopped", ""
    logs = compose(project, "logs", "--tail", "300", "cloudflared", timeout=30)
    found = URL_RE.findall(logs.stdout + logs.stderr)
    return "running", (found[-1] if found else "")


def log(project, line):
    with LOCK:
        t = TASKS.get(project)
        if t is not None:
            t["log"].append(line)
            del t["log"][:-400]


def launch(project, action):
    with LOCK:
        t = TASKS.get(project)
        if t and t["state"] == "working":
            return
        TASKS[project] = {"action": action, "state": "working", "log": [], "ts": time.time()}

    def run():
        steps = {"start":  [["docker", "compose", "up", "-d"]],
                 "stop":   [["docker", "compose", "down"]],
                 "update": [["git", "pull"], ["docker", "compose", "up", "-d", "--build"]]}[action]
        result = "ok"
        for cmd in steps:
            log(project, "$ " + " ".join(cmd))
            try:
                p = subprocess.Popen(cmd, cwd=os.path.join(BASE, project), stdout=subprocess.PIPE,
                                     stderr=subprocess.STDOUT, text=True, bufsize=1)
                for line in p.stdout:
                    log(project, line.rstrip())
                p.wait(timeout=1800)
                if p.returncode != 0:
                    log(project, "--- failed with exit code " + str(p.returncode))
                    result = "error"
                    break
            except Exception as exc:
                log(project, "--- ERROR: " + str(exc))
                result = "error"
                break
        if result == "ok" and action != "stop":
            log(project, "--- waiting for the tunnel URL...")
            for _ in range(30):
                time.sleep(2)
                if state(project)[1]:
                    log(project, "--- ready")
                    break
            else:
                log(project, "--- the tunnel has not issued a URL yet; check the cloudflared logs")
        elif result == "ok":
            log(project, "--- done")
        with LOCK:
            TASKS[project]["state"] = result

    threading.Thread(target=run, daemon=True).start()


def busy():
    with LOCK:
        return any(t["state"] == "working" for t in TASKS.values())


def card(project):
    e = h(project)
    with LOCK:
        t = dict(TASKS.get(project) or {})
        lines = list(t.get("log") or [])
    working = t.get("state") == "working"
    url = ""
    if working:
        cls, pill, label = "work", "work", t["action"] + "…"
    else:
        st, url = state(project)
        if t.get("state") == "error":
            cls, pill, label = "err", "err", "error"
        elif st == "running":
            cls, pill, label = "on", "on", "running"
        else:
            cls, pill, label = "", "", "stopped"
    on = label == "running"
    buttons = ('<span class=e>working…</span>' if working else
               '<form class=i method=post action="/"><input type=hidden name=project value="' + e + '">'
               '<button class="' + ("st" if on else "go") + '" name=action value="' + ("stop" if on else "start") + '">'
               + ("Stop" if on else "Start") + '</button></form>'
               '<form class=i method=post action="/"><input type=hidden name=project value="' + e + '">'
               '<button class=q name=action value=update>Update</button></form>'
               '<a class="btn q" href="/env?project=' + e + '">.env</a>')
    link = ('<div class=u><input readonly value="' + h(url) + '">'
            '<button type=button class=q onclick="cp(this)">copy</button></div>'
            '<p style="margin:8px 0 0"><a class=e href="' + h(url) + '" target=_blank rel=noopener>open in a new tab</a></p>'
            ) if url else ""
    box = ('<div class=log>' + h("\n".join(lines[-14:])) + '</div>') if lines else ""
    return ('<div class="c ' + cls + '"><div class=r><span class=n>' + e + '</span>'
            '<span class="p ' + pill + '">' + label + '</span>' + buttons + '</div>' + link + box + '</div>')


def index():
    out = ["<h1>Demos</h1><p class=sub>Work-in-progress sites on this server</p>"]
    out += [card(p) for p in projects()] or ["<p class=e>No projects yet.</p>"]
    out.append('<div class=bar><a class="btn go" href="/new">Add project</a></div>')
    return "".join(out)


def form_new(err=""):
    return ("<h2>Add project</h2>"
            + ('<p class=e style="color:#f08478">' + h(err) + '</p>' if err else '')
            + '<form method=post action="/new">'
              '<label>Short name (the folder)</label><input name=name placeholder="my-site" required>'
              '<label>GitHub repository</label><input name=repo placeholder="user/repository" required>'
              '<label>Web service in the compose file</label><input name=svc value="web">'
              '<label>Internal port</label><input name=port value="8000">'
              '<div class=bar><button class=go>Generate key</button><a class="btn q" href="/">Cancel</a></div></form>')


def step_key(name, repo, svc, port, pub):
    return ("<h2>Add this key to GitHub</h2>"
            '<p class=sub>Repository <b>' + h(repo) + '</b> → Settings → Deploy keys → Add deploy key.<br>'
            'Leave <b>Allow write access</b> unchecked.</p>'
            '<div class=u><input readonly value="' + h(pub) + '"><button type=button class=q onclick="cp(this)">copy</button></div>'
            '<div class=key>' + h(pub) + '</div>'
            '<form method=post action="/clone">'
            '<input type=hidden name=name value="' + h(name) + '"><input type=hidden name=repo value="' + h(repo) + '">'
            '<input type=hidden name=svc value="' + h(svc) + '"><input type=hidden name=port value="' + h(port) + '">'
            '<div class=bar><button class=go>Key added, clone</button><a class="btn q" href="/">Cancel</a></div></form>')


def page_env(project, msg=""):
    try:
        content = open(os.path.join(BASE, project, ".env")).read()
    except Exception:
        content = ""
    return ("<h2>.env for " + h(project) + "</h2>"
            '<p class=sub>Set DEMO_PASSWORD so the demo is private.</p>'
            + ('<p class=e style="color:#56d2ab">' + h(msg) + '</p>' if msg else '')
            + '<form method=post action="/env"><input type=hidden name=project value="' + h(project) + '">'
              '<textarea name=content spellcheck=false>' + h(content) + '</textarea>'
              '<div class=bar><button class=go>Save</button><a class="btn q" href="/">Back</a></div></form>'
              '<form method=post action="/delete" class=i><input type=hidden name=project value="' + h(project) + '">'
              '<div class=bar><button class=st onclick="return confirm(\'Delete ' + h(project) +
            ' and all its data?\')">Delete project</button></div></form>')


def make_key(name):
    os.makedirs(SSH, mode=0o700, exist_ok=True)
    key = os.path.join(SSH, "id_" + name)
    if not os.path.exists(key):
        subprocess.run(["ssh-keygen", "-t", "ed25519", "-C", "demos-" + name, "-f", key, "-N", ""],
                       capture_output=True)
    return open(key + ".pub").read().strip()


def clone(name, repo, svc, port):
    key, cfg, alias = os.path.join(SSH, "id_" + name), os.path.join(SSH, "config"), "github-" + name
    try:
        present = alias in open(cfg).read()
    except Exception:
        present = False
    if not present:
        with open(cfg, "a") as f:
            f.write("\nHost " + alias + "\n  HostName github.com\n  User git\n"
                    "  IdentityFile " + key + "\n  IdentitiesOnly yes\n")
        os.chmod(cfg, 0o600)
    subprocess.run("ssh-keyscan github.com >> " + SSH + "/known_hosts", shell=True, capture_output=True)
    dest = os.path.join(BASE, name)
    p = subprocess.run(["git", "clone", "git@" + alias + ":" + repo + ".git", dest],
                       capture_output=True, text=True, timeout=600)
    if p.returncode != 0:
        return (p.stderr or p.stdout or "clone failed").strip()[-500:]
    # Ephemeral tunnel instead of the production one; the repo stays untouched.
    with open(os.path.join(dest, "docker-compose.override.yml"), "w") as f:
        f.write("services:\n  cloudflared:\n    command: tunnel --no-autoupdate --url http://"
                + svc + ":" + port + "\n")
    example = os.path.join(dest, ".env.example")
    if os.path.exists(example):
        shutil.copy(example, os.path.join(dest, ".env"))
    else:
        open(os.path.join(dest, ".env"), "a").close()
    os.chmod(os.path.join(dest, ".env"), 0o600)
    tunnel_env = os.path.join(dest, ".env.tunnel")
    open(tunnel_env, "a").close()
    os.chmod(tunnel_env, 0o600)
    uploads = os.path.join(dest, "app/static/uploads")
    if os.path.isdir(os.path.join(dest, "app", "static")):
        os.makedirs(uploads, exist_ok=True)
        subprocess.run(["chown", "-R", "10001:10001", uploads], capture_output=True)
    return ""


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, code, body=b"", location=None):
        self.send_response(code)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        if location:
            self.send_header("Location", location)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        u = urlparse(self.path)
        q = parse_qs(u.query)
        if u.path == "/":
            return self.reply(200, page("Demos", index(), 3 if busy() else 10))
        if u.path == "/new":
            return self.reply(200, page("Add", form_new()))
        if u.path == "/env":
            p = (q.get("project") or [""])[0]
            if p in projects():
                return self.reply(200, page(".env", page_env(p)))
            return self.reply(303, location="/")
        self.reply(404, b"not found")

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        f = parse_qs(self.rfile.read(n).decode("utf-8"))
        g = lambda k: (f.get(k) or [""])[0]
        path = urlparse(self.path).path

        if path == "/":
            p, a = g("project"), g("action")
            if p in projects() and a in ("start", "stop", "update"):
                launch(p, a)
            return self.reply(303, location="/")

        if path in ("/new", "/clone"):
            name, repo = g("name").strip(), g("repo").strip()
            svc, port = (g("svc").strip() or "web"), (g("port").strip() or "8000")
            valid = OK_NAME.match(name) and OK_REPO.match(repo) and port.isdigit()
            if path == "/new":
                if not OK_NAME.match(name):
                    return self.reply(200, page("Add", form_new("Invalid name.")))
                if not OK_REPO.match(repo):
                    return self.reply(200, page("Add", form_new("Repository must be user/repository.")))
                if not port.isdigit():
                    return self.reply(200, page("Add", form_new("Port must be a number.")))
                if os.path.exists(os.path.join(BASE, name)):
                    return self.reply(200, page("Add", form_new("That project already exists.")))
                return self.reply(200, page("Key", step_key(name, repo, svc, port, make_key(name))))
            if not valid:
                return self.reply(303, location="/")
            err = clone(name, repo, svc, port)
            if err:
                return self.reply(200, page("Error",
                    "<h2>Clone failed</h2><div class=key>" + h(err) + "</div>"
                    "<p class=e>Usually the key is not in Deploy keys yet, or the repository name is wrong.</p>"
                    '<div class=bar><a class="btn q" href="/">Back</a></div>'))
            return self.reply(303, location="/env?project=" + name)

        if path == "/env":
            p = g("project")
            if p in projects():
                target = os.path.join(BASE, p, ".env")
                with open(target, "w") as fh:
                    fh.write(g("content"))
                os.chmod(target, 0o600)
                return self.reply(200, page(".env", page_env(p, "Saved. Start or update the site to apply it.")))
            return self.reply(303, location="/")

        if path == "/delete":
            p = g("project")
            if p in projects():
                compose(p, "down", "-v", timeout=300)
                shutil.rmtree(os.path.join(BASE, p), ignore_errors=True)
                with LOCK:
                    TASKS.pop(p, None)
            return self.reply(303, location="/")

        self.reply(404, b"not found")


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
