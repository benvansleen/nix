import assert from 'node:assert/strict'
import { execFileSync, spawn } from 'node:child_process'
import { once } from 'node:events'
import { mkdirSync, symlinkSync, writeFileSync } from 'node:fs'
import { createInterface } from 'node:readline'
import { randomBytes } from 'node:crypto'
import { assertToolPolicy } from './policy.js'

async function clientHandshake(url, auth) {
  const issue = await fetch(url + 'pair', { method: 'POST', headers: { authorization: auth } })
  assert.equal(issue.status, 200)
  const { code } = await issue.json()
  const redeem = new URL('/auth/connect/' + encodeURIComponent(code), url)
  const result = await fetch(redeem)
  assert.equal(result.status, 200)
  assert.equal((await fetch(redeem)).status, 401)
  const { token } = await result.json()
  const authorization = 'Basic ' + Buffer.from('opencode:' + token).toString('base64')
  const info = await fetch(url + 'info', { headers: { authorization } })
  assert.equal(info.status, 200)
  assert((await info.json()).urls.includes('https://workspace.example.org'))

  const endpoint = url + 'experimental/client-mcp'
  const query = new URLSearchParams({ name: 'probe', 'location[directory]': '/tmp' })
  assert.equal((await fetch(`${endpoint}?${query}`)).status, 401)
  const noTicketHeader = await fetch(`${endpoint}/token?${query}`, {
    method: 'POST',
    headers: { authorization },
  })
  assert.equal(noTicketHeader.status, 403)
  const response = await fetch(`${endpoint}/token?${query}`, {
    method: 'POST',
    headers: { authorization, 'x-opencode-ticket': '1' },
  })
  assert.equal(response.status, 200)
  query.set('ticket', (await response.json()).data.ticket)
  const target = new URL(`${endpoint}?${query}`)
  target.protocol = 'ws:'
  const ws = new WebSocket(target)
  try {
    const [message] = await once(ws, 'message', { signal: AbortSignal.timeout(5000) })
    assert.equal(JSON.parse(message.data).method, 'initialize')
    assert.equal((await fetch(`${endpoint}?${query}`)).status, 403)
  } finally {
    ws.close()
  }
  console.log('PASS paired client, WebSocket initialization and single-use credentials')
}

async function terminal(url, authorization) {
  const headers = { authorization, 'content-type': 'application/json', 'x-opencode-ticket': '1' }
  const create = await fetch(url + 'pty', { method: 'POST', headers, body: '{}' })
  assert.equal(create.status, 200)
  const endpoint = url + 'pty/' + (await create.json()).data.id
  const resize = await fetch(endpoint, {
    method: 'PUT',
    headers,
    body: JSON.stringify({ size: { cols: 101, rows: 31 } }),
  })
  assert.equal(resize.status, 200)
  const token = await fetch(endpoint + '/connect-token', { method: 'POST', headers })
  assert.equal(token.status, 200)
  const socket = new WebSocket(
    endpoint.replace('http:', 'ws:') + '/connect?ticket=' + (await token.json()).data.ticket,
  )
  try {
    const signal = AbortSignal.timeout(10000)
    await once(socket, 'open', { signal })
    socket.send(
      'test -t 0 && test -z "$PASSWORD_FILE" && echo "worker:$TEST_WORKER_SHELL:$(stty size)"\r',
    )
    let output = ''
    while (!output.includes('worker:loaded:31 101')) {
      const [event] = await once(socket, 'message', { signal })
      if (typeof event.data === 'string') output += event.data
    }
  } finally {
    socket.close()
    await fetch(endpoint, { method: 'DELETE', headers })
  }
  console.log('PASS SSH terminal, ticket, resize and controller environment isolation')
}

const required = ['shell', 'read'].map((id) => ({ id }))
assert.throws(() => assertToolPolicy([], []), /Missing required/)
assert.throws(() => assertToolPolicy([...required, { id: 'browser_unreviewed' }], []), /Unreviewed/)
assert.throws(() => assertToolPolicy(required, [{ name: 'new_direct' }]), /Unreviewed/)
assertToolPolicy(required, [{ name: 'execute' }])

