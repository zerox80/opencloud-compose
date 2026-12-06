// Chat bridge: connects the Chat app of OpenCloud Web to its Matrix server (Synapse).
//
// OpenCloud Web sends the access token of the signed-in user. The bridge asks OpenCloud who that
// is, makes sure the user has a chat account and answers with what the app needs to sign in at the
// Matrix server without asking the user anything:
//
// - a login token that is valid for two minutes
// - the key that protects the user's encrypted chats. It is derived from CHAT_SECRET, so the app
//   never has to show a "recovery key" prompt: every browser of the user gets the same key here.
//
// It works with the built-in IDP of OpenCloud and with Keycloak, because OpenCloud checks the token.
//
// The chat has its own domain, and all of it is served here: requests to /_chat are answered by the
// bridge, the Matrix requests of the app are passed on to the Matrix server. So one domain and one
// port are enough, and the Matrix server needs no address of its own.
//
// The Matrix server is the one of chat/matrix-server.yml, or an existing Synapse (SYNAPSE_URL). An
// existing one needs a few settings; "node bridge.mjs --matrix-config" prints them.
import { createHmac, createHash, randomBytes } from 'node:crypto'
import { createServer, request as httpRequest } from 'node:http'
import { request as httpsRequest } from 'node:https'

const required = (name) => {
  const value = process.env[name]
  if (!value) {
    console.error(`${name} is not set`)
    process.exit(1)
  }
  return value
}

const PORT = Number(process.env.PORT || 8080)
const OC_URL = (process.env.OC_INTERNAL_URL || 'http://opencloud:9200').replace(/\/$/, '')
const SYNAPSE_URL = (process.env.SYNAPSE_URL || 'http://chat-synapse:8008').replace(/\/$/, '')
const SECRET = required('CHAT_SECRET')
if (SECRET.length < 32) {
  console.error('CHAT_SECRET must have at least 32 characters')
  process.exit(1)
}

// the same derivation as in config/chat/synapse-start.py
const derived = (purpose) => createHmac('sha256', SECRET).update(purpose).digest('hex')
const JWT_SECRET = derived('jwt')
// an existing Matrix server has a registration secret of its own
const REGISTRATION_SECRET = process.env.CHAT_MATRIX_REGISTRATION_SECRET || derived('registration')
const RECOVERY_SECRET = derived('recovery')
const PASSWORD_SECRET = derived('password')
const JWT_NAME = 'opencloud-chat'
// the account the bridge manages the server with
const BRIDGE_USER = 'opencloud-chat'

// What an existing Synapse needs in its homeserver.yaml to work with this bridge.
if (process.argv.includes('--matrix-config')) {
  console.log(`# Sign-in of OpenCloud users through the chat bridge of OpenCloud
jwt_config:
  enabled: true
  secret: "${JWT_SECRET}"
  algorithm: "HS256"
  issuer: "${JWT_NAME}"
  audiences: ["${JWT_NAME}"]
# The Chat app signs in whenever it is opened, and all users come from the address of the bridge.
rc_login:
  address: { per_second: 20, burst_count: 200 }
  account: { per_second: 20, burst_count: 200 }
# Optional: keeps the keys of new messages for users whose browsers are all closed.
experimental_features:
  msc3814_enabled: true`)
  process.exit(0)
}

const PUBLIC_URL = required('CHAT_PUBLIC_URL').replace(/\/$/, '')
// OpenCloud Web, the only page that may call the bridge from a browser
const OC_PUBLIC_URL = required('OC_PUBLIC_URL').replace(/\/$/, '')
// The name of the Matrix server, the part after the colon in @user:example.com. The bridge learns
// it when it signs in.
let serverName = ''

class HttpError extends Error {
  constructor(status, message) {
    super(message)
    this.status = status
  }
}

const base64url = (value) => Buffer.from(value).toString('base64url')

function loginToken(localpart) {
  const now = Math.floor(Date.now() / 1000)
  const head = base64url(JSON.stringify({ alg: 'HS256', typ: 'JWT' }))
  const body = base64url(JSON.stringify({ sub: localpart, iss: JWT_NAME, aud: JWT_NAME, iat: now, exp: now + 120 }))
  const signature = createHmac('sha256', JWT_SECRET).update(`${head}.${body}`).digest('base64url')
  return `${head}.${body}.${signature}`
}

