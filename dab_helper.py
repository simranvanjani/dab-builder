#!/usr/bin/env python3
"""Helper for dab-builder.sh: edits bundle YAML files. Called as: dab_helper.py <command> <json-args>"""
import json, os, re, subprocess, sys, shutil
import yaml

class Dumper(yaml.SafeDumper):
    pass
Dumper.add_representer(str, lambda d, s: d.represent_scalar("tag:yaml.org,2002:str", s, style='"' if s.startswith("${") or s.startswith("{{") else None))

def dump(obj, path, header=""):
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    with open(path, "w") as f:
        if header: f.write(header if header.endswith("\n") else header + "\n")
        yaml.dump(obj, f, Dumper=Dumper, sort_keys=False, width=200, allow_unicode=True)

def load(path):
    with open(path) as f: return yaml.safe_load(f) or {}

def cli(profile, *args):
    r = subprocess.run(["databricks", *args, "-p", profile, "-o", "json"], capture_output=True, text=True)
    if r.returncode: raise RuntimeError(f"databricks {' '.join(args[:3])}: {r.stderr.strip()[:300]}")
    return json.loads(r.stdout) if r.stdout.strip() else {}

def walk_tasks(tasks):
    """yield every task incl. tasks nested in for_each_task"""
    for t in tasks or []:
        yield t
        inner = (t.get("for_each_task") or {}).get("task")
        if inner: yield from walk_tasks([inner])

# ---------------------------------------------------------------- commands
def init_bundle(a):
    """create databricks.yml for a new bundle (or make sure includes/targets exist in an existing one)"""
    p = os.path.join(a["bundle_dir"], "databricks.yml")
    cfg = load(p) if os.path.exists(p) else {}
    cfg.setdefault("bundle", {"name": a["bundle_name"]})
    inc = cfg.setdefault("include", [])
    for i in ["resources/*.yml", "targets/*.yml"]:
        if i not in inc: inc.append(i)
    tg = cfg.setdefault("targets", {})
    dev = tg.setdefault("dev", {})
    dev.setdefault("default", True)
    dev.pop("mode", None)                                   # update existing dev assets in place, no [dev user] copies
    dev.setdefault("workspace", {})["host"] = a["dev_host"]
    if "prod" in tg and not a.get("keep_inline_prod"):     # prod lives in targets/prod.yml
        tg.pop("prod")
    dump(cfg, p, "# Declarative Automation Bundle - generated/updated by dab-builder\n"
                 "# dev values live here; prod values live in targets/prod.yml\n")
    print(p)

