#!/usr/bin/env bats
# tests/macupdate.bats — macupdate behavior tests
#
# Run:  bats tests/macupdate.bats
#
# Each test uses an isolated HOME and a PATH made up only of stubs
# (STUB_DIR:/usr/bin:/bin:/usr/sbin:/sbin). sudo and softwareupdate are always
# stubbed; the real system is never touched. Stubs write the arguments they
# were called with to the $CALLS file.

setup() {
    SCRIPT="$BATS_TEST_DIRNAME/../${MACUPDATE_SCRIPT:-macupdate}"
    [ -f "$SCRIPT" ] || { echo "missing $SCRIPT" >&2; return 1; }
    TEST_HOME=$(mktemp -d -t macupdate6-XXXXXX)
    STUB_DIR=$(mktemp -d -t macupdate6-stubs-XXXXXX)
    export HOME="$TEST_HOME"
    export PATH="$STUB_DIR:/usr/bin:/bin:/usr/sbin:/sbin"
    export MACUPDATE_NO_CLEAR=1
    CALLS="$TEST_HOME/.calls"
    LOGDIR="$TEST_HOME/.cache/macupdate"
    touch "$CALLS"
    stub sudo
    stub softwareupdate 'echo "No new software available." >&2'
    HOLDER_PID=""
}

teardown() {
    [ -n "$HOLDER_PID" ] && kill "$HOLDER_PID" 2>/dev/null || true
    rm -rf "$TEST_HOME" "$STUB_DIR" 2>/dev/null || true
}

# stub NAME [BODY] — puts a fake command on PATH that records the call
stub() {
    local name="$1" body="${2:-exit 0}"
    {
        printf '#!/bin/bash\n'
        printf 'echo "%s $*" >> "%s"\n' "$name" "$CALLS"
        printf '%s\n' "$body"
    } >"$STUB_DIR/$name"
    chmod +x "$STUB_DIR/$name"
}

# brew stub driven by environment variables
stub_brew() {
    stub brew '
case "$1" in
  --prefix) if [[ "${2:-}" == node ]]; then echo "${BREW_NODE_PREFIX:-/nonexistent}"; else echo "${BREW_RUBY_PREFIX:-/nonexistent}"; fi ;;
  outdated) if [[ "$*" == *--cask* ]]; then printf "%b" "${BREW_OUTDATED_CASK:-}";
            elif [[ -f "${BREW_STATE:-/nonexistent}" ]]; then printf "%b" "${BREW_OUTDATED_AFTER:-}";
            else printf "%b" "${BREW_OUTDATED_FORMULA:-}"; fi ;;
  list)     [[ "$*" == *--pinned* ]] && printf "%b" "${BREW_PINNED:-}" ;;
  doctor)   if [[ -n "${BREW_DOCTOR_RC:-}" ]]; then echo "Warning: unlinked kegs"; exit "$BREW_DOCTOR_RC"; fi ;;
  upgrade)  [[ -n "${BREW_STATE:-}" ]] && touch "$BREW_STATE"; exit "${BREW_UPGRADE_RC:-0}" ;;
  services) printf "%b" "${BREW_SERVICES:-Name Status User File\n}" ;;
esac
exit 0'
}

calls() { cat "$CALLS"; }
log_count() { find "$LOGDIR" -maxdepth 1 -name 'macupdate-*.log' 2>/dev/null | wc -l | tr -d ' '; }
json_status() {  # json_status FILE MODULE
    /usr/bin/python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["modules"][sys.argv[2]]["status"])' "$1" "$2"
}
last_json() { find "$LOGDIR" -maxdepth 1 -name 'macupdate-*.json' | sort | tail -1; }
json_detail() {  # json_detail FILE MODULE
    /usr/bin/python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["modules"][sys.argv[2]]["detail"])' "$1" "$2"
}

# ── Arguments and exit codes ──────────────────────────────────────────

@test "--version prints 6.x" {
    run "$SCRIPT" --version
    [ "$status" -eq 0 ]
    [[ "$output" == "macupdate 6."* ]]
}

@test "--help documents the exit codes" {
    run "$SCRIPT" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"64"* ]]
    [[ "$output" == *"75"* ]]
}

@test "unknown parameter exits with 64 and writes no log" {
    run "$SCRIPT" --bogus
    [ "$status" -eq 64 ]
    [ "$(log_count)" -eq 0 ]
}

@test "--only with an unknown module exits with 64" {
    run "$SCRIPT" --only bogus --dry-run
    [ "$status" -eq 64 ]
    [[ "$output" == *"Unknown module"* ]]
}

@test "--only without a value exits with 64" {
    run "$SCRIPT" --only
    [ "$status" -eq 64 ]
}

@test "--list-modules lists core and extended modules" {
    run "$SCRIPT" --list-modules
    [ "$status" -eq 0 ]
    [[ "$output" == *"brew"* ]]
    [[ "$output" == *"deno"* ]]
    [[ "$output" == *"browser-cache"* ]]
}

@test "--only runs an extended module without the group flag" {
    stub deno
    run "$SCRIPT" --only deno
    [ "$status" -eq 0 ]
    grep -q '^deno upgrade' "$CALLS"
}

@test "--only accepts a comma-separated list" {
    stub deno
    stub mise
    run "$SCRIPT" --only deno,mise
    [ "$status" -eq 0 ]
    grep -q '^deno upgrade' "$CALLS"
    grep -q '^mise ' "$CALLS"
}

# ── Dry-run ───────────────────────────────────────────────────────────

@test "--dry-run runs no command that changes anything" {
    stub_brew
    export BREW_OUTDATED_FORMULA='wget\n'
    stub mas 'case "$1" in outdated) echo "123 AppA (1.0 -> 1.1)";; esac'
    stub npm 'case "$1" in outdated) echo "{\"left-pad\": {\"current\":\"1\",\"latest\":\"2\"}}";; esac'
    stub pipx
    stub rustup
    stub cargo '[[ "$*" == "install-update --version" ]] && echo "cargo-install-update 1"; exit 0'
    stub uv 'case "$1 $2" in "tool list") echo "serena v1";; esac'
    stub poetry
    stub bun
    run "$SCRIPT" --dry-run
    [ "$status" -eq 0 ]
    # read-only queries (e.g. brew autoremove --dry-run) are allowed
    ! grep -v -- '--dry-run' "$CALLS" | grep -qE '^(pipx upgrade-all|rustup update|rustup self|cargo install-update -a|uv tool upgrade|uv cache|npm update|npm cache|brew (update|upgrade|cleanup|autoremove)|mas upgrade|poetry self|bun upgrade)'
}

