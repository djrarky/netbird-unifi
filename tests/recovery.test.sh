#!/bin/sh
set -eu

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
holder_pid=
cleanup(){
  if [ -n "$holder_pid" ]; then kill -KILL "$holder_pid" 2>/dev/null || true; wait "$holder_pid" 2>/dev/null || true; fi
  rm -rf "$TMP"
}
trap cleanup EXIT
assert(){ "$@" || { printf 'assertion failed: %s\n' "$*" >&2; exit 1; }; }

mkdir -p "$TMP/bin" "$TMP/data/netbird/.manage.lock" "$TMP/systemd" "$TMP/sysconfig"
cp "$REPO_ROOT/package/netbird-env" "$TMP/netbird-env"
export NETBIRD_UNIFI_TESTING=true
export ENV_FILE="$TMP/netbird-env"
export PACKAGE_ROOT="$REPO_ROOT/package"
export LOCK_FILE="$TMP/run/netbird-unifi/manage.lock"
export LOCK_DIR="$TMP/data/netbird/.manage.lock"
export SYSTEMD_UNIT_DIR="$TMP/systemd"
export SYSCONFIG_FILE="$TMP/sysconfig/netbird"
export APT_KEY="$TMP/key.gpg"
export APT_SOURCE="$TMP/netbird.list"
export PORT_FILE="$TMP/port"
export BOOT_HOOK_FILE="$TMP/boot-hook"

lock_command(){
  sh -c 'set -eu; . "$1"; shift; acquire_lock; "$@"; release_lock' sh "$REPO_ROOT/package/common.sh" "$@"
}

# An old PID directory (including one naming a live, unrelated process) has no
# authority over the new kernel lock. Never unlink the new lock file on release.
printf '%s\n' "$$" >"$LOCK_DIR/pid"
lock_command true
assert test -f "$LOCK_DIR/pid"
assert test "$(stat -c %a "$LOCK_FILE")" = 600
lock_inode="$(stat -c %i "$LOCK_FILE")"
lock_command true
assert test "$(stat -c %i "$LOCK_FILE")" = "$lock_inode"
assert flock -n "$LOCK_FILE" true

# A failed operation releases its descriptor without relying on shell traps.
if lock_command sh -c 'exit 7'; then
  echo 'locked operation unexpectedly succeeded' >&2; exit 1
else
  assert test "$?" -eq 7
fi
lock_command true

# Use a real competing process and flock, with no child process retaining its
# descriptor. SIGKILL cannot run cleanup traps; reacquisition must still succeed.
mkfifo "$TMP/release"
sh -c 'set -eu; . "$1"; acquire_lock; : >"$2/ready"; read -r release <"$2/release"; release_lock' sh "$REPO_ROOT/package/common.sh" "$TMP" >"$TMP/holder-output" 2>&1 &
holder_pid=$!
attempt=0
while [ ! -f "$TMP/ready" ]; do
  kill -0 "$holder_pid" 2>/dev/null || { cat "$TMP/holder-output" >&2; exit 1; }
  attempt=$((attempt + 1))
  [ "$attempt" -le 100 ] || { echo 'lock holder did not become ready' >&2; exit 1; }
  sleep 0.05
done
if lock_output="$(timeout 5 sh -s "$REPO_ROOT/package/common.sh" 2>&1 <<'EOF'
set -eu
. "$1"
acquire_lock
EOF
)"; then
  echo 'concurrent lifecycle operation acquired the lock' >&2; exit 1
else
  assert test "$?" -eq 1
fi
case "$lock_output" in *'Another lifecycle operation is running'*) :;; *) echo 'missing lock contention diagnostic' >&2; exit 1;; esac
kill -KILL "$holder_pid"
wait "$holder_pid" 2>/dev/null || true
holder_pid=
lock_command true
assert test "$(stat -c %i "$LOCK_FILE")" = "$lock_inode"

