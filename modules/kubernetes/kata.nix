{
  # Kata Containers runtime (per-Pod microVM). The host side is
  # modules/system/kata.nix (modules.kata.enable on the node); this
  # side owns the RuntimeClass and enables the opencode-dev admission guard.
  flake.modules.kubernetes.kata =
    { config, lib, ... }:
    {
      options.modules.kata.enable = lib.mkEnableOption "Kata Containers RuntimeClass (per-Pod microVMs)";

      config = lib.mkIf config.modules.kata.enable {
        applications.kata = {
          # nixidy requires a namespace string per application (defaulting
          # to the app name, not created here); the RuntimeClass itself is
          # cluster-scoped and renders with no namespace.
          resources.runtimeClasses.kata-qemu = {
            handler = "kata-qemu";
            # Alpine used ~268 MiB QEMU PSS at agent startup on desktop.
            # Keep headroom until we measure full pod overhead under k3s.
            overhead.podFixed = {
              cpu = "250m";
              memory = "320Mi";
            };
            scheduling.nodeSelector."katacontainers.io/kata-runtime" = "true";
          };
        };
      };
    };
}
