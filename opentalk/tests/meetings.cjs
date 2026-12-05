// Browser test of OpenTalk in OpenCloud Web, against an OpenCloud on *.opencloud.test (see
// .github/workflows/opentalk-e2e.yml): the Meetings app, a call that keeps running in the files,
// meetings about a folder (needs the folder "Project Alpha" of admin), leaving and hanging up.
// OC_URL, ADMIN_PASSWORD, SHOTS (screenshot folder) and PLAYWRIGHT_MODULE override the defaults.
const { chromium } = require(process.env.PLAYWRIGHT_MODULE || 'playwright')

const BASE = process.env.OC_URL || 'https://cloud.opencloud.test'
const SHOTS = process.env.SHOTS || 'shots'
require('fs').mkdirSync(SHOTS, { recursive: true })
const ADMIN_PASSWORD = process.env.ADMIN_PASSWORD || 'admin'
const FOLDER = process.env.FOLDER || 'Project Alpha'
const results = []
const errors = []
const failed = []

const t0 = () => Date.now()
function ok(step, detail = '') { results.push(['PASS', step, detail]); console.log('PASS', step, detail) }
function bad(step, detail = '') { results.push(['FAIL', step, detail]); console.log('FAIL', step, detail) }
async function shot(page, name) { await page.screenshot({ path: `${SHOTS}/${name}.png` }) }
async function step(name, fn) {
  try { await fn() } catch (e) {
    const lines = String(e.message || e).split('\n')
    bad(name, lines.slice(0, 14).join('\n    '))
  }
}
const router = (page, path) =>
  page.evaluate((p) => document.querySelector('#opencloud').__vue_app__.config.globalProperties.$router.push(p), path)