@test "--dry-run reports python and rust as 'planned', not 'current'" {
    stub pipx
    stub rustup
    run "$SCRIPT" --dry-run --json --skip-system
    [ "$status" -eq 0 ]
    j=$(last_json)
    [ "$(json_status "$j" python)" = "planned" ]
    [ "$(json_status "$j" rust)" = "planned" ]
}

@test "--dry-run reports a pending brew package as 'available', not partial" {
    stub_brew
    export BREW_OUTDATED_FORMULA='wget\n'
    run "$SCRIPT" --dry-run --json --only brew
    [ "$status" -eq 0 ]
    [ "$(json_status "$(last_json)" brew)" = "available" ]
}

# ── Status accuracy ───────────────────────────────────────────────────

@test "an app skipped via MAS_SKIP_IDS is not counted as 'left over'" {
    mkdir -p "$HOME/.config/macupdate"
    echo 'MAS_SKIP_IDS=(456)' >"$HOME/.config/macupdate/config.sh"
    stub mas "
st=\"$TEST_HOME/.mas_state\"
case \"\$1\" in
  outdated) if [ -f \"\$st\" ]; then echo '456 AppB (2.0 -> 2.1)'; else printf '123 AppA (1.0 -> 1.1)\n456 AppB (2.0 -> 2.1)\n'; fi ;;
  upgrade) [ \"\$2\" = 123 ] && touch \"\$st\" ;;
esac"
    run "$SCRIPT" --only mas --json
    [ "$status" -eq 0 ]
    [ "$(json_status "$(last_json)" mas)" = "updated" ]
    ! grep -q '^mas upgrade 456' "$CALLS"
}

@test "a brew doctor warning alone does not make brew partial" {
    stub_brew
    export BREW_DOCTOR_RC=1
    run "$SCRIPT" --only brew --json
    [ "$status" -eq 0 ]
    [ "$(json_status "$(last_json)" brew)" = "current" ]
    [[ "$output" == *"brew doctor"* ]]
}

@test "a pinned formula is not counted as 'left over'" {
    stub_brew
    export BREW_OUTDATED_FORMULA='foo\n' BREW_PINNED='foo\n'
    run "$SCRIPT" --only brew --json
    [ "$status" -eq 0 ]
    [ "$(json_status "$(last_json)" brew)" = "current" ]
}

@test "brew updates are counted; a brew upgrade failure is partial + exit 2" {
    stub_brew
    export BREW_OUTDATED_FORMULA='wget\n' BREW_OUTDATED_AFTER='' BREW_STATE="$TEST_HOME/.brew_state"
    run "$SCRIPT" --only brew --json
    [ "$status" -eq 0 ]
    [ "$(json_status "$(last_json)" brew)" = "updated" ]
    rm -f "$TEST_HOME/.brew_state"
    export BREW_UPGRADE_RC=1
    run "$SCRIPT" --only brew --json
    [ "$status" -eq 2 ]
    [ "$(json_status "$(last_json)" brew)" = "partial" ]
}

@test "gem outdated stderr warnings are not counted as outdated gems" {
    stub_brew
    mkdir -p "$TEST_HOME/rubyprefix/bin" "$TEST_HOME/gems"
    export BREW_RUBY_PREFIX="$TEST_HOME/rubyprefix"
    cat >"$TEST_HOME/rubyprefix/bin/gem" <<EOF
#!/bin/bash
echo "gem \$*" >> "$CALLS"
st="$TEST_HOME/.gem_state"
case "\$1" in
  env) echo "$TEST_HOME/gems" ;;
  outdated)
    if [ -f "\$st" ]; then
      for i in 1 2 3 4 5; do echo "/x/rdoc.rb:\$i: warning: already initialized constant RDoc::X" >&2; done
    else
      printf 'csv (3.3.5 < 3.3.6)\nrdoc (7.0.4 < 8.0.0)\n'
    fi ;;
  update) [[ "\$*" == *--system* ]] || { touch "\$st"; echo "Gems updated: csv rdoc"; } ;;
esac
exit 0
EOF
    chmod +x "$TEST_HOME/rubyprefix/bin/gem"
    run "$SCRIPT" --only ruby --json
    [ "$status" -eq 0 ]
    [ "$(json_status "$(last_json)" ruby)" = "updated" ]
}

@test "npm bundled by volta is not counted as 'still outdated'" {
    stub volta
    stub npm 'case "$1" in outdated) echo "{\"npm\": {\"current\":\"11\",\"latest\":\"12\"}}";; esac'
    run "$SCRIPT" --only node --json
    [ "$status" -eq 0 ]
    [ "$(json_status "$(last_json)" node)" = "current" ]
}

@test "an npm allowScripts block is warned about with package names and is partial" {
    stub npm 'case "$1" in
  outdated) echo "{}";;
  update) echo "npm warn allow-scripts 1 package has install scripts not yet covered by allowScripts:"
          echo "npm warn allow-scripts   node-pty@1.0.0 (install: node-gyp rebuild)";;
esac'
    run "$SCRIPT" --only node --json
    [ "$status" -eq 2 ]
    [ "$(json_status "$(last_json)" node)" = "partial" ]
    [[ "$output" == *"node-pty@1.0.0"* ]]
}

@test "pnpm update -g is not called when there are no pnpm global packages" {
    stub pnpm 'case "$1" in ls) echo "No global packages found";; esac'
    run "$SCRIPT" --only node
    [ "$status" -eq 0 ]
    ! grep -q '^pnpm update' "$CALLS"
}

# ── Safe defaults ─────────────────────────────────────────────────────

@test "a default run does not clean caches and does not touch conda" {
    stub npm 'case "$1" in outdated) echo "{}";; esac'
    stub pnpm 'case "$1" in ls) echo "No global packages found";; esac'
    stub yarn 'case "$1" in --version) echo "4.18.0";; esac'
    stub uv 'case "$1 $2" in "tool list") echo "serena v1";; esac'
    stub pipx
    stub conda
    run "$SCRIPT" --skip-system
    ! grep -qE '^(yarn cache|uv cache|pnpm store|npm cache|conda (update|clean|install))' "$CALLS" || false
    grep -q '^uv tool upgrade --all' "$CALLS"
    grep -q '^pipx upgrade-all' "$CALLS"
}

@test "--extended does not delete the SwiftPM cache without --aggressive-clean" {
    stub swift
    mkdir -p "$HOME/Library/Caches/org.swift.swiftpm"
    touch "$HOME/Library/Caches/org.swift.swiftpm/keep"
    run "$SCRIPT" --only swift
    [ -f "$HOME/Library/Caches/org.swift.swiftpm/keep" ]
}

