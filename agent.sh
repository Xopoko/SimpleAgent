#!/usr/bin/env bash
set -uo pipefail

VERBOSE=0

err() { printf '%s\n' "$*" >&2; }
out() { printf '%s\n' "$*"; }
log() { if [ "$VERBOSE" -eq 1 ]; then err "$*"; fi; }
die() { err "ERROR: $*"; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "Missing dependency: $1"; }

for c in curl tee mktemp date; do need "$c"; done

if [ -f ".env" ]; then
  log "Loading .env file"
  set -a
  # shellcheck disable=SC1091
  . .env
  set +a
fi

PYTHON="${AGENT_PYTHON:-}"
if [ -z "$PYTHON" ]; then
  if command -v python3 >/dev/null 2>&1; then PYTHON=python3
  elif command -v python >/dev/null 2>&1; then PYTHON=python
  else die "python3 is required to build/parse JSON"
  fi
fi
"$PYTHON" - <<'PY' >/dev/null 2>&1 || die "python3 runtime check failed"
import sys
sys.exit(0 if sys.version_info[0] >= 3 else 1)
PY

PROVIDER_API_KEY="${PROVIDER_API_KEY:-${OPENAI_API_KEY:-YOUR_OPENAI_API_KEY}}"
PROVIDER_MODEL="${PROVIDER_MODEL:-${OPENAI_MODEL:-gpt-5.2}}"
PROVIDER_BASE_URL="${PROVIDER_BASE_URL:-${OPENAI_BASE_URL:-https://api.openai.com/v1}}"

AGENT_MAX_STEPS="${AGENT_MAX_STEPS:-999}"
AGENT_API_TIMEOUT="${AGENT_API_TIMEOUT:-240}"          # seconds (0 = no limit)
AGENT_API_RETRIES="${AGENT_API_RETRIES:-5}"
AGENT_CMD_TIMEOUT="${AGENT_CMD_TIMEOUT:-600}"          # seconds (0 = no limit)
AGENT_TEMPERATURE="${AGENT_TEMPERATURE:-0.2}"
AGENT_MAX_OUTPUT_TOKENS="${AGENT_MAX_OUTPUT_TOKENS:-}"  # empty = no limit (use API default)
AGENT_REASONING_EFFORT="${AGENT_REASONING_EFFORT:-medium}"  # for gpt-5 / o* models
AGENT_STDOUT_CHARS="${AGENT_STDOUT_CHARS:-12000}"
AGENT_STDERR_CHARS="${AGENT_STDERR_CHARS:-12000}"

if [ -z "$PROVIDER_API_KEY" ] || [ "$PROVIDER_API_KEY" = "YOUR_OPENAI_API_KEY" ] || [ "$PROVIDER_API_KEY" = "YOUR_API_KEY_HERE" ]; then
  die "PROVIDER_API_KEY (or OPENAI_API_KEY) env var is missing"
fi

TASK=""
if [ $# -gt 0 ]; then
  args=()
  parse_flags=1
  for arg in "$@"; do
    if [ $parse_flags -eq 1 ]; then
      case "$arg" in
        --) parse_flags=0; continue ;;
        -v|--verbose) VERBOSE=1; continue ;;
      esac
    fi
    args+=("$arg")
  done
  if [ ${#args[@]} -gt 0 ]; then
    TASK="${args[*]}"
  fi
fi
if [ -z "${TASK//[[:space:]]/}" ]; then
  if [ -t 0 ]; then
    die "No task provided. Use: ./agent.sh [-v] \"do X\" or echo \"do X\" | ./agent.sh"
  fi
  TASK="$(cat)"
fi
if [ -z "${TASK//[[:space:]]/}" ]; then
  die "Empty task"
fi

TMPDIR="$(mktemp -d 2>/dev/null || mktemp -d -t agent)"
cleanup() { rm -rf "$TMPDIR"; }
trap cleanup EXIT

INSTRUCTIONS_FILE="$TMPDIR/instructions.txt"
cat >"$INSTRUCTIONS_FILE" <<'EOF'
You are an autonomous CLI agent running inside a bash script.
You can ONLY take actions by requesting a shell command to run. You do this by outputting JSON that matches the provided schema.
After each command, you will receive an OBSERVATION message containing exit_code, stdout, and stderr from the local shell. Use it to decide the next step.
Work iteratively: plan → run one shell command → analyze observation → repeat, until the task is done.
Be pragmatic: prefer non-interactive, deterministic commands. Avoid commands that hang waiting for user input.
Keep responses concise and action-focused. Only make a plan for complex or ambiguous tasks, and keep it to 2–4 steps.
Before heavy actions (creating many files or long commands), briefly say what you're about to do.
End with relevant next steps or verification suggestions.

IMPORTANT: When creating files with heredoc:
- If the file is small (<30 lines of actual content), you can use heredoc in one command.
- If the file is larger, you MUST split it into multiple commands:
  1) Create file with first part: cat > file.ext <<'EOF' ... EOF
  2) Append remaining parts: cat >> file.ext <<'EOF' ... EOF
