{
  flake.modules.homeManager.ben-ssh = {
    services.ssh-agent.enable = true;
    programs.ssh = {
      enable = true;
      settings."*" = {
        AddKeysToAgent = true;
      };
    };
  };
}
