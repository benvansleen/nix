{ self, ... }:

let
  user = self.constants.users.ben;
in
{
  flake.modules.homeManager.ben-ssh = {
    services.ssh-agent.enable = true;
    programs.ssh = {
      enable = true;
      enableDefaultConfig = false;
      settings."*" = {
        AddKeysToAgent = true;
        IdentityFile = "${user.home}/.ssh/master";
        UpdateHostKeys = false;
      };
    };
  };
}
