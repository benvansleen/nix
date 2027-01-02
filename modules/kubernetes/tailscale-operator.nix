{ inputs, ... }:
let
  namespace = "tailscale";
  secretName = "tailscale-operator-oidc";
  inherit (inputs.secrets.tailscale-operator) client_id audience;
in
{
  flake.modules.kubernetes.tailscale-operator =
    {
      config,
      lib,
      charts,
      ...
    }:
    {
      options.modules.tailscale-operator = with lib; {
        enable = mkEnableOption "tailscale-operator";
      };

      config =
        let
          cfg = config.modules.tailscale-operator;
        in
        lib.mkIf cfg.enable {
          nixidy.applicationImports = [ ./_generated/tailscale-operator.nix ];

          applications.tailscale-operator = {
            inherit namespace;
            createNamespace = true;

            helm.releases.tailscale-operator = {
              chart = charts.tailscale.tailscale-operator;
              values.oauth = {
                clientId = client_id;
                inherit audience;
              };
            };

            resources = {
              # The Tailnet controller reads these same identifiers from a Secret.
              secrets.${secretName} = {
                type = "Opaque";
                stringData = { inherit client_id audience; };
              };
              tailnets.default = {
                metadata.name = "default";
                spec.credentials = { inherit secretName; };
              };
            };
          };
        };
    };
}
