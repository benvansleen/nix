import assert from "node:assert/strict"
import { existsSync } from "node:fs"
import { Effect, Fiber } from "effect"
import { Permission } from "@opencode/core/permission"
import { Session } from "@opencode/core/session"
import preview from "./preview.mjs"

// Exercise the production tool with the workspace's real permission service.
// Replace only Kubernetes operations with a disposable executable.
export const approval = Effect.fn(function* (location) {
  const session = yield* (yield* Session.Service).create({ location })
  const permission = yield* Permission.Service
  let publish
  yield* preview.effect({
    permission,
    tool: {
      transform: (edit) =>
        Effect.sync(() =>
          edit({
            add(tool) {
              if (tool.name === "publish_preview") publish = tool.execute
            },
          }),
        ),
    },
  })
  for (const reply of ["reject", "always", "once"]) {
    const fiber = yield* publish(
      { service: "demo", port: 80, hours: 1 },
      { sessionID: session.id, id: "tool_test", messageID: "msg_test" },
    ).pipe(Effect.exit, Effect.forkChild)
    let request
    for (let i = 0; i < 100 && !request; ++i) {
      yield* Effect.sleep(20)
      ;[request] = yield* permission.forSession(session.id)
    }
    assert.equal(request?.action, "publish_preview")
    assert.equal(request.metadata.required, true)
    assert.equal(request.save?.length ?? 0, 0)
    assert.match(request.resources[0], /PUBLIC INTERNET: live opencode-dev\/demo:80/)
    assert(!existsSync("created"))
    yield* permission.reply({ requestID: request.id, reply })
    const exit = yield* Fiber.join(fiber)
    assert.equal(exit._tag === "Success", reply === "once")
    assert.equal(existsSync("created"), reply === "once")
  }
  console.error("PASS mandatory native publication approval: reject, always, once")
})
