import { Instance } from "@opencode/core/instance/service"
import { CodeModeApi } from "@opencode/core/codemode/api"
import { Plugin } from "@opencode/core/plugin"
import { Tool } from "@opencode/core/tool"
import { Effect } from "effect"

// Review inventory, not permission grants. Keep exact IDs even for families
// of tools: a new browser or MCP capability needs review too.
const reviewed = new Set([
  // Workspace filesystem and process operations use the Kata spawner.
  "patch",
  "edit",
  "glob",
  "grep",
  "read",
  "shell",
  "write",
  // Trusted controller: session state, user interaction and orchestration.
  "opencode_session_rename",
  "opencode_session_interrupt",
  "opencode_models",
  "question",
  "handoff",
  "skill",
  "subagent",
  "publish_preview",
  "list_previews",
  "unpublish_preview",
  // Controller-side provider calls; limited to public HTTPS.
  "classify",
  "websearch",
  // The immutable Playwright bridge filters unsafe code and Pod-local uploads.
  ...[
    "close",
    "resize",
    "console_messages",
    "handle_dialog",
    "emulate_media",
    "evaluate",
    "find",
    "fill_form",
    "press_key",
    "type",
    "navigate",
    "navigate_back",
    "network_requests",
    "network_request",
    "take_screenshot",
    "snapshot",
    "click",
    "drag",
    "hover",
    "select_option",
    "tabs",
    "wait_for",
    "power_off",
  ].map((name) => `playwright_browser_${name}`),
  "opencode_list_mcp_events",
  "opencode_list_mcp_resources",
  "opencode_read_mcp_resource",
  ...[
    "tabs_list",
    "tabs_open",
    "tabs_focus",
    "tabs_close",
    "navigate",
    "back",
    "forward",
    "reload",
    "stop",
    "frames",
    "snapshot",
    "find",
    "evaluate",
    "click",
    "hover",
    "drag",
    "fill",
    "fill_form",
    "select",
    "check",
    "press",
    "scroll",
    "wait",
    "screenshot",
    "dialog",
    "files_upload",
    "files_drop",
    "files_list",
    "files_get",
    "console",
    "network_list",
    "network_get",
    "trace_start",
    "trace_stop",
    "trace_analyze",
    "cpu_start",
    "cpu_stop",
    "cpu_analyze",
    "heap_snapshot",
    "heap_summary",
    "heap_query",
    "heap_object",
    "heap_compare",
    "lighthouse",
  ].map((name) => `browser_${name}`),
])

export function assertToolPolicy(registry, definitions) {
  // Permission inventory is visible in Code Mode. Settlement must stay
  // exclusive to authenticated clients even across upstream upgrades.
  if (CodeModeApi.allows("POST", "/api/session/ses_probe/permission/per_probe/reply"))
    throw new Error("Code Mode exposes permission replies")
  const ids = new Set(registry.map((tool) => tool.id))
  const unknown = [...ids].filter((id) => !reviewed.has(id))
  // Code Mode synthesizes execute outside the registry. It runs in the
  // controller sandbox with webfetch denied in the controller configuration.
  for (const { name } of definitions) {
    if (name !== "execute" && !ids.has(name)) unknown.push(name)
  }
  if (unknown.length) throw new Error(`Unreviewed controller tools: ${unknown.join(", ")}`)
  for (const id of ["shell", "read"]) {
    if (!ids.has(id)) throw new Error(`Missing required controller tool: ${id}`)
  }
}

export const preflight = Effect.fn("Controller.preflight")(function* (location) {
  const instances = yield* Instance.Service
  // Provider connection requests use directory-only instances. Their plugins
  // activate independently of the session workspace, even for the same root.
  for (const directory of new Set([process.cwd(), location.directory])) {
    yield* Plugin.awaitActivation.pipe(instances.provide({ location: { directory } }))
  }
  yield* Effect.gen(function* () {
    yield* Plugin.awaitActivation
    const tools = yield* Tool.Service
    const registry = yield* tools.list()
    assertToolPolicy(registry, (yield* tools.snapshot()).definitions)
    for (const name of [
      "playwright_browser_navigate",
      "playwright_browser_power_off",
      "publish_preview",
      "list_previews",
      "unpublish_preview",
    ]) {
      if (!registry.some((tool) => tool.id === name)) throw new Error(`Missing bridge tool: ${name}`)
    }
  }).pipe(instances.provide({ location }))
})
