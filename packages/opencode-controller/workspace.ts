import { isAbsolute, resolve } from 'node:path'
import { Context, Effect, Layer, Option } from 'effect'
import { WorkspaceDriver } from '@opencode/sdk/effect'
import { Session } from '@opencode/core/session'
import { Location } from '@opencode/core/location'
import { LocationServiceMap } from '@opencode/core/location-service-map'
import { PtyTicket } from '@opencode/core/pty/ticket'
import { Mcp } from '@opencode/core/mcp/index'
import { StdioClientTransport } from '@modelcontextprotocol/client/stdio'
import { Permission } from '@opencode/core/permission'
import { moves, workerDirectory } from './move.js'
import { projectConfig } from './project.js'
import { terminal } from './terminal.js'
import { SessionTransfer } from '@opencode/core/session/transfer'
import { EnvironmentHost } from '@opencode/core/environment/host'
import { Workspace } from '@opencode/core/workspace'
import { FileSystem } from '@opencode/core/filesystem'
import { CrossSpawnSpawner } from '@opencode/util/cross-spawn-spawner'
import { Project } from '@opencode/core/project'
import { Vcs } from '@opencode/core/vcs'
import { WorkspaceConnector } from '@opencode/core/environment/workspace-connector'
import { connect, probe } from './ssh.js'

type ServiceOf<M> = M extends { readonly Service: Context.ServiceClass<any, any, infer S> }
  ? S
  : never

export interface WorkspacePaths {
  readonly home: string
  readonly root: string
  readonly workerHome: string
}