@test "--all does not include deep-clean modules" {
    run "$SCRIPT" --all --dry-run --skip-system
    [ "$status" -eq 0 ]
    [[ "$output" != *"[browser-cache]"* ]]
    [[ "$output" == *"[deno]"* ]]
}

@test "deep-clean does not delete without confirmation when there is no tty" {
    mkdir -p "$HOME/Library/Caches/Google/Chrome"
    touch "$HOME/Library/Caches/Google/Chrome/keep"
    run bash -c '"$0" --only browser-cache </dev/null' "$SCRIPT"
    [ -f "$HOME/Library/Caches/Google/Chrome/keep" ]
}

@test "deep-clean deletes with --yes" {
    mkdir -p "$HOME/Library/Caches/Google/Chrome"
    touch "$HOME/Library/Caches/Google/Chrome/gone"
    run bash -c '"$0" --only browser-cache --yes </dev/null' "$SCRIPT"
    [ ! -e "$HOME/Library/Caches/Google/Chrome/gone" ]
}

@test "--maintenance uv cache prune times out instead of hanging" {
    stub pgrep 'exit 1'   # isolate from uv processes on the real machine
    stub uv 'case "$1 $2" in "cache prune") exec sleep 30;; esac'
    export MACUPDATE_UV_PRUNE_TIMEOUT=2
    SECONDS=0
    run "$SCRIPT" --maintenance --only cache
    [ "$SECONDS" -lt 15 ]
    [[ "$output" == *"timed out"* ]]
}

# ── Lock, log, JSON ───────────────────────────────────────────────────

@test "exits with 75 when the lock is held and leaves no empty log" {
    mkdir -p "$LOGDIR/run.lock"
    bash -c 'exec -a macupdate-holder sleep 30' &
    HOLDER_PID=$!
    echo "$HOLDER_PID" >"$LOGDIR/run.lock/pid"
    sleep 0.3
    run "$SCRIPT" --dry-run --skip-system
    [ "$status" -eq 75 ]
    [ "$(log_count)" -eq 0 ]
}

@test "latest.log points to this run's log" {
    run "$SCRIPT" --dry-run --skip-system
    [ "$status" -eq 0 ]
    target=$(readlink "$LOGDIR/latest.log")
    [ -f "$target" ]
    [[ "$target" == "$LOGDIR"/macupdate-*.log ]]
}

@test "--json-only stdout is valid JSON (no subcommand output mixed in)" {
    stub git 'echo "Already up to date."'
    mkdir -p "$HOME/.fzf"
    printf '#!/bin/bash\necho "fzf binary installed"\n' >"$HOME/.fzf/install"
    chmod +x "$HOME/.fzf/install"
    run bash -c '"$0" --json-only --only fzf 2>/dev/null' "$SCRIPT"
    [ "$status" -eq 0 ]
    printf '%s' "$output" | /usr/bin/python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["modules"]["fzf"]["status"]'
}

# ── Report mode ───────────────────────────────────────────────────────

@test "--report runs no command that changes anything and counts from stdout" {
    stub_brew
    export BREW_OUTDATED_FORMULA='wget\n'
    stub npm 'case "$1" in outdated) [[ "$*" == *--json* ]] && echo "{\"left-pad\": {}}" || echo "left-pad 1 2"; echo "npm warn something" >&2;; esac'
    stub pipx
    stub rustup
    mkdir -p "$TEST_HOME/rubyprefix/bin" "$TEST_HOME/gems"
    export BREW_RUBY_PREFIX="$TEST_HOME/rubyprefix"
    cat >"$TEST_HOME/rubyprefix/bin/gem" <<GEM
#!/bin/bash
echo "gem \$*" >> "$CALLS"
case "\$1" in
  env) echo "$TEST_HOME/gems" ;;
  outdated) printf 'csv (3.3.5 < 3.3.6)\n'; for i in 1 2 3; do echo "warning: already initialized constant" >&2; done ;;
esac
GEM
    chmod +x "$TEST_HOME/rubyprefix/bin/gem"
    run "$SCRIPT" --report --json --skip-system
    [ "$status" -eq 0 ]
    ! grep -vE -- '--(dry-run|help)' "$CALLS" | grep -qE '^(pipx upgrade-all|rustup update|npm update|brew (update|upgrade|cleanup)|gem (update|cleanup))' || false
    j=$(last_json)
    /usr/bin/python3 - "$j" <<'PY'
import json,sys
m=json.load(open(sys.argv[1]))["modules"]
assert m["ruby"]["detail"].startswith("1 gem"), m["ruby"]
assert m["node"]["detail"].startswith("1 npm"), m["node"]
assert m["brew"]["detail"].startswith("1 package"), m["brew"]
PY
}

@test "--doctor does not run npm's cache-changing and version checks" {
    stub npm
    run "$SCRIPT" --doctor
    grep -q '^npm doctor ' "$CALLS"
    ! grep -qE '^npm doctor *$|^npm doctor .*(cache|versions)' "$CALLS"
}

@test "--report --skip-system does not query softwareupdate" {
    run "$SCRIPT" --report --skip-system
    [ "$status" -eq 0 ]
    ! grep -q '^softwareupdate' "$CALLS"
}

@test "--dry-run does not run gem update/cleanup for ruby" {
    stub_brew
    mkdir -p "$TEST_HOME/rubyprefix/bin" "$TEST_HOME/gems"
    export BREW_RUBY_PREFIX="$TEST_HOME/rubyprefix"
    printf '#!/bin/bash\necho "gem $*" >> "%s"\ncase "$1" in env) echo "%s/gems";; outdated) echo "csv (1 < 2)";; esac\n' "$CALLS" "$TEST_HOME" >"$TEST_HOME/rubyprefix/bin/gem"
    chmod +x "$TEST_HOME/rubyprefix/bin/gem"
    run "$SCRIPT" --dry-run --only ruby --json
    [ "$status" -eq 0 ]
    grep -q '^gem outdated' "$CALLS"
    ! grep -qE '^gem (update|cleanup)' "$CALLS" || false
    [ "$(json_status "$(last_json)" ruby)" = "available" ]
}

# ── v6.0.1 ────────────────────────────────────────────────────────────

