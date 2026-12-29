# T3 Code from llm-agents.nix, the stable build that the llm-agents input moves.
# Config keeps its own copy of this file for the desktop.
{ perSystem, ... }:
perSystem.llm-agents.t3code.override {
  # Only the agents in use, rather than llm-agents' full provider list.
  providerPackages = [
    perSystem.llm-agents.codex
    perSystem.llm-agents.claude-code
  ];
}
