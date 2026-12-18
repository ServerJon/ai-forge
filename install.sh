#!/usr/bin/env bash
#
# ai-forge installer
# -----------------------------------------------------------------------------
# Interactive installer for ai-forge skills and agents.
#
#   ./install.sh -p /path/to/your-project
#
# Behaviour (see install.md for the full spec):
#   * Requires a target project path (-p flag or interactive prompt).
#   * Presents an arrow-key / spacebar checkbox tree of agents, skills and
#     helper commands.
#   * Resolves dependencies, skips already-installed items, copies the
#     selected SKILL.md / agent files into the project's .agents/ folder,
#     drops a pre-filled AGENTS.md, optionally installs curated missing CLIs
#     (--install-deps or an end-of-run prompt; nvm/pyenv + project PM aware),
#     and prints a summary with next steps.
#
# Compatible with Bash 3.2 (default macOS shell) -- no associative arrays,
# no mapfile.
# -----------------------------------------------------------------------------

# The installer relies on bash features (arrays, `read -rsn`, process
# substitution), so hand over to bash whenever another shell started us:
#   * `sh install.sh` on Linux runs dash, which lacks those features entirely.
#   * `sh install.sh` on macOS runs bash in POSIX mode, where the process
#     substitutions further down are a syntax error.
#   * `zsh install.sh` behaves like the first case.
# AIFORGE_REEXEC breaks the loop if the handover lands in a POSIX shell again.
aiforge_needs_bash=""
if [ -z "${BASH_VERSION:-}" ]; then
  aiforge_needs_bash="yes"
else
  case ":${SHELLOPTS:-}:" in
    *:posix:*) aiforge_needs_bash="yes" ;;
  esac
fi

if [ -n "$aiforge_needs_bash" ]; then
  # "$0" is only a path we can re-run when the script came from a file: piping
  # it into a shell leaves "$0" pointing at the shell binary itself.
  case "${0:-}" in
    *.sh) aiforge_self="$0" ;;
    *) aiforge_self="" ;;
  esac

  if [ -z "${AIFORGE_REEXEC:-}" ] && [ -n "$aiforge_self" ] && [ -r "$aiforge_self" ] &&
    command -v bash >/dev/null 2>&1; then
    AIFORGE_REEXEC=1
    export AIFORGE_REEXEC
    exec bash "$aiforge_self" "$@"
  fi
  printf 'This installer requires bash. Run it as: bash install.sh -p <project-path>\n' >&2
  exit 1
fi

unset aiforge_needs_bash AIFORGE_REEXEC

set -uo pipefail

# Absolute path to this repo (the source of skills/agents).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# -----------------------------------------------------------------------------
# Optional external configuration (layering another project on top)
# -----------------------------------------------------------------------------
# A downstream project (e.g. a company layer that vendors ai-forge as a submodule)
# can reuse this installer as an engine without forking it. The easy way is to
# pass its path with `--extra <path>`: this installer then reads that project's
# config file, lists its skills/agents alongside ai-forge's, merges its MCP
# config, and hides any skills/agents the config marks as superseded.
#
# The config file lives at "<extra-project>/${AIFORGE_EXTRA_CONFIG}" and is a
# plain shell snippet that sets any of the AIFORGE_* variables below. Advanced
# users can also set these variables directly in the environment.
#
#   AIFORGE_EXTRA_ROOTS      Space-separated extra source roots to scan (each with
#                            skills/ and/or agents/). Scanned BEFORE this repo, so
#                            downstream items appear first in the menu. `--extra`
#                            adds the given project here automatically.
#   AIFORGE_EXTRA_LABEL      Label suffix shown next to items from the extra roots.
#   AIFORGE_SELF_LABEL       Label suffix shown next to items from THIS repo
#                            (e.g. " (shared)").
#   AIFORGE_HIDE_SKILLS      Space-separated skill names to hide when they come
#                            from THIS repo (superseded by a downstream skill).
#   AIFORGE_HIDE_AGENTS      Space-separated agent names to hide when they come
#                            from THIS repo (superseded by a downstream agent).
#   AIFORGE_MCP_OVERLAY      Space-separated extra mcp.json files to merge into the
#                            target MCP config (needs jq; falls back to a copy).
#                            `--extra` adds the project's assets/MCPs/mcp.json here.
#   AIFORGE_AGENTS_TEMPLATE  Path to an AGENTS.md template overriding the bundled one.

# Name of the per-project config file that `--extra` looks for.
AIFORGE_EXTRA_CONFIG=".ai-forge.env"

AIFORGE_EXTRA_ROOTS="${AIFORGE_EXTRA_ROOTS:-}"
AIFORGE_EXTRA_LABEL="${AIFORGE_EXTRA_LABEL:-}"
AIFORGE_SELF_LABEL="${AIFORGE_SELF_LABEL:-}"
AIFORGE_HIDE_SKILLS="${AIFORGE_HIDE_SKILLS:-}"
AIFORGE_HIDE_AGENTS="${AIFORGE_HIDE_AGENTS:-}"
AIFORGE_MCP_OVERLAY="${AIFORGE_MCP_OVERLAY:-}"
AIFORGE_AGENTS_TEMPLATE="${AIFORGE_AGENTS_TEMPLATE:-}"

# -----------------------------------------------------------------------------
# Terminal helpers
# -----------------------------------------------------------------------------
if [ -t 1 ] && command -v tput >/dev/null 2>&1 && [ -n "${TERM:-}" ]; then
  C_RESET="$(tput sgr0)"
  C_BOLD="$(tput bold)"
  C_DIM="$(tput dim)"
  C_GREEN="$(tput setaf 2)"
  C_YELLOW="$(tput setaf 3)"
  C_BLUE="$(tput setaf 4)"
  C_RED="$(tput setaf 1)"
  C_CYAN="$(tput setaf 6)"
else
  C_RESET=""; C_BOLD=""; C_DIM=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_RED=""; C_CYAN=""
fi

# Timeout used when draining the remaining bytes of an escape sequence (arrow
# keys). Bash 3.2 -- still /bin/bash on macOS -- only accepts whole seconds and
# aborts the read with "invalid timeout specification" otherwise, which would
# leak the leftover bytes into the menu as ordinary keystrokes. The 1s fallback
# is only ever waited out on a bare ESC press; arrow keys arrive in one burst.
if [ "${BASH_VERSINFO[0]:-3}" -ge 4 ]; then
  ESC_SEQ_TIMEOUT="0.001"
else
  ESC_SEQ_TIMEOUT="1"
fi

info()  { printf '%s\n' "${C_BLUE}==>${C_RESET} $*"; }
ok()    { printf '%s\n' "${C_GREEN}✓${C_RESET} $*"; }
dry()   { printf '%s\n' "${C_CYAN}[dry-run]${C_RESET} $*"; }
warn()  { printf '%s\n' "${C_YELLOW}!${C_RESET} $*" >&2; }
err()   { printf '%s\n' "${C_RED}✗${C_RESET} $*" >&2; }
die()   { err "$*"; exit 1; }

# -----------------------------------------------------------------------------
# Menu data model (parallel arrays, indexed by row)
# -----------------------------------------------------------------------------
LBL=()        # display label (without checkbox/indent)
TYPE=()       # cat | sub | skill | agent | readme | cmd
SUB=()        # parent subfolder name (skills/<sub> or agents/<sub>)
NAME=()       # leaf name (skill/agent/command id)
SRC=()        # source path on disk (file or directory)
PARENT=()     # index of immediate parent, or -1
DEPTH=()      # indentation depth
CHECKED=()    # 0 | 1
INSTALLED=()  # 0 | 1 (already present in target -> not selectable)
DISABLED=()   # 0 | 1 (shown for visibility but not selectable, e.g. known-broken commands)

add_row() {
  # add_row <label> <type> <sub> <name> <src> <parent> <depth>
  LBL+=("$1"); TYPE+=("$2"); SUB+=("$3"); NAME+=("$4"); SRC+=("$5")
  PARENT+=("$6"); DEPTH+=("$7"); CHECKED+=(0); INSTALLED+=(0); DISABLED+=(0)
}

# -----------------------------------------------------------------------------
# Argument parsing
# -----------------------------------------------------------------------------
PROJECT_PATH=""
EXTRA_PROJECT=""
ASSUME_YES=0
DRY_RUN=0
LIST_ALL=0
INSTALL_DEPS=0
APPLY_AGENT_SETTINGS=0

usage() {
  cat <<EOF
${C_BOLD}ai-forge installer${C_RESET}

Usage: ./install.sh -p <project-path> [-e <extra-project>] [-a] [-y] [-d] [--dry-run]

  -p <path>       Target project path where skills/agents are installed.
  -e, --extra <p> Extra project to layer on top of ai-forge. Its skills/agents are
                  listed alongside ai-forge's, its MCP config is merged, and its
                  ${AIFORGE_EXTRA_CONFIG} file (if present) is loaded for settings
                  (labels, superseded skills/agents, ...).
  -a, --list-all  Non-interactive: select ALL local skills/agents (no TTY/menu
                  needed). Remote installs and helper commands are NOT auto-run.
                  Combine with -y for fully unattended installs and -n for CI checks.
  -y              Assume "yes" for confirmation prompts.
  -d, --install-deps
                  After installing skills/agents, try to install missing external
                  CLI dependencies (curated recipes only). Without this flag an
                  interactive run still asks once at the end when something is
                  missing. -y alone does NOT imply -d.
  --apply-agent-settings
                  Only (re)render the per-tool agent files (e.g. .claude/agents/) from
                  .agents/agents/ using .agents/agent-settings.ini, then exit. Use it
                  after editing the settings file. See assets/agent-settings.example.ini.
  -n, --dry-run   Preview the actions without writing anything or running commands.
  -h              Show this help.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    -p|--path) PROJECT_PATH="${2:-}"; shift 2 ;;
    -p=*|--path=*) PROJECT_PATH="${1#*=}"; shift ;;
    -e|--extra) EXTRA_PROJECT="${2:-}"; shift 2 ;;
    -e=*|--extra=*) EXTRA_PROJECT="${1#*=}"; shift ;;
    -a|--list-all) LIST_ALL=1; shift ;;
    -y|--yes) ASSUME_YES=1; shift ;;
    -d|--install-deps) INSTALL_DEPS=1; shift ;;
    --apply-agent-settings) APPLY_AGENT_SETTINGS=1; shift ;;
    -n|--dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown argument: $1 (use -h for help)" ;;
  esac
done

# -----------------------------------------------------------------------------
# 1. Resolve and validate the project path
# -----------------------------------------------------------------------------
if [ -z "$PROJECT_PATH" ]; then
  if [ -t 0 ]; then
    printf '%s' "${C_BOLD}Enter the target project path:${C_RESET} "
    IFS= read -r PROJECT_PATH
  fi
fi

[ -n "$PROJECT_PATH" ] || die "No project path provided. Re-run with -p <path>. Nothing to install."

# Expand a leading ~ to $HOME. The tildes below are case patterns matched
# against the literal input, not paths to expand.
# shellcheck disable=SC2088
case "$PROJECT_PATH" in
  "~"|"~/"*) PROJECT_PATH="${HOME}/${PROJECT_PATH#\~/}" ;;
esac

[ -d "$PROJECT_PATH" ] || die "Project path does not exist or is not a directory: $PROJECT_PATH"
PROJECT_PATH="$(cd "$PROJECT_PATH" && pwd)"   # normalize to absolute

[ "$PROJECT_PATH" != "$SCRIPT_DIR" ] || die "Target project must be different from the ai-forge repo itself."

info "Target project: ${C_BOLD}${PROJECT_PATH}${C_RESET}"
[ "$DRY_RUN" -eq 1 ] && dry "DRY-RUN MODE — no files will be written and no commands will be executed."

