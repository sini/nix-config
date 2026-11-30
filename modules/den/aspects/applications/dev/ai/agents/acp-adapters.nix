# ACP adapters for the teams v1 parity pilot (xmsg-lywe.3): Claude Code and Codex
# behind the Agent Client Protocol, from the pinned llm-agents input. Included only
# where the pilot runs (cortex's sini); agy (antigravity-cli) is already installed.
{
  den.aspects.applications.dev.ai.agents.acp-adapters = {
    homeLinux =
      { inputs', ... }:
      {
        home.packages = with inputs'.llm-agents.packages; [
          claude-agent-acp
          codex-acp
        ];
      };
  };
}
