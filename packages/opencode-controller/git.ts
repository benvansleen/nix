// Run the upstream local-only Git plugin entirely inside the worker. It uses
// node:fs as well as subprocesses (notably for untracked file diffs).
import { Effect } from 'effect'
import { AppProcess } from '@opencode/util/process'
import { LayerNode } from '@opencode/util/effect/layer-node'
import { Environment } from '@opencode/core/environment/index'
import { Location } from '@opencode/core/location'
import { VcsGitPlugin } from '@opencode/core/plugin/vcs/git'
import type { Context } from '@opencode/plugin/effect/plugin'
import type { VcsDefinition, VcsEditor } from '@opencode/plugin/effect/vcs'

const [operation, payload] = process.argv.slice(2)
if (!operation || !payload) throw new Error('usage: opencode-git <operation> <json>')
const input = JSON.parse(payload)
const result = await Effect.runPromise(
  Effect.scoped(
    Effect.gen(function* () {
      let git: VcsDefinition | undefined
      yield* VcsGitPlugin.Plugin.effect({
        vcs: {
          transform: (edit: (editor: VcsEditor) => void) =>
            Effect.sync(() => {
              edit({
                add: (provider: VcsDefinition) => {
                  git = provider
                },
              } as unknown as VcsEditor)
              return { dispose: Effect.void }
            }),
        },
      } as unknown as Context)
      if (!git) throw new Error('git provider not registered')
      const candidate: unknown = git[operation as keyof VcsDefinition]
      if (typeof candidate !== 'function') throw new Error(`unknown git operation: ${operation}`)
      const fn = candidate as (input: unknown) => Effect.Effect<unknown, unknown>
      return yield* fn(input)
    }).pipe(
      Effect.provideService(Environment.Service, {
        local: true,
      } as unknown as Environment.Interface),
      Effect.provideService(Location.Service, {
        directory: input.directory,
        project: { directory: input.worktree },
      } as unknown as Location.Interface),
      Effect.provide(LayerNode.compile(AppProcess.node)),
    ),
  ),
)
console.log(JSON.stringify(result))
