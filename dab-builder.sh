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
    shown="${PV[$i]:-<empty>}"
    case "$DECLARED" in *" ${PN[$i]} "*) ALREADY="$ALREADY $i"; LABELS+=("${PN[$i]}  ${D}(already a variable · dev = $shown)${R}");; *) LABELS+=("${PN[$i]}  ${D}(dev = $shown)${R}");; esac
  done
  if [ "$MODE" = sync ]; then PICKED="$ALREADY"
  elif [ $YES -eq 1 ]; then PICKED=""; for i in "${!PN[@]}"; do [ -n "${PV[$i]}" ] && PICKED="$PICKED $i"; done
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
info "Sections you don't need can be skipped (default answer is shown in [ ])."
KV="$LOG.kv"; : >"$KV"
J()  { python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "$1"; }                                  # JSON string
JL() { python3 -c 'import json,sys,re;print(json.dumps([x for x in re.split(r"[,;\s]+",sys.argv[1]) if x]))' "$1"; }  # JSON list
JO() { python3 -c 'import json,sys;print(json.dumps(dict(p.strip().split("=",1) for p in sys.argv[1].split(",") if "=" in p)))' "$1"; }  # k=v,k=v -> JSON object
kv() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >>"$KV"; }
dur() {  # seconds from 7200 / 30m / 2h / 90s ; empty if invalid
  local x="$1" n; case "$x" in *h) n=${x%h}; m=3600;; *m) n=${x%m}; m=60;; *s) n=${x%s}; m=1;; *) n=$x; m=1;; esac
  echo "$n" | grep -qE '^[0-9]+$' && echo $((n*m)); }
ask_int() {  # ask_int VAR "prompt" min max   (blank allowed)
  local __v="$1" q="$2" lo="$3" hi="$4" x
  while :; do ask x "$q" ""; [ -z "$x" ] && { printf -v "$__v" ''; return; }
    if echo "$x" | grep -qE '^[0-9]+$' && [ "$x" -ge "$lo" ] && [ "$x" -le "$hi" ]; then printf -v "$__v" '%s' "$x"; return; fi
    fail "enter a whole number between $lo and $hi (or Enter to skip)"; [ $YES -eq 1 ] && { printf -v "$__v" ''; return; }; done; }
ask_emails() {  # ask_emails VAR "prompt"  -> JSON list or empty
  local __v="$1" q="$2" x bad e
  while :; do ask x "$q" ""; [ -z "$x" ] && { printf -v "$__v" ''; return; }
    bad=""; for e in $(echo "$x" | tr ',;' '  '); do echo "$e" | grep -qE '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' || bad="$bad $e"; done
    [ -z "$bad" ] && { printf -v "$__v" '%s' "$(JL "$x")"; return; }; fail "not a valid email:$bad"; done; }
ask_dur() {  # ask_dur VAR "prompt" min max
  local __v="$1" q="$2" lo="$3" hi="$4" x secs
  while :; do ask x "$q" ""; [ -z "$x" ] && { printf -v "$__v" ''; return; }
    secs=$(dur "$x"); if [ -z "$secs" ]; then fail "use seconds, or e.g. 45m / 2h"; continue; fi
    if [ "$secs" -lt "$lo" ] || [ "$secs" -gt "$hi" ]; then fail "must be between $((lo/60))m and $((hi/3600))h"; continue; fi
    printf -v "$__v" '%s' "$secs"; return; done; }
add_principals() {  # add_principals <kv path> "levels..."   -> appends {user_name|group_name|service_principal_name, level}
  local path="$1"; shift; local levels=("$@") ty nm lv
  while :; do
    pick single "  Who?" "a user (email)" "a group" "a service principal (application id)"; ty=$(echo user_name group_name service_principal_name | cut -d' ' -f$((PICKED+1)))
    ask nm "  name / email / application id" ""; [ -z "$nm" ] && break
    pick single "  Permission level" "${levels[@]}"; lv="${levels[$PICKED]}"
    kv "$path" "+" "{\"$ty\": $(J "$nm"), \"level\": \"$lv\"}"; ok "$ty $nm: $lv"
    confirm "  Add another?" n || break
  done; }
