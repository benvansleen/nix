{ pkgs }:
let
  inherit (pkgs) lib;
  catalog = pkgs.runCommand "playwright-tools.json" { } ''
    export HOME="$TMPDIR"
    timeout 30s ${pkgs.python3}/bin/python3 -I ${../scripts/playwright.py} catalog \
      ${lib.getExe pkgs.playwright-mcp} --browser firefox --headless --isolated > "$out"
  '';
in
pkgs.writeShellScript "playwright-on-demand" ''
  unset LD_LIBRARY_PATH
  export PATH=${lib.makeBinPath [ pkgs.kubectl ]}
  exec ${pkgs.python3}/bin/python3 -I ${../scripts/playwright.py} playwright.opencode.svc.cluster.local:8931 ${catalog}
''
