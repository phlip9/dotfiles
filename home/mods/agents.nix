# configure global AGENTS.md and agent skills
{
  config,
  ...
}:

let
  dotfilesDir = config.home.dotfilesDir;
  agentsDir = "${dotfilesDir}/config/agents";
  mkOutOfStoreSymlink = config.lib.file.mkOutOfStoreSymlink;
  globalAgentsMd = mkOutOfStoreSymlink "${agentsDir}/AGENTS.md";
in
{
  home.file = {
    # configure global AGENTS.md preferences
    ".claude/CLAUDE.md".source = globalAgentsMd;
    ".codex/AGENTS.md".source = globalAgentsMd;
    ".gemini/AGENTS.md".source = globalAgentsMd;
  };
}
