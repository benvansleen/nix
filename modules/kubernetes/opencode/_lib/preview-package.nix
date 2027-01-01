pkgs:
pkgs.buildGoModule {
  pname = "preview-publisher";
  version = "0.1";
  src = ../../../../preview-publisher;
  vendorHash = null;
  env.CGO_ENABLED = "0";
}
