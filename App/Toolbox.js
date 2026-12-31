// Executed in the trusted main frame with a native, per-document nonce.
window.mbot2?.dispose?.()
const host = document.createElement('div')
host.style.cssText = 'position:fixed;right:12px;bottom:12px;z-index:2147483646'
const root = host.attachShadow({mode: 'closed'})
root.innerHTML = `
<style>
details{font:16px system-ui;color:#17233a;background:white;border:2px solid #156058;border-radius:12px;max-width:min(360px,85vw);max-height:70vh;overflow:auto}
summary{background:#156058;color:white;cursor:pointer;padding:12px}
section{padding:10px} button{font:inherit;margin:3px;padding:10px;border:1px solid #156058;border-radius:8px;background:#edf7f6;color:#124942}
pre{white-space:pre-wrap;overflow:auto;max-height:20vh;overflow-wrap:anywhere} p{margin:8px}
</style>
<details><summary>Roboter verbinden</summary>
<section><button id="scan">Suchen</button><button id="stop">Suche beenden</button>
<div id="robots"></div><p id="status">Bluetooth wird geprüft …</p>
<button id="disconnect">Bluetooth trennen</button><button id="cancel">Upload abbrechen</button>
<p>Zum Hochladen im MicroPython-Editor „Datei“ öffnen und „An Roboter senden“ wählen.</p>
<pre></pre></section></details>`
const element = selector => root.querySelector(selector)
const status = message => { element('#status').textContent = message }
const pending = new Map()
const requests = window.webkit.messageHandlers.mbot2
let scan, connection, upload, exportButton, enabled = false

function request(method, params = {}) {
    const id = crypto.randomUUID()
    return new Promise((resolve, reject) => {
        const timer = setTimeout(() => {
            pending.delete(id)
            reject(new Error('Keine Antwort vom iPad. Status prüfen.'))
        }, 10000)
        pending.set(id, {resolve, reject, timer})
        requests.postMessage({nonce, text: JSON.stringify({jsonrpc:'2.0', id, method, params})})
    })
}

const report = error => status(error.message)
function deliver(key, text) {
    if (key !== nonce || !enabled) return
    const {id, result, error, method, params: p} = JSON.parse(text)
    if (id) {
        const call = pending.get(id)
        if (!call) return
        clearTimeout(call.timer)
        pending.delete(id)
        if (error) call.reject(new Error(error.message))
        else call.resolve(result)
        return
    }
    window.dispatchEvent(new CustomEvent('mbot2', {detail:{method, params:p}}))
    switch (method) {
        case 'robot.discovered':
        case 'robot.discoveryUpdated': {
            if (scan !== p.scanId) break
            const robot = p.robot
            let button = element('#r' + robot.robotId)
            if (!button) {
                button = document.createElement('button')
                button.id = 'r' + robot.robotId
                element('#robots').append(button)
                button.onclick = async () => {
                    try {
                        if (scan) await request('robot.scan.stop', {scanId:scan})
                        await request('robot.connect', {robotId:robot.robotId})
                    } catch (error) { report(error) }
                }
            }
            button.textContent = robot.name + ' · ' + robot.robotId.slice(-6)
            break
        }
        case 'robot.scan.completed': scan = null; status('Suche beendet'); break
        case 'robot.connecting': status('Verbinden …'); break
        case 'robot.connected':
            connection = p
            element('pre').textContent = ''
            request('console.subscribe', {robotId:p.robotId}).catch(report)
            status('Verbunden · ' + p.robotId.slice(-6))
            break
        case 'robot.connectionFailed': connection = null; status(p.error.message); break
        case 'robot.disconnected':
            if (!p.willReconnect) connection = null
            status(p.willReconnect ? 'Neustart …' : 'Getrennt')
            break
        case 'robot.reconnected': status('Wieder verbunden'); break
        case 'program.upload.progress': status(p.transferredBytes + ' / ' + p.totalBytes + ' Byte'); break
        case 'program.upload.status':
            status(p.error?.message || ({
                preparing:'Vorbereitung', transferring:'Übertragen …', finalizing:'Datei abschließen …',
                transferCompleted:'Datei übertragen', restarting:'Neustart …', reconnecting:'Wieder verbinden …',
                executionConfirmed:'Ausführung bestätigt', executionUnverified:'Übertragen. Ausführung unbestätigt.'
            })[p.state])
            if (p.error || p.state.startsWith('execution')) upload = null
            break
        case 'console.output': {
            const log = element('pre')
            log.textContent = (log.textContent + p.text).slice(-16000)
            log.scrollTop = log.scrollHeight
            break
        }
        case 'bridge.availabilityChanged': status(p.availability === 'available' ? 'Bereit' : 'Bluetooth prüfen'); break
    }
}
element('#scan').onclick = () => request('robot.scan.start').then(result => {
    scan = result.scanId
    element('#robots').replaceChildren()
    status('Roboter auswählen …')
}).catch(report)
element('#stop').onclick = () => scan && request('robot.scan.stop', {scanId:scan}).catch(report)
element('#disconnect').onclick = () => connection && request('robot.disconnect', connection).catch(report)
element('#cancel').onclick = () => upload && request('program.upload.cancel', {uploadId:upload}).catch(report)

// PR 84 exports the complete editor document synchronously as a Blob. Invoke
// that same export only on the extra button, leaving normal downloads alone.
async function sendExport(button) {
    if (!connection || upload) return status('Zuerst verbinden und laufende Übertragung abwarten.')
    const prototype = HTMLAnchorElement.prototype
    const click = prototype.click
    const create = URL.createObjectURL
    const exports = new Map()
    let file
    try {
        URL.createObjectURL = blob => {
            const url = create.call(URL, blob)
            exports.set(url, blob)
            return url
        }
        prototype.click = function () {
            if (this.download === 'main.py' && exports.has(this.href)) file = exports.get(this.href)
            else click.call(this)
        }
        button.click()
    } finally {
        prototype.click = click
        URL.createObjectURL = create
    }
    if (!(file instanceof Blob)) throw new Error('Export nicht verfügbar.')
    const source = new TextDecoder('utf-8', {fatal:true, ignoreBOM:true}).decode(await file.arrayBuffer())
    upload = crypto.randomUUID()
    try {
        await request('program.upload', {robotId:connection.robotId, uploadId:upload, name:'main.py', language:'micropython', source})
        status('Auf dem iPad bestätigen')
    } catch (error) { upload = null; report(error) }
}
const observer = new MutationObserver(() => {
    if (exportButton?.isConnected) return
    const button = [...document.querySelectorAll('.mbot-files button')].find(b => b.textContent.trim() === 'main.py herunterladen')
    if (!button) return
    exportButton = document.createElement('button')
    exportButton.className = button.className
    exportButton.textContent = 'An Roboter senden'
    exportButton.onclick = () => sendExport(button).catch(report)
    button.after(exportButton)
})
function dispose() {
    enabled = false
    observer.disconnect()
    exportButton?.remove()
    host.remove()
    for (const call of pending.values()) clearTimeout(call.timer)
    pending.clear()
}
window.mbot2 = {request, deliver, dispose}
if (location.hash === '#/werkzeuge/mbot2-simulator') {
    enabled = true
    observer.observe(document.body, {subtree:true, childList:true})
    document.body.append(host)
    request('bridge.hello', {versions:['0.2.0'], component:{name:'Toolbox', version:'84', platform:'web'},
        limits:{maxMessageBytes:1048576}}).then(() => request('bridge.getStatus')).then(s => {
        status(s.availability === 'available' ? 'Bereit' : 'Bluetooth prüfen')
    }).catch(report)
}
