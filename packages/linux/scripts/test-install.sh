#!/usr/bin/env bash
# install.sh's update, each step after the switch made to fail (review #1069, #1298): `current` and the unit go back to
# what they were and the runtime before is started again. Offline and in a throw-away folder: install.sh is copied
# beside a build-runtime.sh that makes a stand-in runtime, and systemctl, systemd-run and curl are stand-ins that
# write down what they were asked. Nothing of this machine's own service or runtimes is touched.
#
#   packages/linux/scripts/test-install.sh
#
# On a Mac (no GNU mv -T, head -n -2, flock) small stand-ins for those come first on PATH.
set -euo pipefail

SRC="$(cd "$(dirname "$0")" && pwd)/install.sh"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/agentswitch-test-install.XXXXXX")"
trap 'rm -rf "$ROOT"' EXIT
failures=0
mark=0

# A fresh world: $W/repo/packages/linux/scripts/install.sh, a home, stand-ins on PATH.
world() {
  W="$ROOT/$1"
  mkdir -p "$W/repo/packages/linux/scripts" "$W/home" "$W/stubs" "$W/state"
  cp "$SRC" "$W/repo/packages/linux/scripts/install.sh"
  echo 0 > "$W/state/generation"

  # Each build is the next generation; its node says which one it is (by the folder it runs from).
  cat > "$W/repo/packages/linux/scripts/build-runtime.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
mkdir -p "$1/node/bin" "$1/daemon/dist"
cat "$STATE/generation" > "$1/generation"
cat > "$1/node/bin/node" <<'NODE'
#!/usr/bin/env bash
gen="$(cat "$(dirname "$0")/../../generation")"
if [ "$1" = "-e" ]; then echo 4711; exit 0; fi
shift 2   # --no-warnings=… cli.js
case "$1 ${2:-}" in
  "service install")
    mkdir -p "$(dirname "$UNIT_FILE")"
    echo "unit written by generation $gen" > "$UNIT_FILE"
    if [ "$FAIL" = install ] && [ "$gen" = "$FAIL_GEN" ]; then exit 21; fi
    # The unit written and then left so that it cannot be written over: what goes back cannot be put back.
    if [ "$FAIL" = install-lock ] && [ "$gen" = "$FAIL_GEN" ]; then chmod 444 "$UNIT_FILE"; exit 21; fi
    # The runtime before taken away meanwhile (generation 1's folder).
    if [ "$FAIL" = install-gone ] && [ "$gen" = "$FAIL_GEN" ]; then rm -rf "$RUNTIMES/20260101-000001-local"; exit 21; fi
    # enable --now: started on what `current` is.
    echo "$gen" > "$STATE/running"; exit 0 ;;
  "gate ") exit 0 ;;
esac
exit 0
NODE
chmod 755 "$1/node/bin/node"
SH
  chmod 755 "$W/repo/packages/linux/scripts/build-runtime.sh"

  cat > "$W/stubs/date" <<'SH'
#!/usr/bin/env bash
n=$(( $(cat "$STATE/generation") + 1 )); echo "$n" > "$STATE/generation"
printf '20260101-0000%02d\n' "$n"
SH
  cat > "$W/stubs/systemctl" <<'SH'
#!/usr/bin/env bash
echo "systemctl $*" >> "$STATE/calls"
current_gen() { cat "$RUNTIMES/current/generation"; }
case "$2" in
  cat) [ -f "$UNIT_FILE" ] ;;
  restart)
    if [ "$FAIL" = restart ] && [ "$(current_gen)" = "$FAIL_GEN" ]; then exit 22; fi
    current_gen > "$STATE/running" ;;
  disable) rm -f "$STATE/running" ;;
  *) exit 0 ;;
esac
SH
  cat > "$W/stubs/systemd-run" <<'SH'