# -----------------------------------------------------------------------------
# 1b. Resolve the extra project (--extra) and load its config
# -----------------------------------------------------------------------------
# When --extra is given, the extra project's skills/agents are listed alongside
# ai-forge's, its MCP config is merged, and its config file supplies settings.
if [ -n "$EXTRA_PROJECT" ]; then
  # shellcheck disable=SC2088
  case "$EXTRA_PROJECT" in
    "~"|"~/"*) EXTRA_PROJECT="${HOME}/${EXTRA_PROJECT#\~/}" ;;
  esac
  [ -d "$EXTRA_PROJECT" ] || die "Extra project does not exist or is not a directory: $EXTRA_PROJECT"
  EXTRA_PROJECT="$(cd "$EXTRA_PROJECT" && pwd)"   # normalize to absolute
  [ "$EXTRA_PROJECT" != "$PROJECT_PATH" ] || die "Extra project must differ from the target project."

  # Exposed to the config file so it can build paths relative to itself.
  # shellcheck disable=SC2034
  AIFORGE_EXTRA_ROOT="$EXTRA_PROJECT"

  # Load the extra project's config (a shell snippet setting AIFORGE_* vars).
  extra_cfg="${EXTRA_PROJECT}/${AIFORGE_EXTRA_CONFIG}"
  if [ -f "$extra_cfg" ]; then
    # shellcheck disable=SC1090
    . "$extra_cfg"
    info "Loaded extra config: ${C_BOLD}${extra_cfg}${C_RESET}"
  else
    warn "No ${AIFORGE_EXTRA_CONFIG} found in ${EXTRA_PROJECT}; using defaults for the extra layer."
  fi

  # Wire the extra project into the scan roots (prepend if not already present).
  case " $AIFORGE_EXTRA_ROOTS " in
    *" $EXTRA_PROJECT "*) : ;;
    *) AIFORGE_EXTRA_ROOTS="$EXTRA_PROJECT${AIFORGE_EXTRA_ROOTS:+ }$AIFORGE_EXTRA_ROOTS" ;;
  esac

  # Merge the extra project's MCP config by default (unless the config overrode it).
  if [ -z "$AIFORGE_MCP_OVERLAY" ] && [ -f "${EXTRA_PROJECT}/assets/MCPs/mcp.json" ]; then
    AIFORGE_MCP_OVERLAY="${EXTRA_PROJECT}/assets/MCPs/mcp.json"
  fi

  info "Layering extra project: ${C_BOLD}${EXTRA_PROJECT}${C_RESET}"
fi

SKILLS_DEST="${PROJECT_PATH}/.agents/skills"
AGENTS_DEST="${PROJECT_PATH}/.agents/agents"

# -----------------------------------------------------------------------------
# 1d. Per-project agent settings (model / effort / tools, per tool)
# -----------------------------------------------------------------------------
# The agent files in .agents/agents/ stay generic (no model, effort or tool
# list). A project can add <project>/.agents/agent-settings.ini to decide those
# per tool; the installer then renders one file per agent into that tool's own
# folder (e.g. .claude/agents/<name>.md) with the keys injected into the
# frontmatter. Each tool gets its own file, so vocabularies never collide
# (Claude Code's `tools: Read, Grep` vs another tool's lowercase list).
#
#   [claude]                  defaults for every agent rendered for Claude Code
#   [claude:mr-pr-reviewer]   overrides for one agent
#   model = opus              written to the frontmatter verbatim as `model: opus`
#
# Without the settings file nothing is rendered and nothing changes.
AGENT_SETTINGS_FILE="${PROJECT_PATH}/.agents/agent-settings.ini"
AGENT_SETTINGS_TARGETS="claude"        # space-separated supported targets
AGENT_SETTINGS_RESERVED=" name description "   # owned by the agent file

# Target -> folder (relative to the project) the rendered files go to.
agent_target_dir() {
  case "$1" in
    claude) printf '%s' ".claude/agents" ;;
    *) return 1 ;;
  esac
}

