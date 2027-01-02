import { readFileSync } from 'node:fs'
import { isIPv4 } from 'node:net'
import { join } from 'node:path'
import { NodeRuntime } from '@effect/platform-node'
import { Effect } from 'effect'
import { listen } from './listener.js'
import { preflight } from './policy.js'
import { workspace } from './workspace.js'
import { cleanup } from './preview.js'

// Only the deployment chooses the SSH target, workspace and state directory.
const {
  WORKSPACE_NODE: node,
  WORKSPACE_HOST: host,
  POD_IP: hostname,
  WORKER_SSH_CONFIG: ssh,
} = process.env
if (!node || !/^[a-z0-9-]+$/.test(node)) throw new Error('Invalid workspace')
if (!ssh?.startsWith('/')) throw new Error('Invalid workspace SSH configuration')
if (
  !host ||
  !/^[a-z0-9.-]+$/.test(host) ||
  !hostname ||
  !isIPv4(hostname) ||
  hostname === '0.0.0.0'
)
  throw new Error('Invalid controller address')
const passwordFile = process.env.PASSWORD_FILE
if (!passwordFile) throw new Error('Missing server password file')
const password = readFileSync(passwordFile, 'utf8').trim()
if (password.length < 32) throw new Error('Expected a random server password')
const state = process.env.HOME
if (!state) throw new Error('Missing home directory')
const pathsJson = process.env.WORKSPACE_PATHS
if (!pathsJson) throw new Error('Missing workspace paths')
const paths = JSON.parse(pathsJson)
const { location, overrides, bindLocations } = workspace(node, ssh, paths)

const main = Effect.gen(function* () {
  const address = yield* listen(
    {
      hostname,
      port: Number(process.env.PORT ?? 4096),
      password,
      app: { version: '2.7.0' },
      database: { path: join(state, 'opencode/opencode.db') },
      events: { persist: true },
      config: {
        project: false,
        claude: false,
        directory: join(state, 'config'),
        content: JSON.stringify({
          instructions: process.env.WORKSPACE_GUIDE ? [process.env.WORKSPACE_GUIDE] : [],
          policies: [
            { action: 'experimental.tool.auto', resource: 'publish_preview:*', effect: 'deny' },
          ],
          permissions: [
            { action: 'webfetch', resource: '*', effect: 'deny' },
            ...['allow', 'permit', 'grant'].map((verb) => ({
              action: 'shell',
              resource: `direnv ${verb} *`,
              effect: 'ask',
            })),
          ],
        }),
      },
      instructions: { claude: false },
      models: { fetch: false },
      fs: { filewatcher: false },
    },
    overrides,
    location.workspaceID,
    paths.home,
    `https://${host}`,
    bindLocations.pipe(Effect.andThen(preflight(location))),
  )
  cleanup()
  if (!('port' in address)) throw new Error('Expected a TCP server address')
  console.log(`OpenCode ready on ${address.port}`)
  yield* Effect.never
})

// listen's service requirements are discharged by the contexts built inside
// it at runtime; the static R channel collapses to `any` through upstream
// service methods, so assert the discharged type at the runMain boundary.
NodeRuntime.runMain(Effect.scoped(main as Effect.Effect<void, unknown, never>))
