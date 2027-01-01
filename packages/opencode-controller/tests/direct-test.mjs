import assert from "node:assert/strict"
import { Effect, Stream } from "effect"
import { ChildProcess } from "effect/process"
import { connect } from "./ssh.mjs"

await Effect.runPromise(
  Effect.scoped(
    Effect.gen(function* () {
      const { spawner } = yield* connect(
        process.env.WORKER_SSH_CONFIG,
        process.cwd(),
        (e) => new Error(String(e)),
      )
      const run = (script, options) =>
        spawner.spawn(ChildProcess.make("/bin/sh", ["-ec", script], options))
      const value = "a 'quoted' $(false)\nsecond line"
      const proc = yield* run('printf "%s" "$TEST"; cat; exit 17', {
        stdin: Stream.make(Buffer.from("\0stdin")),
        env: { TEST: value },
      })
      const output = Buffer.concat(Array.from(yield* Stream.runCollect(proc.stdout)))
      assert.equal(output.toString(), value + "\0stdin")
      assert.equal(yield* proc.exitCode, 17)
      const wait = yield* run("echo ready; sleep 30")
      yield* Stream.runHead(wait.stdout)
      yield* wait.kill({ killSignal: "SIGKILL" })
      assert.notEqual(yield* wait.exitCode, 0)
      const check = yield* run('test "$PWD" = "$EXPECTED"', { env: { EXPECTED: process.cwd() } })
      assert.equal(yield* check.exitCode, 0)
      console.log("PASS SSH cwd, quoting, binary stdin, status and cancellation")
    }),
  ),
)