@test "ruby: a plugin symlink pointing to a read-only target is detected in advance" {
    stub_brew
    mkdir -p "$TEST_HOME/rubyprefix/bin" "$TEST_HOME/gems/plugins" "$TEST_HOME/cellar"
    echo "# plugin" >"$TEST_HOME/cellar/rdoc_plugin.rb"
    chmod 444 "$TEST_HOME/cellar/rdoc_plugin.rb"
    ln -s "$TEST_HOME/cellar/rdoc_plugin.rb" "$TEST_HOME/gems/plugins/rdoc_plugin.rb"
    export BREW_RUBY_PREFIX="$TEST_HOME/rubyprefix"
    printf '#!/bin/bash\necho "gem $*" >> "%s"\ncase "$1" in env) echo "%s/gems";; outdated) echo "csv (1 < 2)";; esac\n' "$CALLS" "$TEST_HOME" >"$TEST_HOME/rubyprefix/bin/gem"
    chmod +x "$TEST_HOME/rubyprefix/bin/gem"
    run "$SCRIPT" --only ruby --json
    chmod 644 "$TEST_HOME/cellar/rdoc_plugin.rb"
    [ "$status" -eq 2 ]
    ! grep -qE '^gem (update|cleanup)' "$CALLS" || false
    [[ "$output" == *"symlink"* ]]
}

@test "node: a volta package version change counts as an update" {
    stub volta 'case "$1" in list)
  if [ -f "$HOME/.volta_state" ]; then v=1.1.0; else v=1.0.0; fi
  echo "package openclaw@$v / openclaw / node@24 npm@built-in (default)";; esac'
    stub npm 'case "$1" in outdated) echo "{}";; update) touch "$HOME/.volta_state";; esac'
    run "$SCRIPT" --only node --json
    [ "$status" -eq 0 ]
    [ "$(json_status "$(last_json)" node)" = "updated" ]
    [[ "$output" == *"openclaw"* ]]
}

@test "node: partial reasons are reported together (blocked + still outdated)" {
    stub npm 'case "$1" in
  outdated) echo "{\"left-pad\": {}}";;
  update) echo "npm warn allow-scripts   node-pty@1.0.0 (install: node-gyp rebuild)";;
esac'
    run "$SCRIPT" --only node --json
    [ "$status" -eq 2 ]
    detail=$(/usr/bin/python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["modules"]["node"]["detail"])' "$(last_json)")
    [[ "$detail" == *"node-pty@1.0.0"* ]]
    [[ "$detail" == *"left-pad"* ]]
}

# ── v6.0.2 ────────────────────────────────────────────────────────────

# Volta applies `npm update -g` to every package as `npm update --global <name>`
# and reinstalls the package even when the version is the same (REPLACE); allowScripts
# warnings come back on every run. An up-to-date package must never be installed.
@test "node: npm update -g is not called when volta packages are up to date" {
    stub volta 'case "$1" in list) echo "package openclaw@2026.9.7 / openclaw / node@24 npm@built-in (default)";; esac'
    stub npm 'case "$1" in
  outdated) echo "{}";;
  view) echo "2026.9.7";;
  update) echo "npm warn allow-scripts   koffi@3.3.1 (install: node ./cnoke.cjs)";;
esac'
    run "$SCRIPT" --only node --json
    [ "$status" -eq 0 ]
    grep -q '^npm view openclaw version' "$CALLS"
    ! grep -q '^npm update' "$CALLS" || false
    [ "$(json_status "$(last_json)" node)" = "current" ]
}

@test "node: only the volta package with a newer version is updated" {
    stub volta 'case "$1" in list)
  if [ -f "$HOME/.volta_state" ]; then v=1.1.0; else v=1.0.0; fi
  echo "package @scope/tool@$v / tool / node@24 npm@built-in (default)"
  echo "package docsify-cli@5.0.0 / docsify / node@24 npm@built-in (default)";; esac'
    stub npm 'case "$1" in
  outdated) echo "{}";;
  view) case "$2" in @scope/tool) echo "1.1.0";; docsify-cli) echo "5.0.0";; esac;;
  update) touch "$HOME/.volta_state";;
esac'
    run "$SCRIPT" --only node --json
    [ "$status" -eq 0 ]
    grep -qx 'npm update -g @scope/tool' "$CALLS"
    [ "$(json_status "$(last_json)" node)" = "updated" ]
}

@test "node: a volta package whose version cannot be queried is still updated" {
    stub volta 'case "$1" in list) echo "package openclaw@1.0.0 / openclaw / node@24 npm@built-in (default)";; esac'
    stub npm 'case "$1" in outdated) echo "{}";; view) exit 1;; esac'
    run "$SCRIPT" --only node
    grep -qx 'npm update -g openclaw' "$CALLS"
}

@test "node --dry-run: an outdated volta package is reported as 'available', npm update does not run" {
    stub volta 'case "$1" in list) echo "package openclaw@1.0.0 / openclaw / node@24 npm@built-in (default)";; esac'
    stub npm 'case "$1" in outdated) echo "{}";; view) echo "1.1.0";; esac'
    run "$SCRIPT" --dry-run --only node --json
    [ "$status" -eq 0 ]
    ! grep -q '^npm update' "$CALLS" || false
    [ "$(json_status "$(last_json)" node)" = "available" ]
}

@test "node --report: a volta package update is counted" {
    stub volta 'case "$1" in list) echo "package openclaw@1.0.0 / openclaw / node@24 npm@built-in (default)";; esac'
    stub npm 'case "$1" in outdated) [[ "$*" == *--json* ]] && echo "{}";; view) echo "1.1.0";; esac'
    run "$SCRIPT" --report --only node --json
    [ "$status" -eq 0 ]
    ! grep -q '^npm update' "$CALLS" || false
    [[ "$output" == *"openclaw 1.0.0 → 1.1.0"* ]]
    detail=$(/usr/bin/python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["modules"]["node"]["detail"])' "$(last_json)")
    [[ "$detail" == "1 "* ]]
}

@test "brew: the deprecated HOMEBREW_NO_REQUIRE_TAP_TRUST is not exported" {
    unset HOMEBREW_NO_REQUIRE_TAP_TRUST
    stub brew "echo \"TRUST=\${HOMEBREW_NO_REQUIRE_TAP_TRUST-unset}\" >> \"$CALLS\""
    run "$SCRIPT" --only brew-services
    grep -q '^TRUST=unset' "$CALLS"
    ! grep -q '^TRUST=1' "$CALLS"
}

