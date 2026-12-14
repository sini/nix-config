#!/usr/bin/env zsh
# APP-F1 minimal daemon-only swap on bitstream (sini). Run as sini, ONLY after Artemis's go and a verified idle.
set -u
D=$HOME/.config/systemd/user/xmsg.service.d
NEW=$HOME/xmsg-appf1/daemon-eac91360.conf
OLD_SHA=2f1b944dfdf7dab693a4a45202060496a0c55d99dae9856136c3a96273446594
CAP_SHA=add899e11885194a125dadf646d300b2973f870bedbfeeefd689e70fcf3a0560
NEW_SHA=8a20ae4e8fab4e2a30ba57c33aa769757e5682545a9cafd682a7e49bf49263ed
OLD_EXE=/nix/store/v2pbf8s78fscpglnjflvwdzsr22qrd8h-xmsg-0.1.0/bin/xmsg
NEW_EXE=/nix/store/k9gf9svjvivsarrd1hwv9kf7yv0lmkhd-xmsg-0.1.0/bin/xmsg
PEERS=/nix/store/39zxvsvjbzhjfjndwwmxx582p9jnsgb3-xmsg-peers.json
TJSON=/nix/store/amsi4z3yv27frb4ynrjizcjdziw563wx-xmsg-harness-transcripts.json
EXEC_EXE=/nix/store/6xgjaixmfypvc6wxd8aaj6lsv224rjw7-xmsg-executor-0.1.0/bin/xmsg-executor
fail() { echo "FENCE FAIL: $*"; exit 3; }
# --- fence: nothing changes unless every recorded value holds ---
[ "$(sha256sum $D/daemon-23e8a07b.conf | cut -c1-64)" = $OLD_SHA ] || fail "daemon-23e8a07b.conf hash"
[ "$(sha256sum $D/capture-bodies.conf | cut -c1-64)" = $CAP_SHA ] || fail "capture-bodies.conf hash"
[ "$(ls $D/*.conf | wc -l)" = 2 ] || fail "drop-in set is not exactly the two recorded files"
[ "$(sha256sum $NEW | cut -c1-64)" = $NEW_SHA ] || fail "candidate drop-in hash"
p=$(systemctl --user show -p MainPID --value xmsg); [ "$(readlink -f /proc/$p/exe)" = $OLD_EXE ] || fail "running daemon exe"
systemctl --user show -p ExecStart xmsg | grep -q -- "--peers-file $PEERS" || fail "peers file"
[ "$(nix shell nixpkgs#sqlite -c sqlite3 "file:$HOME/.local/state/xmsg/xmsg.db?mode=ro" 'PRAGMA user_version;')" = 3 ] || fail "db user_version"
[ -x $NEW_EXE ] && [ -r $TJSON ] || fail "candidate store paths missing"
ep=$(systemctl --user show -p MainPID --value xmsg-executor); [ "$(readlink -f /proc/$ep/exe)" = $EXEC_EXE ] || fail "lane executor exe"
echo "fence ok: daemon pid=$p executor pid=$ep"
# --- swap (daemon only) ---
B=$HOME/.local/state/xmsg/backup-pre-appf1-$(date +%s); mkdir -p $B && cp -a $D/daemon-23e8a07b.conf $D/capture-bodies.conf $B/ || fail "backup"
echo "backup: $B"
mv $D/daemon-23e8a07b.conf $B/daemon-23e8a07b.conf.removed && cp $NEW $D/daemon-eac91360.conf
systemctl --user daemon-reload && systemctl --user restart xmsg
sleep 5
# --- readback ---
np=$(systemctl --user show -p MainPID --value xmsg); nexe=$(readlink -f /proc/$np/exe)
echo "daemon pid=$np exe=$nexe active=$(systemctl --user is-active xmsg)"
systemctl --user show -p ExecStart xmsg | grep -c -- "--harness-transcript-config $TJSON" | sed 's/^/transcript flag present: /'
echo "executor pid now=$(systemctl --user show -p MainPID --value xmsg-executor) (was $ep)"
xmsg list 2>&1 | grep -E 'sini\.(cortex|collector)' | head -3
[ "$nexe" = $NEW_EXE ] && [ "$(systemctl --user is-active xmsg)" = active ] || { echo "READBACK RED: run xmsg-appf1-rollback.zsh $B"; exit 4; }
echo "READBACK GREEN"