// The Matrix name of an OpenCloud user is built from the id of the user, which never changes, and
// not from the user name, which somebody else may get later.
function localpart(openCloudId) {
  const name = String(openCloudId)
    .toLowerCase()
    .replace(/[^a-z0-9._\-]/g, (c) => [...Buffer.from(c)].map((b) => '=' + b.toString(16).padStart(2, '0')).join(''))
  if (!name || name === BRIDGE_USER || name.startsWith('_')) {
    throw new HttpError(400, 'this user cannot use the chat')
  }
  return name
}
const matrixId = (openCloudId) => `@${localpart(openCloudId)}:${serverName}`

// --- OpenCloud -----------------------------------------------------------------------------------

async function openCloud(token, path) {
  const res = await fetch(`${OC_URL}${path}`, { headers: { authorization: `Bearer ${token}` } })
  if (res.status === 401 || res.status === 403) throw new HttpError(401, 'not signed in')
  if (res.status === 404) return null
  if (!res.ok) throw new HttpError(502, `OpenCloud answered ${res.status}`)
  return res.json()
}

const person = (user) => ({ id: user.id, name: user.displayName || user.onPremisesSamAccountName || user.id })

// who a token belongs to, remembered for a minute
const callers = new Map()
async function caller(req) {
  const token = /^Bearer (.+)$/i.exec(req.headers.authorization || '')?.[1]
  if (!token) throw new HttpError(401, 'not signed in')
  const key = createHash('sha256').update(token).digest('hex')
  const hit = callers.get(key)
  if (hit && hit.until > Date.now()) return { token, ...hit.user }
  const me = await openCloud(token, '/graph/v1.0/me')
  if (!me?.id) throw new HttpError(401, 'not signed in')
  const user = person(me)
  callers.set(key, { user, until: Date.now() + 60_000 })
  if (callers.size > 5000) for (const [k, v] of callers) if (v.until < Date.now()) callers.delete(k)
  return { token, ...user }
}

// --- Synapse -------------------------------------------------------------------------------------

// the bridge signs in once; everybody who needs the Matrix server waits for that
let login
const signedIn = () =>
  (login ??= bridgeLogin().catch((error) => {
    login = undefined
    throw error
  }))

async function synapse(method, path, body, { retry = true, missingIsFine = false } = {}) {
  const token = await signedIn()
  const res = await fetch(`${SYNAPSE_URL}${path}`, {
    method,
    headers: { authorization: `Bearer ${token}`, 'content-type': 'application/json' },
    body: body === undefined ? undefined : JSON.stringify(body)
  })
  if (res.status === 401 && retry) {
    login = undefined
    return synapse(method, path, body, { retry: false, missingIsFine })
  }
  const data = await res.json().catch(() => ({}))
  if (res.status === 404 && missingIsFine) return null
  if (!res.ok) throw new HttpError(502, `chat server answered ${res.status} ${data.errcode || ''} for ${method} ${path}`)
  return data
}

// Creates the account of the bridge when the server is new, otherwise signs in to it.
async function bridgeLogin() {
  const json = { 'content-type': 'application/json' }
  const register = `${SYNAPSE_URL}/_synapse/admin/v1/register`
  const { nonce } = await fetch(register).then(
    (res) => res.json(),
    () => {
      throw new HttpError(502, `the Matrix server cannot be reached at ${SYNAPSE_URL}`)
    }
  )
  const password = randomBytes(32).toString('hex')
  const mac = createHmac('sha1', REGISTRATION_SECRET).update(`${nonce}\0${BRIDGE_USER}\0${password}\0admin`).digest('hex')
  let res = await fetch(register, {
    method: 'POST',
    headers: json,
    body: JSON.stringify({ nonce, username: BRIDGE_USER, password, admin: true, mac })
  })
  if (!res.ok) {
    // Only an account that exists already is a reason to sign in instead. With a wrong secret,
    // signing in would create the account without the right to manage the server.
    const { errcode, error } = await res.json().catch(() => ({}))
    if (errcode !== 'M_USER_IN_USE') {
      throw new HttpError(502, `the Matrix server refused the registration secret of the bridge (${res.status} ${error || ''})`)
    }
    res = await fetch(`${SYNAPSE_URL}/_matrix/client/v3/login`, {
      method: 'POST',
      headers: json,
      body: JSON.stringify({
        type: 'org.matrix.login.jwt',
        token: loginToken(BRIDGE_USER),
        device_id: 'BRIDGE',
        initial_device_display_name: 'OpenCloud chat bridge'
      })
    })
  }
  if (!res.ok) throw new HttpError(502, `cannot sign in at the Matrix server (${res.status}): is jwt_config set there?`)
  const { access_token: token, user_id: userId } = await res.json()
  serverName = userId.slice(userId.indexOf(':') + 1)
  // the bridge sets up many accounts and rooms at once
  await fetch(`${SYNAPSE_URL}/_synapse/admin/v1/users/${encodeURIComponent(userId)}/override_ratelimit`, {
    method: 'POST',
    headers: { ...json, authorization: `Bearer ${token}` },
    body: JSON.stringify({ messages_per_second: 0, burst_count: 0 })
  })
  return token
}