#!/usr/bin/env bash
echo "systemd-run $*" >> "$STATE/calls"
[ "$FAIL" != run ] || exit 23
# What it is to run later, one word a line: from install.sh on.
found=0; : > "$STATE/queued"
for a in "$@"; do case "$a" in */install.sh) found=1 ;; esac; [ "$found" = 0 ] || printf '%s\n' "$a" >> "$STATE/queued"; done
SH
  # GitHub: the latest release is v9.9.9, its files are in $W/release. Else the daemon, which answers unless what runs
  # is the generation told not to.
  cat > "$W/stubs/curl" <<'SH'
#!/usr/bin/env bash
url=""; out=""; prev=""
for a in "$@"; do
  case "$a" in https://api.github.com/*) printf '{\n  "tag_name": "v9.9.9",\n  "draft": false\n}\n'; exit 0 ;; https://github.com/*) url="$a" ;; esac
  [ "$prev" = "-o" ] && out="$a"; prev="$a"
done
if [ -n "$url" ]; then
  echo "curl $url" >> "$STATE/calls"
  [ -f "$RELEASE/$(basename "$url")" ] || exit 22
  cp "$RELEASE/$(basename "$url")" "$out"; exit 0
fi
[ -f "$STATE/running" ] || exit 7
if [ "$FAIL" = health ] && [ "$(cat "$STATE/running")" = "$FAIL_GEN" ]; then exit 7; fi
echo '{"ok":true}'
SH
  printf '#!/bin/sh\nexit 0\n' > "$W/stubs/sleep"
  printf '#!/bin/sh\nexit 1\n' > "$W/stubs/pgrep"
  printf '#!/bin/sh\nexit 1\n' > "$W/stubs/git"
  if [ "$(uname)" = Darwin ]; then
    printf '#!/bin/sh\nexit 0\n' > "$W/stubs/flock"
    cat > "$W/stubs/mv" <<'SH'
#!/bin/sh
if [ "$1" = "-T" ]; then exec perl -e 'rename($ARGV[0], $ARGV[1]) or die "mv: $!\n"' "$2" "$3"; fi
exec /bin/mv "$@"
SH
    cat > "$W/stubs/head" <<'SH'
#!/bin/sh
if [ "$1" = "-n" ] && [ "${2#-}" != "$2" ]; then exec perl -e 'my @l = <STDIN>; print @l[0 .. $#l - '"${2#-}"']'; fi
exec /usr/bin/head "$@"
SH
  fi
  chmod 755 "$W/stubs/"*
}

# A script in the world, with FAIL=<step> for generation FAIL_GEN; its exit status in $status, what it said in out.
invoke() {
  local fail="$1" gen="$2"; shift 2
  set +e
  env -i HOME="$W/home" PATH="$W/stubs:/usr/bin:/bin" XDG_DATA_HOME="$W/home/.local/share" XDG_CONFIG_HOME="$W/home/.config" \
    STATE="$W/state" RELEASE="$W/release" RUNTIMES="$W/home/.local/share/agentswitch/runtime" UNIT_FILE="$W/home/.config/systemd/user/agentswitch.service" \
    FAIL="$fail" FAIL_GEN="$gen" AGENTSWITCH_INSTALL_CGROUP="$W/state/cgroup" \
    bash "$@" > "$W/state/out" 2>&1
  status=$?
  set -e
}
run() { local fail="$1" gen="$2"; shift 2; invoke "$fail" "$gen" "$W/repo/packages/linux/scripts/install.sh" "$@"; }
# The restart systemd-run was given, run now (as its unit would, later).
run_queued() {
  local q=() line
  while IFS= read -r line; do q+=("$line"); done < "$W/state/queued"
  invoke "$1" "$2" "${q[@]}"
}
as_terminal() { echo "0::/user.slice/user@1000.service/app.slice/agentswitch.service" > "$W/state/cgroup"; }
said() { grep -c -- "$1" "$W/state/out" || true; }

