#!/usr/bin/env zsh
# APP-F1 minimal daemon-only swap on bitstream (sini): xmsg 23e8a07b drop-in -> eac91360 + harness transcript config.
# Run as sini over ssh from another host (`ssh bitstream zsh -s < xmsg-appf1-swap.zsh`), ONLY after Artemis's go.
# `ssh bitstream zsh -s -- --check < xmsg-appf1-swap.zsh` evaluates the fence and idle predicate only.
# Order: fence -> idle predicate (last check) -> swap -> readback. Any failure after the first file change restores
# the backed-up drop-ins, reloads and restarts the daemon, and exits non-zero. The lane executor is never touched.
set -u
D=$HOME/.config/systemd/user/xmsg.service.d
NEW=$HOME/xmsg-appf1/daemon-eac91360.conf
SQ=/nix/store/rlw5dkjn5ldhkkarkii05q0f5hjhiqj0-sqlite-interactive-3.54.0-bin/bin/sqlite3
OLD_SHA=2f1b944dfdf7dab693a4a45202060496a0c55d99dae9856136c3a96273446594
CAP_SHA=add899e11885194a125dadf646d300b2973f870bedbfeeefd689e70fcf3a0560
NEW_SHA=8a20ae4e8fab4e2a30ba57c33aa769757e5682545a9cafd682a7e49bf49263ed
OLD_EXE=/nix/store/v2pbf8s78fscpglnjflvwdzsr22qrd8h-xmsg-0.1.0/bin/xmsg
NEW_EXE=/nix/store/k9gf9svjvivsarrd1hwv9kf7yv0lmkhd-xmsg-0.1.0/bin/xmsg
PEERS=/nix/store/39zxvsvjbzhjfjndwwmxx582p9jnsgb3-xmsg-peers.json
TJSON=/nix/store/amsi4z3yv27frb4ynrjizcjdziw563wx-xmsg-harness-transcripts.json
EXEC_EXE=/nix/store/6xgjaixmfypvc6wxd8aaj6lsv224rjw7-xmsg-executor-0.1.0/bin/xmsg-executor
QUIET=300
fail() { echo "FENCE/IDLE FAIL (nothing changed): $*"; exit 3; }

# --- 1. fence: every recorded value must hold ---
[ -x $SQ ] || fail "sqlite3 $SQ missing"
[ "$(sha256sum $D/daemon-23e8a07b.conf | cut -c1-64)" = $OLD_SHA ] || fail "daemon-23e8a07b.conf hash"
[ "$(sha256sum $D/capture-bodies.conf | cut -c1-64)" = $CAP_SHA ] || fail "capture-bodies.conf hash"
[ "$(ls $D | wc -l)" = 2 ] || fail "drop-in set is not exactly the two recorded files"
[ "$(sha256sum $NEW | cut -c1-64)" = $NEW_SHA ] || fail "candidate drop-in hash"
p=$(systemctl --user show -p MainPID --value xmsg); [ "$(readlink -f /proc/$p/exe)" = $OLD_EXE ] || fail "running daemon exe"
systemctl --user show -p ExecStart xmsg | grep -q -- "--peers-file $PEERS" || fail "peers file"
[ "$($SQ "file:$HOME/.local/state/xmsg/xmsg.db?mode=ro" 'PRAGMA user_version;')" = 3 ] || fail "db user_version"
[ -x $NEW_EXE ] && [ -r $TJSON ] || fail "candidate store paths missing"
ep=$(systemctl --user show -p MainPID --value xmsg-executor); [ "$(readlink -f /proc/$ep/exe)" = $EXEC_EXE ] || fail "lane executor exe"
echo "fence ok: daemon pid=$p executor pid=$ep"

