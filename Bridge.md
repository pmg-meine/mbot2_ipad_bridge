# Application bridge

## Configuration

Build with the shared scheme following [README](README.md). Edit these string keys in `App/Info.plist` before building. Use complete HTTPS deployment directories ending in a slash, without credentials, query or fragment.

| Key | Example | Trust |
| --- | --- | --- |
| `ToolboxProduction` | `https://pmg-meine.github.io/pmg_digital_toolbox/` | Default |
| `ToolboxTrustedPreview` | `https://pmg-meine.github.io/pmg_digital_toolbox/previews/pr-84/` | Optional shortcut in the native picker |
| `ToolboxDevelopment` | `https://dev.school.example:5173/` | Debug builds only, with a certificate trusted on the iPad |

To open a preview before the simulator reaches production, tap **PMG Digital Toolbox** in the footer five times within three seconds and choose the preview in **Version**. This also works on the missing-tool page. The version selector keeps the simulator route. No per-PR configuration or rebuild is required.

The default deployment allows navigation to every path on the exact HTTPS origin `https://pmg-meine.github.io` (port 443). This includes other projects on that origin. Any of them can use the bridge at `#/werkzeuge/mbot2-simulator`, so review who can publish there. The native upload confirmation shows the requesting document’s address without query or fragment. Other configured origins remain restricted to their exact deployment directory. File URLs and offline assets are unsupported.

Bluetooth access is requested when a hardware channel opens or a diagnostic scan starts. Camera permission is requested for scanning. iPadOS may request local network access for the broker or a development server. All three usage strings are in the plist. No Bonjour discovery or background BLE service is needed.

## Protocol and ownership

