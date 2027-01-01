# Preview publisher

A Lisette program (compiled to Go, no Go source committed; emitted code lives
in gitignored `target/`). Build with `nix build .#preview-publisher`; check
and test with `lis check` and `lis test` inside this directory.

With no arguments the binary runs the shared HTTP relay. The trusted
controller invokes the same executable as a local CLI, passing JSON on
stdin. No RPC listener accepts publication requests. Both modes require
TAILNET_DOMAIN (the tailnet suffix without a wildcard), in-cluster
credentials and the 10.43.0.0/16 Service network.

`prepare` takes service, port and hours and returns a proposed record.
Only after fresh native approval, pass that unchanged record as `approved`
to `create`. This CLI trusts its caller. Never install its credentials on
the worker. `list` and `reap` take `{}`; `revoke` takes a publication name
in `name`. Controllers need get on sandbox Services and list/create/delete
on public Ingresses. Run `reap` periodically to clean up expired Ingresses.

## Relay

Expose port 8080 to the operator's Ingress proxies only. This process can
list the public Ingresses and get sandbox Services. It needs no write
permissions or access to OpenCode. The Ingress status hostname and incoming
Host must agree with the approved name. Routes refresh every two seconds;
they fail closed on lookup failure, and expire within eight seconds even if
refresh stalls. A deletion or Service change can take that long to stop
traffic. Upstream request deadlines are bounded by the remaining lease and
publication deadline. Use for short HTTP requests; WebSockets and long
streams are unsupported. Operator and DNS cleanup can take longer.