# awk helpers shared by the three programs below: classify() sets T (target),
# A (agent), K (key), V (value) and returns skip | section | pair | bad.
AGENT_SETTINGS_AWK_COMMON='
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
function classify(raw,   line, n, eq) {
  if (NR == 1 && substr(raw, 1, 3) == "\357\273\277") raw = substr(raw, 4)   # UTF-8 BOM
  line = raw; sub(/\r$/, "", line); line = trim(line)
  T = ""; A = ""; K = ""; V = ""
  if (line == "" || line ~ /^[#;]/) return "skip"
  if (line ~ /^\[.*\]$/) {
    line = trim(substr(line, 2, length(line) - 2))
    n = index(line, ":")
    if (n) { T = trim(substr(line, 1, n - 1)); A = trim(substr(line, n + 1)) } else { T = line }
    if (T !~ /^[A-Za-z0-9_-]+$/) return "bad"
    if (n && A !~ /^[A-Za-z0-9._-]+$/) return "bad"
    return "section"
  }
  eq = index(line, "=")
  if (eq == 0) return "bad"
  K = trim(substr(line, 1, eq - 1)); V = trim(substr(line, eq + 1))
  if (K !~ /^[A-Za-z][A-Za-z0-9_-]*$/ || V == "") return "bad"
  return "pair"
}
'

# Print one warning per problem found in the settings file (line numbers incl.).
agent_settings_validate() {
  local msg
  while IFS= read -r msg; do
    [ -n "$msg" ] && warn "${AGENT_SETTINGS_FILE##*/}: ${msg}"
  done < <(awk -v targets=" ${AGENT_SETTINGS_TARGETS} " -v reserved="$AGENT_SETTINGS_RESERVED" \
    "${AGENT_SETTINGS_AWK_COMMON}"'
    BEGIN { shown = targets; gsub(/^ +| +$/, "", shown) }
    { c = classify($0) }
    c == "skip" { next }
    c == "section" {
      seen = 1; live = 1
      if (index(targets, " " T " ") == 0) {
        printf "line %d: unknown target \"%s\" (supported: %s); section ignored\n", NR, T, shown
        live = 0
      }
      next
    }
    c == "pair" {
      if (!seen) { printf "line %d: \"%s\" is outside any [section]; ignored\n", NR, K; next }
      if (live && index(reserved, " " tolower(K) " ")) {
        printf "line %d: \"%s\" belongs to the agent file and cannot be set here; ignored\n", NR, K
      }
      next
    }
    c == "bad" {
      if ($0 ~ /^[ \t]*\[/) { live = 0 }
      printf "line %d: cannot parse (expected [target], [target:agent] or key = value); ignored\n", NR
    }' "$AGENT_SETTINGS_FILE")
}

# Does the settings file declare any section for <target>?
agent_settings_has_target() {
  awk -v t="$1" "${AGENT_SETTINGS_AWK_COMMON}"'
    { if (classify($0) == "section" && T == t) { found = 1; exit } }
    END { exit (found ? 0 : 1) }' "$AGENT_SETTINGS_FILE"
}

# Print the merged `key: value` lines for <target> + <agent>: [target] defaults,
# overridden key by key by [target:agent]. Later duplicates win.
agent_settings_for() {
  awk -v t="$1" -v a="$2" -v reserved="$AGENT_SETTINGS_RESERVED" "${AGENT_SETTINGS_AWK_COMMON}"'
    { c = classify($0) }
    c == "section" { scope = (T == t && A == "") ? "d" : ((T == t && A == a) ? "a" : ""); next }
    c == "bad" { if ($0 ~ /^[ \t]*\[/) scope = ""; next }
    c != "pair" || scope == "" { next }
    index(reserved, " " tolower(K) " ") { next }
    scope == "d" { if (!(K in dv)) dord[++dn] = K; dv[K] = V; next }
    { if (!(K in av)) aord[++an] = K; av[K] = V }
    END {
      for (i = 1; i <= dn; i++) { k = dord[i]; print k ": " ((k in av) ? av[k] : dv[k]) }
      for (i = 1; i <= an; i++) { k = aord[i]; if (!(k in dv)) print k ": " av[k] }
    }' "$AGENT_SETTINGS_FILE"
}

# Write <src> to <dest> with the `key: value` lines in $2 injected before the
# closing frontmatter delimiter. A key that already exists in the frontmatter is
# replaced (together with its indented / "- " continuation lines).
render_agent_file() {
  local src="$1" kv="$2" marker="$3" dest="$4" tmp="${4}.tmp.$$"
  if AF_KV="$kv" AF_MARKER="$marker" awk '
    BEGIN {
      n = split(ENVIRON["AF_KV"], kvl, "\n")
      for (i = 1; i <= n; i++) {
        if (kvl[i] == "") continue
        out[++m] = kvl[i]; drop[substr(kvl[i], 1, index(kvl[i], ":") - 1)] = 1
      }
      state = 0
    }
    {
      line = $0; sub(/\r$/, "", line)
      if (state == 0) { if (line != "---") exit; state = 1; print "---"; next }
      if (state == 1) {
        if (line == "---") {
          for (i = 1; i <= m; i++) print out[i]
          print "---"; print ENVIRON["AF_MARKER"]; state = 2; next
        }
        if (skipping && line ~ /^([ \t]|- )/) next
        skipping = 0
        if (match(line, /^[A-Za-z][A-Za-z0-9_-]*:/) && (substr(line, 1, RLENGTH - 1) in drop)) { skipping = 1; next }
      }
      print line
    }
    END { if (state != 2) exit 3 }' "$src" > "$tmp" 2>/dev/null; then
    mv -f "$tmp" "$dest"
  else
    rm -f "$tmp"
    return 1
  fi
}

# Refuse to write into a symlinked target folder: .claude/agents -> .agents/agents
# is the usual setup, and rendering through it would overwrite the generic files.
agent_target_safe() {
  local rel="$1" top="${1%%/*}"
  if [ -L "${PROJECT_PATH}/${top}" ] || [ -L "${PROJECT_PATH}/${rel}" ]; then
    warn "${rel} is a symlink (probably to .agents/agents); rendering through it would overwrite the generic agent files."
    warn "Remove the symlink (e.g. rm ${rel}) and re-run with --apply-agent-settings."
    return 1
  fi
}

# Render every agent in .agents/agents/ for each target the settings file declares.
apply_agent_settings() {
  local target rel src name kv keys marker
  [ -f "$AGENT_SETTINGS_FILE" ] || return 0
  [ -d "$AGENTS_DEST" ] || return 0
  agent_settings_validate
  for target in $AGENT_SETTINGS_TARGETS; do
    agent_settings_has_target "$target" || continue
    rel="$(agent_target_dir "$target")"
    agent_target_safe "$rel" || continue
    for src in "$AGENTS_DEST"/*.md; do
      [ -f "$src" ] || continue
      name="$(basename "$src" .md)"
      kv="$(agent_settings_for "$target" "$name")"
      keys="$(printf '%s\n' "$kv" | sed -n 's/:.*//p' | paste -sd, - | sed 's/,/, /g')"
      [ -n "$keys" ] || keys="no overrides"
      if [ "$DRY_RUN" -eq 1 ]; then
        dry "Would render agent: ${name} -> ${rel}/${name}.md (${keys})"
        continue
      fi
      marker="<!-- Generated by ai-forge from .agents/agents/${name}.md and .agents/agent-settings.ini. Edit those, not this file. -->"
      mkdir -p "${PROJECT_PATH}/${rel}"
      if render_agent_file "$src" "$kv" "$marker" "${PROJECT_PATH}/${rel}/${name}.md"; then
        ok "Rendered agent: ${name} -> ${rel}/${name}.md (${keys})"
      else
        warn "Skipped ${name}: no frontmatter found in ${src}"
      fi
    done
  done
  return 0
}

if [ "$APPLY_AGENT_SETTINGS" -eq 1 ]; then
  [ -f "$AGENT_SETTINGS_FILE" ] || die "No agent settings file at ${AGENT_SETTINGS_FILE} (see assets/agent-settings.example.ini)."
  [ -d "$AGENTS_DEST" ] || die "No agents installed in ${AGENTS_DEST}; nothing to render."
  apply_agent_settings
  exit 0
fi

# -----------------------------------------------------------------------------
# 1c. Project runtime (nvm / pyenv) + Node package manager detection
# -----------------------------------------------------------------------------
# Skills often need CLIs installed for a specific Node/Python version. When the
# target pins one via .nvmrc / .node-version / .python-version / .pyenv, prefer
# that toolchain for availability checks and dependency installs. If the pinned
# version (or the version manager) is missing, fall back to the ambient PATH.
#
# NODE_PM picks the project's package manager (pnpm/yarn/bun/npm) so global and
# project-scoped Node installs follow local convention instead of always npm.

NODE_PM="npm"
RUNTIME_PATH_PREFIX=""
NODE_VERSION_LABEL=""
PYTHON_VERSION_LABEL=""

# Read a single trimmed line from a version pin file (ignores blanks/comments).
read_version_pin() {
  local file="$1" line
  [ -f "$file" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    case "$line" in ""|\#*) continue ;; esac
    printf '%s' "$line"
    return 0
  done < "$file"
  return 1
}

# Prepend a directory to RUNTIME_PATH_PREFIX when it exists and is not already in.
prepend_runtime_path() {
  local dir="$1"
  [ -n "$dir" ] && [ -d "$dir" ] || return 0
  case ":${RUNTIME_PATH_PREFIX}:" in
    *":${dir}:"*) return 0 ;;
  esac
  RUNTIME_PATH_PREFIX="${dir}${RUNTIME_PATH_PREFIX:+:}${RUNTIME_PATH_PREFIX}"
}

# Detect the Node package manager for the target project.
detect_node_package_manager() {
  local project="$1" pm_field=""
  NODE_PM="npm"

  if [ -f "${project}/pnpm-lock.yaml" ]; then NODE_PM="pnpm"; return 0; fi
  if [ -f "${project}/yarn.lock" ]; then NODE_PM="yarn"; return 0; fi
  if [ -f "${project}/bun.lockb" ] || [ -f "${project}/bun.lock" ]; then NODE_PM="bun"; return 0; fi
  if [ -f "${project}/package-lock.json" ]; then NODE_PM="npm"; return 0; fi

  if [ -f "${project}/package.json" ]; then
    pm_field="$(grep -E '"packageManager"[[:space:]]*:' "${project}/package.json" 2>/dev/null | head -n 1 || true)"
    case "$pm_field" in
      *pnpm*) NODE_PM="pnpm"; return 0 ;;
      *yarn*) NODE_PM="yarn"; return 0 ;;
      *bun*)  NODE_PM="bun"; return 0 ;;
      *npm*)  NODE_PM="npm"; return 0 ;;
    esac
  fi
}

# Try to activate the Node version pinned by the project (nvm).
try_activate_project_node() {
  local project="$1" pin_file="" ver="" node_bin="" npm_gbin=""
  if [ -f "${project}/.nvmrc" ]; then
    pin_file="${project}/.nvmrc"
  elif [ -f "${project}/.node-version" ]; then
    pin_file="${project}/.node-version"
  else
    return 1
  fi

  ver="$(read_version_pin "$pin_file")" || return 1
  NODE_VERSION_LABEL="${ver} ($(basename "$pin_file"))"

  export NVM_DIR="${NVM_DIR:-${HOME}/.nvm}"
  if [ ! -s "${NVM_DIR}/nvm.sh" ]; then
    warn "Project pins Node ${ver} via $(basename "$pin_file") but nvm was not found; using the current PATH."
    return 1
  fi

  # shellcheck disable=SC1090
  . "${NVM_DIR}/nvm.sh"
  if ! nvm use "$ver" >/dev/null 2>&1; then
    warn "Project pins Node ${ver} via $(basename "$pin_file") but that version is not installed in nvm; using the current PATH."
    return 1
  fi

  node_bin="$(command -v node 2>/dev/null || true)"
  [ -n "$node_bin" ] && prepend_runtime_path "$(dirname "$node_bin")"
  # Global CLI bin dir for the active Node (npm/pnpm/yarn share this prefix).
  npm_gbin="$(npm prefix -g 2>/dev/null || true)"
  [ -n "$npm_gbin" ] && prepend_runtime_path "${npm_gbin}/bin"
  npm_gbin="$(npm bin -g 2>/dev/null || true)"
  [ -n "$npm_gbin" ] && prepend_runtime_path "$npm_gbin"
  ok "Using Node ${ver} from nvm for dependency checks/installs."
  return 0
}

# Try to activate the Python version pinned by the project (pyenv).
try_activate_project_python() {
  local project="$1" pin_file="" ver="" py_bin=""
  if [ -f "${project}/.python-version" ]; then
    pin_file="${project}/.python-version"
  elif [ -f "${project}/.pyenv" ]; then
    pin_file="${project}/.pyenv"
  else
    return 1
  fi

  ver="$(read_version_pin "$pin_file")" || return 1
  PYTHON_VERSION_LABEL="${ver} ($(basename "$pin_file"))"

  if ! command -v pyenv >/dev/null 2>&1; then
    warn "Project pins Python ${ver} via $(basename "$pin_file") but pyenv was not found; using the current PATH."
    return 1
  fi

  py_bin="$(PYENV_VERSION="$ver" pyenv which python 2>/dev/null || \
            PYENV_VERSION="$ver" pyenv which python3 2>/dev/null || true)"
  if [ -z "$py_bin" ] || [ ! -x "$py_bin" ]; then
    warn "Project pins Python ${ver} via $(basename "$pin_file") but that version is not installed in pyenv; using the current PATH."
    return 1
  fi

  prepend_runtime_path "$(dirname "$py_bin")"
  ok "Using Python ${ver} from pyenv for dependency checks/installs."
  return 0
}

prepare_project_runtime() {
  detect_node_package_manager "$PROJECT_PATH"
  try_activate_project_node "$PROJECT_PATH" || true
  try_activate_project_python "$PROJECT_PATH" || true

  if [ -f "${PROJECT_PATH}/package.json" ] || [ "$NODE_PM" != "npm" ]; then
    info "Node package manager for this project: ${C_BOLD}${NODE_PM}${C_RESET}"
  fi
}

# Resolve a binary on the project-aware PATH (pinned runtimes first, then ambient).
project_command_path() {
  local name="$1"
  PATH="${RUNTIME_PATH_PREFIX}${RUNTIME_PATH_PREFIX:+:}${PATH}" command -v "$name" 2>/dev/null || true
}

project_has_command() {
  local found
  found="$(project_command_path "$1")"
  [ -n "$found" ]
}

# Run a command with the project-aware PATH (and cwd = project).
run_in_project_env() {
  ( cd "$PROJECT_PATH" && PATH="${RUNTIME_PATH_PREFIX}${RUNTIME_PATH_PREFIX:+:}${PATH}" "$@" )
}

prepare_project_runtime

# -----------------------------------------------------------------------------
# Helpers to detect "already installed" items
# -----------------------------------------------------------------------------
skill_installed() { [ -f "${SKILLS_DEST}/$1/SKILL.md" ]; }
agent_installed() { [ -f "${AGENTS_DEST}/$1.md" ]; }

# Extract the first fenced code block of a given language from a markdown file.
# Usage: extract_code_block <file> <lang>
extract_code_block() {
  local file="$1" lang="$2"
  [ -f "$file" ] || return 0
  awk -v lang="$lang" '
    $0 == "```" lang { grab=1; next }
    grab && $0 == "```" { exit }
    grab { print }
  ' "$file"
}

# -----------------------------------------------------------------------------
# 2. Build the installable item tree
# -----------------------------------------------------------------------------

# Is skill <name> hidden (superseded) when it comes from this repo's own root?
# Only THIS repo's items are hidden; items from extra roots always show.
skill_is_hidden() {
  local name="$1" is_self="$2" hidden
  [ "$is_self" -eq 1 ] || return 1
  for hidden in $AIFORGE_HIDE_SKILLS; do
    [ "$hidden" = "$name" ] && return 0
  done
  return 1
}

# Is agent <name> hidden (superseded) when it comes from this repo's own root?
agent_is_hidden() {
  local name="$1" is_self="$2" hidden
  [ "$is_self" -eq 1 ] || return 1
  for hidden in $AIFORGE_HIDE_AGENTS; do
    [ "$hidden" = "$name" ] && return 0
  done
  return 1
}

# Add every agent found under <root>/agents into the Agents category.
#   add_agents_from_root <root> <label-suffix> <category-index> <is-self>
add_agents_from_root() {
  local root="$1" suffix="$2" cat_idx="$3" is_self="$4"
  local subdir sub file name parent_idx visible
  [ -d "${root}/agents" ] || return 0
  while IFS= read -r subdir; do
    [ -n "$subdir" ] || continue
    sub="$(basename "$subdir")"
    # Only add the subfolder if it has at least one non-hidden .md agent file.
    visible=0
    while IFS= read -r file; do
      [ -n "$file" ] || continue
      name="$(basename "$file" .md)"
      agent_is_hidden "$name" "$is_self" && continue
      visible=1; break
    done < <(find "$subdir" -maxdepth 1 -type f -name '*.md' 2>/dev/null | sort)
    [ "$visible" -eq 1 ] || continue

    add_row "${sub}${suffix}" "sub" "$sub" "" "$subdir" "$cat_idx" 1
    parent_idx=$(( ${#LBL[@]} - 1 ))

    while IFS= read -r file; do
      [ -n "$file" ] || continue
      name="$(basename "$file" .md)"
      agent_is_hidden "$name" "$is_self" && continue
      add_row "$name" "agent" "$sub" "$name" "$file" "$parent_idx" 2
      if agent_installed "$name"; then INSTALLED[$(( ${#LBL[@]} - 1 ))]=1; fi
    done < <(find "$subdir" -maxdepth 1 -type f -name '*.md' 2>/dev/null | sort)
  done < <(find "${root}/agents" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort)
}

# Add every skill found under <root>/skills into the Skills category.
#   add_skills_from_root <root> <label-suffix> <category-index> <is-self>
add_skills_from_root() {
  local root="$1" suffix="$2" cat_idx="$3" is_self="$4"
  local subdir sub dir sd name parent_idx
  [ -d "${root}/skills" ] || return 0
  while IFS= read -r subdir; do
    [ -n "$subdir" ] || continue
    sub="$(basename "$subdir")"

    # Collect skill directories (those containing a SKILL.md) under this sub.
    local skill_dirs=()
    while IFS= read -r dir; do
      [ -n "$dir" ] || continue
      skill_dirs+=("$dir")
    done < <(find "$subdir" -type f -name 'SKILL.md' -exec dirname {} \; 2>/dev/null | sort -u)

    if [ "${#skill_dirs[@]}" -gt 0 ]; then
      # Normal subfolder with one or more SKILL.md leaves.
      add_row "${sub}${suffix}" "sub" "$sub" "" "$subdir" "$cat_idx" 1
      parent_idx=$(( ${#LBL[@]} - 1 ))
      for sd in "${skill_dirs[@]}"; do
        name="$(basename "$sd")"
        skill_is_hidden "$name" "$is_self" && continue
        add_row "$name" "skill" "$sub" "$name" "$sd" "$parent_idx" 2
        if skill_installed "$name"; then INSTALLED[$(( ${#LBL[@]} - 1 ))]=1; fi
      done
    elif [ -f "${subdir}/install.args" ]; then
      # Remote bundle whose executable and arguments are reviewed separately.
      add_row "${sub}${suffix} ${C_DIM}(runs an external command)${C_RESET}" "readme" "$sub" "$sub" "$subdir" "$cat_idx" 1
    fi
  done < <(find "${root}/skills" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort)
}

build_items() {
  local root

  # ---- Agents (extra roots first, then this repo) -------------------------
  add_row "Agents" "cat" "" "" "" "-1" 0
  local agents_cat_idx=$(( ${#LBL[@]} - 1 ))
  for root in $AIFORGE_EXTRA_ROOTS; do
    add_agents_from_root "$root" "$AIFORGE_EXTRA_LABEL" "$agents_cat_idx" 0
  done
  add_agents_from_root "$SCRIPT_DIR" "$AIFORGE_SELF_LABEL" "$agents_cat_idx" 1

  # ---- Skills (extra roots first, then this repo) -------------------------
  add_row "Skills" "cat" "" "" "" "-1" 0
  local skills_cat_idx=$(( ${#LBL[@]} - 1 ))
  for root in $AIFORGE_EXTRA_ROOTS; do
    add_skills_from_root "$root" "$AIFORGE_EXTRA_LABEL" "$skills_cat_idx" 0
  done
  add_skills_from_root "$SCRIPT_DIR" "$AIFORGE_SELF_LABEL" "$skills_cat_idx" 1

  # ---- Helper commands ----------------------------------------------------
  # NOTE: "auto-skills" and "Scan Cursor recommendations" are currently known
  # to misbehave (see project notes). They are kept visible in the menu for
  # discoverability but marked DISABLED so they can't be (mis)selected here;
  # the summary reminds the user to run them manually instead.
  add_row "Run \`auto-skills\` on the project (npx autoskills)" "cmd" "" "auto-skills" "" "-1" 0
  DISABLED[$(( ${#LBL[@]} - 1 ))]=1

  # Show recommendation scanners only when the relevant config exists in the
  # target project (per install.md).
  if [ -d "${PROJECT_PATH}/.cursor" ] || [ -f "${PROJECT_PATH}/CLAUDE.md" ]; then
    add_row "Scan Cursor recommendations (agent automation-recommender)" "cmd" "" "scan-cursor-recommendations" "" "-1" 0
    DISABLED[$(( ${#LBL[@]} - 1 ))]=1
  fi
  if [ -d "${PROJECT_PATH}/.claude" ] || [ -f "${PROJECT_PATH}/CLAUDE.md" ]; then
    add_row "Scan Claude recommendations (claude automation-recommender)" "cmd" "" "scan-claude-recommendations" "" "-1" 0
  fi

  # Copy/merge the ready-to-use MCP server configuration into the project.
  if [ -f "${SCRIPT_DIR}/assets/MCPs/mcp.json" ] || [ -n "$AIFORGE_MCP_OVERLAY" ]; then
    if [ -n "$AIFORGE_MCP_OVERLAY" ]; then
      add_row "MCP (merge base + overlay servers -> .agents/mcp/mcp.json)" "cmd" "" "install-mcp" "" "-1" 0
    else
      add_row "MCP (copy assets/MCPs/mcp.json -> .agents/mcp/)" "cmd" "" "install-mcp" "" "-1" 0
    fi
  fi
}

build_items
[ "${#LBL[@]}" -gt 0 ] || die "No installable items found in ${SCRIPT_DIR}."

# -----------------------------------------------------------------------------
# 3. Interactive checkbox menu (arrow keys + spacebar)
# -----------------------------------------------------------------------------

# Is row $1 a descendant of row $2?
is_descendant() {
  local cur="${PARENT[$1]}" anc="$2"
  while [ "$cur" -ge 0 ] 2>/dev/null; do
    [ "$cur" -eq "$anc" ] && return 0
    cur="${PARENT[$cur]}"
  done
  return 1
}

# Set row $1 (and all its descendants) to checked-state $2, skipping installed.
toggle_subtree() {
  local idx="$1" val="$2" j
  if [ "${INSTALLED[$idx]}" = "0" ] && [ "${DISABLED[$idx]}" = "0" ]; then CHECKED[$idx]="$val"; fi
  for (( j=0; j<${#LBL[@]}; j++ )); do
    if [ "${INSTALLED[$j]}" = "0" ] && [ "${DISABLED[$j]}" = "0" ] && is_descendant "$j" "$idx"; then
      CHECKED[$j]="$val"
    fi
  done
}

# Recompute cat/sub checkmarks based on their children (cosmetic aggregation).
recompute_parents() {
  local i j has_child all_checked
  for (( i=${#LBL[@]}-1; i>=0; i-- )); do
    case "${TYPE[$i]}" in
      cat|sub)
        has_child=0; all_checked=1
        for (( j=0; j<${#LBL[@]}; j++ )); do
          if [ "${PARENT[$j]}" = "$i" ]; then
            has_child=1
            if [ "${INSTALLED[$j]}" = "1" ] || [ "${DISABLED[$j]}" = "1" ]; then
              :   # installed/disabled children count as satisfied
            elif [ "${CHECKED[$j]}" = "0" ]; then
              all_checked=0
            fi
          fi
        done
        if [ "$has_child" = "1" ] && [ "$all_checked" = "1" ]; then
          CHECKED[$i]=1
        else
          CHECKED[$i]=0
        fi
        ;;
    esac
  done
}

# Top row of the scrolling viewport; persists across renders.
VP_TOP=0

render_menu() {
  local cursor="$1" i indent box mark line
  local rows cols visible total last maxtop path_disp maxpath

  # Detect terminal size (fall back to a sane default if unavailable).
  rows="$(tput lines 2>/dev/null || echo "${LINES:-24}")"
  cols="$(tput cols  2>/dev/null || echo "${COLUMNS:-80}")"
  case "$rows" in (*[!0-9]*|'') rows=24 ;; esac
  case "$cols" in (*[!0-9]*|'') cols=80 ;; esac

  total=${#LBL[@]}
  # Reserve lines for the title, hint, position bar, bottom indicator and a
  # one-line safety margin (so the final newline never forces a scroll).
  visible=$(( rows - 5 ))
  [ "$visible" -lt 3 ] && visible=3
  [ "$visible" -gt "$total" ] && visible=$total

  # Scroll the viewport so the cursor is always inside it.
  [ "$cursor" -lt "$VP_TOP" ] && VP_TOP=$cursor
  [ "$cursor" -ge $(( VP_TOP + visible )) ] && VP_TOP=$(( cursor - visible + 1 ))
  maxtop=$(( total - visible )); [ "$maxtop" -lt 0 ] && maxtop=0
  [ "$VP_TOP" -gt "$maxtop" ] && VP_TOP=$maxtop
  [ "$VP_TOP" -lt 0 ] && VP_TOP=0
  last=$(( VP_TOP + visible - 1 )); [ "$last" -ge "$total" ] && last=$(( total - 1 ))

  printf '\033[H\033[J'   # clear screen, home cursor

  # Header — truncate the target path so it never wraps and offsets the layout.
  path_disp="$PROJECT_PATH"
  maxpath=$(( cols - 22 )); [ "$maxpath" -lt 10 ] && maxpath=10
  if [ "${#path_disp}" -gt "$maxpath" ]; then
    path_disp="…${path_disp: -$(( maxpath - 1 ))}"
  fi
  printf '%s\n' "${C_BOLD}ai-forge installer${C_RESET} — ${C_CYAN}${path_disp}${C_RESET}"
  printf '%s\n' "${C_DIM}↑/↓ move · space toggle · a all · n none · enter confirm · q quit${C_RESET}"

  # Position bar (+ "more above" hint when scrolled).
  if [ "$VP_TOP" -gt 0 ]; then
    printf '%s\n' "${C_DIM}  [$(( cursor + 1 ))/${total}]  ▲ more above${C_RESET}"
  else
    printf '%s\n' "${C_DIM}  [$(( cursor + 1 ))/${total}]${C_RESET}"
  fi

  for (( i=VP_TOP; i<=last; i++ )); do
    indent=""
    case "${DEPTH[$i]}" in
      1) indent="  " ;;
      2) indent="    " ;;
    esac

    if [ "${INSTALLED[$i]}" = "1" ]; then
      box="${C_GREEN}[✓]${C_RESET}"
      mark=" ${C_DIM}(installed)${C_RESET}"
    elif [ "${DISABLED[$i]}" = "1" ]; then
      box="${C_DIM}[-]${C_RESET}"
      mark=" ${C_DIM}(currently unavailable — run manually, see summary)${C_RESET}"
    else
      if [ "${CHECKED[$i]}" = "1" ]; then
        box="${C_GREEN}[x]${C_RESET}"
      else
        box="[ ]"
      fi
      mark=""
    fi

    if [ "${DISABLED[$i]}" = "1" ]; then
      line="${box} ${indent}${C_DIM}${LBL[$i]}${C_RESET}${mark}"
    else
      line="${box} ${indent}${LBL[$i]}${mark}"
    fi
    if [ "$i" -eq "$cursor" ]; then
      printf '%s\n' "${C_BLUE}❯${C_RESET} ${line}"
    else
      printf '%s\n' "  ${line}"
    fi
  done

  # Bottom "more below" hint (always emit a line to keep the layout stable).
  if [ "$last" -lt $(( total - 1 )) ]; then
    printf '%s\n' "${C_DIM}  ▼ more below${C_RESET}"
  else
    printf '\n'
  fi
}

run_menu() {
  [ -t 0 ] || die "Interactive menu requires a TTY. Run the script directly in a terminal."

  local cursor=0 key key2 i
  VP_TOP=0
  while :; do
    recompute_parents
    render_menu "$cursor"

    IFS= read -rsn1 key || break
    if [ "$key" = $'\033' ]; then
      key2=""
      read -rsn2 -t "$ESC_SEQ_TIMEOUT" key2
      key="${key}${key2}"
    fi

    case "$key" in
      $'\033[A'|k)  # up
        cursor=$(( cursor - 1 )); [ "$cursor" -lt 0 ] && cursor=$(( ${#LBL[@]} - 1 )) ;;
      $'\033[B'|j)  # down
        cursor=$(( cursor + 1 )); [ "$cursor" -ge "${#LBL[@]}" ] && cursor=0 ;;
      ' ')          # toggle
        if [ "${INSTALLED[$cursor]}" = "1" ] || [ "${DISABLED[$cursor]}" = "1" ]; then
          :
        else
          if [ "${CHECKED[$cursor]}" = "1" ]; then
            toggle_subtree "$cursor" 0
          else
            toggle_subtree "$cursor" 1
          fi
        fi ;;
      a|A)          # select all
        for (( i=0; i<${#LBL[@]}; i++ )); do
          [ "${INSTALLED[$i]}" = "0" ] && [ "${DISABLED[$i]}" = "0" ] && CHECKED[$i]=1
        done ;;
      n|N)          # select none
        for (( i=0; i<${#LBL[@]}; i++ )); do CHECKED[$i]=0; done ;;
      ''|$'\n'|$'\r')   # enter -> confirm
        break ;;
      q|Q)
        printf '\033[H\033[J'
        die "Installation cancelled." ;;
    esac
  done
  printf '\033[H\033[J'
}

# Non-interactive selection: check every local skill/agent leaf. Remote bundles
# and helper commands are intentionally left unselected so a bulk install never
# triggers an external command without an explicit menu choice.
select_all_items() {
  local i n=0
  for (( i=0; i<${#LBL[@]}; i++ )); do
    case "${TYPE[$i]}" in
      skill|agent)
        if [ "${INSTALLED[$i]}" = "0" ]; then CHECKED[$i]=1; n=$(( n + 1 )); fi ;;
    esac
  done
  info "--list-all: selected ${C_BOLD}${n}${C_RESET} skill/agent item(s), local only (remote installs and helper commands not auto-run)."
  if [ "$n" -eq 0 ]; then
    ok "Nothing to install — every available skill/agent is already present in the target."
    exit 0
  fi
}

if [ "$LIST_ALL" -eq 1 ]; then
  select_all_items
else
  run_menu
fi

# -----------------------------------------------------------------------------
# 4. Resolve selection -> concrete install actions
# -----------------------------------------------------------------------------
SEL_SKILL_NAME=(); SEL_SKILL_SRC=(); SEL_SKILL_SUB=()
SEL_AGENT_NAME=(); SEL_AGENT_SRC=()
SEL_README_NAME=(); SEL_README_SRC=()
SEL_CMD=()

for (( i=0; i<${#LBL[@]}; i++ )); do
  [ "${CHECKED[$i]}" = "1" ] || continue
  [ "${INSTALLED[$i]}" = "0" ] || continue
  case "${TYPE[$i]}" in
    skill)  SEL_SKILL_NAME+=("${NAME[$i]}"); SEL_SKILL_SRC+=("${SRC[$i]}"); SEL_SKILL_SUB+=("${SUB[$i]}") ;;
    agent)  SEL_AGENT_NAME+=("${NAME[$i]}"); SEL_AGENT_SRC+=("${SRC[$i]}") ;;
    readme) SEL_README_NAME+=("${NAME[$i]}"); SEL_README_SRC+=("${SRC[$i]}") ;;
    cmd)    SEL_CMD+=("${NAME[$i]}") ;;
  esac
done

total_selected=$(( ${#SEL_SKILL_NAME[@]} + ${#SEL_AGENT_NAME[@]} + ${#SEL_README_NAME[@]} + ${#SEL_CMD[@]} ))
[ "$total_selected" -gt 0 ] || die "Nothing selected. Exiting."

# -----------------------------------------------------------------------------
# 5. Dependency resolution
# -----------------------------------------------------------------------------
# Declare skill -> "dep1 dep2" relationships here as the catalog grows.
# (Currently no hard dependencies are defined; the engine below enforces any
# that you add.)
deps_for() {
  case "$1" in
    # example) echo "git-workflow" ;;
    *) echo "" ;;
  esac
}

is_skill_selected() {
  local target="$1" s
  for s in "${SEL_SKILL_NAME[@]:-}"; do [ "$s" = "$target" ] && return 0; done
  return 1
}

# Items whose dependencies are missing get dropped (with confirmation).
DROP_NAMES=()
check_dependencies() {
  local idx name dep missing
  local kept_name=() kept_src=() kept_sub=()
  for idx in "${!SEL_SKILL_NAME[@]}"; do
    name="${SEL_SKILL_NAME[$idx]}"
    missing=""
    for dep in $(deps_for "$name"); do
      if ! is_skill_selected "$dep" && ! skill_installed "$dep"; then
        missing="${missing} ${dep}"
      fi
    done
    if [ -n "$missing" ]; then
      warn "Skill '${name}' is missing dependencies:${missing}"
      DROP_NAMES+=("$name")
    else
      kept_name+=("$name"); kept_src+=("${SEL_SKILL_SRC[$idx]}"); kept_sub+=("${SEL_SKILL_SUB[$idx]}")
    fi
  done

  if [ "${#DROP_NAMES[@]}" -gt 0 ]; then
    local ans="y"
    if [ "$ASSUME_YES" -eq 0 ]; then
      printf '%s' "${C_YELLOW}Continue and skip the items above? [y/N]${C_RESET} "
      IFS= read -r ans
    fi
    case "$ans" in
      y|Y|yes|YES) SEL_SKILL_NAME=("${kept_name[@]:-}"); SEL_SKILL_SRC=("${kept_src[@]:-}"); SEL_SKILL_SUB=("${kept_sub[@]:-}")
                   # Strip the empty placeholder if arrays ended up empty.
                   [ "${#kept_name[@]}" -eq 0 ] && SEL_SKILL_NAME=() && SEL_SKILL_SRC=() && SEL_SKILL_SUB=() ;;
      *) die "Aborted due to unmet dependencies." ;;
    esac
  fi
}
check_dependencies

# -----------------------------------------------------------------------------
# 5b. External command (system tool) dependencies
# -----------------------------------------------------------------------------
# Maps a selected item to the external CLI command(s) it expects to be on the
# PATH. Availability is checked against the project-aware PATH (nvm/pyenv pins
# first). Installation is opt-in via --install-deps or an end-of-run prompt;
# only curated recipes below are auto-runnable.
#
# Key format:
#   * skills / readme skills -> "<subfolder>/<name>"
#   * agents                 -> "agent/<name>"
#
# A token may list interchangeable alternatives separated by "|"
# (e.g. "gh|glab" = satisfied if EITHER is available).
cmd_deps_for() {
  case "$1" in
    common/context7-cli)                                echo "ctx7" ;;
    common/gh)                                          echo "gh" ;;
    common/glab)                                        echo "glab" ;;
    common/git-workflow)                                echo "git" ;;
    common/create-mr-pr)                                echo "git gh|glab" ;;
    python/pytest)                                      echo "python3|python pytest" ;;
    hexagonal-architecture/create-alembic-migration)    echo "python3|python alembic|poetry|uv|pdm" ;;
    hexagonal-architecture/hexagonal-architecture-testing) echo "python3|python pytest poetry|uv" ;;
    playwright/playwright-cli)                           echo "playwright-cli|playwright" ;;
    agent/mr-pr-reviewer)                               echo "git gh|glab" ;;
    *)                                                  echo "" ;;
  esac
}

# Curated install recipes for individual binaries (not "a|b" tokens).
# Prints: <kind>|<payload>
#   node-global|<npm package>   install with the project's Node PM (-g)
#   python-pip|<pip package>    install with the active python -m pip
#   brew|<formula>              brew install (macOS/Linuxbrew) when brew exists
#   hint|<human text>           print guidance only (never auto-run)
# Empty output => no recipe (report only).
cmd_install_recipe() {
  case "$1" in
    ctx7)            echo "node-global|ctx7" ;;
    playwright-cli)  echo "node-global|@playwright/cli" ;;
    playwright)      echo "node-global|@playwright/cli" ;;
    pytest)          echo "python-pip|pytest" ;;
    alembic)         echo "python-pip|alembic" ;;
    gh)              echo "brew|gh" ;;
    glab)            echo "brew|glab" ;;
    git)             echo "hint|Install Git from https://git-scm.com/downloads" ;;
    python3|python)  echo "hint|Install Python via pyenv (pyenv install <ver>) or https://python.org" ;;
    poetry)          echo "hint|Install Poetry: https://python-poetry.org/docs/#installation" ;;
    uv)              echo "hint|Install uv: https://docs.astral.sh/uv/getting-started/installation/" ;;
    pdm)             echo "hint|Install PDM: https://pdm-project.org/en/latest/#installation" ;;
    *)               echo "" ;;
  esac
}

# Parallel arrays holding the rendered dependency table rows.
DEP_ROW_ITEM=()
DEP_ROW_REQ=()
DEP_ROW_TOKEN=()  # original token (may contain "|")
DEP_ROW_OK=()       # 1 = available, 0 = missing
DEP_ROW_FOUND=()    # which concrete binary satisfied the requirement
DEP_MISSING_COUNT=0

# Resolve a single token (possibly "a|b|c") into requirement display + status.
# Sets the RT_* globals. Uses the project-aware PATH.
resolve_token() {
  local tok="$1" alt found=""
  case "$tok" in
    *"|"*)
      local OLD_IFS="$IFS"; IFS='|'
      for alt in $tok; do
        found="$(project_command_path "$alt")"
        [ -n "$found" ] && { found="$alt"; break; }
      done
      IFS="$OLD_IFS"
      RT_REQ="${tok//|/ or }"
      ;;
    *)
      RT_REQ="$tok"
      found="$(project_command_path "$tok")"
      [ -n "$found" ] && found="$tok" || found=""
      ;;
  esac
  if [ -n "$found" ]; then RT_OK=1; RT_FOUND="$found"; else RT_OK=0; RT_FOUND=""; fi
}

# Append one row per required token for a given item label.
add_dependency_rows() {
  local label="$1" toks="$2" t
  [ -n "$toks" ] || return 0
  for t in $toks; do
    resolve_token "$t"
    DEP_ROW_ITEM+=("$label")
    DEP_ROW_REQ+=("$RT_REQ")
    DEP_ROW_TOKEN+=("$t")
    DEP_ROW_OK+=("$RT_OK")
    DEP_ROW_FOUND+=("$RT_FOUND")
    [ "$RT_OK" -eq 0 ] && DEP_MISSING_COUNT=$(( DEP_MISSING_COUNT + 1 ))
  done
}

build_dependency_table() {
  local i
  DEP_ROW_ITEM=(); DEP_ROW_REQ=(); DEP_ROW_TOKEN=(); DEP_ROW_OK=(); DEP_ROW_FOUND=()
  DEP_MISSING_COUNT=0
  for i in "${!SEL_SKILL_NAME[@]}"; do
    [ -n "${SEL_SKILL_NAME[$i]:-}" ] || continue
    add_dependency_rows "${SEL_SKILL_NAME[$i]}" "$(cmd_deps_for "${SEL_SKILL_SUB[$i]}/${SEL_SKILL_NAME[$i]}")"
  done
  for i in "${!SEL_README_NAME[@]}"; do
    [ -n "${SEL_README_NAME[$i]:-}" ] || continue
    add_dependency_rows "${SEL_README_NAME[$i]}" "$(cmd_deps_for "${SEL_README_NAME[$i]}/${SEL_README_NAME[$i]}")"
  done
  for i in "${!SEL_AGENT_NAME[@]}"; do
    [ -n "${SEL_AGENT_NAME[$i]:-}" ] || continue
    add_dependency_rows "${SEL_AGENT_NAME[$i]}" "$(cmd_deps_for "agent/${SEL_AGENT_NAME[$i]}")"
  done
}

# Render the dependency table (aligned columns, colored status).
print_dependency_table() {
  [ "${#DEP_ROW_ITEM[@]}" -gt 0 ] || return 0
  local i w_item=4 w_req=7 status

  for i in "${!DEP_ROW_ITEM[@]}"; do
    [ "${#DEP_ROW_ITEM[$i]}" -gt "$w_item" ] && w_item="${#DEP_ROW_ITEM[$i]}"
    [ "${#DEP_ROW_REQ[$i]}"  -gt "$w_req"  ] && w_req="${#DEP_ROW_REQ[$i]}"
  done

  printf '\n%s\n' "${C_BOLD}External command dependencies:${C_RESET}"
  if [ -n "$NODE_VERSION_LABEL" ] || [ -n "$PYTHON_VERSION_LABEL" ]; then
    printf '%s\n' "${C_DIM}(checked against project runtime${NODE_VERSION_LABEL:+; Node $NODE_VERSION_LABEL}${PYTHON_VERSION_LABEL:+; Python $PYTHON_VERSION_LABEL})${C_RESET}"
  fi
  printf '%s\n'   "${C_DIM}(use --install-deps or confirm the prompt below to install curated missing tools)${C_RESET}"
  printf '  %-*s  %-*s  %s\n' "$w_item" "Item" "$w_req" "Command" "Status"
  printf '  %-*s  %-*s  %s\n' "$w_item" "$(printf '%.0s-' $(seq 1 "$w_item"))" \
                              "$w_req"  "$(printf '%.0s-' $(seq 1 "$w_req"))"  "------"

  for i in "${!DEP_ROW_ITEM[@]}"; do
    if [ "${DEP_ROW_OK[$i]}" -eq 1 ]; then
      status="${C_GREEN}✓ available (${DEP_ROW_FOUND[$i]})${C_RESET}"
    else
      status="${C_RED}✗ missing${C_RESET}"
    fi
    printf '  %-*s  %-*s  %b\n' "$w_item" "${DEP_ROW_ITEM[$i]}" "$w_req" "${DEP_ROW_REQ[$i]}" "$status"
  done

  if [ "$DEP_MISSING_COUNT" -gt 0 ]; then
    printf '%s\n' "${C_YELLOW}${DEP_MISSING_COUNT} command(s) missing.${C_RESET} Install them before using the affected skills/agents."
  fi
}

build_dependency_table

# -----------------------------------------------------------------------------
# 5c. MCP server dependencies
# -----------------------------------------------------------------------------
# Maps a selected item to the MCP server(s) it relies on. These are reported in
# the summary only -- the installer does not configure MCP servers. Use the
# repo's assets/MCPs/.mcp.json as a starting template.
#
# Key format matches cmd_deps_for (skills: "<sub>/<name>", agents: "agent/<n>").
# A token may carry an optional "(fallback)" suffix to mark non-critical use.
mcp_deps_for() {
  case "$1" in
    chrome/chrome-devtools)              echo "chrome-devtools" ;;
    astro/astro)                         echo "astro-docs" ;;
    common/context7-cli)                 echo "context7(fallback)" ;;
    playwright/webapp-testing)           echo "playwright(fallback)" ;;
    playwright/e2e-testing)              echo "playwright(fallback)" ;;
    playwright/web-design-reviewer)      echo "playwright(fallback)" ;;
    *)                                   echo "" ;;
  esac
}

# MCP config files that may declare servers in the target project.
mcp_config_files() {
  printf '%s\n' \
    "${PROJECT_PATH}/.mcp.json" \
    "${PROJECT_PATH}/.cursor/mcp.json" \
    "${PROJECT_PATH}/.agents/mcp/mcp.json"
}

# Best-effort check: is an MCP server name referenced in any project config?
# Echoes the file it was found in (and returns 0) or returns 1 when absent.
mcp_configured() {
  local name="$1" f
  while IFS= read -r f; do
    [ -f "$f" ] || continue
    if grep -q "\"${name}\"" "$f" 2>/dev/null; then
      printf '%s' "$f"; return 0
    fi
  done < <(mcp_config_files)
  return 1
}

MCP_ROW_ITEM=()
MCP_ROW_SERVER=()
MCP_ROW_OK=()       # 1 = configured, 0 = not found
MCP_ROW_NOTE=()     # "" | "fallback"
MCP_MISSING_COUNT=0

add_mcp_rows() {
  local label="$1" toks="$2" t server note
  [ -n "$toks" ] || return 0
  for t in $toks; do
    note=""
    case "$t" in *"(fallback)") note="fallback"; server="${t%%(*}" ;; *) server="$t" ;; esac
    MCP_ROW_ITEM+=("$label")
    MCP_ROW_SERVER+=("$server")
    MCP_ROW_NOTE+=("$note")
    if mcp_configured "$server" >/dev/null; then
      MCP_ROW_OK+=("1")
    else
      MCP_ROW_OK+=("0")
      MCP_MISSING_COUNT=$(( MCP_MISSING_COUNT + 1 ))
    fi
  done
}

build_mcp_table() {
  local i
  for i in "${!SEL_SKILL_NAME[@]}"; do
    [ -n "${SEL_SKILL_NAME[$i]:-}" ] || continue
    add_mcp_rows "${SEL_SKILL_NAME[$i]}" "$(mcp_deps_for "${SEL_SKILL_SUB[$i]}/${SEL_SKILL_NAME[$i]}")"
  done
  for i in "${!SEL_README_NAME[@]}"; do
    [ -n "${SEL_README_NAME[$i]:-}" ] || continue
    add_mcp_rows "${SEL_README_NAME[$i]}" "$(mcp_deps_for "${SEL_README_NAME[$i]}/${SEL_README_NAME[$i]}")"
  done
  for i in "${!SEL_AGENT_NAME[@]}"; do
    [ -n "${SEL_AGENT_NAME[$i]:-}" ] || continue
    add_mcp_rows "${SEL_AGENT_NAME[$i]}" "$(mcp_deps_for "agent/${SEL_AGENT_NAME[$i]}")"
  done
}

print_mcp_table() {
  [ "${#MCP_ROW_ITEM[@]}" -gt 0 ] || return 0
  local i w_item=4 w_srv=10 status

  for i in "${!MCP_ROW_ITEM[@]}"; do
    [ "${#MCP_ROW_ITEM[$i]}"   -gt "$w_item" ] && w_item="${#MCP_ROW_ITEM[$i]}"
    [ "${#MCP_ROW_SERVER[$i]}" -gt "$w_srv"  ] && w_srv="${#MCP_ROW_SERVER[$i]}"
  done

  printf '\n%s\n' "${C_BOLD}MCP server dependencies:${C_RESET}"
  printf '%s\n'   "${C_DIM}(not configured by this script — see assets/MCPs/.mcp.json for a template)${C_RESET}"
  printf '  %-*s  %-*s  %s\n' "$w_item" "Item" "$w_srv" "MCP server" "Status"
  printf '  %-*s  %-*s  %s\n' "$w_item" "$(printf '%.0s-' $(seq 1 "$w_item"))" \
                              "$w_srv"  "$(printf '%.0s-' $(seq 1 "$w_srv"))"  "------"

  local note
  for i in "${!MCP_ROW_ITEM[@]}"; do
    if [ "${MCP_ROW_OK[$i]}" -eq 1 ]; then
      status="${C_GREEN}✓ configured${C_RESET}"
    else
      status="${C_YELLOW}● not configured${C_RESET}"
    fi
    note=""
    [ -n "${MCP_ROW_NOTE[$i]}" ] && note="  ${C_DIM}(${MCP_ROW_NOTE[$i]})${C_RESET}"
    printf '  %-*s  %-*s  %b%b\n' "$w_item" "${MCP_ROW_ITEM[$i]}" "$w_srv" "${MCP_ROW_SERVER[$i]}" "$status" "$note"
  done

  if [ "$MCP_MISSING_COUNT" -gt 0 ]; then
    printf '%s\n' "${C_YELLOW}${MCP_MISSING_COUNT} MCP server(s) not found${C_RESET} in the project's MCP config. Add them to use the affected skills."
  fi
}

build_mcp_table

# -----------------------------------------------------------------------------
# 5d. Optional install of missing external command dependencies
# -----------------------------------------------------------------------------
# Collect unique missing tokens (preserving "a|b" groups) from the dep table.
collect_missing_dep_tokens() {
  local i t seen=" "
  MISSING_DEP_TOKENS=()
  for i in "${!DEP_ROW_OK[@]}"; do
    [ "${DEP_ROW_OK[$i]}" -eq 0 ] || continue
    t="${DEP_ROW_TOKEN[$i]}"
    case "$seen" in *" ${t} "*) continue ;; esac
    seen="${seen}${t} "
    MISSING_DEP_TOKENS+=("$t")
  done
}

# Pick which concrete binary to install for a token (possibly "a|b").
# Prefers the first alternative that has a non-hint recipe.
pick_install_candidate() {
  local tok="$1" alt recipe kind
  case "$tok" in
    *"|"*)
      local OLD_IFS="$IFS"; IFS='|'
      for alt in $tok; do
        if project_has_command "$alt"; then
          IFS="$OLD_IFS"
          PICKED_CMD=""; return 1
        fi
      done
      for alt in $tok; do
        recipe="$(cmd_install_recipe "$alt")"
        kind="${recipe%%|*}"
        if [ -n "$recipe" ] && [ "$kind" != "hint" ]; then
          IFS="$OLD_IFS"
          PICKED_CMD="$alt"
          return 0
        fi
      done
      # Fall back to first alt so we can still print a hint.
      set -- $tok
      PICKED_CMD="$1"
      IFS="$OLD_IFS"
      return 0
      ;;
    *)
      if project_has_command "$tok"; then PICKED_CMD=""; return 1; fi
      PICKED_CMD="$tok"
      return 0
      ;;
  esac
}

# Build argv for a node-global install using the given package manager.
# Sets NG_ARGS array.
node_global_install_args() {
  local pkg="$1" pm="${2:-$NODE_PM}"
  NG_ARGS=()
  case "$pm" in
    pnpm)
      NG_ARGS=(pnpm add -g "$pkg") ;;
    yarn)
      NG_ARGS=(yarn global add "$pkg") ;;
    bun)
      NG_ARGS=(bun add -g "$pkg") ;;
    *)
      NG_ARGS=(npm install -g "$pkg") ;;
  esac
}

