import { Context, Effect, Layer } from 'effect'
import { FSUtil } from '@opencode/util/fs-util'
import { Global } from '@opencode/util/global'
import { Project } from '@opencode/core/project'
import { SessionMove } from '@opencode/core/session/move'
import { SessionStore } from '@opencode/core/session/store'
import type { Workspace } from '@opencode/core/workspace'
import { probe } from './ssh.js'

// Scope worker probes to upstream SessionMove. Its inbox lock, execution
// handoff, child propagation and event projection remain upstream-owned.
export function moves(
  ssh: string,
  home: string,
  workspaceID: Workspace.ID,
  allowed: (directory: string) => boolean,
) {
  const missing = (directory: string) =>
    Effect.fail(new SessionMove.DestinationNotFoundError({ directory: directory as never }))
  const check = (directory: string) =>
    probe(ssh, 'sh', '-ec', 'test -d "$1" && realpath -e -- "$1"', 'sh', directory)
  return SessionMove.node.replace(
    SessionMove.node.mapLayer((layer) =>
      Layer.effect(
        SessionMove.Service,
        Effect.gen(function* () {
          const projects = yield* Project.Service
          const sessions = yield* SessionStore.Service
          const fs = {
            isDir: (dir: string) => Effect.isSuccess(check(dir)),
            stat: (dir: string) =>
              allowed(dir)
                ? check(dir).pipe(
                    Effect.flatMap((real) =>
                      real === dir ? Effect.succeed({ type: 'Directory' }) : missing(dir),
                    ),
                  )
                : missing(dir),
            // stat already checked the canonical path. Never follow a link into
            // another tree between validation and recording the destination.
            resolve: Effect.succeed,
          }
          const context = yield* Layer.build(layer).pipe(
            Effect.provideService(FSUtil.Service, fs as unknown as FSUtil.Interface),
            Effect.provideService(Global.Service, { home } as unknown as Global.Interface),
            Effect.provideService(Project.Service, {
              resolve: (dir: string) =>
                projects.resolve(dir as never, { local: false, workspaceID, persist: true }),
            } as unknown as Project.Interface),
          )
          const service = Context.get(context, SessionMove.Service)
          return {
            move: Effect.fn(function* (input) {
              const session = yield* sessions.get(input.sessionID)
              if (
                (session && session.location.workspaceID !== workspaceID) ||
                (input.workspaceID !== undefined && input.workspaceID !== workspaceID)
              )
                return yield* missing(input.directory)
              return yield* service.move({ ...input, workspaceID })
            }),
          }
        }) as never,
      ),
    ),
  )
}
