# configure global AGENTS.md and agent skills
{
  config,
  ...
}:

let
  dotfilesDir = config.home.dotfilesDir;
  agentsDir = "${dotfilesDir}/config/agents";
  skillsDir = "${agentsDir}/skills";
  mkOutOfStoreSymlink = config.lib.file.mkOutOfStoreSymlink;
  globalAgentsMd = mkOutOfStoreSymlink "${agentsDir}/AGENTS.md";

  # ~/.agents/skills/{skill} -> ~/dev/dotfiles/config/agents/skills/{skill}
  # ~/.claude/skills/{skill} -> ~/dev/dotfiles/config/agents/skills/{skill}
  configSkillsDir = builtins.readDir ../../config/agents/skills;
  skillNames = builtins.filter (skill: configSkillsDir.${skill} == "directory") (
    builtins.attrNames configSkillsDir
  );
  agentsSkills = builtins.listToAttrs (
    builtins.concatMap (skill: [
      {
        name = ".agents/skills/${skill}";
        value = {
          source = mkOutOfStoreSymlink "${skillsDir}/${skill}";
        };
      }
      {
        name = ".claude/skills/${skill}";
        value = {
          source = mkOutOfStoreSymlink "${skillsDir}/${skill}";
        };
      }
    ]) skillNames
  );
in

{
  home.file = {
    # configure global AGENTS.md preferences
    ".claude/CLAUDE.md".source = globalAgentsMd;
    ".codex/AGENTS.md".source = globalAgentsMd;
    ".gemini/AGENTS.md".source = globalAgentsMd;

  }
  # configure global agent skills
  // agentsSkills;
}