# Render a shell-safe display string for an argv list.
render_argv() {
  local rendered="" quoted arg
  for arg in "$@"; do
    printf -v quoted '%q' "$arg"
    rendered="${rendered}${rendered:+ }${quoted}"
  done
  printf '%s' "$rendered"
}

# Install one concrete binary using its curated recipe. Returns 0 on success.
install_one_dependency() {
  local cmd="$1"
  local recipe kind payload py rendered answer pm="$NODE_PM"
  recipe="$(cmd_install_recipe "$cmd")"
  if [ -z "$recipe" ]; then
    warn "No install recipe for '${cmd}' — install it manually."
    return 1
  fi
  kind="${recipe%%|*}"
  payload="${recipe#*|}"

  case "$kind" in
    hint)
      info "Install hint for ${C_BOLD}${cmd}${C_RESET}: ${payload}"
      return 1
      ;;
    node-global)
      if ! project_has_command node && ! project_has_command npm; then
        warn "Node.js is required to install '${cmd}' but was not found on PATH."
        return 1
      fi
      # Ensure the chosen PM binary exists; fall back to npm.
      if ! project_has_command "$pm"; then
        warn "Package manager '${pm}' not found; falling back to npm for '${cmd}'."
        pm="npm"
      fi
      node_global_install_args "$payload" "$pm"
      rendered="$(render_argv "${NG_ARGS[@]}")"
      ;;
    python-pip)
      py="$(project_command_path python3)"
      [ -n "$py" ] || py="$(project_command_path python)"
      if [ -z "$py" ]; then
        warn "Python is required to install '${cmd}' but was not found on PATH."
        return 1
      fi
      NG_ARGS=("$py" -m pip install --user "$payload")
      rendered="$(render_argv "${NG_ARGS[@]}")"
      ;;
    brew)
      if ! command -v brew >/dev/null 2>&1; then
        warn "'brew' not found — install '${cmd}' manually (e.g. from the vendor docs)."
        return 1
      fi
      NG_ARGS=(brew install "$payload")
      rendered="$(render_argv "${NG_ARGS[@]}")"
      ;;
    *)
      warn "Unknown install kind '${kind}' for '${cmd}'."
      return 1
      ;;
  esac

  if [ "$DRY_RUN" -eq 1 ]; then
    dry "Would install dependency '${cmd}': ${rendered}"
    RAN_COMMANDS+=("dep:${cmd}: ${rendered} (skipped: dry-run)")
    return 0
  fi

  info "Install command for '${cmd}': ${C_BOLD}${rendered}${C_RESET}"
  if [ "$ASSUME_YES" -eq 0 ]; then
    printf '%s' "${C_YELLOW}Run this install command? [y/N]${C_RESET} "
    IFS= read -r answer
    case "$answer" in
      y|Y|yes|YES) ;;
      *)
        warn "Skipped install for '${cmd}'."
        RAN_COMMANDS+=("dep:${cmd}: ${rendered} (skipped: not confirmed)")
        return 1
        ;;
    esac
  fi

  if run_in_project_env "${NG_ARGS[@]}"; then
    ok "Installed dependency: ${cmd}"
    RAN_COMMANDS+=("dep:${cmd}: ${rendered}")
    return 0
  fi
  warn "Install command failed for '${cmd}'."
  return 1
}

