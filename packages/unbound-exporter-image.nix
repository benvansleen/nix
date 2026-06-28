{
  dockerTools,
  lib,
  prometheus-unbound-exporter,
}:

dockerTools.buildLayeredImage {
  name = "unbound-exporter";
  tag = prometheus-unbound-exporter.version;
  config.Entrypoint = [
    (lib.getExe prometheus-unbound-exporter)
  ];
}
