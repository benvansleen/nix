import { NodeServices } from "@effect/platform-node"
import { execFile } from "node:child_process"
import { promisify } from "node:util"
import { Effect, PlatformError, Stream } from "effect"
import { ChildProcess, ChildProcessSpawner } from "effect/process"
import type { WorkspaceDriver } from "@opencode/sdk/effect"

// OpenSSH passes one string to the remote login shell. Never interpolate a
// command, cwd or environment assignment without quoting it as one word.
function quote(word: string) {
  assertString(word)
  return "'" + word.replaceAll("'", "'\\''") + "'"
}

const run = promisify(execFile)
export const probe = (config: string, ...argv: string[]) =>
  Effect.tryPromise(async (signal: AbortSignal) => {
    const { stdout } = await run(
      "/usr/bin/ssh",
      ["-F", config, "worker", argv.map(quote).join(" ")],
      {
        signal,
        timeout: 15000,
        maxBuffer: 16 * 1024 * 1024,
        env: {},
      },
    )
    return stdout.replace(/\n$/, "")
  })

export const connect = (
  config: string,
  directory: string,
  fail: (description: string) => WorkspaceDriver.Error,
) =>
  Effect.gen(function* () {
    const local = yield* ChildProcessSpawner.ChildProcessSpawner.pipe(
      Effect.provide(NodeServices.layer),
    )
    const exec = (
      args: string[],
      stdin?: Stream.Stream<Uint8Array, PlatformError.PlatformError, never>,
    ) =>
      local.spawn(
        ChildProcess.make("/usr/bin/ssh", ["-F", config, "worker", args.map(quote).join(" ")], {
          stdin: stdin ?? "ignore",
          extendEnv: false,
        }),
      )
    const error = (description: string) =>
      PlatformError.badArgument({ module: "Kata", method: "spawn", description })
    const probe = yield* exec(["test", "-d", directory])
    if ((yield* probe.exitCode) !== 0) return yield* Effect.fail(fail("worker unavailable"))
    const spawner = ChildProcessSpawner.make((command) =>
      Effect.gen(function* () {
        if (command._tag !== "StandardCommand")
          return yield* Effect.fail(error("unsupported pipeline"))
        const { cwd = directory, stdin, env = {} } = command.options
        const file = "/tmp/proc-" + crypto.randomUUID()
        const assignments = Object.entries(env).map(([k, v]) => {
          assertString(v)
          return `${k}=${v}`
        })
        command.args.forEach(assertString)
        const handle = yield* exec(
          [
            "/usr/bin/setsid",
            "--wait",
            "/bin/sh",
            "-ec",
            `cd -- "$1"; pidfile=$2; shift 2
             trap 'rm -f -- "$pidfile"' EXIT
             echo $$ > "$pidfile"
             /usr/bin/env -- "$@"`,
            "sh",
            cwd,
            file,
            ...assignments,
            command.command,
            ...command.args.map(String),
          ],
          Stream.isStream(stdin) ? stdin : undefined,
        )
        const kill = ({ killSignal: signal = "SIGTERM" } = {}) =>
          Effect.scoped(
            Effect.gen(function* () {
              if (!(yield* handle.isRunning)) return
              const stop = yield* exec([
                "/bin/bash",
                "-ec",
                'read -r pid < "$1"; [[ $pid =~ ^[1-9][0-9]+$ ]]; kill -s "$2" -- "-$pid"',
                "bash",
                file,
                signal,
              ])
              if ((yield* stop.exitCode) !== 0) return yield* Effect.fail(error("signal failed"))
            }),
          )
        yield* Effect.addFinalizer(() => kill({ killSignal: "SIGKILL" }).pipe(Effect.ignore))
        return { ...handle, kill }
      }),
    )
    return { spawner }
  }).pipe(Effect.mapError((cause) => fail(String(cause))))

function assertString(value: unknown): asserts value is string {
  if (typeof value !== "string") throw new Error("unsupported non-string argument")
}
