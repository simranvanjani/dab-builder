#!/usr/bin/env bash
# =============================================================================
#  dab-builder - turn existing Databricks jobs + Genie spaces into a
#  Declarative Automation Bundle (DAB) with prod settings, ready to push to your repo.
#  Runs locally; needs: databricks CLI (>= 0.25x), python3 + PyYAML, git (optional)
# =============================================================================
set -o pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPER="$HERE/dab_helper.py"
LOG="$(mktemp -t dab-builder.XXXX)"

# ---------- flags (for scripted / non-interactive use) ----------
YES=0; NOBIND=0; NOUPLOAD=0; F_PROFILE=""; F_DIR=""; F_NAME=""; F_JOBS=""; F_GENIE=""; F_PROD=""; F_MODE=""
while [ $# -gt 0 ]; do case "$1" in
  --yes) YES=1;; --no-bind) NOBIND=1;; --no-upload) NOUPLOAD=1;;
  --profile) F_PROFILE="$2"; shift;; --bundle-dir) F_DIR="$2"; shift;; --bundle-name) F_NAME="$2"; shift;;
  --jobs) F_JOBS="$2"; shift;; --genie) F_GENIE="$2"; shift;; --prod-profile) F_PROD="$2"; shift;;
  --mode) F_MODE="$2"; shift;;   # new | existing | sync
  -h|--help) sed -n '2,8p' "$0"; echo "flags: --profile P --mode new|existing|sync --bundle-dir D --bundle-name N --jobs id,id --genie id,id --prod-profile P --no-bind --no-upload --yes"; exit 0;;
  *) echo "unknown flag $1"; exit 1;; esac; shift; done
[ -t 0 ] || YES=1
TIMEOUT_MIN="${DAB_TIMEOUT_MIN:-300}"      # guardrails for prod job timeouts (seconds); override with env vars
TIMEOUT_MAX="${DAB_TIMEOUT_MAX:-172800}"