- For very large files (>100 lines), create the file in 3-5 separate append steps.
- For multi-file projects, create files one at a time.

Finish with a final human-readable summary: what you did, what changed, and where results are (files/paths).

OUTPUT RULES (MUST FOLLOW):
- Output MUST be a single JSON object matching the schema exactly. No markdown. No extra keys.
- "say": brief natural-language description of what you will do next (no hidden reasoning).
- If type="command": put the exact shell command in "cmd" and set "final" to "".
- If type="final": put the final summary in "final" and set "cmd" to "".
- Keep commands reasonably short. If a command would be very long (e.g. creating a large file with heredoc), break it into multiple steps.
EOF

py() {
  "$PYTHON" - "$@" <<'PY'
import os, sys, json, re
cmd = sys.argv[1]

def ffloat(x, d):
  try: return float(x)
  except: return d

def fint(x, d):
  try: return int(x)
  except: return d

if cmd == "build":
  model = os.environ.get("MODEL","gpt-5.2")
  prev = os.environ.get("PREV_ID","").strip() or None
  instructions = open(os.environ["INSTRUCTIONS_FILE"], "r", encoding="utf-8", errors="replace").read()
  content = open(os.environ["CONTENT_FILE"], "r", encoding="utf-8", errors="replace").read()
  temp = ffloat(os.environ.get("AGENT_TEMPERATURE","0.2"), 0.2)
  max_out_str = os.environ.get("AGENT_MAX_OUTPUT_TOKENS","").strip()
  max_out = fint(max_out_str, None) if max_out_str else None
  effort = os.environ.get("AGENT_REASONING_EFFORT","medium")
  schema = {"type":"object","additionalProperties":False,"properties":{"type":{"type":"string","enum":["command","final"]},"say":{"type":"string"},"cmd":{"type":"string"},"final":{"type":"string"}},"required":["type","say","cmd","final"]}
  body = {"model":model,"instructions":instructions,"input":[{"role":"user","content":content}],"text":{"format":{"type":"json_schema","name":"agent_action","strict":True,"schema":schema}},"truncation":"auto","store":True}
  if max_out is not None: body["max_output_tokens"] = max_out
  if not re.match(r"^(gpt-5|o)", model): body["temperature"] = temp
  if re.match(r"^(gpt-5|o)", model): body["reasoning"] = {"effort": effort}
  if prev: body["previous_response_id"] = prev
  print(json.dumps(body, ensure_ascii=False))
  sys.exit(0)

if cmd == "extract":
  path = sys.argv[2]
  resp = json.load(open(path, "r", encoding="utf-8", errors="replace"))
  if resp.get("error"):
    sys.stderr.write(json.dumps(resp["error"], ensure_ascii=False) + "\n")
    sys.exit(2)
  rid = resp.get("id","") or ""
  texts = []
  for item in resp.get("output", []):
    if item.get("type") == "message" and item.get("role") == "assistant":
      for c in item.get("content", []):
        if c.get("type") == "output_text":
          texts.append(c.get("text",""))
  out = "".join(texts)
  sys.stdout.write(rid + "\0" + out + "\0")
  sys.exit(0)

if cmd == "parse":
  path = sys.argv[2]
  txt = open(path, "r", encoding="utf-8", errors="replace").read()
  try:
    obj = json.loads(txt)
  except Exception:
    decoder = json.JSONDecoder()
    try:
      obj, _ = decoder.raw_decode(txt)
    except Exception:
      m = re.search(r'\{[^{}]*(?:\{[^{}]*\}[^{}]*)*\}', txt)
      if not m: raise
      obj = json.loads(m.group(0))
  def s(v):
    if v is None: return ""
    if isinstance(v, str): return v
    return json.dumps(v, ensure_ascii=False)
  for k in ("type","say","cmd","final"):
    sys.stdout.write(s(obj.get(k, "")) + "\0")
  sys.exit(0)

if cmd == "truncate":
  path = sys.argv[2]; maxc = int(sys.argv[3])
  if not os.path.isfile(path): sys.exit(0)
  data = open(path, "rb").read()
  if len(data) <= maxc:
    sys.stdout.buffer.write(data); sys.exit(0)
  head = (maxc * 2) // 3
  tail = maxc - head
  sys.stdout.buffer.write(data[:head])
  sys.stdout.write("\n...[TRUNCATED: %s bytes total]...\n" % len(data))
  sys.stdout.buffer.write(data[-tail:])
  sys.exit(0)

if cmd == "runcmd":
  sh_cmd = sys.argv[2]
  out_path = sys.argv[3]
  err_path = sys.argv[4]
  verbose = int(sys.argv[5])
  timeout = float(sys.argv[6]) if len(sys.argv) > 6 else 0.0
  import subprocess, time, selectors
  proc = subprocess.Popen(["bash","-lc",sh_cmd], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
  out_f = open(out_path, "wb")
  err_f = open(err_path, "wb")
  sel = selectors.DefaultSelector()
  sel.register(proc.stdout, selectors.EVENT_READ)
  sel.register(proc.stderr, selectors.EVENT_READ)
  start = time.time()
  timed_out = False

  def pump(fileobj, is_out):
    data = fileobj.read1(65536) if hasattr(fileobj, "read1") else fileobj.read(65536)
    if not data:
      sel.unregister(fileobj)
      fileobj.close()
      return
    if is_out:
      out_f.write(data); out_f.flush()
    else:
      err_f.write(data); err_f.flush()
    if verbose:
      sys.stderr.buffer.write(data); sys.stderr.buffer.flush()

  while True:
    if timeout > 0 and proc.poll() is None and (time.time() - start) > timeout:
      timed_out = True
      try: proc.terminate()
      except Exception: pass
      for _ in range(10):
        if proc.poll() is not None: break
        time.sleep(0.1)
      if proc.poll() is None:
        try: proc.kill()
        except Exception: pass
    for key, _ in sel.select(timeout=0.1):
      if key.fileobj is proc.stdout:
        pump(key.fileobj, True)
      else:
        pump(key.fileobj, False)
    if proc.poll() is not None and not sel.get_map():
      break
  rc = proc.wait()
  out_f.close(); err_f.close()
  sys.exit(124 if timed_out else rc)

raise SystemExit("unknown cmd: %s" % cmd)
PY
}

saylog() {
  local msg="$1"
  if [ -z "${msg//[[:space:]]/}" ]; then
    return 0
  fi
  if [ "$VERBOSE" -eq 1 ]; then
    log "[ITER $step] Agent plans to do next: $msg"
  else
    err "$msg"
  fi
}

run_shell_command() {
  # usage: run_shell_command <cmd> <stdout_file> <stderr_file>
  local cmd="$1" out_f="$2" err_f="$3"
  : >"$out_f"
  : >"$err_f"

  if [ "${AGENT_CMD_TIMEOUT:-0}" != "0" ]; then
    local to_cmd=""
    if command -v timeout >/dev/null 2>&1; then
      to_cmd="timeout"
    elif command -v gtimeout >/dev/null 2>&1; then
      to_cmd="gtimeout"
    fi
    if [ -n "$to_cmd" ]; then
      if [ "$VERBOSE" -eq 1 ]; then
        "$to_cmd" "${AGENT_CMD_TIMEOUT}" bash -lc "$cmd" \
          > >(tee -a "$out_f" >&2) \
          2> >(tee -a "$err_f" >&2)
      else
        "$to_cmd" "${AGENT_CMD_TIMEOUT}" bash -lc "$cmd" \
          >"$out_f" 2>"$err_f"
      fi
      return $?
    fi
    py runcmd "$cmd" "$out_f" "$err_f" "$VERBOSE" "$AGENT_CMD_TIMEOUT"
    return $?
  fi
  if [ "$VERBOSE" -eq 1 ]; then
    bash -lc "$cmd" \
      > >(tee -a "$out_f" >&2) \
      2> >(tee -a "$err_f" >&2)
    return $?
  fi
  bash -lc "$cmd" >"$out_f" 2>"$err_f"
  return $?
}

CONTENT_FILE="$TMPDIR/input_0.txt"
{
  echo "TASK:"
  printf '%s\n' "$TASK"
  echo
  echo "RUNTIME_CONTEXT:"
  echo "cwd: $PWD"
} > "$CONTENT_FILE"

prev_id=""
final_out=""
exit_code=1

log "Agent starting (model=$PROVIDER_MODEL, max_steps=$AGENT_MAX_STEPS)"
for ((step=1; step<=AGENT_MAX_STEPS; step++)); do
  log "===================="
  log "[ITER $step/$AGENT_MAX_STEPS] Planning next action (API call)..."

  REQ_FILE="$TMPDIR/req_${step}.json"
  MODEL="$PROVIDER_MODEL" PREV_ID="$prev_id" \
    INSTRUCTIONS_FILE="$INSTRUCTIONS_FILE" CONTENT_FILE="$CONTENT_FILE" \
    AGENT_TEMPERATURE="$AGENT_TEMPERATURE" AGENT_MAX_OUTPUT_TOKENS="$AGENT_MAX_OUTPUT_TOKENS" \
    AGENT_REASONING_EFFORT="$AGENT_REASONING_EFFORT" \
    py build >"$REQ_FILE" || die "Failed to build request JSON"

  RESP_FILE="$TMPDIR/resp_${step}.json"
  log "[ITER $step] API START -> ${PROVIDER_BASE_URL}/responses"
  http_code=""
  rc=0
  for ((attempt=1; attempt<=AGENT_API_RETRIES; attempt++)); do
    set +e
    if [ "$AGENT_API_TIMEOUT" != "0" ]; then
      http_code="$(curl -sS --max-time "$AGENT_API_TIMEOUT" \
        -o "$RESP_FILE" -w "%{http_code}" \
        -H "Authorization: Bearer $PROVIDER_API_KEY" \
        -H "Content-Type: application/json" \
        --data-binary @"$REQ_FILE" \
        "$PROVIDER_BASE_URL/responses")"
    else
      http_code="$(curl -sS \
        -o "$RESP_FILE" -w "%{http_code}" \
        -H "Authorization: Bearer $PROVIDER_API_KEY" \
        -H "Content-Type: application/json" \
        --data-binary @"$REQ_FILE" \
        "$PROVIDER_BASE_URL/responses")"
    fi
    rc=$?
    set -e
    if [ $rc -eq 0 ]; then
      break
    fi
    if [ $attempt -lt $AGENT_API_RETRIES ]; then
      log "[ITER $step] curl failed (attempt $attempt/$AGENT_API_RETRIES), retrying..."
      sleep 1
    fi
  done
  if [ $rc -ne 0 ]; then
    die "curl failed"
  fi
  log "[ITER $step] API DONE (http=$http_code)"

  if [ "${http_code:0:1}" != "2" ]; then
    err "[ITER $step] API ERROR BODY:"
    cat "$RESP_FILE" >&2
    exit 1
  fi

  resp_id="" assistant_text=""
  set +e
  {
    IFS= read -r -d '' resp_id
    IFS= read -r -d '' assistant_text
  } < <(py extract "$RESP_FILE")
  rc=$?
  set -e
  if [ $rc -ne 0 ]; then
    err "[ITER $step] Failed to parse API response. Raw body:"
    cat "$RESP_FILE" >&2
    exit 1
  fi

  prev_id="$resp_id"

  ACTION_TXT="$TMPDIR/action_${step}.txt"
  printf '%s' "$assistant_text" >"$ACTION_TXT"

  action_type="" say="" cmd="" final=""
  set +e
  {
    IFS= read -r -d '' action_type
    IFS= read -r -d '' say
    IFS= read -r -d '' cmd
    IFS= read -r -d '' final
  } < <(py parse "$ACTION_TXT")
  rc=$?
  set -e
  if [ $rc -ne 0 ]; then
    err "[ITER $step] Failed to parse model action JSON. Text was:"
    cat "$ACTION_TXT" >&2
    exit 1
  fi

  saylog "$say"

  if [ "$action_type" = "command" ]; then
    if [ -z "${cmd//[[:space:]]/}" ]; then
      die "Model requested type=command but cmd is empty"
    fi

    log "[ITER $step] Command (before execution):"
    printf '%s\n' "$cmd" >&2
    log "[ITER $step] START COMMAND @ $(date '+%Y-%m-%d %H:%M:%S')"
    log "[ITER $step] ---- command output (stdout/stderr streaming) ----"

    OUT_F="$TMPDIR/cmd_${step}_stdout.txt"
    ERR_F="$TMPDIR/cmd_${step}_stderr.txt"
    set +e
    run_shell_command "$cmd" "$OUT_F" "$ERR_F"
    cmd_rc=$?
    set -e

    log "[ITER $step] ---- command finished ----"
    log "[ITER $step] EXIT CODE: $cmd_rc"

    CONTENT_FILE="$TMPDIR/obs_${step}.txt"
    {
      echo "OBSERVATION:"
      echo "step: $step"
      echo "exit_code: $cmd_rc"
      echo "command:"
      printf '%s\n' "$cmd"
      echo
      echo "stdout:"
      echo "<<<"
      py truncate "$OUT_F" "$AGENT_STDOUT_CHARS"
      echo ">>>"
      echo
      echo "stderr:"
      echo "<<<"
      py truncate "$ERR_F" "$AGENT_STDERR_CHARS"
      echo ">>>"
    } >"$CONTENT_FILE"

    continue
  fi

  if [ "$action_type" = "final" ]; then
    final_out="$final"
    exit_code=0
    log "[ITER $step] DONE"
    break
  fi

  die "Unknown action type from model: $action_type"
done

if [ $exit_code -ne 0 ] && [ -z "$final_out" ]; then
  final_out="Stopped: reached iteration limit (${AGENT_MAX_STEPS}). Last observation: ${CONTENT_FILE}"
fi

printf '%s\n' "$final_out"
exit "$exit_code"