// Every chat account has a password that nobody knows or types: it is derived from CHAT_SECRET. The
// Matrix server asks for it in one case only, when an account has to replace its keys (see
// reset-keys below), and then the bridge hands it to the Chat app of that user.
const accountPassword = (userId) => createHmac('sha256', PASSWORD_SECRET).update(userId).digest('hex')

// Makes sure the OpenCloud user has a chat account that carries the name from OpenCloud.
const accounts = new Map()
async function account(user) {
  await signedIn()
  const userId = matrixId(user.id)
  if (accounts.get(userId) !== user.name) {
    const path = `/_synapse/admin/v2/users/${encodeURIComponent(userId)}`
    const existing = await synapse('GET', path, undefined, { missingIsFine: true })
    if (!existing) {
      await synapse('PUT', path, { displayname: user.name, password: accountPassword(userId) })
    } else if (existing.displayname !== user.name) {
      await synapse('PUT', path, { displayname: user.name })
    }
    accounts.set(userId, user.name)
  }
  return userId
}

// --- HTTP ----------------------------------------------------------------------------------------

async function body(req) {
  let text = ''
  for await (const chunk of req) {
    text += chunk
    if (text.length > 100_000) throw new HttpError(413, 'too large')
  }
  try {
    return text ? JSON.parse(text) : {}
  } catch {
    throw new HttpError(400, 'not JSON')
  }
}

const routes = {
  // signs the caller in
  'POST /_chat/session': async (req) => {
    const me = await caller(req)
    const userId = await account(me)
    return {
      homeserver: PUBLIC_URL,
      userId,
      name: me.name,
      loginToken: loginToken(localpart(me.id)),
      // 32 bytes, the same for every browser of this user
      recoveryKey: createHmac('sha256', RECOVERY_SECRET).update(userId).digest('base64')
    }
  },

  // Gives the chat accounts of OpenCloud users, creating the ones that are missing, so that a chat
  // can be started with people who have not opened the Chat app yet.
  'POST /_chat/users': async (req) => {
    const me = await caller(req)
    const { ids } = await body(req)
    if (!Array.isArray(ids) || ids.length > 100 || ids.some((id) => typeof id !== 'string')) {
      throw new HttpError(400, 'ids must be a list of up to 100 user ids')
    }
    const users = []
    for (const id of new Set(ids)) {
      // read with the token of the caller: only users the caller may see in OpenCloud
      const user = await openCloud(me.token, `/graph/v1.0/users/${encodeURIComponent(id)}`)
      if (!user?.id) continue
      users.push({ ...person(user), userId: await account(person(user)) })
    }
    return { users }
  },

  // Lets the caller replace the keys of their account. The Chat app asks for it when the existing
  // keys cannot be opened, for example after a first start that was interrupted. The Matrix server
  // wants the password of the account for that, which no user has: the app gets it here.
  'POST /_chat/reset-keys': async (req) => {
    const me = await caller(req)
    const userId = await account(me)
    const path = `/_synapse/admin/v2/users/${encodeURIComponent(userId)}`
    const password = accountPassword(userId)
    // An account from before the bridge set passwords gets it now. The Matrix server of
    // chat/matrix-server.yml refuses that, there every account has it from the start.
    await synapse('PUT', path, { password, logout_devices: false }).catch(() => {})
    // a Matrix server with the Matrix Authentication Service asks for this instead of a password
    await synapse('POST', `/_synapse/admin/v1/users/${encodeURIComponent(userId)}/_allow_cross_signing_replacement_without_uia`, {}, {
      missingIsFine: true
    }).catch(() => {})
    return { ok: true, password }
  }
}

