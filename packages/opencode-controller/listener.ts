import { createServer } from 'node:http'
import { projectSkills } from './project.js'
import { NodeHttpServer } from '@effect/platform-node'
import { Context, Effect, Layer, Option } from 'effect'
import { HttpRouter, HttpServerRequest, UrlParams } from 'effect/http'
import { ServerAuth } from '@opencode/server/auth'
import { ServerFetch } from '@opencode/server/fetch'
import { authorizedRequest, unauthorizedResponse } from '@opencode/server/middleware/authorization'
import { REDACTED_URL_PARAMS, withoutParentSpan } from '@opencode/server/request-tracing'
import { createRoutes } from '@opencode/server/routes'
import { isPairingConnectURL } from '@opencode/protocol/groups/server'
import { hasMcpClientTicketURL } from '@opencode/protocol/groups/mcp'
import { hasPtyConnectTicketURL } from '@opencode/protocol/groups/pty'
import { hasPersistentPtyConnectTicketURL } from '@opencode/protocol/groups/persistent-pty'
import { Automation } from '@opencode/core/automation'
import { BrowserTunnelGateway } from '@opencode/core/experimental/browser-tunnel'
import { SessionSearchBuild } from '@opencode/core/session/search-build'
import { SessionRestart } from '@opencode/core/session/execution/restart'
import { Workspace } from '@opencode/core/workspace'
import { SdkPlugins } from '@opencode/core/plugin/sdk'
import preview from './preview.js'
import { Instance } from '@opencode/core/instance/service'
import { LocationServiceMap } from '@opencode/core/location-service-map'
import type { projectConfig } from './project.js'

// Only let canonical pairing and ticket URLs reach their own OpenCode
// validators without Basic auth. The router still authorizes every API call.
function usesRouteCredential(request: HttpServerRequest.HttpServerRequest) {
  if (request.method !== 'GET' || !request.url.startsWith('/')) return false
  const url = URL.parse(request.url, 'http://localhost')
  const path = request.url.split('?', 1)[0]
  if (!url || url.pathname !== path || /[;#\\]/.test(path) || path.startsWith('//')) return false
  return (
    isPairingConnectURL(url) ||
    hasMcpClientTicketURL(url) ||
    hasPtyConnectTicketURL(url) ||
    hasPersistentPtyConnectTicketURL(url)
  )
}

export const listen = Effect.fn('Kata.listen')(function* (
  options: Parameters<typeof createRoutes>[0],
  overrides: (config: Parameters<typeof projectConfig>[0]) => Parameters<typeof createRoutes>[2],
  workspaceID: Workspace.ID | undefined,
  pickerHome: string,
  publicURL: string,
  preflight: Effect.Effect<unknown, unknown, Instance.Service | LocationServiceMap.Service>,
) {
  if (!options.password) throw new Error('Missing server password')
  const host = options.hostname
  const socket = createServer()
  const urls = () => [publicURL]
  const services = yield* Layer.build(
    createRoutes(options, urls, overrides(options.config)).pipe(
      Layer.provideMerge(NodeHttpServer.layerHttpServices),
    ),
  ).pipe(withoutParentSpan)
  yield* Context.get(services, SdkPlugins.Service).register(preview)
  yield* Context.get(services, SdkPlugins.Service).register(projectSkills)
  yield* Context.get(services, Workspace.Service).create({
    id: workspaceID as unknown as Workspace.ID,
    provider: 'kata',
  })
  yield* preflight.pipe(Effect.provide(services))

  const http = yield* NodeHttpServer.make(() => socket, { host, port: options.port })
  yield* Effect.addFinalizer(() => Effect.sync(() => socket.closeAllConnections()))
  const gateway = Context.get(services, BrowserTunnelGateway.Service)
  if (!('port' in http.address)) return yield* Effect.die('Expected a TCP server address')
  const port = http.address.port
  yield* Effect.acquireRelease(gateway.addReservedLocalPort(port), () =>
    gateway.removeReservedLocalPort(port),
  )
  const auth = ServerAuth.Config.of({
    username: 'opencode',
    password: Option.some(options.password),
  })
  const routes = Context.get(services, HttpRouter.HttpRouter).asHttpEffect()
  const app = Effect.gen(function* () {
    const request = yield* HttpServerRequest.HttpServerRequest
    if (!usesRouteCredential(request) && !(yield* authorizedRequest(request, auth)))
      return unauthorizedResponse(request)
    // Start the location-less phone picker above both shared checkouts.
    if (
      request.url.split('?', 1)[0] === '/api/fs/list' &&
      !request.headers['x-opencode-directory']
    ) {
      const headers = { ...request.headers, 'x-opencode-directory': encodeURIComponent(pickerHome) }
      return yield* routes.pipe(
        Effect.provideService(HttpServerRequest.HttpServerRequest, request.modify({ headers })),
      )
    }
    return yield* routes
  })
  for (const task of [
    Context.get(services, SessionRestart.Service).resumeSuspendedSessions,
    Context.get(services, Automation.Service).run,
    Context.get(services, SessionSearchBuild.Service).run,
  ])
    yield* task.pipe(Effect.provideContext(services), withoutParentSpan, Effect.forkScoped)

  // Serve the Effect router directly: preserve request upgrades and stream
  // cancellation instead of converting through a buffered Fetch adapter.
  yield* http
    .serve(ServerFetch.middleware(options)(app))
    .pipe(
      Effect.provide(NodeHttpServer.layerHttpServices),
      Effect.provideService(UrlParams.CurrentRedactedNames, REDACTED_URL_PARAMS),
      withoutParentSpan,
    )
  return http.address
})
