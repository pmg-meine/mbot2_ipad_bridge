// Optional WebKit smoke test against the PR 84 export contract, without BLE.
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { webkit } = require('playwright')

async function run(browser) {
    const page = await browser.newPage()
    await page.route('https://toolbox.test/**', route => route.fulfill({
        contentType: 'text/html',
        body: '<div class="mbot-files"><button>main.py herunterladen</button></div>'
    }))
    await page.goto('https://toolbox.test/#/werkzeuge/mbot2-simulator')
    const source = '\ufeff# __BRIDGE_RUN__\r\nprint("💚")\n'
    await page.evaluate(source => {
        const original = HTMLAnchorElement.prototype.click
        document.querySelector('button').onclick = () => {
            const link = document.createElement('a')
            link.href = URL.createObjectURL(new Blob([source], {type:'text/x-python;charset=utf-8'}))
            link.download = 'main.py'
            link.click()
            setTimeout(() => URL.revokeObjectURL(link.href), 0)
        }
        window.restored = () => HTMLAnchorElement.prototype.click === original
        window.calls = []
        window.webkit = {messageHandlers: {mbot2: {postMessage({nonce, text}) {
            const call = JSON.parse(text)
            calls.push(call)
            const result = call.method === 'bridge.getStatus' ? {availability:'available'} : {}
            setTimeout(() => window.mbot2.deliver(nonce, JSON.stringify({id:call.id, result})), 0)
        }}}}
    }, source)
    const script = readFileSync(join(__dirname, '../../App/Toolbox.js'), 'utf8')
    await page.evaluate('(function(nonce) {' + script + '\n})("page-1")')
    await page.waitForFunction(() => calls.length === 2)
    const connect = nonce => page.evaluate(nonce => window.mbot2.deliver(nonce, JSON.stringify({
        method:'robot.connected', params:{robotId:'robot', connectionId:'link'}
    })), nonce)
    await connect('obsolete-page')
    assert.deepEqual(await page.evaluate(() => calls[0].params.versions), ['0.2.0'])
    assert.deepEqual(await page.evaluate(() => calls.map(c => c.method)), ['bridge.hello', 'bridge.getStatus'])
    await connect('page-1')
    await page.getByText('An Roboter senden').click()
    await page.waitForFunction(() => calls.some(c => c.method === 'program.upload'))
    assert.equal(await page.evaluate(() => calls.find(c => c.method === 'program.upload').params.source), source)
    assert.equal(await page.evaluate(() => restored()), true)
    await page.evaluate(() => window.mbot2.dispose())
    assert.equal(await page.getByText('An Roboter senden').count(), 0)
}

webkit.launch().then(async browser => {
    try { await run(browser) } finally { await browser.close() }
}).catch(error => { console.error(error); process.exitCode = 1 })
