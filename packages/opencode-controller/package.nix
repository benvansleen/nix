{
  importNpmLock,
  nodejs_26,
  runCommand,
  runtimeShell,
  typescript,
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
runCommand "opencode-controller"
  {
    # `typescript` is the Go-based compiler (tsgo) since TS 7.
    nativeBuildInputs = [ typescript ];
    meta.mainProgram = "opencode-controller";
  }
  /* sh */ ''
    cp -r ${./.} build
    chmod -R u+w build
    cd build
    ln -s ${deps}/node_modules node_modules
    tsc -p tsconfig.json

    mkdir -p "$out/bin" "$out/lib"
    cp dist/*.js "$out/lib/"
    ln -s ${deps}/node_modules "$out/lib/node_modules"
    cat > "$out/bin/opencode-controller" <<EOF
    #!${runtimeShell}
    exec ${nodejs_26}/bin/node "$out/lib/server.js" "\$@"
    EOF
    chmod +x "$out/bin/opencode-controller"
    cat > "$out/bin/opencode-git" <<EOF
    #!${runtimeShell}
    exec ${nodejs_26}/bin/node "$out/lib/git.js" "\$@"
    EOF
    chmod +x "$out/bin/opencode-git"
    cat > "$out/bin/opencode-discover" <<EOF
    #!${runtimeShell}
    exec ${nodejs_26}/bin/node "$out/lib/discover.js" "\$@"
    EOF
    chmod +x "$out/bin/opencode-discover"
    cat > "$out/bin/opencode-pty" <<EOF
    #!${runtimeShell}
    exec ${nodejs_26}/bin/node "$out/lib/pty-worker.js"
    EOF
    chmod +x "$out/bin/opencode-pty"
  ''
