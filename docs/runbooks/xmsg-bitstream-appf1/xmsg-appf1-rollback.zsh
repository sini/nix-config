#!/usr/bin/env zsh
# APP-F1 rollback: back to the 23e8a07b drop-in. Arg: the backup dir the swap printed.
set -u
B=$1; D=$HOME/.config/systemd/user/xmsg.service.d
OLD_SHA=2f1b944dfdf7dab693a4a45202060496a0c55d99dae9856136c3a96273446594
OLD_EXE=/nix/store/v2pbf8s78fscpglnjflvwdzsr22qrd8h-xmsg-0.1.0/bin/xmsg
[ "$(sha256sum $B/daemon-23e8a07b.conf | cut -c1-64)" = $OLD_SHA ] || { echo "backup hash mismatch"; exit 3; }
rm -f $D/daemon-eac91360.conf; cp -a $B/daemon-23e8a07b.conf $D/daemon-23e8a07b.conf
systemctl --user daemon-reload && systemctl --user restart xmsg; sleep 5
np=$(systemctl --user show -p MainPID --value xmsg)
echo "daemon pid=$np exe=$(readlink -f /proc/$np/exe) active=$(systemctl --user is-active xmsg) executor pid=$(systemctl --user show -p MainPID --value xmsg-executor)"
[ "$(readlink -f /proc/$np/exe)" = $OLD_EXE ] && echo "ROLLBACK GREEN" || echo "ROLLBACK RED"