current() { cat "$W/home/.local/share/agentswitch/runtime/current/generation"; }
unit() { cat "$W/home/.config/systemd/user/agentswitch.service"; }
running() { cat "$W/state/running"; }
expect() {   # what, got, wanted
  if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1: got '$2', wanted '$3'"; failures=$((failures + 1)); fi
}
show() { [ "$failures" = "$mark" ] || sed 's/^/    | /' "$W/state/out"; }

# Generation 1 installed and answering; then generation 2 with `$1` failing.
update_failing() {
  mark=$failures
  world "$1"
  run none 0
  expect "first install" "$status/$(current)/$(running)/$(unit)" "0/1/1/unit written by generation 1"
  case "$1" in run|queued-later) as_terminal ;; esac
  : > "$W/state/calls"
  run "$1" 2
}

echo "an update whose new unit cannot be written"
update_failing install
expect "fails" "$status" 1
expect "current is the runtime before" "$(current)" 1
expect "the unit is the one before" "$(unit)" "unit written by generation 1"
expect "the runtime before runs" "$(running)" 1
show

echo "an update whose restart fails"
update_failing restart
expect "fails" "$status" 1
expect "current is the runtime before" "$(current)" 1
expect "the unit is the one before" "$(unit)" "unit written by generation 1"
expect "the runtime before runs" "$(running)" 1
show

echo "an update from one of the node's terminals whose systemd-run fails"
update_failing run
expect "fails" "$status" 1
expect "current is the runtime before" "$(current)" 1
expect "the unit is untouched" "$(unit)" "unit written by generation 1"
expect "the service was not restarted" "$(grep -c 'restart' "$W/state/calls" || true)" 0
show

echo "an update whose daemon does not answer"
update_failing health
expect "fails" "$status" 1
expect "current is the runtime before" "$(current)" 1
expect "the unit is the one before" "$(unit)" "unit written by generation 1"
expect "the runtime before runs" "$(running)" 1
show

echo "an update that goes through"
update_failing none
expect "succeeds" "$status" 0
expect "current is the new runtime" "$(current)" 2
expect "the unit is the new one" "$(unit)" "unit written by generation 2"
expect "the new runtime runs" "$(running)" 2
expect "nothing kept to put back" "$(ls -A "$W/home/.local/share/agentswitch/runtime" | grep -c unit.before || true)" 0
show

echo "an update from a terminal whose restart, run later as its own unit, fails"
update_failing queued-later
expect "queues the restart" "$status/$(current)" "0/2"
run_queued install 2
expect "fails" "$status" 1
expect "current is the runtime before" "$(current)" 1
expect "the unit is the one before" "$(unit)" "unit written by generation 1"
expect "the runtime before runs" "$(running)" 1
show

echo "a restart queued from a terminal, overtaken by a later install before it runs"
mark=$failures
world overtaken
run none 0
as_terminal
run none 0
expect "the second queues its restart" "$status/$(current)" "0/2"
rm -f "$W/state/cgroup"
run none 0
expect "a third goes through" "$status/$(current)/$(running)" "0/3/3"
: > "$W/state/calls"
run_queued install 2
expect "the service is not touched" "$(grep -c 'systemctl' "$W/state/calls" || true)" 0
expect "the queued one does nothing" "$status/$(current)/$(running)/$(unit)" "0/3/3/unit written by generation 3"
expect "and says why" "$(said 'from a later install')" 1
show

echo "an update of a node that had no service, whose daemon does not answer"
mark=$failures
world noservice
run none 0 --no-service
expect "first install, no service" "$status/$(current)/$([ -f "$W/home/.config/systemd/user/agentswitch.service" ] && echo unit || echo none)" "0/1/none"
run health 2
expect "fails" "$status" 1
expect "current is the runtime before" "$(current)" 1
expect "the unit it wrote is gone" "$([ -f "$W/home/.config/systemd/user/agentswitch.service" ] && echo unit || echo none)" none
expect "nothing runs, as before" "$([ -f "$W/state/running" ] && cat "$W/state/running" || echo none)" none
expect "says so" "$(said 'removed the unit this install wrote')" 1
show