@test "brew-services: a service in the error state is warned about" {
    stub_brew
    export BREW_SERVICES='Name          Status  User File\ncloudflared   error  1       user ~/Library/LaunchAgents/sh.brew.cloudflared.plist\nredis         started user ~/Library/LaunchAgents/homebrew.mxcl.redis.plist\ncolima        none\n'
    run "$SCRIPT" --only brew-services --json
    [ "$status" -eq 0 ]
    [[ "$output" == *"⚠"*"cloudflared"* ]]
    /usr/bin/python3 - "$(last_json)" <<'PY'
import json,sys
d=json.load(open(sys.argv[1]))
m=d["modules"]["brew-services"]
assert m["status"]=="completed", m
assert "cloudflared" in m["detail"] and "redis" in m["detail"], m
assert any("cloudflared" in w for w in d["warnings"]), d["warnings"]
PY
}

@test "the right edge of the header box is aligned" {
    run "$SCRIPT" --dry-run --skip-system --only mas
    [ "$status" -eq 0 ]
    printf '%s\n' "$output" | head -4 | /usr/bin/python3 -c '
import sys
lines = sys.stdin.buffer.read().decode("utf-8").splitlines()
assert lines[0].startswith("╔") and lines[3].startswith("╚"), lines
assert len({len(l) for l in lines}) == 1, [len(l) for l in lines]'
}

@test "a skipped module's reason is written once" {
    run "$SCRIPT" --only docker
    [ "$status" -eq 0 ]
    [ "$(printf '%s\n' "$output" | grep -c 'Docker prune is optional')" -eq 1 ]
}

@test "durations in the slowest modules list are right-aligned" {
    stub mas 'sleep 2'
    run "$SCRIPT" --only mas
    printf '%s\n' "$output" | grep -qE '^ {2}[ 0-9]{3}s  mas$'
}

@test "softwareupdate does not show header noise" {
    stub softwareupdate 'echo "Software Update Tool"; echo; echo "Finding available software"; echo "No new software available." >&2'
    run "$SCRIPT" --only softwareupdate
    [ "$status" -eq 0 ]
    [[ "$output" != *"Finding available software"* ]]
    [[ "$output" == *"No new software available."* ]]
}

@test "rust: rustup self update is not called if rustup update already checked itself" {
    stub rustup 'case "$1" in update) echo "info: checking for self-update (current version: 1.29.1)";; esac'
    run "$SCRIPT" --only rust
    grep -q '^rustup update' "$CALLS"
    ! grep -q '^rustup self update' "$CALLS"
}

@test "rust: rustup self update is called if there was no self-update check" {
    stub rustup
    run "$SCRIPT" --only rust
    grep -q '^rustup self update' "$CALLS"
}

# ── v6.0.3 ────────────────────────────────────────────────────────────

# CodingAssistant/codex is the settings/session directory of the Codex agent in Xcode;
# Agents/* are downloaded agents. They are not caches (they had been deleted on 2026-10-02).
@test "app-cache does not touch the Xcode CodingAssistant directories" {
    local ca="$HOME/Library/Developer/Xcode/CodingAssistant"
    mkdir -p "$ca/Agents/claude" "$ca/Agents/codex" "$ca/codex" "$HOME/Library/Caches/JetBrains"
    touch "$ca/Agents/claude/agent" "$ca/Agents/codex/agent" "$ca/codex/auth.json" "$HOME/Library/Caches/JetBrains/gone"
    run bash -c '"$0" --only app-cache --yes </dev/null' "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -f "$ca/Agents/claude/agent" ]
    [ -f "$ca/Agents/codex/agent" ]
    [ -f "$ca/codex/auth.json" ]
    [ ! -e "$HOME/Library/Caches/JetBrains/gone" ]
}

@test "node: a failed subcommand is reported by name" {
    stub bun 'echo "Bun upgrade failed with error: HTTPForbidden"; exit 1'
    run "$SCRIPT" --only node --json
    [ "$status" -eq 2 ]
    [[ "$(json_detail "$(last_json)" node)" == *"bun upgrade"* ]]
}

@test "python: a failed subcommand is reported by name" {
    stub pipx 'exit 1'
    run "$SCRIPT" --only python --json
    [ "$status" -eq 2 ]
    [[ "$(json_detail "$(last_json)" python)" == *"pipx upgrade-all"* ]]
}

@test "rust: a failed subcommand is reported by name" {
    stub rustup 'case "$1" in update) exit 1;; esac'
    run "$SCRIPT" --only rust --json
    [ "$status" -eq 2 ]
    [[ "$(json_detail "$(last_json)" rust)" == *"rustup update"* ]]
}

@test "deep-clean: the confirmation timeout reason is written correctly" {
    mkdir -p "$HOME/Library/Caches/Google/Chrome"
    touch "$HOME/Library/Caches/Google/Chrome/keep"
    export MACUPDATE_CONFIRM_TIMEOUT=1
    run bash -c 'sleep 3 | script -q /dev/null "$0" --only browser-cache --json' "$SCRIPT"
    [ -f "$HOME/Library/Caches/Google/Chrome/keep" ]
    [[ "$(json_detail "$(last_json)" browser-cache)" == *"no answer"* ]]
}

@test "mail-downloads: without a tty the reason is not 'user cancelled'" {
    local md="$HOME/Library/Containers/com.apple.mail/Data/Library/Mail Downloads/X"
    mkdir -p "$md"; echo data >"$md/a.pdf"
    run bash -c '"$0" --only mail-downloads --json </dev/null' "$SCRIPT"
    [ -f "$md/a.pdf" ]
    [[ "$(json_detail "$(last_json)" mail-downloads)" == *"no tty"* ]]
}

@test "mail-downloads: when deleted, the status detail says so" {
    local md="$HOME/Library/Containers/com.apple.mail/Data/Library/Mail Downloads/X"
    mkdir -p "$md"; echo data >"$md/a.pdf"
    run bash -c '"$0" --only mail-downloads --yes --json </dev/null' "$SCRIPT"
    [ ! -e "$md" ]
    [[ "$(json_detail "$(last_json)" mail-downloads)" == *"cleaned"* ]]
}

# Gems bundled with Ruby (default/bundled) come with `brew upgrade ruby`;
# passing them to gem update had produced an io-wait 1.0.0 / rdoc 8.1.0 mix.
ruby_fixture() {  # ruby_fixture "<outdated before>" "<outdated after>" "<bundled with Ruby>"
    stub_brew
    mkdir -p "$TEST_HOME/rubyprefix/bin" "$TEST_HOME/gems"
    export BREW_RUBY_PREFIX="$TEST_HOME/rubyprefix"
    cat >"$TEST_HOME/rubyprefix/bin/gem" <<EOF
#!/bin/bash
echo "gem \$*" >> "$CALLS"
st="$TEST_HOME/.gem_state"
case "\$1" in
  env) echo "$TEST_HOME/gems" ;;
  outdated) if [ -f "\$st" ]; then printf '$2'; else printf '$1'; fi ;;
  update) [[ "\$*" == *--system* ]] || touch "\$st" ;;
