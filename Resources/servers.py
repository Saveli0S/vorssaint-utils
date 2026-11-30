"""Local process and Git backend for the Dev Servers island."""
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import socket
import subprocess
import sys
import time
import uuid

HOME = Path(os.environ.get("DEV_SERVERS_HOME", Path.home() / "Library/Application Support/Dev Servers")).resolve()
STATE = HOME / "state.json"
os.environ["LC_ALL"] = "C"
os.environ["PATH"] = os.environ.get("PATH", "") + ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin"
DEV = re.compile(r"(?:^|[/\s])(?:vite|next(?:-server)?|nuxt|astro|webpack-dev-server|react-scripts|vue-cli-service|parcel|nodemon|live-server|http-server|uvicorn|gunicorn)(?:\b|/)|\b(?:webpack serve|flask run|manage\.py runserver|rails (?:s|server)|artisan serve|ng serve|http\.server|spring-boot:run|quarkus:dev)\b", re.I)
RUNTIME = re.compile(r"^(node|bun|deno|tsx|python[\d.]*|ruby)$", re.I)


def output(args, cwd=None, check=True):
    r = subprocess.run(args, cwd=cwd, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
    if check and r.returncode:
        raise ValueError(r.stderr.strip() or "Command failed: " + args[0])
    return r.stdout.rstrip("\n")


def git(root, *args, check=True):
    return output(["/usr/bin/git", "-C", str(root), *args], check=check)


def digest(value):
    return hashlib.sha256(value.encode()).hexdigest()[:20]


def persist(state):
    tmp = STATE.with_suffix(".tmp")
    tmp.write_text(json.dumps(state))
    tmp.replace(STATE)


def trees(root):
    result = {}
    for block in git(root, "worktree", "list", "--porcelain", "-z").split("\0\0"):
        fields = dict(f.split(" ", 1) for f in block.strip("\0").split("\0") if " " in f)
        branch = fields.get("branch", "")
        if branch.startswith("refs/heads/"):
            result[branch[11:]] = fields["worktree"]
    return result


def branch_at(path):
    branch = git(path, "branch", "--show-current", check=False)
    return branch or git(path, "rev-parse", "--short", "HEAD", check=False) or "No branch"


def package(path):
    file = Path(path) / "package.json"
    return json.loads(file.read_text()) if file.is_file() else {}


def manager(path, pkg):
    selected = pkg.get("packageManager", "").split("@")[0]
    if selected in ("npm", "yarn", "pnpm", "bun"):
        return selected
    for lock, tool in [("pnpm-lock.yaml","pnpm"), ("yarn.lock","yarn"), ("bun.lock","bun"), ("bun.lockb","bun")]:
        if (Path(path) / lock).exists():
            return tool
    return "npm"


def default_command(root):
    pkg = package(root)
    scripts = pkg.get("scripts", {})
    for k in ["start:dc", "dev", "start", "serve"]:
        if k in scripts:
            return manager(root, pkg) + " run " + k
    return ""


def process_table():
    data = output(["/bin/ps","-axww","-o","pid=,ppid=,pgid=,uid=,stat=,lstart=,command="])
    result = {}
    for line in data.splitlines():
        cols = line.split(None,10)
        if len(cols) == 11 and int(cols[3]) == os.getuid() and not cols[4].startswith("Z"):
            pid, parent, group = map(int,cols[:3])
            result[pid] = (parent,group," ".join(cols[5:10]),cols[10])
    return result


def listeners():
    data = output(["/usr/sbin/lsof","-nP","-a","-u",str(os.getuid()),"-iTCP","-sTCP:LISTEN","-Fpcn"],check=False)
    found = {}
    for line in data.splitlines():
        if line.startswith("p"):
            pid = int(line[1:])
            found[pid] = {"name":"", "ports":set()}
        elif line.startswith("c"):
            found[pid]["name"] = line[1:]
        elif line.startswith("n") and re.search(r":\d+$",line):
            found[pid]["ports"].add(int(line.rsplit(":",1)[-1]))
    return found


def cwds(pids):
    if not pids:
        return {}
    data = output(["/usr/sbin/lsof","-nP","-a","-p",",".join(map(str,pids)),"-d","cwd","-Fpn"],check=False)
    dirs = {}
    for line in data.splitlines():
        if line.startswith("p"):
            pid = int(line[1:])
        elif line.startswith("n/"):
            dirs[pid] = line[1:]
    return dirs


def inventory(state):
    processes = process_table()
    sockets = listeners()
    rows = []
    groups = set()
    for run in state["runs"]:
        proc = processes.get(run["pid"])
        alive = proc and proc[2] == run["stamp"] and proc[1] == run["pid"]
        ports = sorted({port for pid, sock in sockets.items() if alive and processes.get(pid,(0,0))[1] == run["pid"] for port in sock["ports"]})
        if alive:
            groups.add(run["pid"])
        status = "Exited"
        if alive:
            status = "Running" if ports else "Starting"
        rows.append({**run, "ports":ports, "status":status, "managed":True})
    candidates = {}
    for pid, sock in sockets.items():
        proc = processes.get(pid)
        if not proc or proc[1] in groups or not sock["ports"]:
            continue
        cmd = proc[3]
        if re.search(r"(?:Cursor|Visual Studio Code)\.app/|/\.cursor/extensions/|playwright-mcp|/mcp(?:/|[-.])|language-server|tsserver\.js",cmd,re.I):
            continue
        if DEV.search(cmd) or RUNTIME.match(sock["name"]):
            candidates[pid] = sock
    ancestry = {}
    for pid in candidates:
        path = []
        parent = pid
        while parent in processes and parent not in path and len(path)<16:
            path.append(parent)
            parent = processes[parent][0]
        ancestry[pid] = path
    dirs = cwds(sorted({p for path in ancestry.values() for p in path}))
    known = {}
    for project in state["projects"]:
        if (Path(project["path"])/".git").exists():
            for branch, path in trees(project["path"]).items():
                known[path] = (project,branch)
    for pid,sock in candidates.items():
        cwd = dirs.get(pid)
        if not cwd or not Path(cwd).is_dir():
            continue
        proc = processes[pid]
        # Prefer the caller's registered checkout when a script launches from a sibling project.
        chain = ancestry[pid]
        dc_callers = [p for p in chain if re.search(r"\bstart:dc\b|--startWidget\b|webpack --watch",processes[p][3])]
        match = next(((d,val) for p in dc_callers + chain for d,val in known.items()
                      if dirs.get(p) and (dirs[p]==d or dirs[p].startswith(d+"/"))),None)
        lineage = [processes[p][3] for p in ancestry[pid]]
        framework = any(DEV.search(command) for command in lineage[:5])
        local_script = re.search(r"(?:^|[/\s])(?:dev[-_.]?server|server|app|index|main)\.(?:[cm]?[jt]s|py|rb)(?:\s|$)",proc[3],re.I)
        if not framework and not (match and local_script and RUNTIME.match(sock["name"])):
            continue
        root = match[0] if match else git(cwd,"rev-parse","--show-toplevel",check=False) or cwd
        project = match[1][0]["path"] if match else root
        branch = match[1][1] if match else branch_at(root)
        stamp = proc[2]
        rows.append(dict(id=digest(f"{pid}:{stamp}:{cwd}"), project=project, path=root, branch=branch,
                         pid=pid, stamp=stamp, ports=sorted(sock["ports"]), status="Running", managed=False, log=""))
    return rows


def checkout(root, branch):
    worktrees = trees(root)
    if branch in worktrees:
        return Path(worktrees[branch])
    if not branch or branch.startswith("-") or output(["git","check-ref-format","--branch",branch],check=False)!=branch:
        raise ValueError("Enter a valid branch name.")
    refs = git(root,"for-each-ref","--format=%(refname)","refs/heads","refs/remotes").splitlines()
    local = "refs/heads/"+branch in refs
    remote = None
    if not local:
        remotes = git(root,"remote").splitlines()
        matches = [(r,branch) for r in remotes if f"refs/remotes/{r}/{branch}" in refs]
        if not matches and "/" in branch:
            r,b = branch.split("/",1)
            if r in remotes and "refs/remotes/"+branch in refs:
                matches = [(r,b)]
        if len(matches)!=1:
            raise ValueError("Branch not found or ambiguous. Fetch it in Git or enter remote/branch.")
        r,branch = matches[0]
        if branch == "HEAD":
            raise ValueError("Choose a named branch.")
        if branch in worktrees:
            return Path(worktrees[branch])
        if "refs/heads/"+branch not in refs:
            remote = r+"/"+branch
    path = HOME/"Worktrees"/(Path(root).name+"-"+digest(root+":"+branch))
    path.parent.mkdir(parents=True,exist_ok=True)
    args = ["worktree","add"]
    if remote:
        args += ["--track","-b",branch,str(path),remote]
    else:
        args += [str(path),branch]
    git(root,*args)
    return path


def parse_port(raw):
    value = raw.strip()
    if not value:
        return None
    if not re.fullmatch(r"[0-9]{1,5}",value) or not 1 <= int(value) <= 65535:
        raise ValueError("Enter a TCP port from 1 to 65535, or leave Port empty for Auto.")
    return int(value)


def available(port, used):
    if port in used:
        return False
    try:
        with contextlib.ExitStack() as stack:
            for family, address in [(socket.AF_INET,"0.0.0.0"),(socket.AF_INET6,"::")]:
                sock = stack.enter_context(socket.socket(family))
                if family == socket.AF_INET6:
                    sock.setsockopt(socket.IPPROTO_IPV6,socket.IPV6_V6ONLY,1)
                sock.bind((address,port))
        return True
    except OSError:
        return False


def select_port(requested, used, first):
    if requested is not None:
        if not available(requested,used):
            raise ValueError(f"Port {requested} is in use or unavailable. Choose another port or use Auto.")
        return requested
    for port in range(first,first+2000):
        if available(port,used):
            return port
    raise ValueError("No available development port.")


def launch(state, project, branch, cmd, raw_port="", expected_branch=None):
    root = project["path"]
    if not cmd.strip():
        raise ValueError("Enter a start command for this project.")
    requested = parse_port(raw_port)
    rows = inventory(state)
    used = {p for row in rows if row["status"]!="Exited" for p in row["ports"] + ([row["port"]] if row.get("port") else [])}
    if requested is not None:
        select_port(requested,used,5173)
    path = checkout(root,branch) if branch else Path(root)
    branch = branch_at(path)
    if expected_branch and branch != expected_branch:
        raise ValueError("The selected branch changed. Refresh and check its port before starting.")
    if any(row["path"]==str(path) and row["status"]!="Exited" for row in rows):
        raise ValueError("A server is already running in this checkout.")
    dc = bool(re.search(r"\bstart:dc\b",cmd)) and (path/"scripts/dc-dev-port.js").is_file()
    if "start:dc" in cmd and Path(root).name=="prism-ui" and not dc:
        raise ValueError("This branch does not support isolated DC ports. Choose a different start command.")
    port = select_port(requested,used,8443 if dc else 5173)
    env = dict(os.environ, PORT=str(port), HOST="127.0.0.1")
    pkg = package(path)
    pm = manager(path,pkg)
    version = path/".nvmrc"
    if version.is_file():
        v = version.read_text().strip().lstrip("v")
        bins = Path.home()/".nvm/versions/node"
        if re.fullmatch(r"\d+(?:\.\d+){0,2}",v) and bins.is_dir():
            versions = [d for d in bins.iterdir() if re.fullmatch(r"v"+re.escape(v)+r"(?:\.\d+)*",d.name)]
            if versions:
                chosen = max(versions,key=lambda d:tuple(map(int,d.name[1:].split("."))))
                env["PATH"] = str(chosen/"bin")+":"+env["PATH"]
    if dc:
        env["DC_DEV_PORT"] = str(port)
        env["DC_DEV_DIST_DIR"] = str(path/"build"/("dc-dist-"+str(port)))
        # Only the sibling Core UI location is needed from the main checkout.
        if path!=Path(root) and not (path/".env.local").exists():
            config = Path(root)/".env.local"
            if config.is_file():
                m = re.search(r"(?m)^\s*DC_PATH\s*=\s*([^\n#]+)",config.read_text())
                if m:
                    core = Path(m[1].strip().strip("\"'")).expanduser()
                    env["DC_PATH"] = str((Path(root)/core).resolve())
    script = cmd.strip()
    match = re.fullmatch(r"(npm|pnpm|yarn|bun) (?:run ([\w:.-]+)|(start))",script)
    if match:
        name = match[2] or match[3]
        payload = pkg.get("scripts",{}).get(name,"")
        if not payload and not (name == 'start' and (path/'server.js').is_file()):
            raise ValueError(f"Script '{name}' is missing on this branch.")
        opener = path/"scripts/open-standalone-chrome.js"
        wrapper = path/"scripts/start-standalone.js"
        if ("scripts/start-standalone.js" in payload and opener.is_file() and wrapper.is_file()
                and "http://localhost:3000" in opener.read_text() and "webpack-dev-server --hot`" in wrapper.read_text()):
            if requested not in (None,3000) or not available(3000,used):
                raise ValueError("This standalone script uses port 3000. For parallel Prism DC servers, use npm run start:dc. For standalone dev, use: NODE_ENV=development STANDALONE_ENV=dev ./node_modules/.bin/webpack-dev-server --hot --port \"$PORT\"")
            port = 3000
            env["PORT"] = str(port)
        if not dc and re.search(r"\b(?:vite|next dev|nuxt dev|astro dev|webpack-dev-server|webpack serve)\b",payload):
            script += (" --" if match[1]=="npm" else "")+" --port "+str(port)
    if path != Path(root) and (Path(root)/"node_modules").is_dir() and not (path/"node_modules").exists():
        # APFS clones give compatible checkouts private writable dependencies without downloading again.
        inputs = ["package.json","package-lock.json","npm-shrinkwrap.json","yarn.lock","pnpm-lock.yaml",".nvmrc",".npmrc"]
        def contents(base, name):
            f = base/name
            return f.read_bytes() if f.is_file() else None
        if (path/"package-lock.json").is_file() and all(contents(path,n)==contents(Path(root),n) for n in inputs):
            import ctypes
            clone = ctypes.CDLL(None,use_errno=True).clonefile
            clone(os.fsencode(Path(root)/"node_modules"),os.fsencode(path/"node_modules"),0)
    if pkg and not (path/"node_modules").exists() and (pkg.get("dependencies") or pkg.get("devDependencies")):
        install = {"npm":"npm ci" if (path/"package-lock.json").exists() else "npm install",
                   "pnpm":"pnpm install --frozen-lockfile","yarn":"yarn install","bun":"bun install"}[pm]
        script = install+" && "+script
    ident = uuid.uuid4().hex
    logs = HOME/"Logs"
    logs.mkdir(exist_ok=True)
    log = logs/(ident+".log")
    run = dict(id=ident,project=root,path=str(path),branch=branch,port=port,log=str(log),
               scheme="https" if dc else "http")
    with log.open("wb") as f:
        child = subprocess.Popen(["/bin/zsh","-c",script],cwd=path,env=env,start_new_session=True,
                                 stdin=subprocess.DEVNULL,stdout=f,stderr=subprocess.STDOUT)
    try:
        info = process_table().get(child.pid)
        if not info:
            raise ValueError("Command exited during launch. See " + str(log))
        run.update(pid=child.pid,stamp=info[2])
        state["runs"] = [r for r in state["runs"] if r["path"]!=str(path) or r["id"] in {v["id"] for v in rows if v["status"]!="Exited"}]+[run]
        project["command"] = cmd
        persist(state)
        return ident
    except Exception:
        if child.poll() is None:
            os.killpg(child.pid,signal.SIGTERM)
        raise


def stop(state, ident):
    rows = inventory(state)
    row = next((r for r in rows if r["id"]==ident),None)
    if not row or row["status"]=="Exited":
        raise ValueError("Server has already exited. Refresh the list.")
    pid = row["pid"]
    table = process_table()
    if pid not in table or table[pid][2]!=row["stamp"] or (row["managed"] and table[pid][1]!=pid):
        raise ValueError("Process changed. Refresh and try again.")
    if row["managed"]:
        os.killpg(pid,signal.SIGTERM)
    else:
        os.kill(pid,signal.SIGTERM)
    for _ in range(35):
        time.sleep(.1)
        table = process_table()
        if row["managed"]:
            done = not any(proc[1]==pid for proc in table.values())
        else:
            done = pid not in table or table[pid][2]!=row["stamp"]
        if done:
            state["runs"] = [r for r in state["runs"] if r["id"]!=ident]
            persist(state)
            return
    raise ValueError("The process is still stopping. Check its status or log.")


def compare(state, project, selected, command, selected_port, main_port):
    root = project["path"]
    if not selected or selected == "HEAD":
        raise ValueError("Choose a named branch to compare.")
    refs = git(root, "for-each-ref", "--format=%(refname)", "refs/heads", "refs/remotes").splitlines()
    if "refs/heads/main" in refs:
        main = "main"
    elif "refs/remotes/origin/main" in refs:
        main = "origin/main"
    else:
        raise ValueError("main was not found. Fetch it in Git and try again.")

    paths = [checkout(root, ref) for ref in (selected, main)]
    if paths[0] == paths[1]:
        raise ValueError("Choose a branch other than main.")
    created, comparison = [], []
    try:
        for path, raw_port in zip(paths, (selected_port, main_port)):
            rows = inventory(state)
            running = next((row for row in rows if row["path"] == str(path)
                            and row["status"] != "Exited"), None)
            if running:
                comparison.append(running["id"])
            else:
                branch = branch_at(path)
                ident = launch(state, project, branch, command, raw_port, branch)
                created.append(ident)
                comparison.append(ident)
    except Exception:
        for ident in reversed(created):
            with contextlib.suppress(ValueError, OSError):
                stop(state, ident)
        raise
    return comparison


def handle(action, args):
    HOME.mkdir(parents=True,exist_ok=True,mode=0o700)
    with (HOME/"lock").open("a") as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        state = json.loads(STATE.read_text()) if STATE.exists() else {"projects":[],"runs":[]}
        projects = state["projects"]
        comparison = None
        if action=="add":
            root = git(args[0],"rev-parse","--show-toplevel")
            if not any(p["path"]==root for p in projects):
                projects.append({"path":root,"command":default_command(root)})
                persist(state)
        elif action=="remove":
            remaining = [project for project in projects if project["path"] != args[0]]
            if len(remaining) != len(projects):
                projects = state["projects"] = remaining
                persist(state)
        elif action=="branches":
            root = args[0]
            refs = git(root,"for-each-ref","--sort=-committerdate","--format=%(refname)%09%(symref)","refs/heads","refs/remotes").splitlines()
            names = [line.split("\t",1)[0] for line in refs if line.endswith("\t")]
            local = {ref[len("refs/heads/"):] for ref in names if ref.startswith("refs/heads/")}
            remote = [ref[len("refs/remotes/"):] for ref in names if ref.startswith("refs/remotes/")]
            short_names = {name.partition("/")[2] for name in remote}
            aliases = {name:name.partition("/")[2] for name in remote if name not in local and name not in short_names}
            return {"current":branch_at(root),"branches":list(dict.fromkeys(ref.split("/",2)[2] for ref in names))[:80],"aliases":aliases}
        elif action in {"start", "compare"}:
            project = next((p for p in projects if p["path"]==str(Path(args[0]).resolve())),None)
            if not project:
                raise ValueError("Add this project first.")
            if action == "compare":
                comparison = compare(state, project, args[1], args[2], args[3], args[4])
            else:
                launch(state,project,args[1].strip(),args[2],*args[3:5])
        elif action=="stop":
            stop(state,args[0])
        elif action=="dismiss":
            exited = {row["id"] for row in inventory(state) if row["status"]=="Exited"}
            state["runs"] = [r for r in state["runs"] if r["id"] != args[0] or r["id"] not in exited]
            persist(state)
        elif action!="list":
            raise ValueError("Unknown action.")
        result = {"projects":projects,"servers":inventory(state)}
        if comparison is not None:
            result["comparison"] = comparison
        if action == "list" and len(args) > 1:
            port = parse_port(args[1])
            result["pinnedPortBusy"] = not available(port, set()) if port is not None else False
        if action=="list" and args and any(p["path"]==args[0] for p in projects):
            result["currentBranch"] = branch_at(args[0])
        return result


if __name__=="__main__":
    try:
        print(json.dumps(handle(sys.argv[1],sys.argv[2:])))
    except Exception as error:
        print(str(error),file=sys.stderr)
        sys.exit(1)
