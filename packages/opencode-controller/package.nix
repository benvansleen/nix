{
  importNpmLock,
  nodejs_26,
  runCommand,
  runtimeShell,
}:
let
  deps = importNpmLock.buildNodeModules {
    nodejs = nodejs_26;
    npmRoot = ./.;
    derivationArgs = {
      version = "2.7.0";
      npmFlags = [ "--ignore-scripts" ];
      dontFixup = true;
    };
  };
in
runCommand "opencode-controller" { } ''
  mkdir -p "$out/bin" "$out/lib"
  ${builtins.concatStringsSep "\n" (
    map (name: ''cp ${./. + "/${name}.mjs"} "$out/lib/${name}.mjs"'') [
      "server"
      "workspace"
      "ssh"
      "listener"
      "policy"
      "preview"
      "git"
      "move"
      "discover"
      "project"
      "terminal"
      "pty-worker"
    ]
  )}
  ln -s ${deps}/node_modules "$out/lib/node_modules"
  cat > "$out/bin/opencode-controller" <<EOF
  #!${runtimeShell}
  exec ${nodejs_26}/bin/node "$out/lib/server.mjs" "\$@"
  EOF
  chmod +x "$out/bin/opencode-controller"
  cat > "$out/bin/opencode-git" <<EOF
  #!${runtimeShell}
  exec ${nodejs_26}/bin/node "$out/lib/git.mjs" "\$@"
  EOF
  chmod +x "$out/bin/opencode-git"
  cat > "$out/bin/opencode-discover" <<EOF
  #!${runtimeShell}
  exec ${nodejs_26}/bin/node "$out/lib/discover.mjs" "\$@"
  EOF
  chmod +x "$out/bin/opencode-discover"
  cat > "$out/bin/opencode-pty" <<EOF
  #!${runtimeShell}
  exec ${nodejs_26}/bin/node "$out/lib/pty-worker.mjs"
  EOF
  chmod +x "$out/bin/opencode-pty"
''
