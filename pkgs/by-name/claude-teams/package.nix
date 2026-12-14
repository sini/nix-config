{ writeShellApplication }:
# A Claude parent whose xmsg MCP offers the local teams tools: it points the inherited
# XMSG_MCP_EXECUTOR_LIFECYCLE_SOCKET at this host's own owner-trust executor lifecycle socket.
# Only sessions started through it get the teams tools; the default MCP configuration, grants
# and approval modes are unchanged. Run it on the host whose executor should launch the teammates.
writeShellApplication {
  name = "claude-teams";
  text = ''
    sock="''${XMSG_MCP_EXECUTOR_LIFECYCLE_SOCKET:-''${XDG_RUNTIME_DIR:?XDG_RUNTIME_DIR unset}/xmsg-executor/lifecycle.sock}"
    if [ ! -S "$sock" ]; then
      echo "claude-teams: no executor lifecycle socket at $sock (is xmsg-executor running here?)" >&2
      exit 1
    fi
    export XMSG_MCP_EXECUTOR_LIFECYCLE_SOCKET="$sock"
    exec claude "$@"
  '';
  meta.description = "Claude with the xmsg MCP's local teams tools, through this host's executor lifecycle socket";
}
