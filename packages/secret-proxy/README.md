# secret-proxy

Secret-injecting credential broker (Lisette). Only Kata workers in
enrolled namespaces may reach either listener. Workers can use the full
GitHub API permissions of the configured token without reading it.
`opencode-dev` workloads have no access. It runs in the `opencode` namespace (see
`modules/kubernetes/opencode/secret-proxy.nix`) with two listeners sharing one
operator-defined route table:

- **Metadata** `:8080` — no forwarding. Only `GET /healthz`,
  `GET /routes`, and `GET /ca.crt` (public MITM CA certificate).
- **MITM** `:8081` — HTTP `CONNECT` proxy. HTTPS requests to configured
  hosts are intercepted with per-host leaf certificates signed by the
  proxy CA; other hosts are tunnelled untouched.

Only HTTPS upstreams are accepted. Clients select a configured CONNECT
host and send requests over TLS. Client-supplied `Authorization`/`Cookie`
and hop-by-hop headers are stripped before injection. Non-`allowPrivate`
upstreams are dialed only at public IPs (SSRF guard). Secrets are read
from files per request, so rotation needs no restart. Access logs
contain only `kind`, route name, and status — never secrets, headers,
or bodies.

## Configuration

Environment (with defaults):

| Variable               | Default                    |
| ---------------------- | -------------------------- |
| `SECRET_PROXY_CONFIG`  | `/config/config.json`      |
| `SECRET_PROXY_SECRETS` | `/secrets`                 |
| `SECRET_PROXY_CA_CERT` | `/secrets/ca.crt`          |
| `SECRET_PROXY_CA_KEY`  | `/secrets/ca.key` (EC key) |
| `BROKER_ADDR`          | `:8080`                    |
| `MITM_ADDR`            | `:8081`                    |

Route JSON (keys are the Go field names): `Name`, `Host`, `Port`,
`Scheme` (HTTPS only), `Path`, `PathPrefix`, `Method` (`"*"` for any), `Secret`
(filename under the secrets dir), `Header` (default `Authorization`),
`Prefix` (e.g. `"Bearer "`), `BasicUsername`, `AllowPrivate`.

Generate a CA (once, EC):

```sh
openssl ecparam -name prime256v1 -genkey -noout -out ca.key
openssl req -new -x509 -key ca.key -out ca.crt -days 3650 \
  -subj "/CN=secret-proxy" \
  -addext "basicConstraints=critical,CA:true" \
  -addext "keyUsage=critical,keyCertSign,cRLSign"
```

## Develop

```sh
lis check   # typecheck
lis test    # unit tests (src/main.test.lis)
lis build   # binary at target/.lisette/bin/secret-proxy
python3 integration.py target/.lisette/bin/secret-proxy  # loopback TLS; requires openssl
```

The emitted Go under `target/` is a build artifact and is gitignored;
only the Lisette sources are committed.
