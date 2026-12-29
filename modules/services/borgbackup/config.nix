{
  flake.borgbackup-machine-config = {
    clients = {
      desktop = {
        paths = [ "/persist" ];
        exclude = [
          "/var/lib/rancher"
          "sh:**/llama/models/**"
          "sh:**/llama/llama-models/**"
          "sh:**/ollama/blobs/**"

          "sh:**/node_modules/**"
          "sh:**/.venv/**"
          "sh:**/target/debug/**"
          "sh:**/target/release/**"
        ];
      };
      laptop = {
        paths = [ "/persist" ];
        exclude = [
          "/var/lib/rancher"
        ];
      };
      pi = {
        paths = [ "/" ];
        exclude = [
          "/var/lib/rancher"
          "/bin"
          "/boot"
          "/dev"
          "/lib"
          "/mnt"
          "/nix"
          "/proc"
          "/run"
          "/sys"
          "/usr"
        ];
      };
    };
  };
}
