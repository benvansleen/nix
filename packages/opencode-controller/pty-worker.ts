import { createRequire } from "node:module"
import { createInterface } from "node:readline"

interface Terminal {
  onData(callback: (data: string) => void): void
  pause(): void
  resume(): void
  onExit(callback: (event: { exitCode: number }) => void): void
  write(data: string): void
  resize(cols: number, rows: number): void
  kill(signal?: string): void
}

const pty = createRequire(import.meta.url)("@lydell/node-pty") as {
  spawn: (command: string, args: string[], options: Record<string, unknown>) => Terminal
}
const lines = createInterface({ input: process.stdin })
let terminal: Terminal | undefined
lines.on("line", (line) => {
  const input = JSON.parse(line)
  if (!terminal) {
    const spawned = pty.spawn(input.command, input.args, {
      cwd: input.cwd,
      name: "xterm-256color",
      env: { ...process.env, ...input.env, TERM: "xterm-256color", OPENCODE_TERMINAL: "1" },
    })
    terminal = spawned
    spawned.onData((data) => {
      if (!process.stdout.write(data)) spawned.pause()
    })
    process.stdout.on("drain", () => spawned.resume())
    spawned.onExit(({ exitCode }) => {
      process.exitCode = exitCode
      process.stdin.destroy()
    })
  } else if (typeof input.data === "string") terminal.write(input.data)
  else terminal.resize(input.cols, input.rows)
})
lines.on("close", () => terminal?.kill("SIGKILL"))
