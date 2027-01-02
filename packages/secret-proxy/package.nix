{ buildLisetteModule, lib, ... }:

buildLisetteModule {
  src = lib.cleanSource ./.;
  vendorHash = "sha256-JdSGoZQU9AQZ5z23yekVSgyNDniM+1Q+/hZ8dp5Iu2I=";
}
