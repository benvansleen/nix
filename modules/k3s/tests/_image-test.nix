{ pkgs }:
let
  image = import ../_image.nix;
  archive = builtins.head (image.images pkgs);
in
pkgs.runCommand "check-workload-image" { } ''
  ${pkgs.python3}/bin/python3 - <<'PY'
  import json
  import tarfile

  with tarfile.open("${archive}") as docker:
      manifest, = json.load(docker.extractfile("manifest.json"))
      assert manifest["RepoTags"] == ["${image.reference}"]
      config = json.load(docker.extractfile(manifest["Config"]))
      assert config["os"] == "linux"
      assert config["config"]["User"] == "65535:65535"
      assert config["architecture"] == "${pkgs.stdenv.hostPlatform.go.GOARCH}"
      layer, = manifest["Layers"]
      with tarfile.open(fileobj=docker.extractfile(layer)) as root:
          dirs = {}
          links = {}
          for item in root:
              assert item.uid == item.gid == 0, item
              path = item.name.removeprefix("./")
              if item.issym():
                  links[path] = item.linkname
              else:
                  assert item.isdir(), item
                  dirs[path] = item.mode
          assert links == {
              "var/run": "/run",
              "etc/passwd": "/entrypoint/etc/passwd",
              "etc/group": "/entrypoint/etc/group",
              "usr/bin": "/entrypoint/bin",
              **{d: "/usr/"+d for d in ("bin", "sbin", "lib", "lib64")},
              **{"usr/"+d: "/entrypoint/fhs/usr/"+d for d in ("sbin", "lib", "lib64", "libexec")},
              "etc/ssl/certs/ca-certificates.crt": "/entrypoint/ca-bundle.crt",
              "usr/share/zoneinfo": "/entrypoint/zoneinfo",
          }, links
          assert dirs["tmp"] == 0o1777
          for path in "usr dev etc entrypoint nix/store proc run sys var".split():
              assert dirs[path] == 0o755, path
  PY
  touch "$out"
''