def fix_jobs(a):
    """download every notebook the jobs use into src/ and make all notebook paths relative"""
    bdir, prof = a["bundle_dir"], a["profile"]
    jobs = a["jobs"]                                         # {key: job_id}
    settings = {k: cli(prof, "jobs", "get", str(v))["settings"] for k, v in jobs.items()}
    paths = set()
    for s in settings.values():
        for t in walk_tasks(s.get("tasks")):
            nb = (t.get("notebook_task") or {}).get("notebook_path")
            if nb and nb.startswith("/"): paths.add(nb)
    if not paths:
        print("no workspace notebooks referenced"); return
    norm = lambda p: p if p.startswith("/Workspace/") else "/Workspace" + p
    EXT = {"PYTHON": ".py", "SQL": ".sql", "SCALA": ".scala", "R": ".r"}
    ext_paths = [norm(p) for p in paths if not ((a.get("ws_parent") or "\0") and norm(p).startswith((a.get("ws_parent") or "\0").rstrip("/") + "/"))]
    dirs = sorted({os.path.dirname(p) for p in ext_paths}) or ["/"]
    root = os.path.commonpath(dirs)                        # common folder of the notebooks that must be downloaded
    src = os.path.join(bdir, "src")
    exported = {}
    def export(ws_path, obj_type, lang):
        rel = os.path.relpath(ws_path, root)
        local = os.path.join(src, rel) + (EXT.get(lang, "") if obj_type == "NOTEBOOK" and not os.path.splitext(rel)[1] else "")
        os.makedirs(os.path.dirname(local), exist_ok=True)
        r = subprocess.run(["databricks", "workspace", "export", ws_path, "--format", "SOURCE" if obj_type == "NOTEBOOK" else "AUTO",
                            "--file", local, "-p", prof], capture_output=True, text=True)
        if r.returncode: raise RuntimeError(f"export {ws_path}: {r.stderr[:200]}")
        exported[ws_path] = local
    ws_b, ws_p = a.get("ws_bundle_dir"), a.get("ws_parent")
    sync_dirs = set()
    def find_ext(base):
        for ext in ("", ".py", ".sql", ".scala", ".r", ".ipynb"):
            if os.path.exists(base + ext): return base + ext
        raise FileNotFoundError(base)
    to_export = []
    for p in sorted(paths):
        n = norm(p)
        if ws_b and n.startswith(ws_b.rstrip("/") + "/"):          # already inside the bundle folder
            exported[n] = find_ext(os.path.join(bdir, os.path.relpath(n, ws_b)))
        elif ws_p and n.startswith(ws_p.rstrip("/") + "/"):        # next to the bundle (e.g. ../src in the same Git folder)
            rel = os.path.relpath(n, ws_p)
            exported[n] = find_ext(os.path.join(os.path.dirname(bdir), rel))
            sync_dirs.add(rel.split("/")[0])
        else:
            to_export.append(p)
    for p in to_export:                                   # 1) notebooks outside the project: download into src/
        st = cli(prof, "workspace", "get-status", norm(p))
        export(norm(p), st.get("object_type", "NOTEBOOK"), st.get("language", "PYTHON"))
    for d in sorted({os.path.dirname(norm(p)) for p in to_export}):   # 2) + notebooks/modules in the same folders
        for o in cli(prof, "workspace", "list", d) or []:
            if o["path"] in exported: continue
            if o.get("object_type") == "NOTEBOOK": export(o["path"], "NOTEBOOK", o.get("language", "PYTHON"))
            elif o.get("object_type") == "FILE" and o["path"].endswith(".py"): export(o["path"], "FILE", None)
    if sync_dirs:                                         # ship the sibling folders with the bundle
        cp = os.path.join(bdir, "databricks.yml"); cfg = load(cp)
        paths_ = cfg.setdefault("sync", {}).setdefault("paths", ["."])
        for d in sorted(sync_dirs):
            if f"../{d}" not in paths_: paths_.append(f"../{d}")
        dump(cfg, cp, "# Declarative Automation Bundle - generated/updated by dab-builder\n# dev values live here; prod values live in targets/prod.yml\n")
    def local_file(abs_path): return exported[norm(abs_path)]
    resdir = os.path.join(bdir, "resources")
    for key, s in settings.items():
        f = os.path.join(resdir, f"{key}.job.yml")
        doc = load(f); job = doc["resources"]["jobs"][key]
        api = {t["task_key"]: t for t in walk_tasks(s.get("tasks"))}
        for t in walk_tasks(job.get("tasks")):
            nbt = t.get("notebook_task")
            src_t = api.get(t["task_key"], {}).get("notebook_task", {})
            if nbt and src_t.get("notebook_path", "").startswith("/"):
                nbt["notebook_path"] = os.path.relpath(local_file(src_t["notebook_path"]), resdir)
                nbt["source"] = "WORKSPACE"
        dump(doc, f, f"# Generated from existing job id {jobs[key]} by dab-builder (databricks bundle generate job)\n")
    print(json.dumps({"exported_root": root, "files": len(exported), "sync": sorted(sync_dirs)}))

def list_params(a):
    """unique job parameters with non-empty defaults across the selected jobs"""
    out = {}
    for key in a["keys"]:
        job = load(os.path.join(a["bundle_dir"], "resources", f"{key}.job.yml"))["resources"]["jobs"][key]
        for p in job.get("parameters") or []:
            d = str(p.get("default", ""))
            if not d.startswith("${"): out.setdefault(p["name"], d)
    print(json.dumps(out))