# Ask / run installs for every unique missing dependency token.
maybe_install_missing_dependencies() {
  local i tok candidate do_install=0 ans="n" any_attempt=0

  [ "$DEP_MISSING_COUNT" -gt 0 ] || return 0
  collect_missing_dep_tokens
  [ "${#MISSING_DEP_TOKENS[@]}" -gt 0 ] || return 0

  if [ "$INSTALL_DEPS" -eq 1 ]; then
    do_install=1
  elif [ "$DRY_RUN" -eq 1 ]; then
    return 0
  elif [ -t 0 ] && [ "$ASSUME_YES" -eq 0 ]; then
    printf '\n%s' "${C_YELLOW}Install missing dependencies now (curated recipes only)? [y/N]${C_RESET} "
    IFS= read -r ans
    case "$ans" in y|Y|yes|YES) do_install=1 ;; esac
  else
    # Non-interactive / -y without -d: report only (do not hang CI on a prompt).
    if [ "$ASSUME_YES" -eq 1 ]; then
      info "Missing dependencies detected. Re-run with ${C_BOLD}--install-deps${C_RESET} to install curated tools (${C_BOLD}-y${C_RESET} alone does not install them)."
    else
      info "Missing dependencies detected. Re-run with ${C_BOLD}--install-deps${C_RESET} (and ${C_BOLD}-y${C_RESET} if unattended) to install curated tools."
    fi
    return 0
  fi

  [ "$do_install" -eq 1 ] || return 0

  printf '\n%s\n' "${C_BOLD}Installing missing dependencies...${C_RESET}"
  for tok in "${MISSING_DEP_TOKENS[@]}"; do
    pick_install_candidate "$tok" || continue
    candidate="$PICKED_CMD"
    [ -n "$candidate" ] || continue
    any_attempt=1
    install_one_dependency "$candidate" || true
  done

  [ "$any_attempt" -eq 1 ] || return 0

  # Re-scan so the summary reflects anything that just became available.
  build_dependency_table
  printf '\n%s\n' "${C_BOLD}Updated dependency status:${C_RESET}"
  print_dependency_table
}