# --- 2. idle predicate: runs last, immediately before the first file change ---
anc=" $$ "; q=$$; while [ "$q" -gt 1 ]; do q=$(ps -o ppid= -p $q | tr -d ' '); anc="$anc$q "; done
busy=()
# 2a. executor journal (read-only): report non-terminal sessions; their activity is judged by 2b-2d
nt=$($SQ "file:$HOME/.local/state/xmsg-executor/journal?mode=ro" "SELECT count(*) FROM sessions WHERE state NOT IN ('ended','failed')") || busy+=("executor journal unreadable")
echo "executor non-terminal sessions: $nt"
# 2b. Claude: no tool-call shell (argv contains shell-snapshots) outside this script's own ancestry; transcripts quiet
for pid in $(ps -u sini -o pid=,args= | awk '/shell-snapshots/ {print $1}'); do
  [[ "$anc" == *" $pid "* ]] || busy+=("claude tool shell pid $pid")
done
n=$(find $HOME/.claude/projects -name '*.jsonl' -newermt "-$QUIET seconds" 2>/dev/null | wc -l); [ "$n" = 0 ] || busy+=("$n claude transcripts written in the last ${QUIET}s")
# 2c. codex and agy: no child shell under a codex/agy process; rollout and conversation files quiet
for pid in $(ps -u sini -o pid=,comm= | awk '$2=="codex" || $2=="agy" {print $1}'); do
  k=$(ps -o comm= --ppid $pid | grep -c -E '^(bash|zsh|sh)$'); [ "$k" = 0 ] || busy+=("shell under codex/agy pid $pid")
done
n=$(find $HOME/.codex/sessions $HOME/.gemini/antigravity-cli/conversations -type f -newermt "-$QUIET seconds" 2>/dev/null | wc -l); [ "$n" = 0 ] || busy+=("$n codex/agy files written in the last ${QUIET}s")
# 2d. no genie request in flight (genie-root/dispatcher/guard as a daemon child)
k=$(ps -o args= --ppid $p | grep -c -E 'genie-(root|dispatcher|guard)'); [ "$k" = 0 ] || busy+=("$k genie children of the daemon")
[ ${#busy} = 0 ] || fail "not idle: ${(j:; :)busy}"
echo "idle ok"
[ "${1:-}" = --check ] && { echo "CHECK ONLY: fence and idle evaluated, nothing changed"; exit 0; }

# --- 3. swap (daemon only); any failure restores ---
B=$HOME/.local/state/xmsg/backup-pre-appf1-$(date +%s)
restore() {
  echo "RESTORING after: $*"
  rm -f $D/daemon-eac91360.conf
  cp -a $B/daemon-23e8a07b.conf $D/daemon-23e8a07b.conf
  systemctl --user daemon-reload; systemctl --user restart xmsg
  np=$(systemctl --user show -p MainPID --value xmsg)
  echo "restored: exe=$(readlink -f /proc/$np/exe) active=$(systemctl --user is-active xmsg)"
  exit 4
}
mkdir -p $B && cp -a $D/daemon-23e8a07b.conf $D/capture-bodies.conf $B/ || fail "backup to $B"
echo "backup: $B"
mv $D/daemon-23e8a07b.conf $B/daemon-23e8a07b.conf.removed || restore "mv"
cp $NEW $D/daemon-eac91360.conf || restore "cp"
systemctl --user daemon-reload || restore "daemon-reload"
systemctl --user restart xmsg || restore "restart"
sleep 5

# --- 4. readback: GREEN requires all ---
red=()
np=$(systemctl --user show -p MainPID --value xmsg)
[ "$(readlink -f /proc/$np/exe)" = $NEW_EXE ] || red+=("exe $(readlink -f /proc/$np/exe)")
[ "$(systemctl --user is-active xmsg)" = active ] || red+=("not active")
systemctl --user show -p ExecStart xmsg | grep -q -- "--harness-transcript-config $TJSON" || red+=("transcript flag absent")
[ "$(systemctl --user show -p MainPID --value xmsg-executor)" = $ep ] || red+=("executor pid changed")
xmsg list 2>/dev/null | grep -q -E '^sini\.cortex[[:space:]]+ok' || red+=("list does not reach sini.cortex")
echo "daemon pid=$np exe=$(readlink -f /proc/$np/exe) executor pid=$(systemctl --user show -p MainPID --value xmsg-executor)"
if [ ${#red} = 0 ]; then echo "READBACK GREEN"; else echo "READBACK RED: ${(j:; :)red}"; echo "rollback: zsh xmsg-appf1-rollback.zsh $B"; exit 5; fi
