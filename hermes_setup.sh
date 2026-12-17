#!/usr/bin/env bash
# One-shot, standalone bootstrap for the Hermes portable-layer git repo (Shape C
# in hermes-agent/references/multi-machine-and-transfer.md).
#
# Self-contained: no files from the repo are needed, so it can be downloaded on
# its own and run, or piped straight into bash:
#   bash hermes_setup.sh                      # default remote/key, fresh or existing
#   bash hermes_setup.sh --remote git@github.com:USER/REPO.git
#   GITHUB_TOKEN=ghp_... bash hermes_setup.sh # also registers the deploy key via API
#   curl -fsSL -H "Authorization: Bearer $GITHUB_TOKEN" \
#     https://raw.githubusercontent.com/07mel/hermes-setup/main/hermes_setup.sh \
#     | bash -s -- [--remote ...] [--key ...] [--force]
# (anonymous curl of that URL only works while 07mel/hermes-setup is public;
#  it is private today - either send the Authorization header, or download the
#  file in the logged-in browser via the file page's "Download raw file" button)
# Needs only bash, git, ssh, curl (all present in Git for Windows / git-bash).
#
# Piped execution safety: every external command below redirects stdin from
# /dev/null. Without that, ssh/git inherit the pipe that bash is still reading
# this script from, swallow the remaining bytes, and the run stops silently
# after the key step with rc 0.
#
# What it does, idempotently:
#   1. finds $HERMES_HOME, or creates the default one if Hermes has never run here
#   2. creates an ed25519 SSH deploy key at ~/.ssh/hermes_home_deploy if missing,
#      restricts it to the current user (icacls on Windows)
#   3. optionally registers the public key as a write deploy key (GITHUB_TOKEN)
#   4. proves SSH auth, then configures the repo: SSH remote, core.sshCommand,
#      no credential.helper, core.autocrlf false
#   5. fresh home -> fetch + reset to origin/main; existing repo -> pull --rebase
#   6. verifies the tracked tree contains no state/secret paths
# Exits 3 with the public key printed when the machine still has to be authorised.
set -euo pipefail

usage() {
  cat <<'USAGEEOF'
Usage: hermes_setup.sh [--remote URL] [--key PATH] [--force]

  --remote URL   git remote to adopt (default git@github.com:07mel/hermes-home.git)
  --key PATH     SSH deploy key (default ~/.ssh/hermes_home_deploy), created if missing
  --force        proceed even when tracked files are dirty (existing repo)
Env: HERMES_HOME (target home), GITHUB_TOKEN (register the deploy key via the API),
     HERMES_SYNC_REMOTE, HERMES_SYNC_KEY.
Exit codes: 0 ok, 1 no home, 2 bad args, 3 machine not authorised (pubkey printed),
            4 dirty tracked files, 5 tracked state/secret paths found.
USAGEEOF
}

REMOTE="${HERMES_SYNC_REMOTE:-git@github.com:07mel/hermes-home.git}"
KEY="${HERMES_SYNC_KEY:-$HOME/.ssh/hermes_home_deploy}"
FORCE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --remote) [ $# -ge 2 ] || { usage >&2; exit 2; }; REMOTE="$2"; shift 2 ;;
    --key)    [ $# -ge 2 ] || { usage >&2; exit 2; }; KEY="$2"; shift 2 ;;
    --force)  FORCE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

# ---- 1. locate HERMES_HOME -------------------------------------------------
if [ -n "${HERMES_HOME:-}" ] && [ -d "$HERMES_HOME" ]; then
  H="$HERMES_HOME"
elif [ -d "$HOME/AppData/Local/hermes" ]; then
  H="$HOME/AppData/Local/hermes"
elif [ -d "$HOME/.hermes" ]; then
  H="$HOME/.hermes"
elif [ -d "$HOME/AppData/Local" ]; then
  H="$HOME/AppData/Local/hermes"          # Windows default, never used yet
  mkdir -p "$H"; echo "created empty Hermes home: $H"
else
  H="$HOME/.hermes"
  mkdir -p "$H"; echo "created empty Hermes home: $H"
fi
H="$(cd "$H" && pwd)"
echo "HERMES_HOME: $H"

# ---- 2. deploy key ---------------------------------------------------------
mkdir -p "$(dirname "$KEY")"
if [ ! -f "$KEY" ]; then
  ssh-keygen -t ed25519 -N "" -C "hermes-home-deploy-$(hostname -s </dev/null 2>/dev/null || echo host)" -f "$KEY" -q </dev/null
  echo "generated deploy key: $KEY"
else
  echo "deploy key exists: $KEY"
fi
if command -v icacls >/dev/null 2>&1; then
  icacls "$(cygpath -w "$KEY" 2>/dev/null || echo "$KEY")" /inheritance:r /grant:r "$(whoami):(R)" >/dev/null 2>&1 </dev/null || true
fi
PUB="$(cat "$KEY.pub" </dev/null)"

# ---- 3. optional registration via API --------------------------------------
if [ -n "${GITHUB_TOKEN:-}" ]; then
  slug="${REMOTE#*:}"; slug="${slug%.git}"     # git@github.com:u/r.git -> u/r
  case "$REMOTE" in *git@github.com:*) ;; *) slug="" ;; esac
  if [ -n "$slug" ]; then
    body=$(printf '{"title":"hermes-home-deploy-%s","key":"%s","read_only":false}' \
      "$(hostname -s </dev/null 2>/dev/null || echo host)" "$PUB")
    code=$(curl -s </dev/null -o /dev/null -w '%{http_code}' -X POST \
      -H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/vnd.github+json" \
      -H "Content-Type: application/json" -d "$body" \
      "https://api.github.com/repos/$slug/keys" </dev/null)
    case "$code" in
      201) echo "deploy key registered on $slug" ;;
      422) echo "deploy key already present on $slug" ;;
      *)   echo "deploy key registration returned HTTP $code (continuing to auth check)" ;;
    esac
  fi
