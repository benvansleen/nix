// Upstream's node-pty backend contract. Keep terminal sessions, replay,
// tickets, events and WebSocket handling in OpenCode.
import { spawn as child, type ChildProcessWithoutNullStreams } from "node:child_process"
import { fileURLToPath } from "node:url"
import { Context, Effect, Layer } from "effect"
import { Environment } from "@opencode/core/environment/index"
import { EnvironmentHost } from "@opencode/core/environment/host"
import { Pty } from "@opencode/core/pty"

const check = Symbol("SSH terminal backend")

interface SpawnedTerminal {
  pid: number | undefined | typeof check
  onData(fn: (data: string) => void): { dispose: () => void }
  onExit(fn: (event: { exitCode: number }) => void): { dispose: () => void }
  write(data: string): void
  resize(cols: number, rows: number): void
  kill(): void
}

export function spawn(
  command: string | typeof check,
  args: string[],
  { cwd, env }: { cwd?: string; env?: Record<string, string> },
): SpawnedTerminal {
  if (command === check) return { pid: check } as unknown as SpawnedTerminal
  // OpenCode merges process.env into env. Only forward the original client
  // map, never the controller's environment or its SSH credentials.
  const raw = env?.KATA_TERMINAL_ENV
  if (raw === undefined) throw new Error("KATA_TERMINAL_ENV is not set")
  const input = JSON.parse(raw)
  const sshConfig = process.env.WORKER_SSH_CONFIG
  if (!sshConfig) throw new Error("WORKER_SSH_CONFIG is not configured")
  const ssh = child("/usr/bin/ssh", ["-F", sshConfig, "worker", "/usr/bin/opencode-pty"], {
    env: {},
    stdio: ["pipe", "pipe", "ignore"],
  }) as unknown as ChildProcessWithoutNullStreams
  ssh.stdout.setEncoding("utf8")
  ssh.on("error", () => ssh.stdin.destroy())
  ssh.stdin.on("error", () => ssh.kill())
  const send = (frame: unknown) => {
    if (ssh.stdin.writable) ssh.stdin.write(JSON.stringify(frame) + "\n")
  }
  send({ command, args, cwd, env: input })
  return {
    pid: ssh.pid,
    onData(fn: (data: string) => void) {
      ssh.stdout.on("data", fn)
      return { dispose: () => ssh.stdout.off("data", fn) }
    },
    onExit(fn: (event: { exitCode: number }) => void) {
      const close = (code: number | null) => fn({ exitCode: code ?? 1 })
      ssh.on("close", close)
      return { dispose: () => ssh.off("close", close) }
    },
    write: (data: string) => send({ data }),
    resize: (cols: number, rows: number) => send({ cols, rows }),
    kill: () => ssh.stdin.end(),
  }
}

export const terminal = Pty.node.replace(
  Pty.node.mapLayer((layer) =>
    Layer.effect(
      Pty.Service,
      Effect.gen(function* () {
        process.env.OPENCODE_NODE_PTY_PATH = fileURLToPath(import.meta.url)
        const backend = yield* Effect.promise(() => import("@opencode/core/pty/pty.node"))
        const probeSpawn = backend.spawn as unknown as typeof spawn
        // Fail closed on upstream changes. Only this layer sees the SSH adapter
        // as its host PTY; all other services retain the remote environment.
        if (probeSpawn(check, [], { env: {} }).pid !== check)
          throw new Error("SSH PTY adapter unavailable")
        const context = yield* Layer.build(layer).pipe(
          Effect.provideService(Environment.Service, {
            local: true,
          } as unknown as Environment.Interface),
          Effect.provideService(EnvironmentHost.Service, {
            available: true,
          } as unknown as EnvironmentHost.Interface),
        )
        const service = Context.get(context, Pty.Service)
        return {
          ...service,
          create: (input) =>
            service.create({
              ...input,
              command: input.command || "/usr/bin/opencode-shell",
              env: { KATA_TERMINAL_ENV: JSON.stringify(input.env ?? {}) },
            }),
        }
      }),
    ),
  ),
)