def variablize(a):
    """replace selected job parameter defaults with ${var.x}; declare variables + dev values"""
    bdir, sel = a["bundle_dir"], a["params"]               # {param_name: dev_value}
    for key in a["keys"]:
        f = os.path.join(bdir, "resources", f"{key}.job.yml"); doc = load(f)
        job = doc["resources"]["jobs"][key]
        for p in job.get("parameters") or []:
            if p["name"] in sel: p["default"] = "${var.%s}" % p["name"]
        dump(doc, f, f"# Generated by dab-builder; parameters mapped to bundle variables\n")
    p = os.path.join(bdir, "databricks.yml"); cfg = load(p)
    vars_ = cfg.setdefault("variables", {})
    for name in sel: vars_.setdefault(name, {"description": f"job parameter '{name}' (per environment)"})
    dev = cfg["targets"]["dev"].setdefault("variables", {})
    for name, val in sel.items(): dev[name] = val
    dump(cfg, p, "# Declarative Automation Bundle - generated/updated by dab-builder\n# dev values live here; prod values live in targets/prod.yml\n")

def genie_inline(a):
    """make generated Genie spaces environment-aware: catalog names -> ${var.<x>_catalog}, warehouse -> ${var.genie_warehouse_id}"""
    bdir, cmap = a["bundle_dir"], a["catalog_map"]         # {dev_catalog: prod_catalog}
    resdir = os.path.join(bdir, "resources")
    for f in sorted(os.listdir(resdir)):
        if not f.endswith(".yml"): continue
        path = os.path.join(resdir, f); doc = load(path)
        gs = (doc.get("resources") or {}).get("genie_spaces")
        if not gs: continue
        for key, g in gs.items():
            ser = g.get("serialized_space")
            if g.get("file_path"):
                ser = open(os.path.join(resdir, g.pop("file_path"))).read()
            text = ser if isinstance(ser, str) else json.dumps(ser)
            for dev in cmap:
                text = re.sub(rf"(?<![\w`]){re.escape(dev)}(?=\.)", "${var.%s_catalog}" % re.sub(r'\W', '_', dev), text)
            g["serialized_space"] = json.loads(text)
            g["warehouse_id"] = "${var.genie_warehouse_id}"
        dump(doc, path, "# Genie space generated by dab-builder (databricks bundle generate genie-space), parameterized per environment\n")
    p = os.path.join(bdir, "databricks.yml"); cfg = load(p)
    v = cfg.setdefault("variables", {}); dev = cfg["targets"]["dev"].setdefault("variables", {})
    v.setdefault("genie_warehouse_id", {"description": "SQL warehouse for Genie spaces"})
    dev["genie_warehouse_id"] = a["dev_warehouse"]
    for d in cmap:
        n = re.sub(r'\W', '_', d) + "_catalog"
        v.setdefault(n, {"description": f"catalog '{d}' per environment"}); dev[n] = d
    dump(cfg, p, "# Declarative Automation Bundle - generated/updated by dab-builder\n# dev values live here; prod values live in targets/prod.yml\n")