export RECOVERY_TRACE="$TMP/trace"
export RESTORE_STATES="$TMP/restore-states"
export TEST_GPG_READY="$TMP/gpg-ready"
printf 'key\n' >"$APT_KEY"
cat >"$TMP/bin/systemctl" <<'EOF'
#!/bin/sh
set -eu
if [ "$1" = show ]; then
  if [ -s "$RESTORE_STATES" ]; then
    IFS= read -r state <"$RESTORE_STATES"
    sed '1d' "$RESTORE_STATES" >"$RESTORE_STATES.next"
    mv "$RESTORE_STATES.next" "$RESTORE_STATES"
  else
    state="${RESTORE_STATE:-inactive}"
  fi
  printf 'restore:%s\n' "$state" >>"$RECOVERY_TRACE"
  case "$state" in
    missing) printf 'LoadState=not-found\nActiveState=inactive\n'; exit 1;;
    error) printf 'failed to connect to system bus\n' >&2; exit 1;;
    malformed) printf 'LoadState=loaded\n'; exit 0;;
    *) printf 'LoadState=loaded\nActiveState=%s\n' "$state";;
  esac
else
  printf 'systemctl:%s\n' "$*" >>"$RECOVERY_TRACE"
  if [ "$*" = 'cat udm-boot.service' ]; then exit 1; fi
fi
EOF
cat >"$TMP/bin/apt-get" <<'EOF'
#!/bin/sh
set -eu
# Package work must be inside the actual lifecycle lock, and immediately follow
# a successful restore-state check, including dependency bootstrap and removal.
if flock -n "$LOCK_FILE" true; then echo 'apt ran without the lifecycle lock' >&2; exit 90; fi
case "$(tail -n 1 "$RECOVERY_TRACE")" in
  restore:inactive|restore:active|restore:failed|restore:missing) :;;
  *) echo 'apt ran without checking that the restore had finished' >&2; exit 91;;
esac
printf 'apt:%s\n' "$*" >>"$RECOVERY_TRACE"
if [ "$*" = 'install -y ca-certificates gnupg' ]; then : >"$TEST_GPG_READY"; fi
EOF
cat >"$TMP/bin/sleep" <<'EOF'
#!/bin/sh
printf 'sleep:%s\n' "$*" >>"$RECOVERY_TRACE"
EOF
cat >"$TMP/bin/id" <<'EOF'
#!/bin/sh
printf '0\n'
EOF
cat >"$TMP/bin/dpkg-query" <<'EOF'
#!/bin/sh
[ "${NETBIRD_PACKAGE_MISSING:-false}" != true ] || exit 1
printf 'install ok installed'
EOF
cat >"$TMP/bin/netbird" <<'EOF'
#!/bin/sh
printf 'netbird:%s\n' "$*" >>"$RECOVERY_TRACE"
if [ "$1" = version ]; then printf 'test-version\n'; fi
EOF
cat >"$TMP/bin/curl" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$TMP/bin/gpg" <<'EOF'
#!/bin/sh
cat
EOF
chmod +x "$TMP/bin/"*
export PATH="$TMP/bin:$PATH"
cat >"$TMP/driver.sh" <<'EOF'
#!/bin/sh
set -eu
set -- help
. "$PACKAGE_ROOT/manage.sh" >/dev/null
# Exercise the real lifecycle commands without requiring root, a TUN device, or
# writes to /data. Other filesystem and service paths already use test fixtures.
preflight_runtime(){ preflight; }
ensure_state(){ :; }
has(){
  if [ "$1" = gpg ] && [ "${TEST_BOOTSTRAP_GPG:-false}" = true ]; then
    [ -f "$TEST_GPG_READY" ]
  else
    command -v "$1" >/dev/null 2>&1
  fi
}
"$RECOVERY_COMMAND"
EOF
run_driver(){ RECOVERY_COMMAND="$1" sh "$TMP/driver.sh"; }
reset_trace(){ : >"$RECOVERY_TRACE"; : >"$RESTORE_STATES"; rm -f "$TEST_GPG_READY"; }

# An absent restore unit is normal on some firmware. Completed/failed units do
# not block operations either. Preflight itself must never invoke apt.
reset_trace
TEST_BOOTSTRAP_GPG=true run_driver preflight_package
assert test ! -s "$RECOVERY_TRACE"
for restore_state in missing inactive active failed; do
  reset_trace
  RESTORE_STATE="$restore_state" lock_command apt_get update
  assert grep -qx 'apt:update' "$RECOVERY_TRACE"
  if grep -q '^sleep:' "$RECOVERY_TRACE"; then echo 'idle or absent restore caused a wait' >&2; exit 1; fi
done

# Both starting and stopping restores must finish before apt is allowed to run.
reset_trace
printf 'activating\ndeactivating\ninactive\n' >"$RESTORE_STATES"
lock_command apt_get update >"$TMP/wait-output"
printf 'restore:activating\nsleep:10\nrestore:deactivating\nsleep:10\nrestore:inactive\napt:update\n' >"$TMP/expected-trace"
assert cmp -s "$TMP/expected-trace" "$RECOVERY_TRACE"

