#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ORCA_BOTS_DIR="${ORCA_BOTS_DIR:-/root/.orca/bots}"
ORCA_PROFILE_DB="${ORCA_PROFILE_DB:-/root/.orca/profiles/local-default/profile-state.db}"
ORCA_BIN="${ORCA_BIN:-/root/.orca/cli/bin/orca}"
BACKUP_BOTS_DIR="$REPO_DIR/bots"
AUTOMATIONS_DIR="$REPO_DIR/automations"
MANIFEST_FILE="$REPO_DIR/bots-manifest.json"
EXCLUDE_FILE="$REPO_DIR/exclude-bots.txt"
LOG_FILE="${ORCA_BOTS_LOG_FILE:-/root/.local/share/logs/orca-bots-personal-sync.log}"
ALERT_BOT="${ORCA_BOTS_ALERT_BOT:-}"

export PATH="/root/.orca/cli/bin:/root/.local/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

CURRENT_STEP="init"

notify_failure() {
  local reason="$1"
  local ts
  ts="$(date '+%Y-%m-%d %H:%M:%S')"
  echo "[${ts}] [ERROR] ${reason}" >&2
  # Optional: once an IM connector (Feishu/Telegram) is paired to ALERT_BOT, push alert via `orca bot post`
  if [[ -n "$ALERT_BOT" ]] && [[ -x "$ORCA_BIN" ]]; then
    "$ORCA_BIN" bot post --bot "$ALERT_BOT" --text "[orca-bots-personal 同步失败] ${ts} | ${reason}（日志：${LOG_FILE}）" >/dev/null 2>&1 || true
  fi
}

on_err() {
  local exit_code=$?
  local line_no="${1:-unknown}"
  notify_failure "步骤 [${CURRENT_STEP}] 异常退出 (exit=${exit_code}, line=${line_no})"
  exit "$exit_code"
}
trap 'on_err $LINENO' ERR

RSYNC_EXCLUDES=(
  "--exclude=AGENTS.md"
  "--exclude=CLAUDE.md"
  "--exclude=bot.json"
  "--exclude=.agents"
  "--exclude=.agents/**"
  "--exclude=.claude"
  "--exclude=.claude/**"
  "--exclude=.git"
  "--exclude=.DS_Store"
  "--exclude=__pycache__"
  "--exclude=*.pyc"
  "--exclude=node_modules"
  "--exclude=.env"
  "--exclude=.env.*"
  "--exclude=*secret*"
  "--exclude=*token*"
  "--exclude=*credential*"
  "--exclude=*cookie*"
  "--exclude=*.key"
  "--exclude=*.pem"
)

is_excluded_bot() {
  local bot_name="$1"
  if [[ -f "$EXCLUDE_FILE" ]]; then
    grep -Fxq "$bot_name" "$EXCLUDE_FILE" && return 0
  fi
  return 1
}