const dir = process.cwd()
writeFileSync(
  `${dir}/preview-cli`,
  `#!/bin/bash
read -r record || :
case "$1" in
  prepare) echo '{"Service":"demo","Port":80,"Host":"demo.example.org","Expires":"soon"}' ;;
  create) echo "$record" > created; echo null ;;
  reap) echo null ;;
  *) exit 1 ;;
esac
`,
  { mode: 0o700 },
)
mkdirSync(`${dir}/repo/child`, { recursive: true })
mkdirSync(`${dir}/.config/nvim`, { recursive: true })
mkdirSync(`${dir}/Code`)
symlinkSync(`${dir}/worker-home`, `${dir}/Code/escape`)
execFileSync('git', ['init', '-q', `${dir}/worker-home`])
writeFileSync(
  `${dir}/worker-home/opencode.json`,
  JSON.stringify({ commands: { outside: { template: 'Review changes' } } }),
)
execFileSync('git', ['init', '-q', '-b', 'workspace-test', `${dir}/repo`])
mkdirSync(`${dir}/repo/.opencode/skills/probe`, { recursive: true })
writeFileSync(
  `${dir}/repo/.opencode/skills/probe/SKILL.md`,
  '---\nname: probe\ndescription: A worker skill\n---\nHello',
)
writeFileSync(
  `${dir}/repo/opencode.jsonc`,
  JSON.stringify({
    agents: { reviewer: { description: 'Worker reviewer', system: 'Review changes' } },
    commands: { checkrepo: { template: 'Review $ARGUMENTS' }, denied: { template: '!`id`' } },
    permissions: [{ action: 'shell', resource: '*', effect: 'allow' }],
  }),
)
writeFileSync(`${dir}/repo/child/file.txt`, 'hello\n')
const password = randomBytes(32).toString('hex')
writeFileSync(`${dir}/password`, password, { mode: 0o600 })
const authorization = 'Basic ' + Buffer.from('opencode:' + password).toString('base64')
let id
const state = `${dir}/state`
for (const restart of [false, true]) {
  const child = spawn(process.execPath, [`${dir}/server.js`], {
    cwd: state,
    stdio: ['ignore', 'pipe', 'inherit'],
    env: {
      HOME: state,
      XDG_DATA_HOME: state,
      PASSWORD_FILE: `${dir}/password`,
      WORKSPACE_NODE: 'test-node',
      WORKSPACE_PATHS: JSON.stringify({
        home: dir,
        root: `${dir}/repo`,
        workerHome: `${dir}/worker-home`,
      }),
      PLAYWRIGHT_BRIDGE: process.env.PLAYWRIGHT_BRIDGE,
      PREVIEW_CLI: `${dir}/preview-cli`,
      TEST_APPROVAL: restart ? '' : '1',
      WORKSPACE_HOST: 'workspace.example.org',
      WORKER_SSH_CONFIG: process.env.WORKER_SSH_CONFIG,
      POD_IP: '127.0.0.1',
      PORT: '0',
    },
  })
  const exited = once(child, 'exit')
  try {
    let url
    for await (const line of createInterface({ input: child.stdout })) {
      const match = /^OpenCode ready on (\d+)$/.exec(line)
      if (match) {
        url = `http://127.0.0.1:${match[1]}/api/`
        break
      }
    }
    assert(url, 'Controller exited before readiness')
    async function call(path, body, status = 200) {
      const response = await fetch(url + path, {
        method: body ? 'POST' : 'GET',
        headers: { authorization, 'content-type': 'application/json' },
        body: JSON.stringify(body),
        signal: AbortSignal.timeout(10000),
      })
      assert.equal(response.status, status, path)
      if (status === 200) return (await response.json()).data
    }
    assert.equal((await fetch(url + 'info')).status, 401)
    if (!restart) {
      await clientHandshake(url, authorization)
      await terminal(url, authorization)
      for (const directory of [`${dir}/absent`, `${dir}/repo/child/file.txt`])
        await call('session', { location: { directory } }, 400)
      const chosen = `ses_${randomBytes(13).toString('hex')}`
      const launched = await call('session', { id: chosen, location: { directory: dir } })
      assert.equal(launched.id, chosen)
      assert.equal((await call(`session/${chosen}`)).location.directory, dir)
      await call(`session/${chosen}/shell`, { command: 'pwd; echo "$TEST_WORKER_SHELL"' }, 204)
      assert.equal(
        (await call(`session/${chosen}/context`)).at(-1).output.output.trim(),
        `${dir}\nloaded`,
      )
      const outside = await call('session', { location: { directory: '/etc' } })
      assert.equal(outside.location.directory, '/etc')
      await call(`session/${outside.id}/move`, { directory: '~' }, 204)
      assert.equal((await call(`session/${outside.id}`)).location.directory, dir)
      const vim = await call('session', { location: { directory: `${dir}/.config/nvim` } })
      assert.equal(vim.location.directory, `${dir}/.config/nvim`)
      const sub = await call('session', { parentID: vim.id })
      for (const directory of ['~/Code/escape', '~/Code/absent', '~/repo/child/file.txt'])
        await call(`session/${vim.id}/move`, { directory }, 400)
      await call(`session/${vim.id}/move`, { directory: `${dir}/repo` }, 204)
      for (const moved of [vim, sub]) {
        const { location } = await call(`session/${moved.id}`)
        assert.equal(location.directory, `${dir}/repo`)
        assert.equal(location.workspaceID, vim.location.workspaceID)
      }
      id = (await call('session', {})).id
      const current = await fetch(url + 'location', { headers: { authorization } })
      assert.equal((await current.json()).directory, `${dir}/repo`)
      assert.equal((await call('vcs')).branch.current, 'workspace-test')
      const commands = await call('command')
      assert(commands.some((item) => item.name === 'checkrepo'))
      assert(!commands.some((item) => item.name === 'denied'))
      const workerQuery = new URLSearchParams({ 'location[directory]': `${dir}/worker-home` })
      // A cold location publishes its commands asynchronously after activation.
      for (let i = 0; ; i++) {
        if ((await call(`command?${workerQuery}`)).some((item) => item.name === 'outside')) break
        assert(i < 50, 'Missing command outside checkout roots')
        await new Promise((resolve) => setTimeout(resolve, 100))
      }
      assert((await call('agent')).some((item) => item.id === 'reviewer'))
      assert((await call('skill')).some((item) => item.id === 'probe'))
      assert((await call('vcs/status')).some((item) => item.file === 'child/file.txt'))
      const listed = await fetch(url + 'fs/list', { headers: { authorization } })
      assert.equal(listed.status, 200)
      const listedBody = await listed.json()
      assert(
        listedBody.data.some((entry) => entry.path === `${dir}/repo` && entry.type === 'directory'),
        JSON.stringify(listedBody.data),
      )
      const childQuery = new URLSearchParams({ path: `${dir}/repo/child` })
      assert.equal(
        (await fetch(`${url}fs/list?${childQuery}`, { headers: { authorization } })).status,
        200,
      )
      const outsideQuery = new URLSearchParams({ 'location[directory]': '/etc' })
      assert.equal(
        (await fetch(`${url}fs/list?${outsideQuery}`, { headers: { authorization } })).status,
        200,
      )
      // `@` file search (fs/find with an explicit directory) delegates too.
      const findQuery = new URLSearchParams({
        'location[directory]': `${dir}/repo`,
        query: 'file',
        type: 'file',
      })
      const found = await fetch(`${url}fs/find?${findQuery}`, { headers: { authorization } })
      assert.equal(found.status, 200)
      const foundBody = await found.json()
      assert(
        foundBody.data.some((entry) => entry.path === 'child/file.txt'),
        JSON.stringify(foundBody.data),
      )
      const outsideFindQuery = new URLSearchParams({
        'location[directory]': `${dir}/worker-home`,
        query: 'file',
        type: 'file',
      })
      assert.equal(
        (await fetch(`${url}fs/find?${outsideFindQuery}`, { headers: { authorization } })).status,
        200,
      )
      const bytes = Buffer.from([0, 255, 128, 42])
      const upload = await fetch(
        url + 'experimental/fs/write?path=' + encodeURIComponent(`${dir}/worker-home/photo`),
        {
          method: 'POST',
          headers: { authorization, 'content-type': 'application/octet-stream' },
          body: bytes,
        },
      )
      assert.equal(upload.status, 200)
      const preview = await fetch(url + 'fs/read/photo', {
        headers: {
          authorization,
          'x-opencode-directory': `${dir}/worker-home`,
          range: 'bytes=1-2',
        },
      })
      assert.equal(preview.status, 206)
      assert.deepEqual(Buffer.from(await preview.arrayBuffer()), bytes.subarray(1, 3))
      const run = await call('shell', { command: 'echo "$TEST_WORKER_SHELL"; sleep 5' })
      const query = new URLSearchParams({ 'location[directory]': `${dir}/repo/` })
      assert((await call(`shell?${query}`)).some((item) => item.id === run.id))
      assert.equal(
        (await fetch(url + `shell/${run.id}`, { method: 'DELETE', headers: { authorization } }))
          .status,
        204,
      )
    }
    const session = restart ? (await call('session', { parentID: id })).id : id
    if (restart)
      assert.equal(
        (await call(`session/${id}/context`)).at(-1).output.output.trim(),
        `${dir}/repo\nisolated\nloaded`,
      )
    await call(
      `session/${session}/shell`,
      { command: 'pwd; test -z "$PASSWORD_FILE" && echo isolated; echo "$TEST_WORKER_SHELL"' },
      204,
    )
    const result = (await call(`session/${session}/context`)).at(-1).output.output.trim()
    assert.equal(result, `${dir}/repo\nisolated\nloaded`)
  } finally {
    child.kill('SIGINT')
    await exited
  }
}
console.log('PASS auth, pairing, policy, remote sessions, restart and child workspace')