# -----------------------------------------------------------------------------
# 6. Perform the installation
# -----------------------------------------------------------------------------
INSTALLED_SKILLS=()
INSTALLED_AGENTS=()
INSTALLED_REMOTE_NAME=()
INSTALLED_REMOTE_SRC=()
RAN_COMMANDS=()
SPECIAL_NOTES=()

install_skill() {
  # Copy the entire skill directory (so references/ and helpers come along)
  # into .agents/skills/<name>/.
  local name="$1" src="$2" dest="${SKILLS_DEST}/$1"
  if [ "$DRY_RUN" -eq 1 ]; then
    dry "Would install skill: ${name} -> ${dest}/"
  else
    mkdir -p "$dest"
    cp -R "${src}/." "${dest}/"
    ok "Installed skill: ${name}"
  fi
  INSTALLED_SKILLS+=("$name")
}

install_agent() {
  local name="$1" src="$2"
  if [ "$DRY_RUN" -eq 1 ]; then
    dry "Would install agent: ${name} -> ${AGENTS_DEST}/${name}.md"
  else
    mkdir -p "$AGENTS_DEST"
    cp "$src" "${AGENTS_DEST}/${name}.md"
    ok "Installed agent: ${name}"
  fi
  INSTALLED_AGENTS+=("$name")
}

