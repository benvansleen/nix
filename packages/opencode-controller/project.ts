import { join } from 'node:path'
import { Context, Effect, Layer, Option } from 'effect'
import { Config } from '@opencode/core/config'
import { ConfigMarkdown } from '@opencode/core/config/markdown'
import { SkillFile } from '@opencode/core/config/plugin/skill-file'
import { Location } from '@opencode/core/location'
import { Skill } from '@opencode/core/skill'
import type { Context as PluginContext } from '@opencode/plugin/effect/plugin'
import type { Workspace } from '@opencode/core/workspace'
import { probe } from './ssh.js'

// SDK plugins receive a public location and no internal Config service.
const skills = new Map<string, Skill.Info[]>()

interface DeclarativeInfo {
  readonly agents?: Record<
    string,
    {
      readonly description?: string
      readonly system?: string
      readonly mode?: string
      readonly color?: string
      readonly steps?: number
    }
  >
  readonly commands?: Record<
    string,
    {
      readonly description?: string
      readonly template?: string
      readonly agent?: string
      readonly subagent?: string
    }
  >
}

function declarative(info: DeclarativeInfo) {
  // Reconstruct every nested record. In particular, never import permissions,
  // provider requests, plugin paths, MCP launchers or variable substitutions.
  const agents = Object.fromEntries(
    Object.entries(info.agents ?? {}).map(([name, agent]) => {
      const { description, system, mode, color, steps } = agent
      return [name, { description, system, mode, color, steps }]
    }),
  )
  const commands = Object.fromEntries(
    Object.entries(info.commands ?? {})
      .filter(([, command]) => !command.template?.includes('!`'))
      .map(([name, { description, template, agent, subagent }]) => [
        name,
        { description, template, agent, subagent },
      ]),
  )
  return Config.parseInline(JSON.stringify({ agents, commands }))
}

type ParsedConfig = ReturnType<typeof Config.parseInline> extends Option.Option<infer V> ? V : never

function decode(directory: string, files: readonly (readonly [string, string])[]) {
  const entries: ParsedConfig[] = []
  const found: Skill.Info[] = []
  for (const [name, text] of files) {
    try {
      if (name.endsWith('.md')) {
        const [, kind, ...parts] = name.split('/')
        if (kind === 'skills' || kind === 'skill') {
          if (parts.length > 1 && parts.at(-1) !== 'SKILL.md') continue
          const result = SkillFile.parse(
            join(directory, '.opencode', kind) as never,
            join(directory, name) as never,
            text,
          )
          if (result._tag === 'Parsed')
            found.push({ ...result.skill, path: Skill.uri(result.skill.id, 'SKILL.md') as never })
          continue
        }
        const md = ConfigMarkdown.parseOption(text)
        if (!md) continue
        const id = parts.join('/').slice(0, -3)
        const config =
          kind === 'agents' || kind === 'agent'
            ? { agents: { [id]: { ...md.data, system: md.content } } }
            : { commands: { [id]: { ...md.data, template: md.content } } }
        Option.map(declarative(config), (entry) => entries.push(entry))
      } else {
        const doc = Config.parseInline(text)
        if (Option.isSome(doc))
          Option.map(declarative(doc.value.info as unknown as DeclarativeInfo), (entry) =>
            entries.push(entry),
          )
      }
    } catch {
      // An invalid project file must not prevent access to a session.
      continue
    }
  }
  return { entries, found }
}

export function projectConfig(
  options: Parameters<typeof Config.configured>[0],
  ssh: string,
  workspaceID: Workspace.ID,
  allowed: (directory: string) => boolean,
) {
  return Config.node.replace(
    Config.configured(options).mapLayer((layer) =>
      Layer.effect(
        Config.Service,
        Effect.gen(function* () {
          const config = Context.get(yield* Layer.build(layer), Config.Service)
          const location = yield* Location.Service
          if (location.workspaceID !== workspaceID || !allowed(location.directory)) return config
          const directory = location.project.directory
          if (!allowed(directory)) return config
          const project = yield* probe(ssh, '/usr/bin/opencode-discover', directory).pipe(
            Effect.flatMap((text) => Effect.try(() => decode(directory, JSON.parse(text)))),
            Effect.orElseSucceed(() => ({ entries: [], found: [] })),
          )
          skills.set(location.directory, project.found)
          yield* Effect.addFinalizer(() =>
            Effect.sync(() => {
              if (skills.get(location.directory) === project.found)
                skills.delete(location.directory)
            }),
          )
          return {
            ...config,
            entries: () =>
              config.entries().pipe(Effect.map((entries) => [...entries, ...project.entries])),
          }
        }) as never,
      ),
    ),
  )
}

export const projectSkills = {
  id: 'worker-skills',
  effect: Effect.fn(function* (ctx: PluginContext) {
    yield* ctx.skill.transform((editor) => {
      for (const skill of skills.get(ctx.location.directory) ?? []) editor.add(skill)
    })
  }),
}