esac
exit 0
EOF
    printf '#!/bin/bash\nprintf "%s"\n' "$3" >"$TEST_HOME/rubyprefix/bin/ruby"
    chmod +x "$TEST_HOME/rubyprefix/bin/gem" "$TEST_HOME/rubyprefix/bin/ruby"
}

@test "ruby: gems bundled with Ruby are not passed to gem update" {
    ruby_fixture 'csv (3.3.5 < 3.3.6)\nio-wait (0.4.0 < 1.0.0)\nrdoc (7.0.4 < 8.1.0)\n' \
                 'io-wait (0.4.0 < 1.0.0)\nrdoc (7.0.4 < 8.1.0)\n' 'io-wait\\nrdoc\\n'
    run "$SCRIPT" --only ruby --json
    [ "$status" -eq 0 ]
    grep -qx 'gem update --no-document csv' "$CALLS"
    ! grep -E '^gem update --no-document' "$CALLS" | grep -qE 'io-wait|rdoc' || false
    [ "$(json_status "$(last_json)" ruby)" = "updated" ]
    [[ "$output" == *"Skipped 2 gems bundled with Ruby"* ]]
    grep -q 'io-wait rdoc' "$(find "$LOGDIR" -name 'macupdate-*.log' | head -1)"
}

@test "ruby: gem update is not called if only gems bundled with Ruby are outdated" {
    ruby_fixture 'io-wait (0.4.0 < 1.0.0)\n' 'io-wait (0.4.0 < 1.0.0)\n' 'io-wait\\n'
    run "$SCRIPT" --only ruby --json
    [ "$status" -eq 0 ]
    grep -q '^gem update --system' "$CALLS"
    ! grep -q '^gem update --no-document' "$CALLS" || false
    [ "$(json_status "$(last_json)" ruby)" = "current" ]
}

# ── --repos (with real git repositories) ──────────────────────────────

# git_clone_fixture BUCKET NAME — $TEST_HOME/remotes/NAME.git (bare) and its
# $HOME/projects/BUCKET/NAME clone; the first commit has a tracked "file".
git_clone_fixture() {
    local b="$1" n="$2" seed="$TEST_HOME/seed-$1-$2"
    git init -q -b main "$seed"
    echo v1 >"$seed/file"
    git -C "$seed" add file
    git -C "$seed" -c user.email=t@t -c user.name=t commit -q -m init
    mkdir -p "$TEST_HOME/remotes" "$HOME/projects/$b"
    git clone -q --bare "$seed" "$TEST_HOME/remotes/$n.git"
    git clone -q "$TEST_HOME/remotes/$n.git" "$HOME/projects/$b/$n"
}
remote_commit() {  # remote_commit NAME — push a new commit to the remote repository
    local w="$TEST_HOME/work-$1"
    [[ -d "$w" ]] || git clone -q "$TEST_HOME/remotes/$1.git" "$w"
    echo "$RANDOM" >>"$w/file"
    git -C "$w" -c user.email=t@t -c user.name=t commit -q -am upd
    git -C "$w" push -q origin HEAD:main
}
head_of()   { git -C "$HOME/projects/$1" rev-parse HEAD; }
remote_head() { git -C "$TEST_HOME/remotes/$1.git" rev-parse main; }

@test "repos: a clean repository that is behind is fast-forwarded" {
    git_clone_fixture clones foo
    remote_commit foo
    run "$SCRIPT" --only repos --json
    [ "$status" -eq 0 ]
    [ "$(head_of clones/foo)" = "$(remote_head foo)" ]
    [ "$(json_status "$(last_json)" repos)" = "updated" ]
    [[ "$output" == *"clones/foo"*"+1"* ]]
}

@test "repos: a repository with local changes is not touched" {
    git_clone_fixture private bar
    remote_commit bar
    old=$(head_of private/bar)
    echo yerel >>"$HOME/projects/private/bar/file"
    run "$SCRIPT" --only repos --json
    [ "$status" -eq 0 ]
    [ "$(head_of private/bar)" = "$old" ]
    grep -q yerel "$HOME/projects/private/bar/file"
}

@test "repos: a repository without a remote is not an error, yerel/ is out of scope" {
    git_clone_fixture clones foo
    git init -q -b main "$HOME/projects/private/noremote"
    git_clone_fixture yerel baz
    remote_commit baz
    old=$(head_of yerel/baz)
    run "$SCRIPT" --only repos --json
    [ "$status" -eq 0 ]
    [ "$(head_of yerel/baz)" = "$old" ]
    [ "$(json_status "$(last_json)" repos)" = "current" ]
}

@test "repos: a diverged repository is reported as partial by name" {
    git_clone_fixture clones foo
    remote_commit foo
    echo yerel-commit >>"$HOME/projects/clones/foo/file"
    git -C "$HOME/projects/clones/foo" -c user.email=t@t -c user.name=t commit -q -am local
    old=$(head_of clones/foo)
    run "$SCRIPT" --only repos --json
    [ "$status" -eq 2 ]
    [ "$(head_of clones/foo)" = "$old" ]
    [[ "$(json_detail "$(last_json)" repos)" == *"clones/foo"* ]]
}

@test "repos: git hooks in the repository are not run" {
    git_clone_fixture clones foo
    remote_commit foo
    printf '#!/bin/sh\ntouch "%s"\n' "$TEST_HOME/hook-ran" >"$HOME/projects/clones/foo/.git/hooks/post-merge"
    chmod +x "$HOME/projects/clones/foo/.git/hooks/post-merge"
    run "$SCRIPT" --only repos
    [ "$(head_of clones/foo)" = "$(remote_head foo)" ]
    [ ! -e "$TEST_HOME/hook-ran" ]
}

@test "repos --dry-run: no fetch or merge" {
    git_clone_fixture clones foo
    remote_commit foo
    old=$(head_of clones/foo)
    old_remote_ref=$(git -C "$HOME/projects/clones/foo" rev-parse origin/main)
    run "$SCRIPT" --dry-run --only repos --json
    [ "$status" -eq 0 ]
    [ "$(head_of clones/foo)" = "$old" ]
    [ "$(git -C "$HOME/projects/clones/foo" rev-parse origin/main)" = "$old_remote_ref" ]
    [ "$(json_status "$(last_json)" repos)" = "planned" ]
}