;(async () => {
  const browser = await chromium.launch({
    args: [
      '--host-resolver-rules=MAP *.opencloud.test 127.0.0.1',
      '--use-fake-ui-for-media-stream',
      '--use-fake-device-for-media-stream'
    ]
  })
  const context = await browser.newContext({ ignoreHTTPSErrors: true, viewport: { width: 1440, height: 900 } })
  await context.grantPermissions(['camera', 'microphone', 'clipboard-read', 'clipboard-write'])
  const page = await context.newPage()
  page.on('console', (m) => m.type() === 'error' && errors.push(`[${new URL(m.location().url || BASE).host}] ${m.text()}`.slice(0, 300)))
  page.on('pageerror', (e) => errors.push(`[pageerror] ${e.message}`.slice(0, 300)))
  page.on('response', (r) => r.status() >= 400 && failed.push(`${r.status()} ${r.request().method()} ${r.url()}`.slice(0, 200)))

  await step('login', async () => {
    const s = t0()
    await page.goto(BASE)
    const form = page.locator('#username, #oc-login-username, input[name=username]')
    const button = page.getByRole('button', { name: /^Log ?in$/i })
    await form.or(button).first().waitFor({ timeout: 30000 })
    if (!(await form.isVisible())) await button.click()
    await page.locator('#username, #oc-login-username, input[name=username]').fill('admin')
    await page.locator('#password, input[type=password]').fill(ADMIN_PASSWORD)
    await page.keyboard.press('Enter')
    await page.waitForURL(/\/files\//, { timeout: 60000 })
    await page.locator('#opentalk-topbar-button').waitFor({ timeout: 30000 })
    ok('login and files view with meetings button', `${Date.now() - s} ms`)
    await page.waitForTimeout(1500)
    await shot(page, '01-files')
  })

  await step('app switcher entry', async () => {
    await page.locator('#_appSwitcherButton').click({ timeout: 5000 })
    await page.locator('a[href="/opentalk"]').first().waitFor({ timeout: 5000 })
    await shot(page, '02-app-switcher')
    ok('app switcher lists Meetings')
    await page.keyboard.press('Escape')
  })

  await step('dashboard', async () => {
    const s = t0()
    await page.locator('#opentalk-topbar-button').click()
    await page.waitForURL(/\/opentalk\/?$/)
    await page.getByText('Your meetings').waitFor()
    await page.waitForTimeout(1500)
    ok('dashboard from the top bar button', `${Date.now() - s} ms`)
    await shot(page, '03-dashboard')
  })

  let frame
  await step('start meeting', async () => {
    await page.getByLabel('Start a meeting now').fill('Playwright meeting')
    const s = t0()
    await page.getByRole('button', { name: 'Start meeting' }).click()
    await page.waitForURL(/\/opentalk\/room\//, { timeout: 30000 })
    ok('start meeting opens the room', `${Date.now() - s} ms`)
    const handle = await page.locator('#opentalk-call-window iframe').elementHandle({ timeout: 10000 })
    frame = await handle.contentFrame()
    await frame.waitForLoadState('load', { timeout: 30000 })
    // the meeting app signs the OpenCloud user in inside the frame and shows its lobby
    await frame.waitForURL(/talk\.opencloud\.test(:\d+)?\/room\//, { timeout: 45000 })
    await frame.getByText(/hello to yourself|Hallo/i).first().waitFor({ timeout: 30000 })
    ok('meeting frame shows the lobby', `${Date.now() - s} ms`)
    await frame.evaluate(() => { window.__otMarker = 'kept' })
    await frame.waitForTimeout(1500)
    const guest = await frame.getByText(/Already have an account/i).count()
    guest ? bad('frame signed in as the OpenCloud user', 'guest lobby shown') : ok('frame signed in as the OpenCloud user')
    await shot(page, '04-room-lobby')
  })

  await step('join in frame', async () => {
    const join = frame.getByRole('button', { name: /join|enter|beitreten|teilnehmen/i }).first()
    await join.click({ timeout: 15000 })
    await frame.waitForTimeout(8000)
    await shot(page, '05-room-joined')
    ok('joined the meeting in the frame')
  })

  await step('invite search', async () => {
    await page.locator('#opentalk-invite-toggle').click()
    const input = page.locator('#opentalk-invite-drop input').first()
    await input.fill('adm')
    const s = t0()
    await page.locator('#opentalk-invite-drop').getByText(/admin/i).first().waitFor({ timeout: 10000 })
    ok('invite search finds admin', `${Date.now() - s} ms after typing (300 ms debounce)`)
    await input.fill('opentalk')
    await page.waitForTimeout(1500)
    const leaked = await page.locator('#opentalk-invite-drop').getByText('OpenTalk Meetings').count()
    leaked ? bad('technical user hidden from invites') : ok('technical user hidden from invites')
    await input.fill('adm')
    await page.waitForTimeout(1200)
    await shot(page, '06-invite')
    await page.keyboard.press('Escape')
  })

  await step('call keeps running in files', async () => {
    await router(page, '/files/spaces/personal')
    await page.waitForURL(/\/files\/spaces\//)
    await page.getByText(FOLDER).first().waitFor({ timeout: 15000 })
    const win = page.locator('#opentalk-call-window')
    await win.waitFor()
    const box = await win.boundingBox()
    const marker = await frame.evaluate(() => window.__otMarker).catch(() => 'frame gone')
    marker === 'kept'
      ? ok('call floats over files without reloading', `${Math.round(box.width)}x${Math.round(box.height)} at ${Math.round(box.x)},${Math.round(box.y)}`)
      : bad('call floats over files without reloading', `marker: ${marker}`)
    await page.waitForTimeout(1000)
    await shot(page, '07-files-floating-call')
    await win.getByRole('button', { name: 'Minimize' }).click()
    await page.waitForTimeout(400)
    const small = await win.boundingBox()
    const still = await frame.evaluate(() => window.__otMarker).catch(() => 'frame gone')
    small.height < 60 && still === 'kept'
      ? ok('minimize keeps the call', `${Math.round(small.height)} px high`)
      : bad('minimize keeps the call', `height ${small.height}, marker ${still}`)
    await shot(page, '07b-minimized')
    await win.getByRole('button', { name: 'Show the meeting' }).click()
  })

  await step('context menu', async () => {
    await page.getByText(FOLDER).first().click({ button: 'right' })
    const item = page.getByRole('menuitem', { name: /Start meeting/ }).or(page.locator('.oc-files-actions-opentalk-start-meeting-trigger'))
    await item.first().waitFor({ timeout: 5000 })
    await shot(page, '08-context-menu')
    ok('context menu has Start meeting')
    await page.keyboard.press('Escape')
  })

  await step('sidebar panel', async () => {
    await page.getByText(FOLDER).first().click({ button: 'right' })
    await page.getByRole('menuitem', { name: /Details/ }).first().click({ timeout: 5000 })
    await page.locator('#app-sidebar').waitFor()
    await page.locator('#app-sidebar').getByRole('button', { name: /Start a meeting about this/ }).waitFor({ timeout: 5000 })
    await shot(page, '09-sidebar-meetings')
    ok('sidebar has the Meetings panel')
  })

  await step('meeting about a folder', async () => {
    const s = t0()
    await page.getByRole('button', { name: /Start a meeting about this/ }).click()
    await page.waitForURL(/\/opentalk\/room\//, { timeout: 30000 })
    await page.getByText(FOLDER).first().waitFor({ timeout: 10000 })
    ok('meeting about the folder started', `${Date.now() - s} ms`)
    await page.getByRole('button', { name: /Meeting folder|Create meeting folder/ }).first().waitFor({ timeout: 15000 })
    ok('room shows the meeting folder button')
    await page.waitForTimeout(5000)
    await shot(page, '10-folder-meeting')
  })

  await step('leave', async () => {
    await page.getByRole('button', { name: /^Leave/ }).first().click()
    await page.waitForURL(/\/opentalk\/?$/)
    const left = await page.locator('#opentalk-call-window').count()
    left ? bad('leave closes the call') : ok('leave closes the call')
    await page.waitForTimeout(1500)
    await shot(page, '11-after-leave')
  })

  await step('hang up in the meeting', async () => {
    // the dashboard lists the meeting; join it again from its card
    await page.getByRole('button', { name: /^Join/ }).first().click()
    await page.waitForURL(/\/opentalk\/room\//)
    const handle = await page.locator('#opentalk-call-window iframe').elementHandle()
    const f = await handle.contentFrame()
    await f.getByRole('button', { name: /^(join|enter)/i }).first().click({ timeout: 30000 })
    await f.waitForTimeout(6000)
    await shot(page, '12-rejoined')
    await f.getByRole('button', { name: /leave|hang ?up|end call/i }).first().click({ timeout: 10000 })
    const s = t0()
    await page.locator('#opentalk-call-window').waitFor({ state: 'detached', timeout: 15000 })
    await page.waitForURL(/\/opentalk\/?$/, { timeout: 5000 })
    ok('hang up message received', `${Date.now() - s} ms after the click`)
    ok('hanging up in OpenTalk closes the call and shows the dashboard')
    await shot(page, '13-after-hangup')
  })

  await browser.close()
  console.log('\n=== console errors (%d) ===', errors.length)
  ;[...new Set(errors)].slice(0, 25).forEach((e) => console.log(e))
  console.log('\n=== HTTP >= 400 (%d) ===', failed.length)
  ;[...new Set(failed)].slice(0, 25).forEach((e) => console.log(e))
  const fails = results.filter((r) => r[0] === 'FAIL').length
  console.log(`\n${results.length - fails} passed, ${fails} failed`)
  process.exit(fails ? 1 : 0)
})().catch((e) => { console.error(e); process.exit(1) })
