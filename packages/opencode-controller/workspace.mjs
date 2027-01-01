import { normalize } from "node:path"
import { Context, Effect, Layer } from "effect"
import { WorkspaceDriver } from "@opencode/sdk/effect"
import { Session } from "@opencode/core/session"
import { Location } from "@opencode/core/location"
import { Mcp } from "@opencode/core/mcp/index"
import { StdioClientTransport } from "@modelcontextprotocol/client/stdio"
import { Permission } from "@opencode/core/permission"
import { SessionMove } from "@opencode/core/session/move"
import { SessionTransfer } from "@opencode/core/session/transfer"
import { EnvironmentHost } from "@opencode/core/environment/host"
import { Workspace } from "@opencode/core/workspace"
import { CrossSpawnSpawner } from "@opencode/util/cross-spawn-spawner"
import { connect } from "./ssh.mjs"

export function workspace(node, sshConfig) {
  // Keep the upstream ID prefix and use the node as the stable suffix.
  const [prefix] = Workspace.ID.create().split("_")
  const workspaceID = Workspace.ID.make(`${prefix}_${node}`)
  const root = "/home/ben/.config/nix"
  const allowed = (dir) =>
    dir === root ||
    (typeof dir === "string" && normalize(dir) === dir && /^\/home\/ben\/Code(?:\/[^/]+)*$/.test(dir))
  const location = { directory: root, workspaceID }
  const fail = () => new WorkspaceDriver.Error({ message: "Kata worker unavailable" })
  const provider = WorkspaceDriver.make({
    options: {
      shell: "/usr/bin/opencode-shell",
      home: Effect.succeed("/var/lib/opencode/direct/home"),
      rg: Effect.succeed("/usr/bin/rg"),
    },
    create: () => Effect.succeed({ binding: { workspaceID } }),
    connect: () => connect(sshConfig, root, fail),
    suspendForIdle: () => Effect.void,
    destroy: () => Effect.void,
  })

  function decorate(module, update) {
    return module.node.replace(
      module.node.mapLayer((layer) =>
        Layer.effect(
          module.Service,
          Effect.gen(function* () {
            const service = Context.get(yield* Layer.build(layer), module.Service)
            return { ...service, ...update(service) }
          }),
        ),
      ),
    )
  }
  // Public directory requests have no workspaceID, so they otherwise see
  // a different, empty permission queue. Share only the read-only inventory
  // for this controller's workspace. All settlement stays in the owning session.
  const inventories = new Set()
  const permissionLists = Permission.node.mapLayer((layer) =>
    Layer.effect(
      Permission.Service,
      Effect.gen(function* () {
        const service = Context.get(yield* Layer.build(layer), Permission.Service)
        const ref = yield* Location.Service
        if (allowed(ref.directory) && ref.workspaceID === workspaceID) {
          inventories.add(service)
          yield* Effect.addFinalizer(() => Effect.sync(() => inventories.delete(service)))
          return {
            ...service,
            reply: Effect.fn(function* (input) {
              // Upstream treats "always" without a save list as a one-time grant.
              const request = yield* service.get(input.requestID)
              if (request?.action === "publish_preview" && input.reply !== "once")
                return yield* service.reply({ ...input, reply: "reject" })
              return yield* service.reply(input)
            }),
          }
        }
        if (
          ref.workspaceID !== undefined ||
          (!allowed(ref.directory) && ref.directory !== process.cwd())
        )
          return service
        return {
          ...service,
          list: () =>
            Effect.gen(function* () {
              const requests = [...(yield* service.list())]
              for (const owner of inventories) requests.push(...(yield* owner.list()))
              return requests
            }),
        }
      }),
    ),
  )
  const overrides = [
    // Attach only the packaged bridge to the workspace's MCP registry.
    // The worker never gets the controller's browser-scale identity.
    Mcp.node.replace(
      Mcp.node.mapLayer((layer) =>
        Layer.effect(
          Mcp.Service,
          Effect.gen(function* () {
            const service = Context.get(yield* Layer.build(layer), Mcp.Service)
            if ((yield* Location.Service).workspaceID === workspaceID) {
              yield* service.attach(
                "playwright",
                new StdioClientTransport({
                  command: process.env.PLAYWRIGHT_BRIDGE,
                  cwd: process.cwd(),
                  env: {
                    HOME: process.env.HOME,
                    KUBERNETES_SERVICE_HOST: process.env.KUBERNETES_SERVICE_HOST,
                    KUBERNETES_SERVICE_PORT: process.env.KUBERNETES_SERVICE_PORT,
                    PLAYWRIGHT_DEPLOYMENT: `opencode-browser-${node}`,
                  },
                }),
              )
            }
            return service
          }),
        ),
      ),
    ),
    Permission.node.replace(permissionLists),
    decorate(Session, (service) => ({
      create(input) {
        if (input.parentID) return service.create(input)
        const requested = input.location?.directory
        const directory = requested === process.cwd() ? root : requested
        if (!allowed(directory)) return Effect.fail(new Session.FolderNotFoundError({ directory }))
        return service.create({ ...input, location: { directory, workspaceID } })
      },
    })),
    // Upstream move resolves the destination on the controller.
    decorate(SessionMove, () => ({
      move: ({ directory }) => Effect.fail(new SessionMove.DestinationNotFoundError({ directory })),
    })),
    decorate(SessionTransfer, (service) => ({
      import: (input) => service.import({ ...input, location }),
    })),
    WorkspaceDriver.node.replace(WorkspaceDriver.registryNode({ kata: provider })),
    Workspace.node.replace(Workspace.configured({ keepWarm: 0, pollInterval: null })),
    EnvironmentHost.node.replace(EnvironmentHost.unavailableLayer),
    CrossSpawnSpawner.node.replace(EnvironmentHost.unavailableSpawnerLayer),
  ]

  return { location, overrides }
}