@test "repos: an unresponsive remote times out instead of hanging" {
    git_clone_fixture clones foo
    git -C "$HOME/projects/clones/foo" remote set-url origin ssh://example.invalid/foo.git
    stub ssh 'exec sleep 30'
    export MACUPDATE_REPOS_TIMEOUT=2
    SECONDS=0
    run "$SCRIPT" --only repos --json
    [ "$SECONDS" -lt 15 ]
    [ "$status" -eq 2 ]
    [[ "$(json_detail "$(last_json)" repos)" == *"clones/foo"* ]]
}

@test "repos --dry-run lists repositories on one line per bucket" {
    git_clone_fixture clones foo
    git_clone_fixture clones bar
    git_clone_fixture private baz
    run "$SCRIPT" --dry-run --only repos
    [ "$status" -eq 0 ]
    [ "$(printf '%s\n' "$output" | grep -c '^\$ git -C')" -eq 0 ]
    printf '%s\n' "$output" | grep -qE '^  clones \(2\): bar foo$'
    printf '%s\n' "$output" | grep -qE '^  private \(1\): baz$'
}

# When a PR is merged and the remote branch is deleted, fetch --prune removes the upstream;
# the repository must not silently count as "up to date".
@test "repos: a branch whose upstream was deleted is reported" {
    git_clone_fixture clones foo
    local w="$TEST_HOME/work-foo"
    git clone -q "$TEST_HOME/remotes/foo.git" "$w"
    git -C "$w" push -q origin HEAD:refs/heads/feat
    git -C "$HOME/projects/clones/foo" fetch -q
    git -C "$HOME/projects/clones/foo" checkout -q -b feat --track origin/feat
    git -C "$TEST_HOME/remotes/foo.git" branch -q -D feat
    run "$SCRIPT" --only repos --json
    [ "$status" -eq 0 ]
    [[ "$output" == *"upstream deleted"*"clones/foo"* ]]
}

# ── v6.0.6: wrong statuses in --all output ────────────────────────────

@test "aws: a binary that does not run is partial + warning, no 'done with brew' claim" {
    stub aws 'echo "/usr/local/bin/aws: Bad CPU type in executable" >&2; exit 126'
    run "$SCRIPT" --only aws --json
    [ "$status" -eq 2 ]
    [[ "$output" == *"Rosetta"* ]]
    [[ "$output" != *"done with brew upgrade"* ]]
    [ "$(json_status "$(last_json)" aws)" = "partial" ]
}

@test "aws: a non-brew install is reported correctly" {
    stub aws 'echo "aws-cli/2.31.0 Python/3.13 Darwin/27 exe/x86_64"'
    run "$SCRIPT" --only aws --json
    [ "$status" -eq 0 ]
    [[ "$output" != *"done with brew upgrade"* ]]
    [[ "$(json_detail "$(last_json)" aws)" == *"non-brew"* ]]
}

@test "mise: a self-update failure is reported as partial" {
    stub mise 'case "$1" in self-update) echo "mise ERROR RateLimitedError" >&2; exit 1;; esac'
    run "$SCRIPT" --only mise --json
    [ "$status" -eq 2 ]
    [[ "$(json_detail "$(last_json)" mise)" == *"mise self-update"* ]]
}

@test "pyenv: not called if the update plugin is missing" {
    stub pyenv 'case "$1" in root) echo "$HOME/.pyenv";; commands) printf "install\nversions\n";; update) exit 1;; esac'
    run "$SCRIPT" --only pyenv --json
    [ "$status" -eq 0 ]
    ! grep -q '^pyenv update' "$CALLS" || false
    [ "$(json_status "$(last_json)" pyenv)" = "skipped" ]
}

@test "vscode: extensions are not installed twice if the code command belongs to Cursor" {
    local bin="$TEST_HOME/Applications/Cursor.app/Contents/Resources/app/bin"
    mkdir -p "$bin"
    printf '#!/bin/bash\necho "code $*" >> "%s"\n[ "$1" = --list-extensions ] && echo ms-python.python\nexit 0\n' "$CALLS" >"$bin/code"
    chmod +x "$bin/code"
    ln -s "$bin/code" "$STUB_DIR/code"
    run "$SCRIPT" --only vscode --json
    [ "$status" -eq 0 ]
    ! grep -q -- '--install-extension' "$CALLS" || false
    [ "$(json_status "$(last_json)" vscode)" = "skipped" ]
}

@test "--maintenance: cache prune is skipped without waiting while a uv process is running" {
    stub pgrep 'echo 4242'
    stub uv 'case "$1 $2" in "cache prune") exec sleep 30;; esac'
    export MACUPDATE_UV_PRUNE_TIMEOUT=3
    run "$SCRIPT" --maintenance --only cache
    ! grep -q '^uv cache prune' "$CALLS" || false
    [[ "$output" == *"uv is running"* ]]
}

@test "omz: an update is summarized as '+N commit', banner and git output are not printed" {
    mkdir -p "$HOME/.oh-my-zsh/tools" "$HOME/.oh-my-zsh/custom/plugins"
    printf '#!/bin/bash\necho "  __ omz-banner __"\necho "Hooray! Oh My Zsh has been updated!"\n' >"$HOME/.oh-my-zsh/tools/upgrade.sh"
    chmod +x "$HOME/.oh-my-zsh/tools/upgrade.sh"
    git_clone_fixture tmp zsh-x
    git clone -q "$TEST_HOME/remotes/zsh-x.git" "$HOME/.oh-my-zsh/custom/plugins/zsh-x"
    remote_commit zsh-x
    run "$SCRIPT" --only omz --json
    [ "$status" -eq 0 ]
    [[ "$output" == *"zsh-x +1 commit"* ]]
    [[ "$output" != *"omz-banner"* ]]
    [[ "$output" != *"Fast-forward"* ]]
    [ "$(json_status "$(last_json)" omz)" = "updated" ]
}

@test "repos does not run in a default run" {
    git_clone_fixture clones foo
    remote_commit foo
    old=$(head_of clones/foo)
    run "$SCRIPT" --skip-system
    [ "$(head_of clones/foo)" = "$old" ]
}

@test "no color codes are written to the log file" {
    run bash -c 'sleep 2 | script -q /dev/null "$0" --only mas' "$SCRIPT"
    [[ "$output" == *$'\033'* ]]
    ! grep -q $'\033' "$(find "$LOGDIR" -name 'macupdate-*.log' | head -1)"
}

# ── v6.0.7: dry-run does not rotate logs ─────────────────────────

# Puts a log older than LOG_MAX_DAYS and its JSON into LOGDIR
old_log_fixture() {
    mkdir -p "$LOGDIR"
    echo eski >"$LOGDIR/macupdate-20200101-000000.log"
    echo '{}' >"$LOGDIR/macupdate-20200101-000000.json"
    touch -t 202001010000 "$LOGDIR/macupdate-20200101-000000.log" "$LOGDIR/macupdate-20200101-000000.json"
}