echo "a first install whose service cannot be installed"
mark=$failures
world first
run install 1
expect "fails" "$status" 1
expect "says why" "$(said 'installing the service failed')" 1
expect "says there is nothing to go back to" "$(said 'no runtime before this one')" 1
expect "the unit it wrote is gone" "$([ -f "$W/home/.config/systemd/user/agentswitch.service" ] && echo unit || echo none)" none
show

echo "an update that fails after the runtime before was taken away"
update_failing install-gone
expect "fails" "$status" 1
expect "current stays on the new runtime" "$(current)" 2
expect "says why" "$(said 'is not there any more')" 1
expect "the unit is the one before" "$(unit)" "unit written by generation 1"
show

if [ "$(id -u)" != 0 ]; then
  echo "an update whose unit cannot be copied first"
  mark=$failures
  world nocopy
  run none 0
  chmod 000 "$W/home/.config/systemd/user/agentswitch.service"
  : > "$W/state/calls"
  run none 0
  chmod 644 "$W/home/.config/systemd/user/agentswitch.service"
  expect "fails" "$status" 1
  expect "current is the runtime before" "$(current)" 1
  expect "the unit is untouched" "$(unit)" "unit written by generation 1"
  expect "the service is not touched (no write, restart, stop nor removal)" "$(grep -c 'systemctl' "$W/state/calls" || true)" 0
  expect "the runtime before still runs" "$(running)" 1
  expect "says why" "$(said 'could not be copied')" 1
  show

  echo "an update whose unit cannot be put back"
  update_failing install-lock
  expect "fails" "$status" 1
  expect "current is the runtime before" "$(current)" 1
  expect "keeps the unit before" "$(cat "$W/home/.local/share/agentswitch/runtime/.unit.before")" "unit written by generation 1"
  expect "says what to do by hand" "$(said 'By hand: cp')" 1
  expect "and what failed first" "$(said "writing the service's unit failed")" 1
  show
fi

