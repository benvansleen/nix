// Run the upstream local-only Git plugin entirely inside the worker. It uses
// node:fs as well as subprocesses (notably for untracked file diffs).
import { Effect } from "effect"
import { AppProcess } from "@opencode/util/process"
import { LayerNode } from "@opencode/util/effect/layer-node"
import { Environment } from "@opencode/core/environment/index"
import { Location } from "@opencode/core/location"
import { VcsGitPlugin } from "@opencode/core/plugin/vcs/git"

const [operation, payload] = process.argv.slice(2)
const input = JSON.parse(payload)
const result = await Effect.runPromise(
  Effect.gen(function* () {
    let git
    yield* VcsGitPlugin.Plugin.effect({
      vcs: { transform: (edit) => Effect.sync(() => edit({ add: (provider) => { git = provider } })) },
    })
    return yield* git[operation](input)
  }).pipe(
    Effect.provideService(Environment.Service, { local: true }),
    Effect.provideService(Location.Service, { directory: input.directory, project: { directory: input.worktree } }),
    Effect.provide(LayerNode.compile(AppProcess.node)),
  ),
)
console.log(JSON.stringify(result))
