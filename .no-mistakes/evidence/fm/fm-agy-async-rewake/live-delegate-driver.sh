#!/usr/bin/env bash
# Live driver: real worktree scripts against a disposable lab FM_HOME.
set -u
WT=$1
cd "$WT"
for v in NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE CLAUDECODE CLAUDE_PID CLAUDE_CODE_SESSION_ID CLAUDE_CODE_ENTRYPOINT; do unset "$v"; done
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
bin/fm-lab-home.sh create "$LAB" >/dev/null
export FM_HOME=$LAB
mkdir -p "$LAB/fakebin"
cat > "$LAB/fake-agy.c" <<'C'
#include <errno.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>
int main(int argc, char **argv) { int s; pid_t c; if (argc != 3 || strcmp(argv[1], "-c")) return 64;
  c = fork(); if (c == 0) { execl("/bin/bash", "bash", "-c", argv[2], (char *)0); _exit(127); }
  while (waitpid(c, &s, 0) < 0) if (errno != EINTR) return 71; return WIFEXITED(s) ? WEXITSTATUS(s) : 1; }
C
cc -o "$LAB/fakebin/agy" "$LAB/fake-agy.c"
touch "$LAB/config/agy-async"
echo "== lab home: $LAB (config: $(ls "$LAB/config" | tr '\n' ' '))"

echo "== 1. owner session (process named agy) takes the lock and registers the wake channel"
"$LAB/fakebin/agy" -c "cd '$WT'; bin/fm-lock.sh > '$LAB/lock.out' 2>&1; echo lock_rc=\$? >> '$LAB/lock.out';
  ANTIGRAVITY_CONVERSATION_ID=conv1 ANTIGRAVITY_LS_ADDRESS=127.0.0.1:9 ANTIGRAVITY_CSRF_TOKEN=tok ANTIGRAVITY_AGENTAPI_EXE=/usr/bin/true bin/fm-agy-rewake.sh register > '$LAB/reg.out' 2>&1; echo reg_rc=\$? >> '$LAB/reg.out';
  sleep 300" &
OWNER=$!
for i in $(seq 1 60); do grep -q reg_rc "$LAB/reg.out" 2>/dev/null && break; sleep 0.25; done
cat "$LAB/lock.out" "$LAB/reg.out"
echo "state/.lock = $(cat "$LAB/state/.lock")  (agy owner pid $OWNER)"
CH=$LAB/state/.agy-rewake-channel
echo "channel mode: $(stat -f '%Lp' "$CH")  keys: $(cut -d= -f1 "$CH" | tr '\n' ' ')"
SECRET=$(sed -n 's/^delegate_secret=//p' "$CH"); echo "delegate_secret length: ${#SECRET}"

echo "== 2. registration rotates the secret"
"$LAB/fakebin/agy" -c "true" >/dev/null 2>&1
# re-register from inside the owner's ancestry is not possible post-hoc; prove rotation via a second owner below

IDENT=$(bash -c '. bin/fm-wake-lib.sh; . bin/fm-session-lock-lib.sh; fm_session_pid_identity "$1"' _ "$OWNER")
echo "attacker-discoverable: owner pid=$OWNER identity=$IDENT"

host() {  # label; remaining args: extra env assignments; fd8 from caller
  local label=$1; shift
  local out; out=$(env "$@" FM_SUPERVISION_HOST_PRIMARY=agy FM_AGY_SESSION_OWNER_PID="$OWNER" FM_AGY_SESSION_OWNER_IDENTITY="$IDENT" \
    timeout 6 bin/fm-supervision-host.sh park 2>&1 | head -5)
  echo "-- $label:"; echo "${out:-<no output within 6s: host kept running>}" | sed 's/^/   /'
}
echo "== 3. forged worker: discoverable pid+identity, no secret"
host "no secret" </dev/null
echo "== 4. forged worker: secret preset in environment"
host "env FM_AGY_DELEGATE_SECRET" FM_AGY_DELEGATE_SECRET="$SECRET" </dev/null
echo "== 5. forged worker: wrong secret on fd 8"
host "wrong secret" 8<<<"deadbeef"
echo "== 6. forged worker running fm-lock.sh (session-lock claim) with forged owner env"
env FM_AGY_SESSION_OWNER_PID="$OWNER" FM_AGY_SESSION_OWNER_IDENTITY="$IDENT" bin/fm-lock.sh 2>&1 | sed 's/^/   /'; echo "   fm-lock rc=${PIPESTATUS[0]}"
echo "== 7. legitimate rewaker hand-off: secret on fd 8 (what fm-agy-rewake.sh run does)"
host "correct secret" 8<<<"$SECRET"
echo "   host record present after: $([ -e "$LAB/state/.supervision-host" ] && echo yes || echo no)"
pkill -f "$LAB" 2>/dev/null; sleep 1
rm -f "$LAB/state/.supervision-host"
echo "== 8. same correct secret but config/agy-async removed"
rm -f "$LAB/config/agy-async"
host "correct secret, no agy-async" 8<<<"$SECRET"
touch "$LAB/config/agy-async"

echo "== teardown"
kill "$OWNER" 2>/dev/null; pkill -f "$LAB" 2>/dev/null; wait 2>/dev/null
rm -rf "$LAB"; echo "lab removed: $([ -e "$LAB" ] && echo no || echo yes)"