# A release in $W/release, as CI publishes one (user #3885): this machine's runtime tarball, generation 9, version
# 9.9.9, and SHA256SUMS.txt. `$1`: "outside" puts an entry outside runtime/ in it; "badsum" a wrong checksum.
release() {
  local arch tmp
  case "$(uname -m)" in x86_64|amd64) arch=x86_64 ;; *) arch=aarch64 ;; esac
  tmp="$W/state/rel"; rm -rf "$tmp"; mkdir -p "$tmp" "$W/release"
  STATE="$W/state" bash "$W/repo/packages/linux/scripts/build-runtime.sh" "$tmp/runtime"
  echo 9 > "$tmp/runtime/generation"
  printf '{\n  "name": "agentswitch",\n  "version": "9.9.9"\n}\n' > "$tmp/runtime/daemon/package.json"
  : > "$tmp/runtime/daemon/dist/cli.js"
  [ "${1:-}" != outside ] || echo x > "$tmp/elsewhere"
  (cd "$tmp" && tar -czf "$W/release/agentswitch-runtime-linux-$arch.tar.gz" runtime $([ "${1:-}" != outside ] || echo elsewhere))
  (cd "$W/release" && if command -v sha256sum >/dev/null; then sha256sum ./*.tar.gz; else shasum -a 256 ./*.tar.gz; fi | sed 's# \./# #' > SHA256SUMS.txt)
  [ "${1:-}" != badsum ] || sed -i.bak 's/^[0-9a-f]\{64\}/'"$(printf '0%.0s' $(seq 64))"'/' "$W/release/SHA256SUMS.txt"
  # The script by itself, as downloaded: no build-runtime.sh beside it.
  mkdir -p "$W/alone"; cp "$SRC" "$W/alone/agentswitch-install.sh"
}
alone() { invoke "$1" "$2" "$W/alone/agentswitch-install.sh" "${@:3}"; }
runtimes() { ls "$W/home/.local/share/agentswitch/runtime" 2>/dev/null | grep -vc '^current$' || true; }

echo "the script alone installs the latest release, checked, without a build"
mark=$failures
world release
release
alone none 0
expect "succeeds" "$status" 0
expect "current is the release's runtime, and it runs" "$(current)/$(running)" "9/9"
expect "the checksum was checked" "$(said 'checksum ok')" 1
expect "nothing was built" "$(ls "$W/home/.local/share/agentswitch/runtime" | grep -c -- '-local$' || true)" 0
expect "the runtime keeps the script" "$([ -x "$W/home/.local/share/agentswitch/runtime/current/install.sh" ] && echo kept)" kept
expect "no download is left" "$([ -e "$W/home/.local/share/agentswitch/runtime/.download" ] && echo left || echo none)" none
show

echo "a release whose checksum does not match installs nothing"
mark=$failures
world badsum
release badsum
alone none 0
expect "fails" "$status" 1
expect "says why" "$(said 'is not what v9.9.9')" 1
expect "no runtime, no current" "$(runtimes)/$([ -e "$W/home/.local/share/agentswitch/runtime/current" ] && echo current || echo none)" "0/none"
show

echo "a tarball with an entry outside runtime/ installs nothing"
mark=$failures
world outside
release outside
alone none 0
expect "fails" "$status" 1
expect "says why" "$(said 'entries outside runtime/')" 1
expect "no runtime" "$(runtimes)" 0
show

echo "--from a tarball already here, offline"
mark=$failures
world from
release
cp "$W/release/"*.tar.gz "$W/state/local.tar.gz"; rm -rf "$W/release"
alone none 0 --from "$W/state/local.tar.gz"
expect "succeeds" "$status/$(current)/$(running)" "0/9/9"
expect "nothing was downloaded" "$(grep -c '^curl https://github.com' "$W/state/calls" 2>/dev/null || true)" 0
show

echo "two installs in the same second (review #3938)"
mark=$failures
world second
release
cp "$W/release/"*.tar.gz "$W/state/local.tar.gz"
printf '#!/usr/bin/env bash\necho 20260101-000001\n' > "$W/stubs/date"; chmod 755 "$W/stubs/date"
alone none 0 --from "$W/state/local.tar.gz"
alone none 0 --from "$W/state/local.tar.gz"
expect "both succeed, each its own runtime" "$status/$(runtimes)" "0/2"
expect "the second is current" "$(readlink "$W/home/.local/share/agentswitch/runtime/current")" "20260101-000001-file-2"
expect "nothing put inside the first" "$([ -e "$W/home/.local/share/agentswitch/runtime/20260101-000001-file/runtime" ] && echo nested || echo none)" none
show

echo "from one of the node's terminals, the downloaded script gone before the queued restart runs (review #3889)"
mark=$failures
world gone
release
alone none 0
expect "first install" "$status/$(current)" "0/9"
as_terminal
alone none 0
expect "queues the restart" "$status" 0
expect "from the runtime's own copy" "$(head -n 1 "$W/state/queued" | grep -c '/runtime/[0-9]*-[0-9]*-release/install.sh$')" 1
rm -rf "$W/alone" "$W/release"
run_queued none 0
expect "the restart goes through" "$status/$(running)" "0/9"
expect "on the new runtime" "$(readlink "$W/home/.local/share/agentswitch/runtime/current")" "$(sed -n 's#.*/runtime/\([^/]*\)/install.sh$#\1#p' "$W/state/queued" | head -n 1)"
show

echo "a release update whose daemon does not answer goes back"
mark=$failures
world relhealth
release
alone none 0
before="$(readlink "$W/home/.local/share/agentswitch/runtime/current")"
alone health 9
expect "fails" "$status" 1
expect "current is the runtime before" "$(readlink "$W/home/.local/share/agentswitch/runtime/current")" "$before"
show

[ "$failures" = 0 ] && echo "all passed" || { echo "$failures failed"; exit 1; }
