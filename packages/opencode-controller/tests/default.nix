let
  pkgs = import (import ../../../.tack { }).nixpkgs { system = "x86_64-linux"; };
  host = import ../../../modules/kubernetes/opencode/_lib/host.nix {
    inherit pkgs;
    prefix = "test_";
    keys = { };
  };
in
pkgs.writeShellScript "test-opencode-controller" ''
  export CONTROLLER=${pkgs.callPackage ../package.nix { }}
  export PLAYWRIGHT_BRIDGE=${
    import ../../../modules/kubernetes/opencode/_lib/playwright-bridge.nix { inherit pkgs; }
  }
  export NSS_WRAPPER=${pkgs.nss_wrapper}/lib/libnss_wrapper.so
  export SSHD=${pkgs.openssh}/bin/sshd
  export NIX_LOGIN_SHELL=${host.users.users.kata-nix.shell}/bin/kata-nix-only
  export PATH=${pkgs.nodejs_26}/bin:${pkgs.openssh}/bin:${pkgs.socat}/bin:${pkgs.util-linux}/bin:$PATH
  export TEST_NIXPKGS=${pkgs.path}
  exec ${pkgs.python3}/bin/python3 -B packages/opencode-controller/tests/direct_test.py
''