The pinned [0.1.0 bundle](Vendor/mbot2_protocol/README.md) comes from [pmg-meine/mbot2_protocol at b31f947](https://github.com/pmg-meine/mbot2_protocol/tree/b31f9470849d6ba2419c0f74a2c3c1d1d389ff62). Update [REVISION](Vendor/mbot2_protocol/REVISION), spec, schemas and examples together. The Swift decoder checks the implemented shapes directly. Tests consume the examples and transition table offline.

- `Protocol.swift` implements the wire profile and version selection. One JSON-RPC 2.0 object travels per WebSocket text message or local adapter message. Use a fresh request ID for each call. Bootstrap and session messages are limited to 4,096 bytes. Application traffic uses the smallest negotiated limit, up to 1 MiB.
- `Dispatcher` serializes calls on the main actor. It binds a single channel, restricts calls until hello and handles bridge status, scan, explicit connect, disconnect, upload, cancellation, status and console subscriptions. The adapters bound their output queues and close a stalled channel. The dispatcher accepts up to 100 requests per second and retains up to 65,536 request IDs and 64 uploads per logical channel. New work beyond the limits receives -32017.
- `RobotController` owns the transport, timers, confirmation, sample selection and bounded native console. `BLETransport` handles Core Bluetooth. `SimulatedTransport` consumes the same effects and can simulate link loss. `UploadSession` drives file transfer, restart and re-subscription. `Wire` implements the CyberPi frames.
- `UploadLedger` retains exact parameters and state across broker resumption. An identical upload ID and identical parameters return the latest snapshot. Changed parameters are rejected. Only one upload can be active. A fresh request needs native consent even when the program was generated locally.

### Local adapter

The reference is [Toolbox PR 84 at 15f809f](https://github.com/pmg-meine/pmg_digital_toolbox/tree/15f809f4a8c05b8c07c19550fa6574ceacf94656/src/tools/mbot2). It includes the editors, simulator and Python export. The bundled `Toolbox.js` adds a small robot panel and a send button beside the existing `main.py herunterladen` action. It captures the Blob only during that explicit synchronous export, then restores the original DOM methods. Changes to the button text, selector or export implementation require retesting. No code is read from the visible CodeMirror viewport. Blockly users open their generated program in the existing Python editor.

The adapter negotiates on installation. From the trusted page, `await window.mbot2.request('robot.getStatus')` sends a request. Listen for `mbot2` events and read `event.detail.method` and `event.detail.params`. The client uses `window.webkit.messageHandlers.mbot2.postMessage({nonce, text})`. Native delivery uses structured arguments to `callAsyncJavaScript`. The web view, main frame, security origin, deployment policy, route and document nonce must all match. On navigation, renderer termination or teardown the owner and pending consent are released. Never pass an upload through a URL or evaluate its source.

### Remote adapter

A compatible computer client and [broker](https://github.com/pmg-meine/mbot2_broker) are external prerequisites. The computer creates the session. Use the broker's separate iPad-reachable WSS endpoint and [pairing v1](Vendor/mbot2_protocol/spec/pairing.md). The iPad checks address syntax, literal and resolved addresses, the connected peer and user approval. Network.framework uses TLS and WebSocket framing. There is no custom certificate bypass. The QR validity is relative to issue time. The iPad discards an unused scan after at most that interval. Only the broker knows its actual expiry and whether it was already spent.

`BrokerSession` correlates join, resume, status and leave responses. Credentials are memory-only. WebSocket pings detect loss. Reconnection attempts wait 1, 2, 4 and 8 seconds within the grace and lifetime deadlines. An unanswered binding may have consumed the token and requires fresh pairing. During grace stop scans, cancel cancellable uploads, drop subscriptions and invalidate the old channel. Retain the robot reservation and upload snapshots. On recovery repeat hello, reconcile with status queries and subscribe again. Never replay a command. Explicit leave, expiration, backgrounding and mode changes release local control.

## What the robot proves

Student text can be empty, multiline or Unicode. The bridge limit of 65,536 UTF-8 bytes is an application policy. Check free space and firmware compatibility on the actual device. The bridge preserves the submitted bytes and adds only the validated newline padding to reach a length congruent to 4 modulo 80. The reported byte count excludes headers and padding. No heartbeat or instrumentation is injected.

The [reference transport](https://github.com/Coletronix/mbot2-ble/blob/3d010bc59ec34cb93271f410021569d49a0be84b/src/mbot2/device.py) and the validated PoC expose file acknowledgements, a boot frame or reboot text, a possible link interruption and a print-forwarding acknowledgement. None identifies the program that actually started. A boot indication during upload preparation can belong to the previous program. The bridge distinguishes file acceptance, restart evidence and restoration of the monitored connection. After file acceptance a missing restart, failed reconnection or silent program yields `executionUnverified`. A short program can finish before print forwarding returns. Delayed output can belong to another run. Only native diagnostics A and B use a fresh token and a matching full numbered line for confirmation.

The final file block is the irreversible boundary. Before sending it, cancellation can close the link and prevent further writes. After that point cancellation returns -32016. A missing final acknowledgement leaves file acceptance uncertain. Neither cancellation nor disconnect can roll back a partial file or stop an autonomous program. No physical stop command is exposed.

## Validation before classroom use

Run `swift test` and the Xcode commands in [README](README.md). For an optional browser check, make Playwright and its WebKit browser available to Node and run `node Tests/WebKit/toolbox.cjs`. This uses a mock WebKit message handler and the PR 84 export shape. It does not exercise iPad WebKit delegates.

Repeat the [A/B hardware pass](README.md#real-hardware-checklist), then record iPadOS, Xcode, firmware, deployment revision, broker revision and results for each item below. Keep credentials, source and console contents out of logs.

- [ ] Verify portrait and landscape, permission denial and recovery, camera-less manual entry, screen sleep restoration and background release.
- [ ] Switch from production to a PMG preview and back. Verify the preview path in the upload confirmation. Deny a sibling path on a separate development host, another port, a subframe and a redirect to an unconfigured origin. Reload, change versions and terminate the renderer during confirmation. Check that obsolete controls cannot act.
- [ ] Exercise Blockly → MicroPython and hand-written source. Compare the preview, robot behavior and byte counts with Unicode, the literal placeholder, empty source, a single print, silent termination, an event handler and a long-running loop.
- [ ] In each mode scan two robots, select one, subscribe without upload, reject and expire consent, and verify no file writes. Accept once, interrupt during transfer, reconnect and explicitly start a new upload. Check late cancellation, repeated IDs and concurrent upload rejection.
- [ ] Pair by QR and by manual entry. Reject expired, replayed and malformed credentials, forbidden destinations and invalid certificates. Confirm session isolation with two computers.
- [ ] Interrupt Wi-Fi before consent, during transfer and during restart. Check rotated credentials, fresh hello, same upload status, new subscription, no replay and eventual release after grace. End the session from each side.