# Firmware repair installs dependencies only after repairing its retry units.
reset_trace
NETBIRD_PACKAGE_MISSING=true TEST_BOOTSTRAP_GPG=true run_driver cmd_maintain
assert grep -qx 'systemctl:enable --now netbird-install.timer' "$RECOVERY_TRACE"
for apt_command in update 'install -y ca-certificates gnupg' 'install -y netbird'; do
  assert grep -qx "apt:$apt_command" "$RECOVERY_TRACE"
done
assert test "$(grep -c '^apt:' "$RECOVERY_TRACE")" -eq 4

# Recheck before each apt invocation: the restore can start after apt update.
reset_trace
printf 'inactive\nactivating\ninactive\n' >"$RESTORE_STATES"
NETBIRD_PACKAGE_MISSING=true run_driver cmd_update >"$TMP/update-output"
sed -n '/^restore:/p; /^sleep:/p; /^apt:/p' "$RECOVERY_TRACE" >"$TMP/package-trace"
printf 'restore:inactive\napt:update\nrestore:activating\nsleep:10\nrestore:inactive\napt:install -y netbird\n' >"$TMP/expected-trace"
assert cmp -s "$TMP/expected-trace" "$TMP/package-trace"

reset_trace
run_driver cmd_uninstall >"$TMP/uninstall-output"
assert grep -qx 'apt:remove -y netbird' "$RECOVERY_TRACE"

# Simulate the full 30-minute timeout without sleeping in real time. No package
# command may run, retry units must already exist, and the lock must be reusable.
reset_trace
if restore_output="$(RESTORE_STATE=activating NETBIRD_PACKAGE_MISSING=true TEST_BOOTSTRAP_GPG=true run_driver cmd_maintain 2>&1)"; then
  echo 'maintenance unexpectedly continued during a restore timeout' >&2; exit 1
fi
case "$restore_output" in *'still running after 1800 seconds'*) :;; *) echo 'missing restore timeout diagnostic' >&2; exit 1;; esac
assert test "$(grep -c '^sleep:10$' "$RECOVERY_TRACE")" -eq 180
assert test -f "$SYSTEMD_UNIT_DIR/netbird-install.service"
assert grep -qx 'systemctl:enable --now netbird-install.timer' "$RECOVERY_TRACE"
if grep -q '^apt:' "$RECOVERY_TRACE"; then echo 'apt ran during restore timeout' >&2; exit 1; fi
lock_command true

# The update branch invokes apt inside an `if`, where POSIX shells ignore
# errexit within functions. Restore timeouts must still abort that whole run.
reset_trace
if restore_output="$(RESTORE_STATE=activating run_driver cmd_update 2>&1)"; then
  echo 'update unexpectedly ignored a restore timeout' >&2; exit 1
fi
case "$restore_output" in *'still running after 1800 seconds'*) :;; *) echo 'update lost the restore timeout diagnostic' >&2; exit 1;; esac
if grep -Eq '^apt:|^systemctl:start netbird.service' "$RECOVERY_TRACE"; then echo 'update continued after a restore timeout' >&2; exit 1; fi
lock_command true

# Uninstall must time out before disconnecting the peer or disabling its units.
reset_trace
if restore_output="$(RESTORE_STATE=activating run_driver cmd_uninstall 2>&1)"; then
  echo 'uninstall unexpectedly continued during a restore timeout' >&2; exit 1
fi
if grep -Eq '^apt:|^netbird:down|^systemctl:disable' "$RECOVERY_TRACE"; then echo 'uninstall changed the service during a restore timeout' >&2; exit 1; fi
lock_command true

for restore_state in error malformed; do
  reset_trace
  if restore_output="$(RESTORE_STATE="$restore_state" lock_command apt_get update 2>&1)"; then
    echo "apt unexpectedly continued with restore state $restore_state" >&2; exit 1
  fi
  case "$restore_output" in *'Unable to check UniFi application restore'*|*'Unable to determine UniFi application restore activity'*) :;; *) echo 'missing restore query diagnostic' >&2; exit 1;; esac
  if grep -q '^apt:' "$RECOVERY_TRACE"; then echo 'apt ran without a readable restore state' >&2; exit 1; fi
done

echo 'locking and firmware recovery tests OK'
