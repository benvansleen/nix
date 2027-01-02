import { execFile } from 'node:child_process'
import { Effect, Schema } from 'effect'
import type { Context } from '@opencode/plugin/effect/plugin'
import { Tool } from '@opencode/schema/tool'

interface Publication {
  readonly Name: string
  readonly Host: string
  readonly Service: string
  readonly Port: number
  readonly Expires: string
}

function run<T>(operation: string, input: unknown = {}): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    const cli = process.env.PREVIEW_CLI
    if (!cli) return reject(new Error('Preview CLI is not configured'))
    const child = execFile(cli, [operation], { timeout: 12000 }, (error, stdout) => {
      if (error) return reject(new Error(`Preview ${operation} failed`))
      try {
        resolve(JSON.parse(stdout) as T)
      } catch (e) {
        reject(e)
      }
    })
    const stdin = child.stdin
    if (!stdin) return reject(new Error('Preview CLI stdin is unavailable'))
    stdin.on('error', reject)
    stdin.end(JSON.stringify(input))
  })
}

export function cleanup() {
  const reap = () => run('reap').catch(() => console.error('Preview cleanup failed'))
  reap()
  setInterval(reap, 30000).unref()
}

const invoke = <T>(operation: string, input?: unknown) =>
  Effect.tryPromise({
    try: () => run<T>(operation, input),
    catch: (error) =>
      new Tool.Error({
        message: error instanceof Error ? error.message : String(error),
        error,
      }),
  })

export default {
  id: 'preview-publisher',
  effect(ctx: Context) {
    return ctx.tool.transform((editor) => {
      editor.add({
        name: 'publish_preview',
        description:
          'Ask for public internet access to a live opencode-dev HTTP Service via Funnel. Only on explicit request. Private previews use HTTPRoutes instead.',
        input: Schema.Struct({
          service: Schema.String,
          port: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 65535 })),
          hours: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 24 })),
        }),
        execute: Effect.fn(function* (input, context) {
          const approved = yield* invoke<Publication>('prepare', input)
          const deadline = Date.now() + 300000
          const prompt = `PUBLIC INTERNET: live opencode-dev/${approved.Service}:${approved.Port} → https://${approved.Host} until ${approved.Expires}. Anyone can access, including future app changes.`
          yield* ctx.permission.assert({
            sessionID: context.sessionID,
            agent: context.agent,
            source: { type: 'tool', id: context.id, messageID: context.messageID },
            action: 'publish_preview',
            resources: [prompt],
          })
          if (Date.now() >= deadline) throw new Error('Approval expired')
          yield* invoke('create', { approved })
          return {
            content: JSON.stringify({
              name: approved.Name,
              url: `https://${approved.Host}`,
              expires: approved.Expires,
            }),
          }
        }),
      })
      editor.add({
        name: 'list_previews',
        description:
          'List Funnel previews and their expiry. Verify the public URL separately before sharing.',
        input: Schema.Struct({}),
        execute: Effect.fn(function* () {
          return { content: JSON.stringify(yield* invoke('list')) }
        }),
      })
      editor.add({
        name: 'unpublish_preview',
        description:
          'Revoke a Funnel preview by publication name without deleting the application.',
        input: Schema.Struct({ name: Schema.String.check(Schema.isPattern(/^oc-[0-9a-f]{24}$/)) }),
        execute: Effect.fn(function* ({ name }) {
          yield* invoke('revoke', { name })
          // A refresh started before deletion can serve for at most eight seconds.
          yield* Effect.sleep(8100)
          return {
            content:
              'Relay lease expired. Verify the URL stops serving; DNS cleanup may take longer.',
          }
        }),
      })
    })
  },
}