const cors = {
  'access-control-allow-origin': OC_PUBLIC_URL,
  'access-control-allow-headers': 'authorization, content-type',
  'access-control-allow-methods': 'POST, OPTIONS',
  'access-control-max-age': '86400',
  vary: 'origin'
}

// Tells whether the Matrix server is ready for the chat, for chat/install.sh and for finding
// mistakes in the settings of an existing server. The answer is kept for some seconds.
let checked = { until: 0 }
async function check() {
  if (checked.until > Date.now()) return checked.result
  const result = { ok: false, server: '', problem: '' }
  try {
    await signedIn()
    result.server = serverName
    const flows = await (await fetch(`${SYNAPSE_URL}/_matrix/client/v3/login`)).json()
    if (!flows.flows?.some((flow) => flow.type === 'org.matrix.login.jwt')) {
      result.problem = 'The Matrix server does not accept the sign-in of the bridge: jwt_config is missing in its settings.'
    } else {
      await synapse('GET', '/_synapse/admin/v1/server_version')
      result.ok = true
    }
  } catch (error) {
    result.problem =
      error instanceof HttpError && /_synapse\/admin/.test(error.message)
        ? 'The bridge may not manage the Matrix server: can it reach /_synapse/admin there, and is its account opencloud-chat a server admin?'
        : error instanceof HttpError
          ? error.message
          : `the Matrix server cannot be reached at ${SYNAPSE_URL}`
  }
  checked = { until: Date.now() + (result.ok ? 10_000 : 3_000), result }
  return result
}

// Passes a request of the app on to the Matrix server and streams the answer back.
const synapseUrl = new URL(SYNAPSE_URL)
const synapseRequest = synapseUrl.protocol === 'https:' ? httpsRequest : httpRequest
function forward(req, res) {
  const headers = { ...req.headers, host: synapseUrl.host }
  headers['x-forwarded-for'] = [req.headers['x-forwarded-for'], req.socket.remoteAddress].filter(Boolean).join(', ')
  const upstream = synapseRequest(
    {
      protocol: synapseUrl.protocol,
      hostname: synapseUrl.hostname,
      port: synapseUrl.port || (synapseUrl.protocol === 'https:' ? 443 : 80),
      method: req.method,
      path: synapseUrl.pathname.replace(/\/$/, '') + req.url,
      headers
    },
    (answer) => {
      // an existing server may offer HTTP/3 under its own address, which is not this one
      delete answer.headers['alt-svc']
      res.writeHead(answer.statusCode, answer.headers)
      answer.pipe(res)
    }
  )
  upstream.on('error', () => {
    if (res.headersSent) return res.destroy()
    res.writeHead(502, { 'content-type': 'application/json' })
    res.end(JSON.stringify({ errcode: 'M_UNKNOWN', error: 'The chat server cannot be reached' }))
  })
  res.on('close', () => upstream.destroy())
  req.pipe(upstream)
}

createServer(async (req, res) => {
  const send = (status, data) => {
    res.writeHead(status, { 'content-type': 'application/json', 'cache-control': 'no-store', ...cors })
    res.end(JSON.stringify(data))
  }
  const path = new URL(req.url, 'http://bridge').pathname
  // what the app asks the Matrix server: nothing else of that server is reachable through the bridge
  if (path.startsWith('/_matrix/client/') || path.startsWith('/_matrix/media/')) return forward(req, res)
  if (path === '/_chat/healthz') return send(200, { ok: true })
  if (path === '/_chat/check' && req.method === 'GET') return send(200, await check())
  if (req.method === 'OPTIONS') {
    res.writeHead(204, cors)
    return res.end()
  }
  const route = routes[`${req.method} ${path}`]
  if (!route) return send(404, { error: 'not found' })
  try {
    send(200, await route(req))
  } catch (error) {
    if (!(error instanceof HttpError)) console.error(`${req.method} ${path}:`, error)
    else if (error.status >= 500) console.error(`${req.method} ${path}: ${error.message}`)
    send(error.status || 500, { error: error instanceof HttpError ? error.message : 'internal error' })
  }
}).listen(PORT, () => console.log(`chat bridge listening on ${PORT}`))

// stop at once when the container is stopped
for (const signal of ['SIGTERM', 'SIGINT']) process.on(signal, () => process.exit(0))