cron_loop() {  # cron_loop VAR  -> sets VAR to a validated quartz cron, or empty for none
  local __v="$1" x
  while :; do
    ask x "  cron in UTC (Quartz: sec min hour day month weekday; example = 02:00 UTC daily; type none for no schedule)" "0 0 2 * * ?"
    x="$(echo "$x" | sed 's/^ *//;s/ *$//')"; case "$x" in ""|none|NONE|None|-) printf -v "$__v" ''; return;; esac
    if echo "$x" | grep -qE '^[0-9A-Za-z*?/,#-]+( +[0-9A-Za-z*?/,#-]+){5,6}$'; then printf -v "$__v" '%s' "$x"; return; fi
    fail "invalid cron: only digits, letters, * ? / , - # and spaces; 6 or 7 fields"; done; }

# ---- A. workspace & identity ----
printf "\n  ${B}A. Workspace & identity${R}\n"
PPROF="$F_PROD"; PHOST=""
while [ -z "$PHOST" ]; do
  if [ -z "$PPROF" ]; then pick single "Prod workspace" "${PROFILES[@]}" "enter a URL"; [ "$PICKED" = "${#PROFILES[@]}" ] && ask PHOST "Prod workspace URL" "https://adb-xxxx.azuredatabricks.net" || PPROF="${PROFILES[$PICKED]}"; fi
  if [ -n "$PPROF" ]; then
    if databricks current-user me -p "$PPROF" >/dev/null 2>>"$LOG"; then PHOST=$(databricks auth describe -p "$PPROF" 2>/dev/null | awk '/^Host:/{print $2}')
    else fail "profile '$PPROF' cannot log in (deleted workspace or expired login) - pick another"; PPROF=""; [ $YES -eq 1 ] && die "no working prod profile"; fi
  fi
done
[ "$PHOST" = "$DEV_HOST" ] && warn "prod host is the same workspace as dev"
kv target.workspace.host "=" "$(J "$PHOST")"; ok "prod host: $PHOST"
ask RP "  deployment folder (root_path)" '/Workspace/Users/${workspace.current_user.userName}/.bundle/${bundle.name}/${bundle.target}'
kv target.workspace.root_path "=" "$(J "$RP")"
if confirm "  Set advanced workspace paths (artifact_path, state_path, resource_path)?" n; then
  for f in artifact_path state_path resource_path; do ask X "    $f (Enter = default)" ""; [ -n "$X" ] && kv "target.workspace.$f" "=" "$(J "$X")"; done
fi
pick single "Prod jobs run as" "the identity that deploys (default)" "a service principal" "a user" "a group"
case "$PICKED" in
  1) ask X "  service principal application id" ""; [ -n "$X" ] && kv target.run_as.service_principal_name "=" "$(J "$X")";;
  2) ask X "  user email" ""; [ -n "$X" ] && kv target.run_as.user_name "=" "$(J "$X")";;
  3) ask X "  group name" ""; [ -n "$X" ] && kv target.run_as.group_name "=" "$(J "$X")";;
esac

# ---- B. access ----
printf "\n  ${B}B. Access to all prod resources${R}\n"
if confirm "  Grant permissions on all prod resources (users / groups / service principals)?" n; then
  add_principals target.permissions CAN_VIEW CAN_RUN CAN_MANAGE
fi

