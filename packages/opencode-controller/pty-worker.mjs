import { createRequire } from "node:module"
import { createInterface } from "node:readline"

const pty = createRequire(import.meta.url)("@lydell/node-pty")
const lines = createInterface({ input: process.stdin })
let terminal
lines.on("line", (line) => {
  const input = JSON.parse(line)
  if (!terminal) {
    terminal = pty.spawn(input.command, input.args, {
      cwd: input.cwd,
      name: "xterm-256color",
      env: { ...process.env, ...input.env, TERM: "xterm-256color", OPENCODE_TERMINAL: "1" },
    })
    terminal.onData((data) => {
      if (!process.stdout.write(data)) terminal.pause()
    })
    process.stdout.on("drain", () => terminal.resume())
    terminal.onExit(({ exitCode }) => {
      process.exitCode = exitCode
      process.stdin.destroy()
    })
  } else if (typeof input.data === "string") terminal.write(input.data)
  else terminal.resize(input.cols, input.rows)
})
lines.on("close", () => terminal?.kill("SIGKILL"))