generate_manifest() {
  CURRENT_STEP="generate_manifest"
  python3 - "$ORCA_BOTS_DIR" "$MANIFEST_FILE" "$EXCLUDE_FILE" <<'PY'
import json, os, sys

bots_dir, out_file, exclude_file = sys.argv[1], sys.argv[2], sys.argv[3]
excluded = set()
if os.path.exists(exclude_file):
    excluded = {line.strip() for line in open(exclude_file) if line.strip() and not line.startswith("#")}

entries = []
if os.path.isdir(bots_dir):
    for name in sorted(os.listdir(bots_dir)):
        if name.startswith(".") or name in excluded:
            continue
        bdir = os.path.join(bots_dir, name)
        if not os.path.isdir(bdir):
            continue
        agent = "codex"
        bj = os.path.join(bdir, "bot.json")
        if os.path.isfile(bj):
            try:
                agent = json.load(open(bj)).get("agent", agent)
            except Exception:
                pass
        specialty = ""
        soul = os.path.join(bdir, "SOUL.md")
        if os.path.isfile(soul):
            for line in open(soul):
                s = line.strip()
                if s and not s.startswith("#"):
                    specialty = s
                    break
        entries.append({"name": name, "agent": agent, "specialty": specialty})

with open(out_file, "w", encoding="utf-8") as f:
    json.dump({"bots": entries}, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY
}

export_automations() {
  CURRENT_STEP="export_automations"
  python3 - "$ORCA_BOTS_DIR" "$ORCA_PROFILE_DB" "$AUTOMATIONS_DIR" "$EXCLUDE_FILE" "$ORCA_BIN" <<'PY'
import datetime, json, os, shutil, sqlite3, subprocess, sys

bots_dir, profile_db, out_dir, exclude_file, orca_bin = sys.argv[1:6]

excluded = set()
if os.path.exists(exclude_file):
    excluded = {line.strip() for line in open(exclude_file) if line.strip() and not line.startswith("#")}

bot_id_to_name = {}
if os.path.isdir(bots_dir):
    for name in sorted(os.listdir(bots_dir)):
        bj = os.path.join(bots_dir, name, "bot.json")
        if os.path.isfile(bj):
            try:
                bid = json.load(open(bj)).get("id")
                if bid:
                    bot_id_to_name[bid] = name
            except Exception:
                pass

raw_automations = None
source_kind = None

try:
    if os.path.isfile(orca_bin):
        b_res = subprocess.run([orca_bin, "bot", "list", "--json"], capture_output=True, text=True, timeout=10)
        if b_res.returncode == 0:
            b_data = json.loads(b_res.stdout)
            if b_data.get("ok"):
                for b in b_data.get("result", {}).get("bots", []):
                    if b.get("id") and b.get("name"):
                        bot_id_to_name[b["id"]] = b["name"]
        a_res = subprocess.run([orca_bin, "automations", "list", "--json"], capture_output=True, text=True, timeout=15)
        if a_res.returncode == 0:
            a_data = json.loads(a_res.stdout)
            if a_data.get("ok"):
                raw_automations = a_data.get("result", {}).get("automations", [])
                source_kind = "orca-cli"
except Exception:
    pass

if raw_automations is None and os.path.isfile(profile_db):
    conn = sqlite3.connect(f"file:{profile_db}?mode=ro", uri=True)
    try:
        cur = conn.cursor()
        row_b = cur.execute("SELECT payload FROM profile_state_documents WHERE domain='bots'").fetchone()
        if row_b and row_b[0]:
            b_payload = json.loads(row_b[0])
            b_list = b_payload if isinstance(b_payload, list) else b_payload.get("bots", [])
            for b in b_list:
                if isinstance(b, dict) and b.get("id") and b.get("name"):
                    bot_id_to_name[b["id"]] = b["name"]
        row_a = cur.execute("SELECT payload FROM profile_state_documents WHERE domain='automations'").fetchone()
        if row_a and row_a[0]:
            a_payload = json.loads(row_a[0])
            raw_automations = a_payload if isinstance(a_payload, list) else a_payload.get("automations", [])
            source_kind = "profile-db-fallback"
    finally:
        conn.close()

if raw_automations is None:
    raw_automations = []
    source_kind = "empty"

def fmt_ms_iso(ms):
    if not ms:
        return None
    tz = datetime.timezone(datetime.timedelta(hours=8))
    return datetime.datetime.fromtimestamp(ms / 1000.0, tz=tz).isoformat(timespec="seconds")

normalized = []
for a in raw_automations:
    if not isinstance(a, dict):
        continue
    target_type = a.get("executionTargetType") or "local"
    target_id = a.get("executionTargetId") or "local"
    if target_type != "local" or target_id != "local":
        continue

    bot_obj = a.get("bot") or {}
    bot_id = bot_obj.get("botId")
    bot_name = bot_id_to_name.get(bot_id) if bot_id else None
    if bot_name and bot_name in excluded:
        continue

    item = {
        "name": a.get("name", ""),
        "botName": bot_name,
        "enabled": bool(a.get("enabled", False)),
        "scheduleType": "once" if a.get("once") else "recurring",
        "rrule": a.get("rrule"),
        "timezone": a.get("timezone"),
    }
    if a.get("timezoneExplicit") is not None:
        item["timezoneExplicit"] = bool(a.get("timezoneExplicit"))
    if a.get("once"):
        once_obj = dict(a["once"])
        if "by" in once_obj and isinstance(once_obj["by"], (int, float)):
            once_obj["byIso"] = fmt_ms_iso(once_obj["by"])
            del once_obj["by"]
        item["once"] = once_obj
    if a.get("agentId"):
        item["agentId"] = a["agentId"]
    if bot_obj:
        clean_bot = {}
        for k in ("runsIn", "resultsTo", "agentSetup"):
            if bot_obj.get(k):
                clean_bot[k] = bot_obj[k]
        if isinstance(bot_obj.get("chat"), dict) and bot_obj["chat"].get("title"):
            clean_bot["chat"] = {"title": bot_obj["chat"]["title"]}
        if clean_bot:
            item["bot"] = clean_bot
    for k in ("launchSetup", "precheck", "projectId", "workspaceMode", "baseBranch", "missedRunPolicy"):
        if a.get(k):
            item[k] = a[k]
    if a.get("reuseSession"):
        item["reuseSession"] = True
    if a.get("missedRunGraceMinutes") is not None:
        item["missedRunGraceMinutes"] = a["missedRunGraceMinutes"]
    item["prompt"] = a.get("prompt", "")
    normalized.append(item)

normalized.sort(key=lambda x: ((x.get("botName") or "~non-bot"), x.get("name") or "", str(x.get("rrule") or "")))

os.makedirs(out_dir, exist_ok=True)
by_bot_dir = os.path.join(out_dir, "by-bot")
if os.path.isdir(by_bot_dir):
    shutil.rmtree(by_bot_dir)
os.makedirs(by_bot_dir, exist_ok=True)

with open(os.path.join(out_dir, "automations.json"), "w", encoding="utf-8") as f:
    json.dump({"schemaVersion": 1, "automations": normalized}, f, ensure_ascii=False, indent=2)
    f.write("\n")

grouped = {}
for item in normalized:
    grouped.setdefault(item.get("botName") or "_non-bot", []).append(item)

for key, items in sorted(grouped.items()):
    md_lines = [f"# {key} — Orca Automations ({len(items)})\n"]
    for it in items:
        status = "ENABLED" if it["enabled"] else "DISABLED"
        sched = it["rrule"] if it.get("rrule") else f"once ({(it.get('once') or {}).get('byIso', 'n/a')})"
        md_lines.append(f"## {it['name']}\n")
        md_lines.append(f"- **状态**: `{status}`")
        md_lines.append(f"- **触发**: `{sched}` (`{it.get('timezone') or 'local'}`)")
        if it.get("agentId"):
            md_lines.append(f"- **Agent**: `{it['agentId']}`")
        b = it.get("bot") or {}
        if b.get("runsIn") or b.get("resultsTo"):
            md_lines.append(f"- **运行与回传**: `runsIn={b.get('runsIn', '-')}`, `resultsTo={b.get('resultsTo', '-')}`")
        if b.get("agentSetup"):
            md_lines.append(f"- **覆写启动配置**: `{json.dumps(b['agentSetup'], ensure_ascii=False)}`")
        if it.get("precheck"):
            md_lines.append(f"- **Precheck**: `{it['precheck'].get('command', '')}`")
        md_lines.append("\n```markdown")
        md_lines.append((it.get("prompt") or "").rstrip())
        md_lines.append("```\n")
    with open(os.path.join(by_bot_dir, f"{key}.md"), "w", encoding="utf-8") as f:
        f.write("\n".join(md_lines))

print(f"Exported {len(normalized)} automations via {source_kind}.")
PY
}

scan_staged_content() {
  CURRENT_STEP="security_scan"
  local diff_out
  diff_out="$(git -C "$REPO_DIR" diff --cached --unified=0 -- . ':!scripts/sync-bots.sh' || true)"
  if [[ -z "$diff_out" ]]; then
    return 0
  fi

  # Guard 1: Secret / Token / Private key scan
  local secret_pat='(-----BEGIN [A-Z ]*PRIVATE KEY-----|ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|sk-[A-Za-z0-9]{20,}|mul_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16}|cli_[a-f0-9]{16})'
  if printf '%s\n' "$diff_out" | grep -E "^\+.*${secret_pat}" >/dev/null 2>&1; then
    printf '%s\n' "$diff_out" | grep -nE "^\+.*${secret_pat}" | head -n 10 >&2
    git -C "$REPO_DIR" reset -q
    trap - ERR
    notify_failure "检测到疑似明文密钥或 Token，已拦截提交至 GitHub"
    exit 2
  fi

  # Guard 2: Corporate / internal domain & business leakage guard (strict separation from work)
  local corp_pat='(alipay\.com|alipay-inc\.com|antfin\.com|antgroup(-inc)?\.com|antmultica|yuque\.antfin|gbprod|appxprod|opgroupprod|shenquan|神券|dima\.|deepinsight\.alipay|code\.alipay)'
  if printf '%s\n' "$diff_out" | grep -iE "^\+.*${corp_pat}" >/dev/null 2>&1; then
    printf '%s\n' "$diff_out" | grep -inE "^\+.*${corp_pat}" | head -n 10 >&2
    git -C "$REPO_DIR" reset -q
    trap - ERR
    notify_failure "检测到疑似公司内网/业务敏感关键词，已拦截提交至 GitHub 个人仓"
    exit 3
  fi
}

cmd_backup() {
  local do_push=1
  if [[ "${1:-}" == "--no-push" ]]; then
    do_push=0
  fi

  mkdir -p "$ORCA_BOTS_DIR" "$BACKUP_BOTS_DIR"

  CURRENT_STEP="rsync"
  local synced=()
  for bot_path in "$ORCA_BOTS_DIR"/*; do
    [[ -d "$bot_path" ]] || continue
    local name
    name="$(basename "$bot_path")"
    if is_excluded_bot "$name"; then
      continue
    fi
    mkdir -p "$BACKUP_BOTS_DIR/$name"
    rsync -a --delete "${RSYNC_EXCLUDES[@]}" "$bot_path/" "$BACKUP_BOTS_DIR/$name/"
    synced+=("$name")
  done

  generate_manifest
  export_automations

  CURRENT_STEP="git_stage"
  git -C "$REPO_DIR" add -A

  if [[ -z "$(git -C "$REPO_DIR" status --porcelain)" ]]; then
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] No changes in personal Orca bots & automations (${#synced[@]} bots checked)."
    return 0
  fi

  scan_staged_content

  CURRENT_STEP="git_commit"
  local changed_scopes
  changed_scopes="$(git -C "$REPO_DIR" diff --cached --name-only | awk -F/ '$1=="bots"{print $2} $1=="automations"{print "automations"}' | sort -u | paste -sd ',' -)"
  [[ -n "$changed_scopes" ]] || changed_scopes="config"

  local ts
  ts="$(date '+%Y-%m-%d %H:%M')"
  git -C "$REPO_DIR" commit -m "chore(bots): sync ${changed_scopes} (${ts})"

  if [[ "$do_push" -eq 1 ]]; then
    CURRENT_STEP="git_push"
    if ! git -C "$REPO_DIR" remote get-url origin >/dev/null 2>&1; then
      echo "[$(date '+%Y-%m-%d %H:%M:%S')] Committed locally (origin remote not configured yet): ${changed_scopes}"
      return 0
    fi
    git -C "$REPO_DIR" push origin HEAD:main
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] Synced & pushed to GitHub: ${changed_scopes}"
  else
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] Committed locally (--no-push): ${changed_scopes}"
  fi
}

cmd_restore() {
  CURRENT_STEP="restore"
  local target="${1:-}"
  if [[ -z "$target" ]]; then
    echo "Usage: $0 restore <bot-name|--all>" >&2
    exit 1
  fi
  local targets=()
  if [[ "$target" == "--all" ]]; then
    for d in "$BACKUP_BOTS_DIR"/*; do
      [[ -d "$d" ]] && targets+=("$(basename "$d")")
    done
  else
    [[ -d "$BACKUP_BOTS_DIR/$target" ]] || { echo "[ERROR] Backup not found: $target" >&2; exit 1; }
    targets+=("$target")
  fi
  for name in "${targets[@]}"; do
    local dest="$ORCA_BOTS_DIR/$name"
    if [[ ! -d "$dest" ]]; then
      echo "[WARN] $dest does not exist yet. Create bot '$name' on this Orca host first, then re-run restore."
      continue
    fi
    rsync -a "${RSYNC_EXCLUDES[@]}" "$BACKUP_BOTS_DIR/$name/" "$dest/"
    echo "Restored: $name -> $dest"
  done
}

cmd_restore_automations() {
  CURRENT_STEP="restore_automations"
  local match_enabled=0
  [[ "${1:-}" == "--match-enabled" ]] && match_enabled=1
  local json_path="$AUTOMATIONS_DIR/automations.json"
  [[ -f "$json_path" ]] || { echo "[ERROR] Not found: $json_path" >&2; exit 1; }

  python3 - "$json_path" "$match_enabled" "$ORCA_BIN" <<'PY'
import json, subprocess, sys
json_path, match_enabled, orca_bin = sys.argv[1], int(sys.argv[2]), sys.argv[3]
saved = json.load(open(json_path)).get("automations", [])
existing_names = {a.get("name") for a in json.loads(subprocess.check_output([orca_bin, "automations", "list", "--json"], text=True)).get("result", {}).get("automations", [])}
available_bots = {b.get("name") for b in json.loads(subprocess.check_output([orca_bin, "bot", "list", "--json"], text=True)).get("result", {}).get("bots", [])}
created = skipped = 0
for item in saved:
    name = item.get("name", "")
    if name in existing_names or item.get("scheduleType") == "once" or not item.get("rrule"):
        skipped += 1; continue
    bot_name = item.get("botName")
    if bot_name and bot_name not in available_bots:
        print(f"[WARN] Missing bot '{bot_name}', skip: {name}"); skipped += 1; continue
    cmd = [orca_bin, "automations", "create", "--name", name, "--trigger", item["rrule"], "--prompt", item.get("prompt", ""), "--json"]
    if item.get("timezone"): cmd += ["--timezone", item["timezone"]]
    if item.get("missedRunGraceMinutes") is not None: cmd += ["--missed-run-grace-minutes", str(item["missedRunGraceMinutes"])]
    if item.get("precheck") and item["precheck"].get("command"): cmd += ["--precheck", item["precheck"]["command"]]
    if bot_name:
        cmd += ["--bot", bot_name]
        b = item.get("bot") or {}
        runs_in = b.get("runsIn") or "chat"
        cmd += ["--runs-in", "new" if runs_in == "new" else "chat"]
        if b.get("resultsTo"): cmd += ["--results-to", b["resultsTo"]]
    elif item.get("agentId"):
        cmd += ["--provider", item["agentId"]]
    cmd.append("--enabled" if (match_enabled and item.get("enabled")) else "--disabled")
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode == 0: created += 1; print(f"[OK] {name}")
    else: print(f"[FAIL] {name}: {res.stderr.strip() or res.stdout.strip()}", file=sys.stderr)
print(f"Done: created={created}, skipped={skipped}")
PY
}

cmd_status() {
  echo "Repo: $REPO_DIR"
  echo "Source: $ORCA_BOTS_DIR"
  echo "Remote: $(git -C "$REPO_DIR" remote get-url origin 2>/dev/null || echo '(not configured)')"
  git -C "$REPO_DIR" status -sb
}

case "${1:-backup}" in
  backup) shift || true; cmd_backup "$@" ;;
  restore) shift || true; cmd_restore "$@" ;;
  restore-automations) shift || true; cmd_restore_automations "$@" ;;
  status) cmd_status ;;
  *) echo "Usage: $0 [backup [--no-push] | restore <bot-name|--all> | restore-automations [--match-enabled] | status]" >&2; exit 1 ;;
esac
