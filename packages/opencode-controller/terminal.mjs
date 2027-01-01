// Upstream's node-pty backend contract. Keep terminal sessions, replay,
// tickets, events and WebSocket handling in OpenCode.
import { spawn as child } from "node:child_process"
import { fileURLToPath } from "node:url"
import { Context, Effect, Layer } from "effect"
import { Environment } from "@opencode/core/environment/index"
import { EnvironmentHost } from "@opencode/core/environment/host"
import { Pty } from "@opencode/core/pty"

const check = Symbol("SSH terminal backend")
export function spawn(command, args, { cwd, env }) {
  if (command === check) return { pid: check }
  // OpenCode merges process.env into env. Only forward the original client
  // map, never the controller's environment or its SSH credentials.
  const input = JSON.parse(env.KATA_TERMINAL_ENV)
  const ssh = child("/usr/bin/ssh", ["-F", process.env.WORKER_SSH_CONFIG, "worker", "/usr/bin/opencode-pty"], {
    env: {}, stdio: ["pipe", "pipe", "ignore"],
  })
  ssh.stdout.setEncoding("utf8")
  ssh.on("error", () => ssh.stdin.destroy())
  ssh.stdin.on("error", () => ssh.kill())
  const send = (frame) => {
    if (ssh.stdin.writable) ssh.stdin.write(JSON.stringify(frame) + "\n")
  }
  send({ command, args, cwd, env: input })
  return {
    pid: ssh.pid,
    onData(fn) {
      ssh.stdout.on("data", fn)
      return { dispose: () => ssh.stdout.off("data", fn) }
    },
    onExit(fn) {
      const close = (code) => fn({ exitCode: code ?? 1 })
      ssh.on("close", close)
      return { dispose: () => ssh.off("close", close) }
    },
    write: (data) => send({ data }),
    resize: (cols, rows) => send({ cols, rows }),
    kill: () => ssh.stdin.end(),
  }
}

export const terminal = Pty.node.replace(Pty.node.mapLayer((layer) =>
  Layer.effect(Pty.Service, Effect.gen(function* () {
    process.env.OPENCODE_NODE_PTY_PATH = fileURLToPath(import.meta.url)
    const backend = yield* Effect.promise(() => import("@opencode/core/pty/pty.node"))
    // Fail closed on upstream changes. Only this layer sees the SSH adapter
    // as its host PTY; all other services retain the remote environment.
    if (backend.spawn(check, [], { env: {} }).pid !== check) throw new Error("SSH PTY adapter unavailable")
    const context = yield* Layer.build(layer).pipe(
      Effect.provideService(Environment.Service, { local: true }),
      Effect.provideService(EnvironmentHost.Service, { available: true }),
    )
    const service = Context.get(context, Pty.Service)
    return {
      ...service,
      create: (input) => service.create({
        ...input,
        command: input.command || "/usr/bin/opencode-shell",
        env: { KATA_TERMINAL_ENV: JSON.stringify(input.env ?? {}) },
      }),
    }
  })),
))