install_remote_skill() {
  # Each non-comment line in install.args is one argv token. This avoids eval
  # while preserving arguments containing spaces.
  local name="$1" src="$2"
  local args_file="${src}/install.args"
  local line rendered="" quoted answer
  local command_args=()

  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    case "$line" in
      ""|\#*) continue ;;
    esac
    command_args+=("$line")
  done < "$args_file"

  if [ "${#command_args[@]}" -eq 0 ]; then
    warn "No executable found in ${args_file} for '${name}'. Skipping."
    return 0
  fi

  for line in "${command_args[@]}"; do
    printf -v quoted '%q' "$line"
    rendered="${rendered}${rendered:+ }${quoted}"
  done

  if [ "$DRY_RUN" -eq 1 ]; then
    dry "Would run remote install for '${name}': ${rendered}"
    command -v "${command_args[0]}" >/dev/null 2>&1 ||
      warn "'${command_args[0]}' not found; this step would fail on a real run."
    RAN_COMMANDS+=("${name}: ${rendered} (skipped: dry-run)")
    return 0
  fi

  info "Remote install command for '${name}': ${C_BOLD}${rendered}${C_RESET}"
  if [ "$ASSUME_YES" -eq 0 ]; then
    printf '%s' "${C_YELLOW}Run this external command? [y/N]${C_RESET} "
    IFS= read -r answer
    case "$answer" in
      y|Y|yes|YES) ;;
      *)
        warn "Skipped remote install for '${name}'."
        RAN_COMMANDS+=("${name}: ${rendered} (skipped: not confirmed)")
        return 0 ;;
    esac
  fi

  if ! command -v "${command_args[0]}" >/dev/null 2>&1; then
    warn "'${command_args[0]}' not found; remote install for '${name}' skipped."
    return 0
  fi

  ( cd "$PROJECT_PATH" && "${command_args[@]}" )
  if [ $? -eq 0 ]; then
    ok "Ran remote install for: ${name}"
    RAN_COMMANDS+=("${name}: ${rendered}")
    INSTALLED_REMOTE_NAME+=("$name")
    INSTALLED_REMOTE_SRC+=("$src")
  else
    warn "Remote install command failed for '${name}'."
  fi
}

# Validate the output of a recommendation scan. Some CLIs (e.g. claude, agent)
# exit non-zero AND/OR write their error message into stdout, so a redirected
# file can look "generated" while actually containing an auth failure.
# On failure: keep the raw output as <file>.error.md, warn with a fix, and do
# NOT add a "review this file" note.
finalize_recommendation() {
  local label="$1" file="$2" rc="$3" hint="$4" path="${PROJECT_PATH}/$2"
  local failed=0

  [ "$rc" -ne 0 ] && failed=1
  if [ ! -s "$path" ]; then
    failed=1
  elif grep -qiE 'failed to authenticate|invalid authentication|not authenticated|unauthorized|api error:? *40[0-9]' "$path" 2>/dev/null; then
    failed=1
  fi

  if [ "$failed" -eq 1 ]; then
    local errfile="${file%.md}.error.md"
    [ -f "$path" ] && mv "$path" "${PROJECT_PATH}/${errfile}" 2>/dev/null
    warn "${label} failed (CLI exit ${rc}). This is usually an authentication problem."
    warn "  Fix: ${hint}"
    [ -f "${PROJECT_PATH}/${errfile}" ] && warn "  Raw output kept at ${PROJECT_PATH}/${errfile}"
    RAN_COMMANDS+=("${label}: FAILED — see ${errfile}")
    return 1
  fi

  RAN_COMMANDS+=("${label}: ${file} generated")
  SPECIAL_NOTES+=("Review ${path} and re-run install.sh for any suggested skills.")
  return 0
}

run_helper_command() {
  local id="$1" rc
  case "$id" in
    auto-skills)
      if [ "$DRY_RUN" -eq 1 ]; then
        dry "Would run in ${PROJECT_PATH}: npx autoskills"
        command -v npx >/dev/null 2>&1 || warn "npx not found; this step would be skipped on a real run."
        RAN_COMMANDS+=("auto-skills: npx autoskills (skipped: dry-run)"); return 0
      fi
      if ! command -v npx >/dev/null 2>&1; then
        warn "npx not found; cannot run autoskills. Install Node.js >= 22."; return 0
      fi
      info "Running autoskills in ${PROJECT_PATH} ..."
      ( cd "$PROJECT_PATH" && npx autoskills )
      RAN_COMMANDS+=("auto-skills: npx autoskills")
      ;;
    scan-cursor-recommendations)
      if [ "$DRY_RUN" -eq 1 ]; then
        dry "Would run in ${PROJECT_PATH}: agent -p <claude-automation-recommender> > cursor-recommendations.md"
        command -v agent >/dev/null 2>&1 || warn "'agent' CLI not found; this step would be skipped on a real run."
        RAN_COMMANDS+=("scan-cursor: cursor-recommendations.md (skipped: dry-run)"); return 0
      fi
      if ! command -v agent >/dev/null 2>&1; then
        warn "'agent' CLI not found; skipping Cursor recommendations scan."; return 0
      fi
      info "Scanning Cursor recommendations -> cursor-recommendations.md"
      ( cd "$PROJECT_PATH" && agent -p "$(cat "${SCRIPT_DIR}/.agents/skills/claude-automation-recommender/SKILL.md" 2>/dev/null || echo '/claude-automation-recommender')" --output-format text > cursor-recommendations.md ); rc=$?
      finalize_recommendation "scan-cursor" "cursor-recommendations.md" "$rc" \
        "authenticate the Cursor agent CLI (run 'agent login'), then re-run."
      ;;
    scan-claude-recommendations)
      if [ "$DRY_RUN" -eq 1 ]; then
        dry "Would run in ${PROJECT_PATH}: claude -p \"/claude-automation-recommender\" > claude-recommendations.md"
        command -v claude >/dev/null 2>&1 || warn "'claude' CLI not found; this step would be skipped on a real run."
        RAN_COMMANDS+=("scan-claude: claude-recommendations.md (skipped: dry-run)"); return 0
      fi
      if ! command -v claude >/dev/null 2>&1; then
        warn "'claude' CLI not found; skipping Claude recommendations scan."; return 0
      fi
      info "Scanning Claude recommendations -> claude-recommendations.md"
      ( cd "$PROJECT_PATH" && claude -p "/claude-automation-recommender" --output-format text > claude-recommendations.md ); rc=$?
      finalize_recommendation "scan-claude" "claude-recommendations.md" "$rc" \
        "authenticate the Claude CLI (run 'claude login', or set a valid ANTHROPIC_API_KEY), then re-run."
      ;;
    install-mcp)
      local mcp_dest="${PROJECT_PATH}/.agents/mcp/mcp.json"

      # Assemble the ordered list of MCP sources: this repo's base config first,
      # then any overlays (later overlays win on key clashes).
      local mcp_srcs=()
      [ -f "${SCRIPT_DIR}/assets/MCPs/mcp.json" ] && mcp_srcs+=("${SCRIPT_DIR}/assets/MCPs/mcp.json")
      local overlay
      for overlay in $AIFORGE_MCP_OVERLAY; do
        [ -f "$overlay" ] && mcp_srcs+=("$overlay")
      done
      if [ "${#mcp_srcs[@]}" -eq 0 ]; then
        warn "No MCP config found (base or overlay); skipping."; return 0
      fi

      if [ "$DRY_RUN" -eq 1 ]; then
        [ -f "$mcp_dest" ] && dry "Would back up existing .agents/mcp/mcp.json -> mcp.json.bak"
        dry "Would merge MCP servers from: ${mcp_srcs[*]} -> ${mcp_dest}"
        [ "${#mcp_srcs[@]}" -gt 1 ] && ! command -v jq >/dev/null 2>&1 && \
          warn "jq not found; a real run would copy the base config only and list overlay servers to add by hand."
        RAN_COMMANDS+=("install-mcp: mcp.json (skipped: dry-run)"); return 0
      fi

      mkdir -p "${PROJECT_PATH}/.agents/mcp"
      if [ -f "$mcp_dest" ]; then
        cp "$mcp_dest" "${mcp_dest}.bak"
        warn "Existing .agents/mcp/mcp.json backed up to mcp.json.bak"
      fi

      if [ "${#mcp_srcs[@]}" -eq 1 ]; then
        cp "${mcp_srcs[0]}" "$mcp_dest"
        ok "Installed MCP config -> .agents/mcp/mcp.json"
        RAN_COMMANDS+=("install-mcp: .agents/mcp/mcp.json")
      elif command -v jq >/dev/null 2>&1; then
        # Deep-merge every source's .mcpServers; later sources win on key clashes.
        jq -s 'reduce .[] as $f ({}; . * $f.mcpServers) | {mcpServers: .}' "${mcp_srcs[@]}" > "$mcp_dest"
        ok "Merged MCP servers (${#mcp_srcs[@]} source(s)) -> .agents/mcp/mcp.json"
        RAN_COMMANDS+=("install-mcp: merged .agents/mcp/mcp.json")
      else
        cp "${mcp_srcs[0]}" "$mcp_dest"
        warn "jq not found — copied the base config only; add overlay servers by hand (install jq to automate: brew install jq)."
        RAN_COMMANDS+=("install-mcp: .agents/mcp/mcp.json (partial — jq missing)")
      fi
      SPECIAL_NOTES+=("Review ${mcp_dest} and remove any MCP servers you don't need; wire it up with the sync-ai skill.")
      ;;
  esac
}

if [ "$DRY_RUN" -eq 1 ]; then
  dry "Previewing installation (no changes will be made) ..."
else
  info "Starting installation ..."
fi

# Agents
for idx in "${!SEL_AGENT_NAME[@]}"; do
  [ -n "${SEL_AGENT_NAME[$idx]}" ] || continue
  install_agent "${SEL_AGENT_NAME[$idx]}" "${SEL_AGENT_SRC[$idx]}"
done

# Render per-tool agent files when the project ships .agents/agent-settings.ini
apply_agent_settings

# Skills (copy SKILL.md bundles)
for idx in "${!SEL_SKILL_NAME[@]}"; do
  [ -n "${SEL_SKILL_NAME[$idx]}" ] || continue
  install_skill "${SEL_SKILL_NAME[$idx]}" "${SEL_SKILL_SRC[$idx]}"