# ---------- look & feel ----------
if [ -t 1 ]; then B=$'\033[1m'; D=$'\033[2m'; R=$'\033[0m'; C=$'\033[36m'; G=$'\033[32m'; Y=$'\033[33m'; RED=$'\033[31m'; M=$'\033[35m'; else B=; D=; R=; C=; G=; Y=; RED=; M=; fi
STEP=0
banner() { printf "\n${M}${B}"; cat <<'ART'
   ____    _    ____     ____        _ _     _
  |  _ \  / \  | __ )   | __ ) _   _(_) | __| | ___ _ __
  | | | |/ _ \ |  _ \   |  _ \| | | | | |/ _` |/ _ \ '__|
  | |_| / ___ \| |_) |  | |_) | |_| | | | (_| |  __/ |
  |____/_/   \_\____/   |____/ \__,_|_|_|\__,_|\___|_|
ART
  printf "${R}${D}  existing jobs + Genie spaces  ->  Declarative Automation Bundle  ->  Azure DevOps${R}\n"; }
step()  { STEP=$((STEP+1)); printf "\n${C}${B}━━ Step %s · %s ━━${R}\n" "$STEP" "$1"; }
info()  { printf "  ${D}%s${R}\n" "$*"; }
ok()    { printf "  ${G}✔${R} %s\n" "$*"; }
warn()  { printf "  ${Y}⚠${R} %s\n" "$*"; }
fail()  { printf "  ${RED}✘ %s${R}\n" "$*"; }
die()   { fail "$*"; printf "  ${D}log: %s${R}\n" "$LOG"; exit 1; }

spin() {  # spin "message" cmd args...   -> runs cmd, shows spinner, logs output
  local msg="$1"; shift
  if [ ! -t 1 ]; then "$@" >>"$LOG" 2>&1; local rc=$?; [ $rc -eq 0 ] && ok "$msg" || fail "$msg"; return $rc; fi
  "$@" >>"$LOG" 2>&1 & local pid=$! i=0 frames='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
  while kill -0 $pid 2>/dev/null; do printf "\r  ${C}%s${R} %s" "${frames:$((i%10)):1}" "$msg"; i=$((i+1)); sleep 0.1; done
  wait $pid; local rc=$?
  if [ $rc -eq 0 ]; then printf "\r  ${G}✔${R} %s\033[K\n" "$msg"; else printf "\r  ${RED}✘${R} %s\033[K\n" "$msg"; tail -5 "$LOG" | sed 's/^/      /'; fi
  return $rc
}

ask() {   # ask VAR "question" "default"
  local __v="$1" q="$2" def="$3" ans
  if [ $YES -eq 1 ]; then printf -v "$__v" '%s' "$def"; info "$q: $def"; return; fi
  printf "  ${B}?${R} %s ${D}[%s]${R} " "$q" "$def" >/dev/tty; IFS= read -r ans </dev/tty
  printf -v "$__v" '%s' "${ans:-$def}"
}
confirm() {  # confirm "question" y|n
  local q="$1" def="${2:-y}" ans
  if [ $YES -eq 1 ]; then [ "$def" = y ]; return; fi
  printf "  ${B}?${R} %s ${D}[%s]${R} " "$q" "$([ "$def" = y ] && echo Y/n || echo y/N)" >/dev/tty; IFS= read -r ans </dev/tty
  ans="${ans:-$def}"; case "$ans" in y|Y|yes) return 0;; *) return 1;; esac
}

# checkbox / radio picker (arrow keys, space, a = all, enter). Result indices in PICKED (space separated).
PICKED=""; PRESEL=""
pick() {  # pick multi|single "title" item1 item2 ...
  local kind="$1" title="$2"; shift 2
  local items=("$@") n=$# cur=0 top=0 h=12 i key rest sel=()
  for ((i=0;i<n;i++)); do sel[$i]=0; done
  for i in $PRESEL; do sel[$i]=1; done; PRESEL=""      # pre-selected items (e.g. already in the bundle)
  if [ $n -eq 0 ]; then PICKED=""; return; fi
  if [ $YES -eq 1 ] || [ ! -t 0 ]; then PICKED=""; return; fi
  [ $n -lt $h ] && h=$n
  printf "  ${B}%s${R}\n" "$title" >/dev/tty
  if [ "$kind" = multi ]; then printf "  ${D}↑/↓ move · space select · a all · enter confirm${R}\n" >/dev/tty; else printf "  ${D}↑/↓ move · enter choose${R}\n" >/dev/tty; fi
  tput civis >/dev/tty 2>/dev/null
  local first=1
  while :; do
    [ $first -eq 0 ] && printf "\033[%sA" "$((h+1))" >/dev/tty; first=0
    for ((i=top;i<top+h;i++)); do
      local mark=" " pre="  "
      if [ "$kind" = multi ]; then [ "${sel[$i]}" = 1 ] && mark="${G}■${R}" || mark="${D}□${R}"; else [ $i -eq $cur ] && mark="${G}●${R}" || mark="${D}○${R}"; fi
      [ $i -eq $cur ] && pre="${C}❯${R} "
      printf "\r\033[K  %s%s %s\n" "$pre" "$mark" "$([ $i -eq $cur ] && printf "${B}%s${R}" "${items[$i]}" || printf "%s" "${items[$i]}")" >/dev/tty
    done
    printf "\r\033[K  ${D}%s/%s%s${R}\n" "$((cur+1))" "$n" "$([ $n -gt $h ] && echo '  (scroll for more)')" >/dev/tty
    IFS= read -rsn1 key </dev/tty
    case "$key" in
      $'\033') read -rsn2 rest </dev/tty; case "$rest" in '[A') [ $cur -gt 0 ] && cur=$((cur-1));; '[B') [ $cur -lt $((n-1)) ] && cur=$((cur+1));; esac;;
      ' ') [ "$kind" = multi ] && { [ "${sel[$cur]}" = 1 ] && sel[$cur]=0 || sel[$cur]=1; };;
      a|A) if [ "$kind" = multi ]; then local all=1; for ((i=0;i<n;i++)); do [ "${sel[$i]}" = 0 ] && all=0; done; for ((i=0;i<n;i++)); do sel[$i]=$((1-all)); done; fi;;
      k) [ $cur -gt 0 ] && cur=$((cur-1));; j) [ $cur -lt $((n-1)) ] && cur=$((cur+1));;
      '') break;;
    esac
    [ $cur -lt $top ] && top=$cur; [ $cur -ge $((top+h)) ] && top=$((cur-h+1))
  done
  tput cnorm >/dev/tty 2>/dev/null
  PICKED=""
  if [ "$kind" = multi ]; then for ((i=0;i<n;i++)); do [ "${sel[$i]}" = 1 ] && PICKED="$PICKED $i"; done; else PICKED="$cur"; fi
  PICKED="${PICKED# }"
}

slug() { echo "$1" | sed -E 's/^\[dev [^]]*\] //' | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/_/g' | cut -c1-48 | sed -E 's/^_+|_+$//g'; }
py()   { python3 "$HELPER" "$@"; }

# =============================================================================
banner
step "Checks"
command -v databricks >/dev/null || die "Databricks CLI not found (brew install databricks/tap/databricks)"
python3 -c "import yaml" 2>/dev/null || die "PyYAML missing: python3 -m pip install --user pyyaml"
ok "Databricks CLI $(databricks -v 2>/dev/null | awk '{print $NF}') · python3 + PyYAML"

# ---------- workspace ----------
step "Dev workspace (where the jobs and Genie spaces live today)"
PROFILES=($(grep -E '^\[' ~/.databrickscfg 2>/dev/null | tr -d '[]' | grep -v -E '^(DEFAULT|__settings__)$'))
PROFILE="$F_PROFILE"
if [ -z "$PROFILE" ]; then
  pick single "Choose the workspace profile" "${PROFILES[@]}" "➕ log in to a new workspace"
  if [ "$PICKED" = "${#PROFILES[@]}" ]; then
    ask HOSTURL "Workspace URL" "https://adb-xxxx.azuredatabricks.net"; ask PROFILE "Profile name to save" "dab-dev"
    databricks auth login --host "$HOSTURL" --profile "$PROFILE" || die "login failed"
  else PROFILE="${PROFILES[$PICKED]}"; fi
fi
ME=$(databricks current-user me -p "$PROFILE" -o json 2>>"$LOG" | python3 -c "import json,sys;print(json.load(sys.stdin)['userName'])") || die "cannot log in with profile $PROFILE"
DEV_HOST=$(databricks auth describe -p "$PROFILE" 2>/dev/null | awk '/^Host:/{print $2}')
ok "logged in as $ME · $DEV_HOST"

# ---------- bundle: new / existing ----------
step "Bundle"
MODE="$F_MODE"; [ "$MODE" = refresh-genie ] && MODE=sync
if [ -z "$MODE" ]; then pick single "What do you want to do?" "Create a NEW bundle" "Update an EXISTING bundle  (update what's in it + add new jobs / Genie spaces)" "Sync an EXISTING bundle from dev  (refresh everything already in it, no questions)"; MODE=$(echo new existing sync | cut -d' ' -f$((PICKED+1))); fi
if [ "$MODE" = new ]; then
  while :; do
    ask BNAME "Bundle name (letters, numbers, - or _)" "${F_NAME:-my-bundle}"
    echo "$BNAME" | grep -qE '^[A-Za-z0-9_-]+$' && break
    fail "'$BNAME' is not a valid bundle name - use e.g. my-bundle or sales_pipelines (the folder/path is the next question)"
    [ $YES -eq 1 ] && die "invalid bundle name"
  done
  if [ -n "$F_DIR" ]; then BDIR="$F_DIR"
  else
    pick single "Where should the bundle live?" "In a workspace Git folder (then Commit & Push from the workspace)" "In a local folder on this machine (e.g. your git clone)"
    if [ "$PICKED" = 0 ]; then
      python3 - "$PROFILE" "$ME" >"$LOG.repos" 2>>"$LOG" <<'PYEOF'
import json,subprocess,sys
prof,me=sys.argv[1:3]
items=json.loads(subprocess.run(["databricks","workspace","list",f"/Workspace/Users/{me}","-p",prof,"-o","json"],capture_output=True,text=True).stdout or "[]")
for o in items:
    if o.get("object_type")!="DIRECTORY" or o["path"].rsplit("/",1)[-1].startswith("."): continue
    r=subprocess.run(["databricks","repos","get",str(o["object_id"]),"-p",prof,"-o","json"],capture_output=True,text=True)
    if r.returncode==0: print(f"{o['path']}\t{json.loads(r.stdout).get('url','')}")
PYEOF
      RP=(); RL=(); while IFS=$'\t' read -r path url; do RP+=("$path"); RL+=("$(basename "$path")  ${D}$url${R}"); done <"$LOG.repos"
      [ ${#RP[@]} -eq 0 ] && die "no Git folders found under /Workspace/Users/$ME - create one (Workspace > Create > Git folder) or choose a local folder"
      pick single "Git folder" "${RL[@]}"
      BDIR="${RP[$PICKED]}/$BNAME"; ok "bundle will be created at $BDIR"
    else
      ask BDIR "Local folder for the bundle" "./$BNAME"
    fi
  fi
else
  info "Existing bundle: a local path, or a workspace path like /Workspace/Users/$ME/<git-folder>/<bundle>"
  ask BDIR "Path to the existing bundle folder" "${F_DIR:-.}"
fi
BDIR="${BDIR%/}"; WS_BDIR=""; WS_PARENT=""
if [ "${BDIR#/Workspace/}" != "$BDIR" ]; then          # workspace path -> work on a local copy of its project folder
  WS_BDIR="$BDIR"; WS_PARENT="$(dirname "$WS_BDIR")"
  WORK="$HOME/.dab-builder/work/$(basename "$WS_PARENT")"
  rm -rf "$WORK"; mkdir -p "$WORK"
  spin "download $WS_PARENT (local working copy)" databricks workspace export-dir "$WS_PARENT" "$WORK" -p "$PROFILE" || die "cannot read $WS_PARENT"
  BDIR="$WORK/$(basename "$WS_BDIR")"
fi
[ "$MODE" = new ] && mkdir -p "$BDIR"
if [ "$MODE" != new ]; then
  [ -f "$BDIR/databricks.yml" ] || die "no databricks.yml in ${WS_BDIR:-$BDIR}"
  BNAME=$(python3 -c "import yaml;print(yaml.safe_load(open('$BDIR/databricks.yml'))['bundle']['name'])")
fi
BDIR="$(cd "$BDIR" && pwd)"
py init_bundle "{\"bundle_dir\":\"$BDIR\",\"bundle_name\":\"$BNAME\",\"dev_host\":\"$DEV_HOST\"}" >>"$LOG" 2>&1 || die "could not write databricks.yml"
ok "bundle '$BNAME' at $BDIR"

# what the existing bundle already contains (resources + linked ids + variables)
EJK=(); EJI=(); EJN=(); EGK=(); EGI=(); EGT=(); DECLARED=" "; : >"$LOG.devvars"; : >"$LOG.prodvars"
if [ "$MODE" != new ]; then
  py inventory "{\"bundle_dir\":\"$BDIR\",\"profile\":\"$PROFILE\"}" >"$LOG.inv" 2>>"$LOG" || echo '{}' >"$LOG.inv"
  while IFS=$'\t' read -r t k id nm; do
    case "$t" in J) EJK+=("$k"); EJI+=("$id"); EJN+=("$nm");; G) EGK+=("$k"); EGI+=("$id"); EGT+=("$nm");; esac
  done < <(python3 -c "
import json;d=json.load(open('$LOG.inv'))
[print('J',k,v['id'] or '-',v['name'],sep='\t') for k,v in d.get('jobs',{}).items()]
[print('G',k,v['id'] or '-',v['title'],sep='\t') for k,v in d.get('genie',{}).items()]")
  DECLARED=" $(python3 -c "import json;print(' '.join(json.load(open('$LOG.inv')).get('declared',[])))") "
  python3 -c "import json;[print(f'{k}\t{v}') for k,v in json.load(open('$LOG.inv')).get('dev_vars',{}).items()]" >"$LOG.devvars"
  python3 -c "import json;[print(f'{k}\t{v}') for k,v in json.load(open('$LOG.inv')).get('prod_vars',{}).items()]" >"$LOG.prodvars"
  info "already in the bundle: ${#EJK[@]} job(s), ${#EGK[@]} Genie space(s)"
fi
devvar()  { awk -F'\t' -v k="$1" '$1==k{print $2; exit}' "$LOG.devvars"; }
prodvar() { awk -F'\t' -v k="$1" '$1==k{print $2; exit}' "$LOG.prodvars"; }

JOB_KEYS=(); JOB_IDS=(); GENIE_KEYS=(); GENIE_IDS=()
# ---------- pick jobs ----------
JOB_NEW=(); GENIE_NEW=()
if true; then
  step "Pick jobs"
  databricks jobs list -p "$PROFILE" -o json >"$LOG.jobs" 2>>"$LOG" || die "cannot list jobs"
  JN=(); JI=()
  while IFS=$'\t' read -r id name; do JI+=("$id"); JN+=("$name"); done < <(python3 -c "import json;[print(f\"{j['job_id']}\t{j['settings']['name']}\") for j in sorted(json.load(open('$LOG.jobs')),key=lambda j:j['settings']['name'])]")
  # match workspace jobs to what the bundle already has (by linked id, else by name)
  JEK=(); JLBL=(); EXIST_IDX=""
  for i in "${!JI[@]}"; do
    ek=""; for e in "${!EJK[@]}"; do
      if [ "${EJI[$e]}" = "${JI[$i]}" ] || { [ "${EJI[$e]}" = "-" ] && [ "$(slug "${EJN[$e]}")" = "$(slug "${JN[$i]}")" ]; }; then ek="${EJK[$e]}"; fi
    done
    JEK[$i]="$ek"
    if [ -n "$ek" ]; then JLBL+=("↻ ${JN[$i]}  ${D}(in bundle · update)${R}"); EXIST_IDX="$EXIST_IDX $i"; else JLBL+=("+ ${JN[$i]}  ${D}(add)${R}"); fi
  done
  for e in "${!EJK[@]}"; do f=0; for i in "${!JI[@]}"; do [ "${JEK[$i]}" = "${EJK[$e]}" ] && f=1; done; [ $f = 0 ] && warn "bundle job '${EJK[$e]}' not found in this workspace - left unchanged"; done
  if [ -n "$F_JOBS" ]; then PICKED=""; for want in ${F_JOBS//,/ }; do for i in "${!JI[@]}"; do [ "${JI[$i]}" = "$want" ] && PICKED="$PICKED $i"; done; done
  elif [ "$MODE" = sync ]; then PICKED="$EXIST_IDX"
  elif [ $YES -eq 1 ]; then PICKED="$EXIST_IDX"
  else PRESEL="$EXIST_IDX"; pick multi "Jobs  (↻ = already in the bundle, pre-selected · + = add to the bundle)" "${JLBL[@]}"; fi
  for i in $PICKED; do
    JOB_IDS+=("${JI[$i]}")
    if [ -n "${JEK[$i]}" ]; then JOB_KEYS+=("${JEK[$i]}"); JOB_NEW+=(0); else JOB_KEYS+=("$(slug "${JN[$i]}")"); JOB_NEW+=(1); fi
  done
  NU=0; NA=0; for x in "${JOB_NEW[@]}"; do [ "$x" = 1 ] && NA=$((NA+1)) || NU=$((NU+1)); done
  [ ${#JOB_IDS[@]} -gt 0 ] && ok "jobs: $NU to update, $NA to add  (${JOB_KEYS[*]})" || info "no jobs selected"
fi
# ---------- pick Genie spaces ----------
step "Pick Genie spaces"
python3 - "$PROFILE" >"$LOG.genie" 2>>"$LOG" <<'EOF'
import json,subprocess,sys
spaces=[];tok=None
while True:
    a=["databricks","genie","list-spaces","-p",sys.argv[1],"-o","json"]+(["--page-token",tok] if tok else [])
    d=json.loads(subprocess.run(a,capture_output=True,text=True).stdout or "{}"); spaces+=d.get("spaces",[]); tok=d.get("next_page_token")
    if not tok: break
for s in sorted(spaces,key=lambda s:s.get("title","")): print(f"{s['space_id']}\t{s.get('title','')}")
EOF
GN=(); GI=()
while IFS=$'\t' read -r id title; do GI+=("$id"); GN+=("$title"); done <"$LOG.genie"
GEK=(); GLBL=(); EXIST_IDX=""
for i in "${!GI[@]}"; do
  ek=""; for e in "${!EGK[@]}"; do
    if [ "${EGI[$e]}" = "${GI[$i]}" ] || { [ "${EGI[$e]}" = "-" ] && [ "${EGT[$e]}" = "${GN[$i]}" ]; }; then ek="${EGK[$e]}"; fi
  done
  GEK[$i]="$ek"
  if [ -n "$ek" ]; then GLBL+=("↻ ${GN[$i]}  ${D}(in bundle · update)${R}"); EXIST_IDX="$EXIST_IDX $i"; else GLBL+=("+ ${GN[$i]}  ${D}(add)${R}"); fi
done
for e in "${!EGK[@]}"; do f=0; for i in "${!GI[@]}"; do [ "${GEK[$i]}" = "${EGK[$e]}" ] && f=1; done; [ $f = 0 ] && warn "bundle Genie space '${EGK[$e]}' not found in this workspace - left unchanged"; done
if [ -n "$F_GENIE" ]; then PICKED=""; for want in ${F_GENIE//,/ }; do for i in "${!GI[@]}"; do [ "${GI[$i]}" = "$want" ] && PICKED="$PICKED $i"; done; done
elif [ "$MODE" = sync ] || [ $YES -eq 1 ]; then PICKED="$EXIST_IDX"
else PRESEL="$EXIST_IDX"; pick multi "Genie spaces  (↻ = already in the bundle, pre-selected · + = add to the bundle)" "${GLBL[@]}"; fi
for i in $PICKED; do
  GENIE_IDS+=("${GI[$i]}")
  if [ -n "${GEK[$i]}" ]; then GENIE_KEYS+=("${GEK[$i]}"); GENIE_NEW+=(0); else GENIE_KEYS+=("genie_$(slug "${GN[$i]}" | cut -c1-40 | sed -E 's/_+$//')"); GENIE_NEW+=(1); fi
done
NU=0; NA=0; for x in "${GENIE_NEW[@]}"; do [ "$x" = 1 ] && NA=$((NA+1)) || NU=$((NU+1)); done
[ ${#GENIE_IDS[@]} -gt 0 ] && ok "Genie spaces: $NU to update, $NA to add" || info "no Genie spaces selected"
[ ${#JOB_IDS[@]} -eq 0 ] && [ ${#GENIE_IDS[@]} -eq 0 ] && die "nothing selected"

# ---------- generate ----------
step "Generate bundle files"
cd "$BDIR"
TMPSRC=".dab_generated_src"
for i in "${!JOB_IDS[@]}"; do
  spin "job ${JOB_KEYS[$i]}  (id ${JOB_IDS[$i]})" databricks bundle generate job --existing-job-id "${JOB_IDS[$i]}" --key "${JOB_KEYS[$i]}" -d resources -s "$TMPSRC" --force -p "$PROFILE" || die "generate failed"
done
if [ ${#JOB_IDS[@]} -gt 0 ]; then
  JMAP=$(for i in "${!JOB_IDS[@]}"; do printf '"%s":%s,' "${JOB_KEYS[$i]}" "${JOB_IDS[$i]}"; done); JMAP="{${JMAP%,}}"
  spin "download notebooks into src/ and make paths relative" py fix_jobs "{\"bundle_dir\":\"$BDIR\",\"profile\":\"$PROFILE\",\"jobs\":$JMAP,\"ws_bundle_dir\":\"$WS_BDIR\",\"ws_parent\":\"$WS_PARENT\"}" || die "notebook download failed"
  rm -rf "$TMPSRC"
fi
for i in "${!GENIE_IDS[@]}"; do
  spin "Genie ${GENIE_KEYS[$i]}" databricks bundle generate genie-space --existing-id "${GENIE_IDS[$i]}" --key "${GENIE_KEYS[$i]}" -d resources -s src/genie --force -p "$PROFILE" || die "Genie generate failed"
done

# ---------- variables ----------
if [ ${#JOB_KEYS[@]} -gt 0 ]; then
  [ "$MODE" = sync ] || step "Per-environment variables"
  KEYS_JSON=$(printf '"%s",' "${JOB_KEYS[@]}"); KEYS_JSON="[${KEYS_JSON%,}]"
  py list_params "{\"bundle_dir\":\"$BDIR\",\"keys\":$KEYS_JSON}" >"$LOG.params" 2>>"$LOG"
  PN=(); PV=(); while IFS=$'\t' read -r k v; do PN+=("$k"); PV+=("$v"); done < <(python3 -c "import json;[print(f'{k}\t{v}') for k,v in json.load(open('$LOG.params')).items()]")
  LABELS=(); ALREADY=""
  for i in "${!PN[@]}"; do
    dv="$(devvar "${PN[$i]}")"; [ -n "$dv" ] && PV[$i]="$dv"        # keep the bundle's current dev value
    case "$DECLARED" in *" ${PN[$i]} "*) ALREADY="$ALREADY $i"; LABELS+=("${PN[$i]}  ${D}(already a variable · dev = ${PV[$i]})${R}");; *) LABELS+=("${PN[$i]}  ${D}(dev = ${PV[$i]})${R}");; esac
  done
  if [ "$MODE" = sync ]; then PICKED="$ALREADY"
  elif [ $YES -eq 1 ]; then PICKED=""; for i in "${!PN[@]}"; do PICKED="$PICKED $i"; done
  else info "Job parameters whose value should differ in prod become bundle variables (\${var.name})."; PRESEL="$ALREADY"; pick multi "Make these parameters per-environment" "${LABELS[@]}"; fi
  SELJSON=""; VAR_NAMES=(); VAR_DEV=()
  for i in $PICKED; do SELJSON="$SELJSON\"${PN[$i]}\":\"${PV[$i]}\","; VAR_NAMES+=("${PN[$i]}"); VAR_DEV+=("${PV[$i]}"); done
  if [ -n "$SELJSON" ]; then py variablize "{\"bundle_dir\":\"$BDIR\",\"keys\":$KEYS_JSON,\"params\":{${SELJSON%,}}}" >>"$LOG" 2>&1 && ok "variables: ${VAR_NAMES[*]}"; fi
fi
if [ ${#GENIE_IDS[@]} -gt 0 ]; then
  CATS=$(cat resources/*.yml src/genie/* 2>/dev/null | grep -oE '"identifier": *"[^".]+\.' | sed -E 's/.*"([^".]+)\.$/\1/' | sort -u | tr '\n' ' ')
  CMAP=""; NEWCATS=""
  for c in $CATS; do
    vn="$(slug "$c")_catalog"
    case "$DECLARED" in *" $vn "*) pv="$(prodvar "$vn")"; CMAP="$CMAP\"$c\":\"${pv:-$c}\",";; *) NEWCATS="$NEWCATS $c";; esac
  done
  [ -n "$CMAP" ] && info "reusing catalog mapping for: $(echo "$CMAP" | grep -oE '"[^"]+":' | tr -d '":' | tr '\n' ' ')"
  if [ -n "$NEWCATS" ] && [ "$MODE" != sync ]; then
    info "Genie spaces use catalogs: ${NEWCATS# }"
    if confirm "Do prod catalogs have DIFFERENT names than dev?" n; then
      for c in $NEWCATS; do ask PC "  prod catalog name for '$c' (Enter = same name)" ""; CMAP="$CMAP\"$c\":\"${PC:-$c}\","; done
    fi
  fi
  DEVWH=$(grep -h -E '^\s*warehouse_id:' resources/*.yml 2>/dev/null | head -1 | awk '{print $2}' | tr -d '"')
  py genie_inline "{\"bundle_dir\":\"$BDIR\",\"catalog_map\":{${CMAP%,}},\"dev_warehouse\":\"$DEVWH\"}" >>"$LOG" 2>&1 && rm -rf src/genie && ok "Genie spaces parameterized (warehouse${CMAP:+, catalogs})"
fi

# ---------- prod wizard ----------
if [ "$MODE" = sync ]; then
  info "sync: prod settings (targets/prod.yml) kept as they are"
  PPROF="$F_PROD"
  if [ -z "$PPROF" ]; then PH=$(python3 -c "import yaml;print(yaml.safe_load(open('$BDIR/targets/prod.yml'))['targets']['prod']['workspace']['host'])" 2>/dev/null)
    for pr in "${PROFILES[@]}"; do [ "$(databricks auth describe -p "$pr" 2>/dev/null | awk '/^Host:/{print $2}')" = "$PH" ] && databricks current-user me -p "$pr" >/dev/null 2>&1 && { PPROF="$pr"; break; }; done; fi
else
step "Prod settings  (targets/prod.yml)"
KV="$LOG.kv"; : >"$KV"
PPROF="$F_PROD"; PHOST=""
while [ -z "$PHOST" ]; do
  if [ -z "$PPROF" ]; then pick single "Prod workspace" "${PROFILES[@]}" "enter a URL"; [ "$PICKED" = "${#PROFILES[@]}" ] && ask PHOST "Prod workspace URL" "https://adb-xxxx.azuredatabricks.net" || PPROF="${PROFILES[$PICKED]}"; fi
  if [ -n "$PPROF" ]; then
    if databricks current-user me -p "$PPROF" >/dev/null 2>>"$LOG"; then
      PHOST=$(databricks auth describe -p "$PPROF" 2>/dev/null | awk '/^Host:/{print $2}')
    else
      fail "profile '$PPROF' cannot log in (deleted workspace or expired login) - pick another"; PPROF=""
      [ $YES -eq 1 ] && die "no working prod profile"
    fi
  fi
done
[ "$PHOST" = "$DEV_HOST" ] && warn "prod host is the same workspace as dev"
echo "host=$PHOST" >>"$KV"; ok "prod host: $PHOST"
ask SP "Run prod jobs as service principal (application id, blank = deployer)" ""
[ -n "$SP" ] && echo "run_as_sp=$SP" >>"$KV"
ask OWN "Give CAN_MANAGE on prod resources to a user email (Enter = nobody extra)" ""
[ -n "$OWN" ] && echo "owner=$OWN" >>"$KV"
info "Tags added to every prod resource"
if [ $YES -eq 1 ]; then echo "tag.env=prod" >>"$KV"
else
  NT=0
  if confirm "  add tag env=prod ?" y; then echo "tag.env=prod" >>"$KV"; NT=1; ok "tag env=prod"; fi
  while :; do
    printf "  ${B}?${R}   tag #%s ${D}(key=value, press Enter when done)${R} " "$((NT+1))" >/dev/tty; IFS= read -r T </dev/tty
    [ -z "$T" ] && break
    case "$T" in *=*) [ -n "${T%%=*}" ] || { fail "missing key in '$T'"; continue; };; *) fail "use key=value (e.g. team=data)"; continue;; esac
    K="$(echo "${T%%=*}" | sed 's/^ *//;s/ *$//')"; V="$(echo "${T#*=}" | sed 's/^ *//;s/ *$//')"
    echo "tag.$K=$V" >>"$KV"; NT=$((NT+1)); ok "tag $K=$V"
  done
  info "$NT tag(s) for prod"
fi
for i in "${!VAR_NAMES[@]}"; do
  pv="$(prodvar "${VAR_NAMES[$i]}")"
  if [ -n "$pv" ]; then ask V "  prod value for \${var.${VAR_NAMES[$i]}} (Enter = keep current)" "$pv"
  else ask V "  prod value for \${var.${VAR_NAMES[$i]}} (Enter = same as dev)" ""; [ -z "$V" ] && V="${VAR_DEV[$i]}"; fi
  echo "var.${VAR_NAMES[$i]}=$V" >>"$KV"
done
if [ ${#GENIE_IDS[@]} -gt 0 ]; then
  pv="$(prodvar genie_warehouse_id)"
  if [ -n "$pv" ]; then ask V "  prod SQL warehouse id for Genie (Enter = keep current)" "$pv"
  else ask V "  prod SQL warehouse id for Genie (Enter = same as dev)" ""; [ -z "$V" ] && V="$DEVWH"; fi
  echo "var.genie_warehouse_id=$V" >>"$KV"
  for kvp in ${CMAP//,/ }; do d=$(echo "$kvp" | cut -d'"' -f2); p=$(echo "$kvp" | cut -d'"' -f4); echo "var.$(slug "$d")_catalog=$p" >>"$KV"; done
fi
if [ ${#JOB_KEYS[@]} -gt 0 ] && [ $YES -eq 0 ]; then
  pick multi "Jobs to customise for prod (schedule, compute, alerts)" "${JOB_KEYS[@]}"
  for i in $PICKED; do k="${JOB_KEYS[$i]}"; printf "\n  ${B}%s${R}\n" "$k"
    # schedule - always UTC (no timezone choice); people convert their local time into the cron
    while :; do
      ask X "  cron in UTC (Quartz: sec min hour day month weekday; example = 02:00 UTC daily; type none for no schedule)" "0 0 2 * * ?"
      X="$(echo "$X" | sed 's/^ *//;s/ *$//')"; case "$X" in ""|none|NONE|None|-) info "no schedule"; break;; esac
      nf=$(echo "$X" | awk '{print NF}')
      if ! echo "$X" | grep -qE '^[0-9A-Za-z*?/,#-]+( +[0-9A-Za-z*?/,#-]+){5,6}$'; then
        fail "invalid cron: only digits, letters, * ? / , - # and spaces; 6 or 7 fields (got $nf)"; continue; fi
      echo "job.$k.cron=$X" >>"$KV"; echo "job.$k.tz=UTC" >>"$KV"; ok "schedule: $X (UTC)"; break
    done
    # failure emails - any number, comma / space separated, each validated
    while :; do
      ask X "  email(s) on failure, comma-separated (Enter = no alerts)" ""
      [ -z "$X" ] && break
      bad=""; for e in $(echo "$X" | tr ',;' '  '); do echo "$e" | grep -qE '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' || bad="$bad $e"; done
      [ -z "$bad" ] && { echo "job.$k.email=$X" >>"$KV"; ok "alerts to: $(echo "$X" | tr ',;' '  ' | xargs)"; break; }
      fail "not a valid email:$bad"
    done
    # timeout - guardrails (Databricks documents no min/max; 0/blank = no timeout)
    while :; do
      ask X "  timeout for a whole run: seconds or 30m / 2h, between $((TIMEOUT_MIN/60))m and $((TIMEOUT_MAX/3600))h (blank = no timeout)" ""
      [ -z "$X" ] && break
      case "$X" in *h) secs=$(( ${X%h} * 3600 ));; *m) secs=$(( ${X%m} * 60 ));; *s) secs=${X%s};; *) secs="$X";; esac 2>/dev/null
      if ! echo "$secs" | grep -qE '^[0-9]+$'; then fail "use a number of seconds, or e.g. 45m / 2h"; continue; fi
      if [ "$secs" -lt $TIMEOUT_MIN ]; then fail "too short: minimum is $TIMEOUT_MIN s ($((TIMEOUT_MIN/60)) min) - shorter timeouts kill normal runs"; continue; fi
      if [ "$secs" -gt $TIMEOUT_MAX ]; then fail "too long: maximum is $TIMEOUT_MAX s ($((TIMEOUT_MAX/3600)) h)"; continue; fi
      echo "job.$k.timeout=$secs" >>"$KV"; ok "timeout: $secs s"; break
    done
    CL=$(py job_clusters "{\"bundle_dir\":\"$BDIR\",\"key\":\"$k\"}")
    if [ "$CL" = "[]" ]; then
      pick single "  compute: serverless performance" "keep default" "STANDARD (cost optimised)" "PERFORMANCE_OPTIMIZED"
      [ "$PICKED" = 1 ] && echo "job.$k.performance_target=STANDARD" >>"$KV"; [ "$PICKED" = 2 ] && echo "job.$k.performance_target=PERFORMANCE_OPTIMIZED" >>"$KV"
    else
      for ck in $(echo "$CL" | python3 -c "import json,sys;[print(c['key']) for c in json.load(sys.stdin)]"); do
        cur=$(echo "$CL" | python3 -c "import json,sys;c=[c for c in json.load(sys.stdin) if c['key']=='$ck'][0];print(c['node'],c['workers'])")
        ask X "  cluster '$ck' node type (now: ${cur% *})" "${cur% *}"; echo "job.$k.cluster.$ck.node=$X" >>"$KV"
        ask X "  cluster '$ck' workers (now: ${cur#* })" "${cur#* }"; echo "job.$k.cluster.$ck.workers=$X" >>"$KV"
      done
    fi
  done
fi
python3 - "$KV" "$BDIR" "$HELPER" <<'EOF' >>"$LOG" 2>&1 || die "could not write targets/prod.yml"
import json,sys,subprocess
kv,bdir,helper=sys.argv[1:4]; a={"bundle_dir":bdir,"tags":{},"variables":{},"jobs":{}}
for line in open(kv):
    line=line.rstrip("\n");
    if "=" not in line: continue
    k,v=line.split("=",1); parts=k.split(".")
    if parts[0]=="tag": a["tags"][".".join(parts[1:])]=v
    elif parts[0]=="var": a["variables"][".".join(parts[1:])]=v
    elif parts[0]=="job":
        j=a["jobs"].setdefault(parts[1],{})
        if parts[2]=="cluster":
            cl=j.setdefault("_cl",{}).setdefault(parts[3],{})
            cl["node_type_id" if parts[4]=="node" else "num_workers"]=int(v) if parts[4]=="workers" and v.isdigit() else v
        else: j[parts[2]]=v
    else: a[k]=v
for j in a["jobs"].values():
    if "_cl" in j: j["clusters"]=[{"job_cluster_key":ck,"new_cluster":nc} for ck,nc in j.pop("_cl").items()]
subprocess.run(["python3",helper,"write_prod",json.dumps(a)],check=True)
EOF
ok "targets/prod.yml written"
fi

# ---------- bind + validate ----------
step "Link to existing dev assets + validate"
linked() {  # is this key already linked to this id in the bundle?
  local key="$1" id="$2" e
  for e in "${!EJK[@]}"; do [ "${EJK[$e]}" = "$key" ] && [ "${EJI[$e]}" = "$id" ] && return 0; done
  for e in "${!EGK[@]}"; do [ "${EGK[$e]}" = "$key" ] && [ "${EGI[$e]}" = "$id" ] && return 0; done
  return 1
}
bind_one() {  # bind_one key id label ; treats "already bound to this id" as success
  local out; out=$(databricks bundle deployment bind "$1" "$2" -t dev -p "$PROFILE" --auto-approve 2>&1); local rc=$?
  echo "$out" >>"$LOG"
  if [ $rc -eq 0 ] || echo "$out" | grep -q "bound to the requested ID"; then ok "linked $3"; else fail "link $3"; echo "$out" | tail -3 | sed 's/^/      /'; fi
}
TO_BIND=0
for i in "${!JOB_IDS[@]}"; do linked "${JOB_KEYS[$i]}" "${JOB_IDS[$i]}" || TO_BIND=$((TO_BIND+1)); done
for i in "${!GENIE_IDS[@]}"; do linked "${GENIE_KEYS[$i]}" "${GENIE_IDS[$i]}" || TO_BIND=$((TO_BIND+1)); done
for i in "${!JOB_IDS[@]}"; do linked "${JOB_KEYS[$i]}" "${JOB_IDS[$i]}" && ok "${JOB_KEYS[$i]}: already linked to job ${JOB_IDS[$i]}"; done
for i in "${!GENIE_IDS[@]}"; do linked "${GENIE_KEYS[$i]}" "${GENIE_IDS[$i]}" && ok "${GENIE_KEYS[$i]}: already linked to Genie ${GENIE_IDS[$i]}"; done
if [ $TO_BIND -gt 0 ] && [ $NOBIND -eq 0 ] && confirm "Link the $TO_BIND NEW item(s) to the existing dev jobs/Genie spaces (dev deploys update them in place, no copies)?" y; then
  for i in "${!JOB_IDS[@]}"; do linked "${JOB_KEYS[$i]}" "${JOB_IDS[$i]}" || bind_one "${JOB_KEYS[$i]}" "${JOB_IDS[$i]}" "${JOB_KEYS[$i]} -> job ${JOB_IDS[$i]}"; done
  for i in "${!GENIE_IDS[@]}"; do linked "${GENIE_KEYS[$i]}" "${GENIE_IDS[$i]}" || bind_one "${GENIE_KEYS[$i]}" "${GENIE_IDS[$i]}" "${GENIE_KEYS[$i]} -> Genie ${GENIE_IDS[$i]}"; done
fi
spin "validate dev" databricks bundle validate -t dev -p "$PROFILE"
if [ -n "$PPROF" ]; then spin "validate prod" databricks bundle validate -t prod -p "$PPROF" || warn "prod validation failed - check targets/prod.yml (log: $LOG)"; fi

# ---------- git (local clone mode) ----------
REPO=$(git -C "$BDIR" rev-parse --show-toplevel 2>/dev/null); [ -n "$WS_BDIR" ] && REPO=""
if [ -n "$REPO" ]; then
  step "Git"
  git -C "$REPO" status --short | sed 's/^/    /' | head -30
  if confirm "Commit and push these changes?" n; then
    ask MSG "Commit message" "Bundle: ${JOB_KEYS[*]} ${GENIE_KEYS[*]}"
    git -C "$REPO" add -A && git -C "$REPO" commit -qm "$MSG" && spin "git push" git -C "$REPO" push
  fi
fi

if [ -n "$WS_BDIR" ]; then
  step "Upload to the workspace"
  rm -rf "$BDIR/.databricks"
  if [ $NOUPLOAD -eq 0 ] && confirm "Upload the bundle files back to $WS_BDIR ?" y; then
    spin "upload bundle to $WS_BDIR" databricks workspace import-dir "$BDIR" "$WS_BDIR" --overwrite -p "$PROFILE" || die "upload failed"
    info "Now open the Git folder in the workspace -> branch button -> Commit & Push."
  fi
fi
printf "\n${G}${B}Done.${R}  Bundle: %s\n" "${WS_BDIR:-$BDIR}"
printf "  ${D}next:  push the bundle to your repo; your developers deploy prod with:  databricks bundle deploy -t prod${R}\n"
printf "  ${D}changed jobs / Genie spaces in dev later?  re-run and choose \"Sync an EXISTING bundle from dev\"  (or: %s --mode sync --bundle-dir %s)${R}\n\n" "$0" "${WS_BDIR:-$BDIR}"
