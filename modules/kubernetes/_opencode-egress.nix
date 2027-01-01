# Both OpenCode and its development workloads need DNS and public IPv4.
# Only the server gets additional access to the API and monitoring.
[
  {
    to = [
      {
        namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "kube-system";
        podSelector.matchLabels.k8s-app = "kube-dns";
      }
      { ipBlock.cidr = "10.43.0.10/32"; }
    ];
    ports =
      map
        (protocol: {
          inherit protocol;
          port = 53;
        })
        [
          "UDP"
          "TCP"
        ];
  }
  {
    to = [
      {
        ipBlock = {
          cidr = "0.0.0.0/0";
          except = [
            "0.0.0.0/8"
            "10.0.0.0/8"
            "100.64.0.0/10"
            "127.0.0.0/8"
            "169.254.0.0/16"
            "172.16.0.0/12"
            "192.168.0.0/16"
            "198.18.0.0/15"
            "224.0.0.0/4"
            "240.0.0.0/4"
          ];
        };
      }
    ];
  }
]