done

# Explicitly selected remote skill bundles
for idx in "${!SEL_README_NAME[@]}"; do
  [ -n "${SEL_README_NAME[$idx]:-}" ] || continue
  install_remote_skill "${SEL_README_NAME[$idx]}" "${SEL_README_SRC[$idx]}"
done

# Helper commands (run sequentially; each waits for the previous to finish)
for idx in "${!SEL_CMD[@]}"; do
  [ -n "${SEL_CMD[$idx]:-}" ] || continue
  run_helper_command "${SEL_CMD[$idx]}"
done

# -----------------------------------------------------------------------------
# 7. Collect subfolder README post-install prompts (e.g. hexagonal-architecture)
# -----------------------------------------------------------------------------
seen_subs=" "
for idx in "${!SEL_SKILL_SUB[@]}"; do
  sub="${SEL_SKILL_SUB[$idx]}"
  [ -n "$sub" ] || continue
  case "$seen_subs" in *" $sub "*) continue ;; esac
  seen_subs="${seen_subs}${sub} "
  readme="${SCRIPT_DIR}/skills/${sub}/README.md"
  if [ -f "$readme" ]; then
    prompt="$(extract_code_block "$readme" markdown)"
    if [ -n "$prompt" ]; then
      SPECIAL_NOTES+=("Post-install prompt for '${sub}' (from skills/${sub}/README.md):
${prompt}")
    fi
  fi
done

# -----------------------------------------------------------------------------
# 8. Copy AGENTS.template.md -> project AGENTS.md
# -----------------------------------------------------------------------------
# Prefer a caller-provided template (AIFORGE_AGENTS_TEMPLATE); else the bundled one.
AGENTS_TEMPLATE="${AIFORGE_AGENTS_TEMPLATE:-${SCRIPT_DIR}/AGENTS.template.md}"

AGENTS_MD_COPIED=0
if [ -f "$AGENTS_TEMPLATE" ]; then
  dest="${PROJECT_PATH}/AGENTS.md"
  if [ "$DRY_RUN" -eq 1 ]; then
    [ -f "$dest" ] && dry "Would back up existing AGENTS.md -> AGENTS.md.bak"
    dry "Would copy ${AGENTS_TEMPLATE} -> ${dest}"
    AGENTS_MD_COPIED=1
  else
    if [ -f "$dest" ]; then
      cp "$dest" "${dest}.bak"
      warn "Existing AGENTS.md backed up to AGENTS.md.bak"
    fi
    cp "$AGENTS_TEMPLATE" "$dest"
    ok "Copied $(basename "$AGENTS_TEMPLATE") -> AGENTS.md"
    AGENTS_MD_COPIED=1
  fi
else
  warn "AGENTS template not found (${AGENTS_TEMPLATE}); skipped AGENTS.md creation."
fi

# -----------------------------------------------------------------------------
# 8b. Write the install manifest (.agents/manifest.json)
# -----------------------------------------------------------------------------
# Records what was installed, from which source, and at which upstream commit,
# so a later run can update or uninstall deliberately instead of guessing.

# Minimal JSON string escaper (backslash + double-quote; names/paths only).
json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '%s' "$s"
}

# Classify a source path into a human-readable origin label:
#   * under this repo         -> "ai-forge"
#   * under an extra root     -> that root's basename (e.g. "sewan-ai-forge")
#   * otherwise               -> "unknown"
source_label_for() {
  local src="$1" root
  case "$src" in
    "$SCRIPT_DIR"|"$SCRIPT_DIR"/*) printf 'ai-forge'; return 0 ;;
  esac
  for root in $AIFORGE_EXTRA_ROOTS; do
    case "$src" in
      "$root"|"$root"/*) basename "$root"; return 0 ;;
    esac
  done
  printf 'unknown'
}

# Git commit of a root, or "null" (unquoted JSON) when not a repo.
git_commit_of() {
  local root="$1" c
  c="$(git -C "$root" rev-parse HEAD 2>/dev/null)" || { printf 'null'; return 0; }
  printf '"%s"' "$c"
}

write_manifest() {
  local total=$(( ${#INSTALLED_SKILLS[@]} + ${#INSTALLED_AGENTS[@]} + ${#INSTALLED_REMOTE_NAME[@]} ))
  [ "$total" -gt 0 ] || return 0   # nothing meaningful to record

  local manifest="${PROJECT_PATH}/.agents/manifest.json"
  local ts; ts="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u)"

  # --- sources array (ai-forge + each extra root) ---
  local root name src_json="["
  src_json="${src_json}{\"name\":\"ai-forge\",\"root\":\"$(json_escape "$SCRIPT_DIR")\",\"commit\":$(git_commit_of "$SCRIPT_DIR")}"
  for root in $AIFORGE_EXTRA_ROOTS; do
    name="$(basename "$root")"
    src_json="${src_json},{\"name\":\"$(json_escape "$name")\",\"root\":\"$(json_escape "$root")\",\"commit\":$(git_commit_of "$root")}"
  done
  src_json="${src_json}]"

  # --- skills array ---
  local skills_json="[" i sep=""
  for i in "${!SEL_SKILL_NAME[@]}"; do
    [ -n "${SEL_SKILL_NAME[$i]:-}" ] || continue
    skills_json="${skills_json}${sep}{\"name\":\"$(json_escape "${SEL_SKILL_NAME[$i]}")\",\"source\":\"$(json_escape "$(source_label_for "${SEL_SKILL_SRC[$i]}")")\",\"path\":\"$(json_escape ".agents/skills/${SEL_SKILL_NAME[$i]}")\"}"
    sep=","
  done
  skills_json="${skills_json}]"

  # --- agents array ---
  local agents_json="[" ; sep=""
  for i in "${!SEL_AGENT_NAME[@]}"; do
    [ -n "${SEL_AGENT_NAME[$i]:-}" ] || continue
    agents_json="${agents_json}${sep}{\"name\":\"$(json_escape "${SEL_AGENT_NAME[$i]}")\",\"source\":\"$(json_escape "$(source_label_for "${SEL_AGENT_SRC[$i]}")")\",\"path\":\"$(json_escape ".agents/agents/${SEL_AGENT_NAME[$i]}.md")\"}"
    sep=","
  done
  agents_json="${agents_json}]"

  # --- remote skills: installed via their reviewed external command, so no
  #     local path is tracked, only name + source ---
  local remote_json="[" ; sep=""
  for i in "${!INSTALLED_REMOTE_NAME[@]}"; do
    [ -n "${INSTALLED_REMOTE_NAME[$i]:-}" ] || continue
    remote_json="${remote_json}${sep}{\"name\":\"$(json_escape "${INSTALLED_REMOTE_NAME[$i]}")\",\"source\":\"$(json_escape "$(source_label_for "${INSTALLED_REMOTE_SRC[$i]}")")\"}"
    sep=","
  done
  remote_json="${remote_json}]"

  # --- commands array (ids of helper commands that were selected) ---
  local cmds_json="[" ; sep=""
  for i in "${!SEL_CMD[@]}"; do
    [ -n "${SEL_CMD[$i]:-}" ] || continue
    cmds_json="${cmds_json}${sep}\"$(json_escape "${SEL_CMD[$i]}")\""
    sep=","
  done
  cmds_json="${cmds_json}]"

  if [ "$DRY_RUN" -eq 1 ]; then
    dry "Would write install manifest -> ${manifest}"
    return 0
  fi

  mkdir -p "${PROJECT_PATH}/.agents"
  cat > "$manifest" <<JSON
{
  "schema": "ai-forge/install-manifest@1",
  "generatedAt": "${ts}",
  "target": "$(json_escape "$PROJECT_PATH")",
  "sources": ${src_json},
  "skills": ${skills_json},
  "agents": ${agents_json},
  "remoteSkills": ${remote_json},
  "commands": ${cmds_json}
}
JSON
  ok "Wrote install manifest -> .agents/manifest.json"
}

write_manifest

# -----------------------------------------------------------------------------
# 9. Summary
# -----------------------------------------------------------------------------
if [ "$DRY_RUN" -eq 1 ]; then
  _verb="would be installed"
  printf '\n%s\n' "${C_BOLD}═════════════════ Installation summary (dry-run) ═════════════════${C_RESET}"
else
  _verb="installed"
  printf '\n%s\n' "${C_BOLD}════════════════════ Installation summary ════════════════════${C_RESET}"
fi
printf '%s\n'   "Target project: ${C_CYAN}${PROJECT_PATH}${C_RESET}"

if [ "${#INSTALLED_AGENTS[@]}" -gt 0 ]; then
  printf '\n%s\n' "${C_BOLD}Agents ${_verb} (-> .agents/agents/):${C_RESET}"
  for a in "${INSTALLED_AGENTS[@]}"; do printf '  • %s\n' "$a"; done
fi

if [ "${#INSTALLED_SKILLS[@]}" -gt 0 ]; then
  printf '\n%s\n' "${C_BOLD}Skills ${_verb} (-> .agents/skills/):${C_RESET}"
  for s in "${INSTALLED_SKILLS[@]}"; do printf '  • %s\n' "$s"; done
fi

if [ "${#DROP_NAMES[@]}" -gt 0 ]; then
  printf '\n%s\n' "${C_YELLOW}Skipped (unmet dependencies):${C_RESET}"
  for d in "${DROP_NAMES[@]}"; do printf '  • %s\n' "$d"; done
fi

# External command dependencies (system tools the selected items expect).
print_dependency_table

# MCP server dependencies (MCP servers the selected items rely on).
print_mcp_table

# Optionally install curated missing CLIs (--install-deps or interactive prompt).
# Runs before "Commands run" so successful installs appear in that list.
maybe_install_missing_dependencies

if [ "${#RAN_COMMANDS[@]}" -gt 0 ]; then
  printf '\n%s\n' "${C_BOLD}Commands run:${C_RESET}"
  for c in "${RAN_COMMANDS[@]}"; do printf '  • %s\n' "$c"; done
fi

# sync-ai recommendation
if is_skill_selected "sync-ai"; then
  printf '\n%s\n' "${C_YELLOW}Recommended:${C_RESET} run the ${C_BOLD}sync-ai${C_RESET} skill now to sync AI context files across your tools."
fi

# Special README notes (hexagonal prompt, scan recommendations, etc.)
if [ "${#SPECIAL_NOTES[@]}" -gt 0 ]; then
  for note in "${SPECIAL_NOTES[@]}"; do
    printf '\n%s\n' "${C_BOLD}Note:${C_RESET}"
    printf '%s\n' "$note"
  done
fi

# AGENTS.md adapt instruction
if [ "$AGENTS_MD_COPIED" -eq 1 ]; then
  cat <<EOF

${C_BOLD}Next step — adapt AGENTS.md${C_RESET}
From your Agent (Claude, Gemini, etc.), run the following prompt to adapt the \`AGENTS.md\` file:

  ${C_CYAN}> From the \`AGENTS.md\` file, review it and do the instruction on the \`TODO\` sections.${C_RESET}
EOF
fi

# Reminder: auto-skills / Cursor recommendations scan are disabled in the menu
# above (known issue) — point the user at the manual commands instead.
cat <<EOF

${C_YELLOW}${C_BOLD}Remember:${C_RESET} \`auto-skills\` and the Cursor recommendations scan are temporarily disabled
in the menu above. To pull in more recommended skills/agents and improve your AI config,
run both commands yourself in the target project:

  ${C_CYAN}npx autoskills${C_RESET}
  ${C_CYAN}agent -p "/claude-automation-recommender" --output-format text > cursor-recommendations.md${C_RESET}
EOF

if [ "$DRY_RUN" -eq 1 ]; then
  printf '\n%s\n' "${C_CYAN}${C_BOLD}Dry-run complete.${C_RESET} Re-run without ${C_BOLD}--dry-run${C_RESET} to apply these changes."
else
  printf '\n%s\n' "${C_GREEN}${C_BOLD}Done.${C_RESET}"
fi