# ---- C. presets (apply to every resource) ----
printf "\n  ${B}C. Presets (apply to every prod resource)${R}\n"
info "Tags (key=value, one per line; Enter on an empty line when done)"
if [ $YES -eq 0 ]; then NT=0
  while :; do printf "  ${B}?${R}   tag #%s ${D}(key=value, Enter when done)${R} " "$((NT+1))" >/dev/tty; IFS= read -r T </dev/tty
    [ -z "$T" ] && break
    case "$T" in *=*) [ -n "${T%%=*}" ] || { fail "missing key in '$T'"; continue; };; *) fail "use key=value"; continue;; esac
    K="$(echo "${T%%=*}" | sed 's/^ *//;s/ *$//')"; V="$(echo "${T#*=}" | sed 's/^ *//;s/ *$//')"
    kv "target.presets.tags.$K" "=" "$(J "$V")"; NT=$((NT+1)); ok "tag $K=$V"
  done; info "$NT tag(s) for prod"; fi
pick single "Schedules & triggers of ALL prod jobs" "as set per job (default)" "PAUSE all" "UNPAUSE all"
[ "$PICKED" = 1 ] && kv target.presets.trigger_pause_status "=" '"PAUSED"'; [ "$PICKED" = 2 ] && kv target.presets.trigger_pause_status "=" '"UNPAUSED"'
ask_int X "  Max concurrent runs for ALL jobs (Enter = per job)" 1 1000; [ -n "$X" ] && kv target.presets.jobs_max_concurrent_runs "=" "$X"
ask X "  Prefix for ALL prod resource names (Enter = none)" ""; [ -n "$X" ] && kv target.presets.name_prefix "=" "$(J "$X")"
BI=$(py bundle_info "{\"bundle_dir\":\"$BDIR\"}")
if [ "$(echo "$BI" | python3 -c 'import json,sys;print(json.load(sys.stdin)["pipelines"])')" = True ]; then
  pick single "Pipelines development mode in prod" "leave as is" "false (recommended)" "true"; [ "$PICKED" = 1 ] && kv target.presets.pipelines_development "=" false; [ "$PICKED" = 2 ] && kv target.presets.pipelines_development "=" true; fi
if [ "$(echo "$BI" | python3 -c 'import json,sys;print(json.load(sys.stdin)["artifacts"])')" = True ]; then
  confirm "  Dynamic wheel versions for artifacts (artifacts_dynamic_version)?" n && kv target.presets.artifacts_dynamic_version "=" true; fi

# ---- D. deployment guard & files ----
printf "\n  ${B}D. Deployment guard & files${R}\n"
ask X "  Only allow prod deploys from this git branch (Enter = any branch)" ""; [ -n "$X" ] && kv target.git.branch "=" "$(J "$X")"
if confirm "  Change which files are deployed to prod (sync include / exclude)?" n; then
  ask X "    include patterns, comma-separated (Enter = none)" ""; [ -n "$X" ] && kv target.sync.include "=" "$(JL "$X")"
  ask X "    exclude patterns, comma-separated (Enter = none)" ""; [ -n "$X" ] && kv target.sync.exclude "=" "$(JL "$X")"
fi

# ---- E. variables ----
printf "\n  ${B}E. Variable values in prod${R}\n"
for i in "${!VAR_NAMES[@]}"; do
  pv="$(prodvar "${VAR_NAMES[$i]}")"
  if [ -n "$pv" ]; then ask V "  prod value for \${var.${VAR_NAMES[$i]}} (Enter = keep current)" "$pv"
  else ask V "  prod value for \${var.${VAR_NAMES[$i]}} (Enter = same as dev)" ""; [ -z "$V" ] && V="${VAR_DEV[$i]}"; fi
  kv "target.variables.${VAR_NAMES[$i]}" "=" "$(J "$V")"
done
if [ ${#GENIE_IDS[@]} -gt 0 ]; then
  pv="$(prodvar genie_warehouse_id)"
  if [ -n "$pv" ]; then ask V "  prod SQL warehouse id for Genie (Enter = keep current)" "$pv"
  else ask V "  prod SQL warehouse id for Genie (Enter = same as dev)" ""; [ -z "$V" ] && V="$DEVWH"; fi
  kv target.variables.genie_warehouse_id "=" "$(J "$V")"
  for kvp in ${CMAP//,/ }; do d=$(echo "$kvp" | cut -d'"' -f2); p=$(echo "$kvp" | cut -d'"' -f4); kv "target.variables.$(slug "$d")_catalog" "=" "$(J "$p")"; done
fi

# ---- F. per job ----
if [ ${#JOB_KEYS[@]} -gt 0 ] && [ $YES -eq 0 ]; then
  printf "\n  ${B}F. Per-job prod settings${R}\n"
  pick multi "Jobs to customise for prod" "${JOB_KEYS[@]}"
  for i in $PICKED; do k="${JOB_KEYS[$i]}"; JP="job.$k"; printf "\n  ${C}${B}── %s ──${R}\n" "$k"
    JINFO=$(py job_info "{\"bundle_dir\":\"$BDIR\",\"key\":\"$k\"}")
    if confirm "  Rename or describe it in prod?" n; then
      ask X "    prod job name (Enter = keep)" ""; [ -n "$X" ] && kv "$JP.name" "=" "$(J "$X")"
      ask X "    description (Enter = keep)" ""; [ -n "$X" ] && kv "$JP.description" "=" "$(J "$X")"; fi
    # when it runs
    pick single "  How should it run in prod?" "keep as in dev" "on a schedule (cron, UTC)" "when files arrive (file arrival)" "when tables are updated (table update)" "continuously" 
    case "$PICKED" in
      1) cron_loop CR; if [ -n "$CR" ]; then pick single "    schedule state" "UNPAUSED (runs)" "PAUSED"; ps=$([ "$PICKED" = 1 ] && echo PAUSED || echo UNPAUSED)
           kv "$JP.schedule" "=" "{\"quartz_cron_expression\": $(J "$CR"), \"timezone_id\": \"UTC\", \"pause_status\": \"$ps\"}"; ok "schedule: $CR (UTC, $ps)"; fi;;
      2) ask X "    storage location / volume path to watch (e.g. /Volumes/<catalog>/<schema>/<volume>/)" ""
         [ -n "$X" ] && kv "$JP.trigger" "=" "{\"file_arrival\": {\"url\": $(J "$X")}, \"pause_status\": \"UNPAUSED\"}" && ok "file arrival trigger";;
      3) ask X "    tables, comma-separated (catalog.schema.table)" ""
         if [ -n "$X" ]; then pick single "    run when" "ANY of the tables is updated" "ALL tables are updated"; cnd=$([ "$PICKED" = 1 ] && echo ALL_UPDATED || echo ANY_UPDATED)
           kv "$JP.trigger" "=" "{\"table_update\": {\"table_names\": $(JL "$X"), \"condition\": \"$cnd\"}, \"pause_status\": \"UNPAUSED\"}"; ok "table update trigger"; fi;;
      4) kv "$JP.continuous" "=" '{"pause_status": "UNPAUSED"}'; ok "continuous";;
    esac
    # alerts
    ask_emails E "  email(s) on failure, comma-separated (Enter = none)"; [ -n "$E" ] && kv "$JP.email_notifications.on_failure" "=" "$E"
    if confirm "  More email alerts (on start / on success / when a run is too slow)?" n; then
      ask_emails E "    on start (Enter = none)"; [ -n "$E" ] && kv "$JP.email_notifications.on_start" "=" "$E"
      ask_emails E "    on success (Enter = none)"; [ -n "$E" ] && kv "$JP.email_notifications.on_success" "=" "$E"
      ask_emails E "    when a run passes the runtime warning below (Enter = none)"; [ -n "$E" ] && kv "$JP.email_notifications.on_duration_warning_threshold_exceeded" "=" "$E"
    fi
    if confirm "  Webhook alerts (Slack / Teams / PagerDuty notification destinations)?" n; then
      for ev in on_failure on_success on_start on_duration_warning_threshold_exceeded; do
        ask X "    destination id(s) for $ev, comma-separated (Enter = none)" ""
        [ -n "$X" ] && kv "$JP.webhook_notifications.$ev" "=" "$(python3 -c 'import json,sys,re;print(json.dumps([{"id":x} for x in re.split(r"[,;\s]+",sys.argv[1]) if x]))' "$X")"
      done; fi
    confirm "  Mute alerts for skipped and cancelled runs?" n && kv "$JP.notification_settings" "=" '{"no_alert_for_skipped_runs": true, "no_alert_for_canceled_runs": true}'
    # limits
    ask_dur X "  timeout for a whole run: seconds or 30m / 2h, between $((TIMEOUT_MIN/60))m and $((TIMEOUT_MAX/3600))h (Enter = no timeout)" $TIMEOUT_MIN $TIMEOUT_MAX
    [ -n "$X" ] && kv "$JP.timeout_seconds" "=" "$X"
    ask_dur X "  runtime warning: alert when a run takes longer than (e.g. 45m; Enter = none)" 60 $TIMEOUT_MAX
    [ -n "$X" ] && kv "$JP.health" "=" "{\"rules\": [{\"metric\": \"RUN_DURATION_SECONDS\", \"op\": \"GREATER_THAN\", \"value\": $X}]}"
    ask_int X "  max concurrent runs (Enter = keep)" 1 1000; [ -n "$X" ] && kv "$JP.max_concurrent_runs" "=" "$X"
    pick single "  queue runs when the concurrency limit is reached?" "keep as in dev" "yes" "no"; [ "$PICKED" = 1 ] && kv "$JP.queue" "=" '{"enabled": true}'; [ "$PICKED" = 2 ] && kv "$JP.queue" "=" '{"enabled": false}'
    ask X "  budget policy id (Enter = none)" ""; [ -n "$X" ] && kv "$JP.budget_policy_id" "=" "$(J "$X")"
    # compute
    NCL=$(echo "$JINFO" | python3 -c 'import json,sys;print(len(json.load(sys.stdin)["clusters"]))')
    if [ "$NCL" = 0 ]; then
      pick single "  serverless performance" "keep default" "STANDARD (cost optimised)" "PERFORMANCE_OPTIMIZED"
      [ "$PICKED" = 1 ] && kv "$JP.performance_target" "=" '"STANDARD"'; [ "$PICKED" = 2 ] && kv "$JP.performance_target" "=" '"PERFORMANCE_OPTIMIZED"'
      for ek in $(echo "$JINFO" | python3 -c 'import json,sys;[print(e) for e in json.load(sys.stdin)["environments"] if e]'); do
        if confirm "  Override serverless libraries for environment '$ek'?" n; then ask X "    pip dependencies, comma-separated (e.g. pandas==2.2.2)" ""
          [ -n "$X" ] && kv "$JP.environments" "+" "{\"environment_key\": $(J "$ek"), \"spec\": {\"client\": \"2\", \"dependencies\": $(JL "$X")}}"; fi
      done
    else
      for ck in $(echo "$JINFO" | python3 -c 'import json,sys;[print(c["key"]) for c in json.load(sys.stdin)["clusters"]]'); do
        cur=$(echo "$JINFO" | python3 -c "import json,sys;c=[c for c in json.load(sys.stdin)['clusters'] if c['key']=='$ck'][0];print(c['node'] or '-', c['workers'] if c['workers']!='' else c['autoscale'])")
        printf "  ${B}cluster '%s'${R} ${D}(now: %s)${R}\n" "$ck" "$cur"
        NC="{}"
        ask X "    node type (Enter = keep)" ""; [ -n "$X" ] && NC=$(python3 -c 'import json,sys;d=json.loads(sys.argv[1]);d["node_type_id"]=sys.argv[2];print(json.dumps(d))' "$NC" "$X")
        pick single "    size" "keep" "fixed number of workers" "autoscale (min - max)"
        if [ "$PICKED" = 1 ]; then ask_int X "    workers" 0 1000; [ -n "$X" ] && NC=$(python3 -c 'import json,sys;d=json.loads(sys.argv[1]);d["num_workers"]=int(sys.argv[2]);d.pop("autoscale",None);print(json.dumps(d))' "$NC" "$X"); fi
        if [ "$PICKED" = 2 ]; then ask_int MN "    min workers" 0 1000; ask_int MX "    max workers" 1 1000
          [ -n "$MN" ] && [ -n "$MX" ] && NC=$(python3 -c 'import json,sys;d=json.loads(sys.argv[1]);d["autoscale"]={"min_workers":int(sys.argv[2]),"max_workers":int(sys.argv[3])};print(json.dumps(d))' "$NC" "$MN" "$MX"); fi
        ask X "    Databricks Runtime (spark_version, Enter = keep)" ""; [ -n "$X" ] && NC=$(python3 -c 'import json,sys;d=json.loads(sys.argv[1]);d["spark_version"]=sys.argv[2];print(json.dumps(d))' "$NC" "$X")
        ask X "    cluster policy id (Enter = keep)" ""; [ -n "$X" ] && NC=$(python3 -c 'import json,sys;d=json.loads(sys.argv[1]);d["policy_id"]=sys.argv[2];print(json.dumps(d))' "$NC" "$X")
        ask X "    custom cluster tags k=v,k=v (Enter = none)" ""; [ -n "$X" ] && NC=$(python3 -c 'import json,sys;d=json.loads(sys.argv[1]);d["custom_tags"]=json.loads(sys.argv[2]);print(json.dumps(d))' "$NC" "$(JO "$X")")
        ask X "    spark conf k=v,k=v (Enter = none)" ""; [ -n "$X" ] && NC=$(python3 -c 'import json,sys;d=json.loads(sys.argv[1]);d["spark_conf"]=json.loads(sys.argv[2]);print(json.dumps(d))' "$NC" "$(JO "$X")")
        [ "$NC" != "{}" ] && kv "$JP.job_clusters" "+" "{\"job_cluster_key\": $(J "$ck"), \"new_cluster\": $NC}"
      done
    fi
    # task-level
    if confirm "  Task-level settings (retries, task timeouts)?" n; then
      TK=(); while IFS= read -r t; do TK+=("$t"); done < <(echo "$JINFO" | python3 -c 'import json,sys;[print(t) for t in json.load(sys.stdin)["tasks"]]')
      pick multi "    Tasks" "${TK[@]}"
      for ti in $PICKED; do t="${TK[$ti]}"; TJ="{\"task_key\": $(J "$t")}"; printf "    ${B}%s${R}\n" "$t"
        ask_int X "      max retries (Enter = keep)" 0 100; [ -n "$X" ] && TJ=$(python3 -c 'import json,sys;d=json.loads(sys.argv[1]);d["max_retries"]=int(sys.argv[2]);print(json.dumps(d))' "$TJ" "$X")
        ask_dur X "      wait between retries, e.g. 1m (Enter = keep)" 1 86400; [ -n "$X" ] && TJ=$(python3 -c 'import json,sys;d=json.loads(sys.argv[1]);d["min_retry_interval_millis"]=int(sys.argv[2])*1000;print(json.dumps(d))' "$TJ" "$X")
        confirm "      retry when the task times out?" n && TJ=$(python3 -c 'import json,sys;d=json.loads(sys.argv[1]);d["retry_on_timeout"]=True;print(json.dumps(d))' "$TJ")
        ask_dur X "      task timeout, e.g. 30m (Enter = keep)" 60 $TIMEOUT_MAX; [ -n "$X" ] && TJ=$(python3 -c 'import json,sys;d=json.loads(sys.argv[1]);d["timeout_seconds"]=int(sys.argv[2]);print(json.dumps(d))' "$TJ" "$X")
        [ "$TJ" != "{\"task_key\": $(J "$t")}" ] && kv "$JP.tasks" "+" "$TJ"
      done; fi
    if confirm "  Access for this job only (users / groups / service principals)?" n; then
      add_principals "$JP.permissions" CAN_VIEW CAN_MANAGE_RUN CAN_MANAGE IS_OWNER; fi
  done
fi

# ---- G. per Genie space ----
if [ ${#GENIE_KEYS[@]} -gt 0 ] && [ $YES -eq 0 ]; then
  printf "\n  ${B}G. Per-Genie prod settings${R}\n"
  pick multi "Genie spaces to customise for prod" "${GENIE_KEYS[@]}"
  for i in $PICKED; do g="${GENIE_KEYS[$i]}"; GP="genie.$g"; printf "\n  ${C}${B}── %s ──${R}\n" "$g"
    ask X "  prod title (Enter = keep)" ""; [ -n "$X" ] && kv "$GP.title" "=" "$(J "$X")"
    ask X "  description (Enter = keep)" ""; [ -n "$X" ] && kv "$GP.description" "=" "$(J "$X")"
    ask X "  workspace folder for the space (parent_path, Enter = keep)" ""; [ -n "$X" ] && kv "$GP.parent_path" "=" "$(J "$X")"
    if confirm "  Who can use / edit this Genie space?" n; then add_principals "$GP.permissions" CAN_VIEW CAN_RUN CAN_EDIT CAN_MANAGE; fi
  done
fi
py write_prod_kv "{\"bundle_dir\":\"$BDIR\",\"kv_file\":\"$KV\"}" >>"$LOG" 2>&1 || die "could not write targets/prod.yml"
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
