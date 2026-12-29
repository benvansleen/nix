{
  inputs,
  lib,
  pkgs,
  env,
  kubectl,
  preview ? false,
}:
let
  emitter = import "${inputs.nixidy}/modules/build/apply.nix" {
    inherit lib;
    pkgs = pkgs // {
      inherit kubectl;
    };
  };
  inherit (env.config) nixidy;
  emitted = emitter.mkApply {
    inherit (nixidy) env;
    inherit (env.config.build) layout;
    inherit (env) environmentPackage;
    applyAppNames = lib.remove nixidy.appOfApps.name nixidy.publicApps;
  };
  verb = if preview then "Comparing" else "Applying";
  classes = [
    "crds"
    "namespaces"
    "manifests"
  ];
  header = class: "echo \"Applying ${class}\"\n";
  timed =
    class:
    let
      files = lib.filter (f: f.class == class) emitted.applyFiles;
      count = lib.length (lib.concatMap (f: f.source.rendered) files);
    in
    # Bash time covers the whole renderer | kubectl pipeline, including prune.
    ''
      echo "${verb} ${class} (${toString count} resource${lib.optionalString (count != 1) "s"})" >&2
      TIMEFORMAT='  ${class}: %3Rs'
    ''
    + "time ";
  stream = pkgs.writeShellScript "nixidy-stream" (
    builtins.replaceStrings (map header classes) (map timed classes) emitted.applyScript
  );
in
assert lib.assertMsg (
  !preview || lib.all (f: f.rules == [ ]) emitted.applyFiles
) "deploy diff cannot safely preview nixidy post-process commands";
assert lib.assertMsg (lib.all (
  class: lib.hasInfix (header class) emitted.applyScript
) classes) "Unexpected nixidy phase headers; review deployment timings";
pkgs.writeShellScript "k3s-manifests" ''
  set -eo pipefail
  TIMEFORMAT='${verb} total: %3Rs'
  time ${stream}
''
