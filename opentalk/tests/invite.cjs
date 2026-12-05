// Browser test of invitations: admin invites mary, who has never used OpenTalk, found through
// OpenCloud; mary sees the meeting in her dashboard and joins it. Needs the demo users
// (DEMO_USERS=true). Same environment variables as meetings.cjs.
const { chromium } = require(process.env.PLAYWRIGHT_MODULE || 'playwright')
const BASE = process.env.OC_URL || 'https://cloud.opencloud.test'
const SHOTS = process.env.SHOTS || 'shots'
require('fs').mkdirSync(SHOTS, { recursive: true })
const ADMIN_PASSWORD = process.env.ADMIN_PASSWORD || 'admin'
const results = []
function ok(s, d = '') { results.push(['PASS', s]); console.log('PASS', s, d) }
function bad(s, d = '') { results.push(['FAIL', s]); console.log('FAIL', s, d) }
async function step(name, fn) { try { await fn() } catch (e) { bad(name, String(e.message || e).split('\n').slice(0, 8).join('\n    ')) } }
const router = (page, path) => page.evaluate((p) => document.querySelector('#opencloud').__vue_app__.config.globalProperties.$router.push(p), path)
async function newUser(browser) {
  const context = await browser.newContext({ ignoreHTTPSErrors: true, viewport: { width: 1440, height: 900 }, locale: 'en-US' })
  await context.grantPermissions(['camera', 'microphone'])
  return context.newPage()
}
async function login(page, user, password) {
  await page.goto(BASE)
  const form = page.locator('#username, #oc-login-username, input[name=username]')
  const button = page.getByRole('button', { name: /^Log ?in$/i })
  await form.or(button).first().waitFor({ timeout: 30000 })
  if (!(await form.isVisible())) await button.click()
  await form.fill(user)
  await page.locator('#password, input[type=password]').fill(password)
  await page.keyboard.press('Enter')
  await page.waitForURL(/\/files\//, { timeout: 60000 })
  await page.locator('#opentalk-topbar-button').waitFor({ timeout: 30000 })
}
async function join(page) {
  const frame = await (await page.locator('#opentalk-call-window iframe').elementHandle({ timeout: 20000 })).contentFrame()
  await frame.waitForURL(/talk\.opencloud\.test(:\d+)?\/room\//, { timeout: 45000 })
  const guest = await frame.getByText(/Already have an account/i).count()
  await frame.getByRole('button', { name: /^(join|enter)/i }).first().click({ timeout: 30000 })
  await frame.getByRole('button', { name: /leave|hang ?up|end call/i }).first().waitFor({ timeout: 30000 })
  return { frame, guest }
}
;(async () => {
  const browser = await chromium.launch({ args: ['--host-resolver-rules=MAP *.opencloud.test 127.0.0.1', '--use-fake-ui-for-media-stream', '--use-fake-device-for-media-stream'] })
  const admin = await newUser(browser)
  const mary = await newUser(browser)
  let room, adminFrame
  const title = `Built-in IDP ${Date.now() % 100000}`
  await step('admin starts a meeting', async () => {
    await login(admin, 'admin', ADMIN_PASSWORD)
    await admin.locator('#opentalk-topbar-button').click()
    await admin.getByLabel('Start a meeting now').fill(title)
    await admin.getByRole('button', { name: 'Start meeting' }).click()
    await admin.waitForURL(/\/opentalk\/room\//, { timeout: 30000 })
    room = admin.url().split('/opentalk/room/')[1].split(/[?#/]/)[0]
    ;({ frame: adminFrame } = await join(admin))
    ok('admin is in the meeting', room)
  })
  await step('admin finds mary through OpenCloud and invites her', async () => {
    await admin.locator('#opentalk-invite-toggle').click()
    await admin.locator('#opentalk-invite-drop input').first().fill('mary')
    const item = admin.locator('#opentalk-invite-drop [role=listitem]').filter({ hasText: /mary/i }).first()
    await item.waitFor({ timeout: 10000 })
    ok('mary is found although she never used OpenTalk', (await item.innerText()).replace(/\s+/g, ' '))
    await item.getByRole('button', { name: 'Invite' }).click()
    await admin.getByText(/was invited/).first().waitFor({ timeout: 10000 })
    ok('invited')
    await admin.screenshot({ path: `${SHOTS}/bi-01-invite.png` })
    await admin.keyboard.press('Escape')
  })
  await step('mary sees the meeting in her dashboard', async () => {
    await login(mary, 'mary', 'demo')
    await mary.locator('#opentalk-topbar-button').click()
    await mary.getByText('Your meetings').waitFor({ timeout: 20000 })
    await mary.getByText(title).first().waitFor({ timeout: 20000 })
    ok('the invitation became mary\'s on her first sign-in')
    await mary.screenshot({ path: `${SHOTS}/bi-02-mary-dashboard.png` })
  })
  await step('mary joins, both are in the call', async () => {
    await router(mary, `/opentalk/room/${room}`)
    const { frame, guest } = await join(mary)
    guest ? bad('mary signed in automatically', 'guest lobby') : ok('mary signed in automatically')
    await mary.waitForTimeout(6000)
    const names = await frame.evaluate(() => document.body.innerText)
    ;/admin/i.test(names) ? ok('mary sees admin in the call') : bad('mary sees admin in the call')
    const back = await adminFrame.evaluate(() => document.body.innerText)
    ;/mary/i.test(back) ? ok('admin sees mary in the call') : bad('admin sees mary in the call')
    await mary.screenshot({ path: `${SHOTS}/bi-03-mary-call.png` })
  })
  await browser.close()
  const fails = results.filter((r) => r[0] === 'FAIL').length
  console.log(`\n${results.length - fails} passed, ${fails} failed`)
  process.exit(fails ? 1 : 0)
})().catch((e) => { console.error(e); process.exit(1) })
