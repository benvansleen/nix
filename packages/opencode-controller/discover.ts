// Worker only. Return bounded text inputs; never import repository modules.
import { globSync, lstatSync, readFileSync } from "node:fs"
import { join } from "node:path"

const cwd = process.argv[2]
const files = []
let remaining = 1024 * 1024
const patterns = [
  "opencode.json",
  "opencode.jsonc",
  ".opencode/opencode.json",
  ".opencode/opencode.jsonc",
  ".opencode/{agent,agents,command,commands,skill,skills}/**/*.md",
]
for (const name of globSync(patterns, { cwd })) {
  const path = join(cwd, name)
  const stat = lstatSync(path, { throwIfNoEntry: false })
  if (!stat?.isFile() || stat.size > remaining) continue
  remaining -= stat.size
  files.push([name, readFileSync(path, "utf8")])
  if (files.length >= 256) break
}
console.log(JSON.stringify(files))