export function workspace(
  node: string,
  sshConfig: string,
  { home, root, workerHome }: WorkspacePaths,
) {
  // Keep the upstream ID prefix and use the node as the stable suffix.
  const [prefix] = Workspace.ID.create().split('_')
  const workspaceID = Workspace.ID.make(`${prefix}_${node}`)
  const location = { directory: root, workspaceID } as unknown as Location.Info
  const bind = (ref: Location.Ref): Location.Ref =>
    ref.workspaceID === undefined
      ? Location.Ref.make({
          directory: (ref.directory === process.cwd() ? root : ref.directory) as never,
          workspaceID,
        })
      : ref
  // createRoutes owns the unbound map and captures it in HTTP middleware.
  // Adapt this controller's instance before its first lookup. Keep upstream's
  // cache, scopes and session services, including teardown on reload.
  const bindLocations = Effect.gen(function* () {
    const map = yield* LocationServiceMap.Service
    const mutable = map as unknown as Record<string, (ref: Location.Ref) => unknown>
    for (const key of [
      'get',
      'contextEffect',
      'contextEffectOption',
      'cachedContexts',
      'has',
      'invalidate',
    ]) {
      const lookup = mutable[key]
      mutable[key] = (ref: Location.Ref) => lookup(bind(ref))
    }
  })
  const fail = () => new WorkspaceDriver.Error({ message: 'Kata worker unavailable' })
  const provider = WorkspaceDriver.make({
    options: {
      shell: '/usr/bin/opencode-shell',
      home: Effect.succeed(workerHome),
      rg: Effect.succeed('/usr/bin/rg'),
    },
    create: () => Effect.succeed({ binding: { workspaceID } }),
    connect: () => connect(sshConfig, root, fail),
    suspendForIdle: () => Effect.void,
    destroy: () => Effect.void,
  })

  function decorate<M extends { node: any; Service: Context.ServiceClass<any, any, any> }>(
    module: M,
    update: (service: ServiceOf<M>) => Partial<ServiceOf<M>>,
  ) {
    return module.node.replace(
      module.node.mapLayer((layer: Layer.Layer<never, unknown, unknown>) =>
        Layer.effect(
          module.Service,
          Effect.gen(function* () {
            const service = Context.get(
              yield* Layer.build(layer),
              module.Service as never,
            ) as ServiceOf<M>
            return { ...service, ...update(service) }
          }),
        ),
      ),
    )
  }
  // Keep the phone's aggregate inventory. Replies stay with the owner.
  const inventories = new Set<Permission.Interface>()
  const permissionLists = Permission.node.mapLayer(
    (layer) =>
      Layer.effect(
        Permission.Service,
        Effect.gen(function* () {
          const service = Context.get(yield* Layer.build(layer), Permission.Service)
          const ref = yield* Location.Service
          if (ref.workspaceID === workspaceID) {
            inventories.add(service)
            yield* Effect.addFinalizer(() => Effect.sync(() => inventories.delete(service)))
            return {
              ...service,
              list: () =>
                Effect.forEach([...inventories], (owner) => owner.list()).pipe(
                  Effect.map((all) => all.flat()),
                ),
              reply: Effect.fn(function* (input: Parameters<Permission.Interface['reply']>[0]) {
                // Upstream treats "always" without a save list as a one-time grant.
                const request = yield* service.get(input.requestID)
                if (request?.action === 'publish_preview' && input.reply !== 'once')
                  return yield* service.reply({ ...input, reply: 'reject' })
                return yield* service.reply(input)
              }),
            }
          }
          return service
        }),
      ) as never,
  )
  const overrides = [
    terminal,
    // Kata is already provisioned, even between short-lived SSH operations.
    WorkspaceConnector.node.replace(
      Workspace.connectorNode.mapLayer((layer) =>
        Layer.effect(
          WorkspaceConnector.Service,
          Effect.gen(function* () {
            const connector = Context.get(yield* Layer.build(layer), WorkspaceConnector.Service)
            return { ...connector, connected: (id) => Effect.succeed(id === workspaceID) }
          }),
        ),
      ),
    ),
    // Upstream remote discovery computes the project ID but omits the Git store.
    decorate(Project, (projects) => ({
      resolve: Effect.fn(function* (directory, options) {
        const project = yield* projects.resolve(directory, options)
        if (options?.workspaceID !== workspaceID || project.vcs) return project
        const store = yield* probe(
          sshConfig,
          'git',
          '-C',
          directory,
          'rev-parse',
          '--path-format=absolute',
          '--git-common-dir',
        ).pipe(Effect.orElseSucceed(() => undefined))
        return store?.startsWith('/')
          ? { ...project, vcs: { type: 'git', store: store as never } }
          : project
      }),
    })),
    Vcs.node.replace(
      Vcs.node.mapLayer(
        (layer) =>
          Layer.effect(
            Vcs.Service,
            Effect.gen(function* () {
              const vcs = Context.get(yield* Layer.build(layer), Vcs.Service)
              const location = yield* Location.Service
              if (location.workspaceID === workspaceID && location.vcs?.type === 'git') {
                const remote = (operation: string) => (input: unknown) =>
                  probe(sshConfig, '/usr/bin/opencode-git', operation, JSON.stringify(input)).pipe(
                    Effect.flatMap((json) => Effect.try(() => JSON.parse(json))),
                  )
                yield* vcs.transform((editor) =>
                  editor.add({
                    id: 'git',
                    name: 'Git',
                    info: remote('info'),
                    branches: remote('branches'),
                    base: remote('base'),
                    status: remote('status'),
                    diff: remote('diff'),
                  }),
                )
              }
              return vcs
            }),
          ) as never,
      ),
    ),
    // Upgrade handlers reconstruct the public ref without its workspace.
    decorate(PtyTicket, (tickets) => ({
      consume: (input) =>
        tickets.consume(
          input.directory ? { ...input, ...bind(input as unknown as Location.Ref) } : input,
        ),
    })),
    // The phone picker expects absolute entries, including ancestor navigation.
    decorate(FileSystem, (files) => ({
      list: (input) =>
        Effect.gen(function* () {
          const ref = Option.getOrThrow(yield* Effect.serviceOption(Location.Service))
          const entries = yield* files
            .list(input)
            .pipe(Effect.provideService(Location.Service, ref))
          return entries.map((entry) =>
            FileSystem.Entry.make({
              path: resolve(ref.directory, entry.path) as never,
              type: entry.type,
            }),
          )
        }),
    })),
    // Attach only the packaged bridge to the workspace's MCP registry.
    // The worker never gets the controller's browser-scale identity.
    Mcp.node.replace(
      Mcp.node.mapLayer(
        (layer) =>
          Layer.effect(
            Mcp.Service,
            Effect.gen(function* () {
              const service = Context.get(yield* Layer.build(layer), Mcp.Service)
              if ((yield* Location.Service).workspaceID === workspaceID) {
                const bridge = process.env.PLAYWRIGHT_BRIDGE
                if (!bridge) return yield* Effect.die('PLAYWRIGHT_BRIDGE is not configured')
                yield* service.attach(
                  'playwright',
                  new StdioClientTransport({
                    command: bridge,
                    cwd: process.cwd(),
                    env: {
                      HOME: process.env.HOME,
                      KUBERNETES_SERVICE_HOST: process.env.KUBERNETES_SERVICE_HOST,
                      KUBERNETES_SERVICE_PORT: process.env.KUBERNETES_SERVICE_PORT,
                      PLAYWRIGHT_DEPLOYMENT: `opencode-browser-${node}`,
                    } as unknown as Record<string, string>,
                  }),
                )
              }
              return service
            }),
          ) as never,
      ),
    ),
    Permission.node.replace(permissionLists),
    decorate(Session, (service) => ({
      create(input) {
        if (input.parentID) return service.create(input)
        const requested = input.location?.directory
        const directory = requested === process.cwd() ? root : requested
        const missing = () => new Session.FolderNotFoundError({ directory: directory as never })
        if (
          !directory ||
          !isAbsolute(directory) ||
          (input.location?.workspaceID !== undefined && input.location.workspaceID !== workspaceID)
        )
          return Effect.fail(missing())
        const { parentID: _parentID, ...rest } = input
        return workerDirectory(sshConfig, directory).pipe(
          Effect.mapError(missing),
          Effect.flatMap((real) =>
            service.create({ ...rest, location: { directory: real as never, workspaceID } }),
          ),
        )
      },
    })),
    moves(sshConfig, home, workspaceID),
    decorate(SessionTransfer, (service) => ({
      import: (input) => service.import({ ...input, location }),
    })),
    WorkspaceDriver.node.replace(WorkspaceDriver.registryNode({ kata: provider })),
    Workspace.node.replace(Workspace.configured({ keepWarm: 0, pollInterval: null })),
    EnvironmentHost.node.replace(EnvironmentHost.unavailableLayer),
    CrossSpawnSpawner.node.replace(EnvironmentHost.unavailableSpawnerLayer),
  ]

  return {
    location,
    overrides: (config: Parameters<typeof projectConfig>[0]) => [
      ...overrides,
      projectConfig(config, sshConfig, workspaceID),
    ],
    bindLocations,
  }
}
