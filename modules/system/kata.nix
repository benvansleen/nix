{
  flake.modules.nixos.kata =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.modules.kata;
      dropInDir = "/var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.d";
      images = "${pkgs.kata-runtime.kata-images}/share/kata-containers";
      # Keep the packaged kernel, QEMU and virtiofsd settings. Kata accepts
      # either an image or an initrd; the bundled Alpine agent runs as PID 1.
      # Forward the OCI seccomp profile to the agent so RuntimeDefault is
      # enforced inside the VM. This is separate from QEMU's host sandbox.
      alpineConfig = pkgs.runCommand "kata-qemu-alpine.toml" { } ''
        initrd=${images}/kata-containers-initrd.img
        test -s "$initrd"
        case "$(readlink -f "$initrd")" in
          */kata-alpine-*.initrd) ;;
          *) echo "Expected Kata's bundled Alpine initrd" >&2; exit 1 ;;
        esac
        substitute ${pkgs.kata-runtime}/share/defaults/kata-containers/configuration-qemu.toml "$out" \
          --replace-fail 'image = "${images}/kata-containers.img"' 'initrd = "${images}/kata-containers-initrd.img"' \
          --replace-fail 'disable_guest_seccomp = true' 'disable_guest_seccomp = false' \
          --replace-fail 'sandbox_cgroup_only = false' 'sandbox_cgroup_only = true'
      '';
      # k3s (containerd v2 / config v3) merges every file in
      # config-v3.toml.d/ into the generated config.toml via the
      # `imports` line in its base template, so a symlink
      # here registers the Kata runtime without replacing k3s'
      # own template.
      containerdConfig = (pkgs.formats.toml { }).generate "kata-containerd.toml" {
        plugins."io.containerd.cri.v1.runtime".containerd.runtimes.kata-qemu = {
          runtime_type = "io.containerd.kata.v2";
          runtime_path = "${lib.getExe' pkgs.kata-runtime "containerd-shim-kata-qemu-v2"}";
          privileged_without_host_devices = true;
          options.ConfigPath = "${alpineConfig}";
        };
      };
    in
    {
      options.modules.kata = with lib; {
        enable = mkEnableOption "Kata Containers runtime for k3s (per-Pod microVMs)";
        advertise = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Register the Kata scheduling label with k3s. Disable during host
            validation. This does not remove a label from an existing Node.
          '';
        };
      };

      config = lib.mkIf config.services.k3s.enable (
        lib.mkMerge [
          {
            # The directory persists across generations. Reconcile before k3s
            # starts containerd, including on rollback to a disabled runtime.
            systemd.services.k3s.preStart = lib.mkBefore (
              if cfg.enable then
                /* sh */ ''
                  install -d -m 0755 ${dropInDir}
                  ln -sfnT ${containerdConfig} ${dropInDir}/kata.toml
                ''
              else
                /* sh */ ''
                  case "$(readlink ${dropInDir}/kata.toml || true)" in
                    /nix/store/*-kata-containerd.toml) rm -f ${dropInDir}/kata.toml ;;
                  esac
                ''
            );
          }
          (lib.mkIf cfg.enable {
            modules.k3s.nodeLabels = lib.optional cfg.advertise "katacontainers.io/kata-runtime=true";

            # vhost/tun plumbing for Kata's tap networking and vsock agent channel.
            # The CPU module (kvm_amd/kvm_intel) is added per-host.
            boot.kernelModules = [
              "tun"
              "vhost_net"
              "vhost_vsock"
            ];

            systemd.services.k3s = {
              # Shim discovery fallback; runtime_path above is authoritative.
              path = [ pkgs.kata-runtime ];
              serviceConfig = {
                Delegate = "yes";
                DeviceAllow = [
                  "/dev/kvm rwm"
                  "/dev/kmsg rwm"
                  "/dev/net/tun rwm"
                  "/dev/vhost-net rwm"
                  "/dev/vhost-vsock rwm"
                ];
              };
            };
          })
        ]
      );
    };
}