@test "--dry-run does not delete old logs" {
    stub_brew
    old_log_fixture
    run "$SCRIPT" --only brew-services --dry-run
    [ "$status" -eq 0 ]
    [ -f "$LOGDIR/macupdate-20200101-000000.log" ]
    [ -f "$LOGDIR/macupdate-20200101-000000.json" ]
}

@test "a non-dry-run run rotates old logs" {
    stub_brew
    old_log_fixture
    run "$SCRIPT" --only brew-services
    [ "$status" -eq 0 ]
    [ ! -e "$LOGDIR/macupdate-20200101-000000.log" ]
    [ ! -e "$LOGDIR/macupdate-20200101-000000.json" ]
}

# ── v6.1.0: Homebrew node's own global npm packages ─────────────────

# brew_node_fixture — a fake Homebrew node prefix with its own npm and node. Its npm
# records calls as "brew-npm …" plus the node that `env node` resolves to, and
# reports left-pad (and the formula's bundled npm/corepack) as outdated until
# `update` runs. BREW_NPM_AFTER sets what is still outdated after the update.
brew_node_fixture() {
    BREW_NODE_PREFIX="$TEST_HOME/brewnode"
    export BREW_NODE_PREFIX
    mkdir -p "$BREW_NODE_PREFIX/bin"
    printf '#!/bin/bash\nexit 0\n' >"$BREW_NODE_PREFIX/bin/node"
    cat >"$BREW_NODE_PREFIX/bin/npm" <<STUB
#!/bin/bash
echo "brew-npm \$*" >> "$CALLS"
echo "brew-npm-node \$(command -v node)" >> "$CALLS"
case "\$1" in
  outdated) if [ -f "\$HOME/.brew_npm_state" ]; then echo "\${BREW_NPM_AFTER:-{\}}";
            else echo '{"left-pad": {}, "npm": {}, "corepack": {}}'; fi;;
  update)   touch "\$HOME/.brew_npm_state";;
esac
exit 0
STUB
    chmod +x "$BREW_NODE_PREFIX/bin/node" "$BREW_NODE_PREFIX/bin/npm"
    stub_brew
}

@test "node: Homebrew node's global packages are updated with its own npm and node" {
    brew_node_fixture
    stub volta
    stub npm 'case "$1" in outdated) echo "{}";; esac'
    run "$SCRIPT" --only node --json
    [ "$status" -eq 0 ]
    grep -qx 'brew-npm update -g left-pad' "$CALLS"
    grep -qx "brew-npm-node $BREW_NODE_PREFIX/bin/node" "$CALLS"
    ! grep -q '^npm update' "$CALLS" || false
    [ "$(json_status "$(last_json)" node)" = "updated" ]
}

@test "node: Homebrew node's bundled npm and corepack are not updated or counted" {
    brew_node_fixture
    stub npm 'case "$1" in outdated) echo "{}";; esac'
    run "$SCRIPT" --only node --json
    [ "$status" -eq 0 ]
    ! grep -qE '^brew-npm update .*(npm|corepack)' "$CALLS" || false
    [[ "$(json_detail "$(last_json)" node)" == "1 global package updated" ]]
}

@test "node: a Homebrew node package still outdated after the update is partial" {
    brew_node_fixture
    export BREW_NPM_AFTER='{"left-pad": {}}'
    stub npm 'case "$1" in outdated) echo "{}";; esac'
    run "$SCRIPT" --only node --json
    [ "$status" -eq 2 ]
    [[ "$(json_detail "$(last_json)" node)" == *"still outdated (Homebrew node): left-pad"* ]]
}

@test "node --dry-run: Homebrew node packages are counted, brew npm update does not run" {
    brew_node_fixture
    stub npm 'case "$1" in outdated) echo "{}";; esac'
    run "$SCRIPT" --dry-run --only node --json
    [ "$status" -eq 0 ]
    grep -q '^brew-npm outdated' "$CALLS"
    ! grep -q '^brew-npm update' "$CALLS" || false
    [ "$(json_status "$(last_json)" node)" = "available" ]
    [[ "$output" == *"brew_npm update -g left-pad"* ]]
}

@test "node --report: Homebrew node packages are counted" {
    brew_node_fixture
    stub npm 'case "$1" in outdated) [[ "$*" == *--json* ]] && echo "{}";; esac'
    run "$SCRIPT" --report --only node --json
    [ "$status" -eq 0 ]
    ! grep -q '^brew-npm update' "$CALLS" || false
    [[ "$(json_detail "$(last_json)" node)" == "1 npm global update" ]]
}

@test "node: BREW_NPM_GLOBALS=0 leaves Homebrew node's packages alone" {
    brew_node_fixture
    stub npm 'case "$1" in outdated) echo "{}";; esac'
    mkdir -p "$HOME/.config/macupdate"
    echo 'BREW_NPM_GLOBALS=0' >"$HOME/.config/macupdate/config.sh"
    run "$SCRIPT" --only node --json
    [ "$status" -eq 0 ]
    ! grep -q '^brew-npm' "$CALLS" || false
}

@test "node: Homebrew's npm is not run twice when it is the npm on PATH" {
    brew_node_fixture
    ln -s "$BREW_NODE_PREFIX/bin/npm" "$STUB_DIR/npm"
    run "$SCRIPT" --only node --json
    [ "$status" -eq 0 ]
    [ "$(grep -c '^brew-npm update' "$CALLS")" -eq 1 ]
    ! grep -q '^brew-npm update -g left-pad' "$CALLS" || false
}

# ── audit-duplicates: Finder duplicate names ────────────────────────

@test "audit-duplicates: English and Turkish Finder duplicates are found, each once" {
    local a="$HOME/Applications"
    mkdir -p "$a/Foo kopyası.app" "$a/Foo kopyası 2.app" "$a/Bar copy.app" \
             "$a/Bar copy 2.app" "$a/Qux 2.app" "$a/Baz.app" "$a/Baz.app arması"
    run "$SCRIPT" --only audit-duplicates
    [ "$status" -eq 0 ]
    for name in "Foo kopyası.app" "Foo kopyası 2.app" "Bar copy.app" "Bar copy 2.app" "Qux 2.app"; do
        [ "$(grep -cF "$a/$name (" <<<"$output")" -eq 1 ]
    done
    [[ "$output" != *"$a/Baz.app ("* ]]
    [[ "$output" != *"arması"* ]]
}