def inventory(a):
    """what an existing bundle already contains: resources (+ the workspace ids they are linked to), variables"""
    bdir, prof = a["bundle_dir"], a["profile"]
    out = {"jobs": {}, "genie": {}, "declared": [], "dev_vars": {}, "prod_vars": {}}
    r = subprocess.run(["databricks", "bundle", "summary", "-t", "dev", "-p", prof, "-o", "json"], cwd=bdir, capture_output=True, text=True)
    res = (json.loads(r.stdout).get("resources") or {}) if r.returncode == 0 and r.stdout.strip() else {}
    for k, v in (res.get("jobs") or {}).items():
        out["jobs"][k] = {"id": str(v.get("id") or ""), "name": v.get("name", "")}
    for k, v in (res.get("genie_spaces") or {}).items():
        out["genie"][k] = {"id": str(v.get("id") or ""), "title": v.get("title", "")}
    resdir = os.path.join(bdir, "resources")          # fallback / completeness: read resource files directly
    for f in sorted(os.listdir(resdir)) if os.path.isdir(resdir) else []:
        if not f.endswith(".yml"): continue
        doc = (load(os.path.join(resdir, f)).get("resources") or {})
        for k, v in (doc.get("jobs") or {}).items(): out["jobs"].setdefault(k, {"id": "", "name": v.get("name", k)})
        for k, v in (doc.get("genie_spaces") or {}).items(): out["genie"].setdefault(k, {"id": "", "title": v.get("title", k)})
    cfg = load(os.path.join(bdir, "databricks.yml"))
    out["declared"] = list((cfg.get("variables") or {}).keys())
    out["dev_vars"] = {k: str(v) for k, v in (((cfg.get("targets") or {}).get("dev") or {}).get("variables") or {}).items()}
    pp = os.path.join(bdir, "targets", "prod.yml")
    if os.path.exists(pp):
        out["prod_vars"] = {k: str(v) for k, v in ((load(pp).get("targets") or {}).get("prod", {}).get("variables") or {}).items()}
    print(json.dumps(out))

def job_info(a):
    """details of a bundled job used by the prod wizard"""
    job = load(os.path.join(a["bundle_dir"], "resources", f"{a['key']}.job.yml"))["resources"]["jobs"][a["key"]]
    cl = []
    for c in job.get("job_clusters") or []:
        nc = c.get("new_cluster", {})
        cl.append({"key": c["job_cluster_key"], "node": nc.get("node_type_id", ""), "workers": nc.get("num_workers", ""),
                   "autoscale": nc.get("autoscale", {}), "spark_version": nc.get("spark_version", ""), "policy_id": nc.get("policy_id", "")})
    print(json.dumps({"tasks": [t["task_key"] for t in job.get("tasks") or []], "clusters": cl,
                      "environments": [e.get("environment_key") for e in job.get("environments") or []]}))

def bundle_info(a):
    cfg = load(os.path.join(a["bundle_dir"], "databricks.yml")); resdir = os.path.join(a["bundle_dir"], "resources"); pipes = False
    for f in os.listdir(resdir) if os.path.isdir(resdir) else []:
        if f.endswith(".yml") and (load(os.path.join(resdir, f)).get("resources") or {}).get("pipelines"): pipes = True
    print(json.dumps({"pipelines": pipes, "artifacts": bool(cfg.get("artifacts"))}))

def write_prod_kv(a):
    """build targets/prod.yml from wizard lines 'path<TAB>op<TAB>json' and merge into the existing file.
       path: target.<x...> | job.<key>.<x...> | genie.<key>.<x...> ; op: '=' set, '+' append to a list"""
    t = {"mode": "production"}
    def node(path):
        parts = path.split(".")
        if parts[0] == "job":   root, parts = t.setdefault("resources", {}).setdefault("jobs", {}).setdefault(parts[1], {}), parts[2:]
        elif parts[0] == "genie": root, parts = t.setdefault("resources", {}).setdefault("genie_spaces", {}).setdefault(parts[1], {}), parts[2:]
        else: root, parts = t, parts[1:]
        for p in parts[:-1]: root = root.setdefault(p, {})
        return root, parts[-1]
    for line in open(a["kv_file"]):
        line = line.rstrip("\n")
        if not line.strip(): continue
        path, op, val = line.split("\t", 2); val = json.loads(val)
        d, k = node(path)
        if op == "+": d.setdefault(k, []).append(val)
        else: d[k] = val
    path = os.path.join(a["bundle_dir"], "targets", "prod.yml")
    old = (load(path).get("targets") or {}).get("prod", {}) if os.path.exists(path) else {}
    KEYED = {"tasks": "task_key", "job_clusters": "job_cluster_key", "environments": "environment_key"}
    def pid(x): return x.get("user_name") or x.get("group_name") or x.get("service_principal_name")
    def merge(x, y, key=None):
        if isinstance(x, dict) and isinstance(y, dict):
            for k, v in y.items(): x[k] = merge(x.get(k), v, k) if k in x else v
            return x
        if isinstance(x, list) and isinstance(y, list):
            if key in KEYED:
                kk = KEYED[key]; idx = {i.get(kk): i for i in x}
                for i in y:
                    if i.get(kk) in idx: merge(idx[i[kk]], i)
                    else: x.append(i)
                return x
            if key == "permissions":
                idx = {pid(i): i for i in x}
                for i in y:
                    if pid(i) in idx: idx[pid(i)].update(i)
                    else: x.append(i)
                return x
            return y
        return y
    dump({"targets": {"prod": merge(old, t)}}, path,
         "# PROD settings - everything that differs from dev. Generated/updated by dab-builder.\n"
         "# Any target setting from the bundle docs can be added or edited here by hand.\n")
    print(path)