fi

# ---- 4. prove SSH auth -----------------------------------------------------
# ssh -T exits 1 even on success (no shell), so capture output; never pipe it
# under `set -o pipefail` or the pipeline status reads as failure.
ssh_out="$(ssh -i "$KEY" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -T git@github.com </dev/null 2>&1 || true)"
case "$ssh_out" in
  *"successfully authenticated"*) ;;
  *)
    echo
    echo "SSH auth with $KEY did not succeed. A deploy key is probably not registered."
    echo "Give this machine's public key write access to the repo:"
    echo "  Settings -> Deploy keys -> Add deploy key -> tick 'Allow write access'"
    echo "  $(echo "$REMOTE" | sed -E 's|^git@github.com:(.*)\.git$|https://github.com/\1/settings/keys|')"
    echo
    echo "$PUB"
    exit 3 ;;
esac
echo "SSH deploy key accepted for $REMOTE"

# ---- 5. configure repo -----------------------------------------------------
g() { git "$@" </dev/null; }
export GIT_TERMINAL_PROMPT=0
cd "$H"
[ -d .git ] || { g init -b main -q; echo "initialised repo in $H"; }
g config --local --unset credential.helper 2>/dev/null || true
g config --local core.autocrlf false
g config --local core.sshCommand "ssh -i $(cygpath -m "$KEY" 2>/dev/null || echo "$KEY") -o IdentitiesOnly=yes"
if g remote get-url origin >/dev/null 2>&1; then
  g remote set-url origin "$REMOTE"
else
  g remote add origin "$REMOTE"
fi
g fetch -q origin

if ! g rev-parse --verify -q HEAD >/dev/null; then
  # fresh home: adopt the remote's tree over whatever stock files hermes setup made
  g symbolic-ref HEAD refs/heads/main
  g reset --hard origin/main -q
  echo "adopted origin/main into $H"
else
  if [ -n "$(g status --porcelain)" ] && [ "$FORCE" -ne 1 ]; then
    echo "local changes present in tracked files:" >&2
    g status --short >&2
    echo "re-run with --force, or commit/push them first (scripts/hermes_sync push)." >&2
    exit 4
  fi
  g pull --rebase --autostash -q origin main
  echo "updated to $(g log -1 --oneline)"
fi
g branch --set-upstream-to=origin/main main >/dev/null 2>&1 || true

# ---- 6. verify the tracked tree -------------------------------------------
hits="$(g ls-files | grep -Ei '\.db$|\.lock$|(^|/)(google_token|auth|devices)\.json$|(^|/)\.env$|vault\.(json\.enc|key)$|(^|/)venv/|\.pyc$|__pycache__|\.hub/' || true)"
if [ -n "$hits" ]; then
  echo "WARNING: tracked state/secret-like paths found:" >&2
  echo "$hits" >&2
  exit 5
fi
echo "tracked files: $(g ls-files | wc -l) | state/secret paths: 0"
g status -sb | head -1

# ---- 7. per-machine runtime pieces ----------------------------------------
# Venvs, DPAPI-sealed tokens and plugin runtime data never sync; rebuild the
# pieces the tracked scripts need. Currently: scripts/tuya_bulb.py needs
# tinytuya inside tuya/venv.
if [ -f "$H/scripts/tuya_bulb.py" ] && [ ! -d "$H/tuya/venv" ]; then
  py=""
  for cand in python3.11 python3.12 python3 python; do
    command -v "$cand" >/dev/null 2>&1 && { py="$cand"; break; }
  done
  # native interpreters cannot parse MSYS /c/... paths: hand them C:/... form
  HN="$(cygpath -m "$H" 2>/dev/null || echo "$H")"
  if [ -n "$py" ]; then
    echo "creating tuya venv with $py ..."
    "$py" -m venv "$HN/tuya/venv" </dev/null
    vpy="$HN/tuya/venv/Scripts/python.exe"; [ -f "$vpy" ] || vpy="$HN/tuya/venv/bin/python"
    if [ -f "$vpy" ]; then
      "$vpy" -m pip install -q --disable-pip-version-check tinytuya </dev/null >/dev/null 2>&1 \
        && echo "tuya venv ready: $vpy (tinytuya installed)" \
        || echo "WARNING: tinytuya install failed; run: $vpy -m pip install tinytuya"
    else
      echo "WARNING: venv creation produced no interpreter under $HN/tuya/venv"
    fi
  else
    echo "WARNING: no python interpreter found; create the tuya venv by hand:"
    echo "  python -m venv \"$HN/tuya/venv\" && \"$HN/tuya/venv/Scripts/python.exe\" -m pip install tinytuya"
  fi
fi

cat <<EOF

Done. Remaining per-machine steps (not synced on purpose):
  - .env: copy from the other machine once (secrets are never committed)
  - Google OAuth: re-run setup on this machine (DPAPI tokens are machine-bound)
  - tuya/venv: created above when a python interpreter was found; tuya/devices.json (device keys) is still per-machine
  - plugin data: plugin-data/ runtime caches are not synced, plugins/ code is
  - cron: do not run the same job on both machines
Daily: scripts/hermes_sync pull before work, scripts/hermes_sync push before leaving.
EOF
