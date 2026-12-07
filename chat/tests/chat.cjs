// Browser test of the Chat app in OpenCloud Web, against an OpenCloud on *.opencloud.test (see
// e2e.sh): two demo users sign in, each in a new browser, and write to each other in a private
// chat, which is encrypted. With EARLIER, they have that chat already and both must be
// able to read the message EARLIER in it.
// OC_URL, SHOTS (screenshot folder), MESSAGE, EARLIER and PLAYWRIGHT_MODULE override the defaults.
const { chromium } = require(process.env.PLAYWRIGHT_MODULE || 'playwright')

const BASE = process.env.OC_URL || 'https://cloud.opencloud.test'
const SHOTS = process.env.SHOTS || 'shots'
const MESSAGE = process.env.MESSAGE || `Hello Mary ${Date.now().toString(36)}`
const EARLIER = process.env.EARLIER || ''
const ANSWER = `Got it: ${MESSAGE}`
// the screenshots of a second run do not replace those of the first
const RUN = EARLIER ? 'after' : 'first'
require('fs').mkdirSync(SHOTS, { recursive: true })

const ok = (step, detail = '') => console.log('PASS', step, detail)
const shot = (page, name) => page.screenshot({ path: `${SHOTS}/${RUN}-${name}.png` }).catch(() => {})
// the message with exactly this text: the answer repeats the text of the message it answers
const message = (page, text) =>
  page.getByTestId('chat-message').filter({ has: page.getByText(text, { exact: true }) })

// a new browser profile, signed in to OpenCloud, with the Chat app open
async function open(browser, user) {
  const context = await browser.newContext({ ignoreHTTPSErrors: true, viewport: { width: 1440, height: 900 } })
  const page = await context.newPage()
  page.problems = []
  page.on('console', (m) => m.type() === 'error' && page.problems.push(m.text().slice(0, 300)))
  page.on('pageerror', (e) => page.problems.push(`[pageerror] ${e.message}`.slice(0, 300)))
  await page.goto(BASE)
  const form = page.locator('#username, #oc-login-username, input[name=username]')
  const button = page.getByRole('button', { name: /^Log ?in$/i })
  await form.or(button).first().waitFor({ timeout: 60000 })
  if (!(await form.isVisible())) await button.click()
  await form.fill(user)
  await page.locator('#password, input[type=password]').fill('demo')
  await page.keyboard.press('Enter')
  await page.waitForURL(/\/files\//, { timeout: 60000 })
  await page.goto(`${BASE}/chat`)
  // the first time, the account of the user is made on the Matrix server
  await page.getByTestId('chat-new').waitFor({ timeout: 120000 })
  return page
}

;(async () => {
  const browser = await chromium.launch({ args: ['--host-resolver-rules=MAP *.opencloud.test 127.0.0.1'] })
  const pages = {}
  try {
    pages.alan = await open(browser, 'alan')
    pages.mary = await open(browser, 'mary')
    const { alan, mary } = pages
    ok('two users signed in and opened the chat')

    // the same steps open the chat that the two have already
    await alan.getByTestId('chat-new').click()
    await alan.locator('#chat-new-search').fill('mary')
    await alan.getByTestId('chat-new-results').getByRole('button', { name: /Mary Kenneth Keller/ }).click()
    await alan.getByRole('button', { name: 'Start chat' }).click()
    await alan.getByTestId('chat-title').filter({ hasText: 'Mary Kenneth Keller' }).waitFor({ timeout: 30000 })
    // the update test also runs against the version before, which called it end-to-end encrypted
    await alan.getByText(/^(End-to-end encrypted|Encrypted)$/).waitFor({ timeout: 30000 })
    ok('private chat is open and marked as encrypted')

    if (EARLIER) {
      await message(alan, EARLIER).waitFor({ timeout: 90000 })
      ok('the writer reads the earlier message in a new browser')
    }

    await alan.getByTestId('chat-input').fill(MESSAGE)
    await alan.getByTestId('chat-send').click()
    await message(alan, MESSAGE).waitFor({ timeout: 30000 })
    ok('message sent')

    // the other user gets the chat without doing anything
    const row = mary.getByRole('button', { name: /Alan Turing/ }).first()
    await row.waitFor({ timeout: 60000 })
    await row.click()
    await message(mary, MESSAGE).waitFor({ timeout: 60000 })
    ok('the other user reads the message')
    if (EARLIER) {
      await message(mary, EARLIER).waitFor({ timeout: 90000 })
      ok('the other user reads the earlier message in a new browser')
    }

    await mary.getByTestId('chat-input').fill(ANSWER)
    await mary.keyboard.press('Enter')
    await message(alan, ANSWER).waitFor({ timeout: 60000 })
    ok('the answer arrives')

    // nobody is asked for a key or to verify a device
    for (const [name, page] of Object.entries(pages)) {
      const dialogs = await page.locator('[role=dialog], .oc-modal').count()
      if (dialogs) throw new Error(`${name} has ${dialogs} dialog(s) open`)
    }
    ok('no dialog is open')
    for (const [name, page] of Object.entries(pages)) await shot(page, name)
  } catch (e) {
    console.log('FAIL', String(e.message || e).split('\n').slice(0, 14).join('\n    '))
    for (const [name, page] of Object.entries(pages)) {
      await shot(page, `${name}-failed`)
      console.log(`console errors of ${name}:`, page.problems.length)
      page.problems.slice(-10).forEach((line) => console.log('   ', line))
    }
    process.exitCode = 1
  } finally {
    await browser.close()
  }
})()