def write_prod(a):
    """targets/prod.yml: host, mode, run_as, tags, variables and per-job overrides (schedule, alerts, timeout, compute)"""
    t = {"mode": "production",
         "workspace": {"host": a["host"], "root_path": "/Workspace/Users/${workspace.current_user.userName}/.bundle/${bundle.name}/${bundle.target}"}}
    if a.get("run_as_sp"): t["run_as"] = {"service_principal_name": a["run_as_sp"]}
    if a.get("variables"): t["variables"] = a["variables"]
    if a.get("tags"): t["presets"] = {"tags": a["tags"]}
    if a.get("owner"): t["permissions"] = [{"user_name": a["owner"], "level": "CAN_MANAGE"}]
    jobs = {}
    for key, o in (a.get("jobs") or {}).items():
        j = {}
        if o.get("cron"): j["schedule"] = {"quartz_cron_expression": o["cron"], "timezone_id": "UTC", "pause_status": o.get("pause", "UNPAUSED")}
        if o.get("email"): j["email_notifications"] = {"on_failure": [e.strip() for e in re.split(r"[,;\s]+", o["email"]) if e.strip()]}
        if o.get("timeout"): j["timeout_seconds"] = int(o["timeout"])
        if o.get("max_concurrent_runs"): j["max_concurrent_runs"] = int(o["max_concurrent_runs"])
        if o.get("performance_target"): j["performance_target"] = o["performance_target"]
        if o.get("clusters"): j["job_clusters"] = o["clusters"]
        if j: jobs[key] = j
    if jobs: t["resources"] = {"jobs": jobs}
    path = os.path.join(a["bundle_dir"], "targets", "prod.yml")
    existing = load(path).get("targets", {}).get("prod", {}) if os.path.exists(path) else {}
    def merge(x, y):
        for k, v in y.items(): x[k] = merge(x.get(k, {}), v) if isinstance(v, dict) and isinstance(x.get(k), dict) else v
        return x
    dump({"targets": {"prod": merge(existing, t)}}, path,
         "# PROD settings - everything that differs from dev. Generated/updated by dab-builder.\n"
         "# Edit freely: schedules, tags, compute, alerts, variables.\n")
    print(path)

def job_clusters(a):
    """job clusters defined on a job (to offer prod sizing)"""
    job = load(os.path.join(a["bundle_dir"], "resources", f"{a['key']}.job.yml"))["resources"]["jobs"][a["key"]]
    print(json.dumps([{"key": c["job_cluster_key"], "node": c.get("new_cluster", {}).get("node_type_id", ""),
                       "workers": c.get("new_cluster", {}).get("num_workers", c.get("new_cluster", {}).get("autoscale", {}))} for c in job.get("job_clusters") or []]))

if __name__ == "__main__":
    cmd, args = sys.argv[1], json.loads(sys.argv[2]) if len(sys.argv) > 2 else {}
    globals()[cmd](args)
