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

The pinned [0.2.0 bundle](Vendor/mbot2_protocol/README.md) comes from [pmg-meine/mbot2_protocol PR #4 at 8738cdb](https://github.com/pmg-meine/mbot2_protocol/tree/8738cdb45cce14477510eadcfdbdf77a1c240720). Update [REVISION](Vendor/mbot2_protocol/REVISION), spec, schemas and examples together. The Swift decoder checks the implemented shapes directly. Tests consume the examples and transition table offline. The embedded client, bridge hello and broker session calls use 0.2.0. A 0.1.0-only peer needs an upgrade even over WSS. The QR payload remains version 1.

- `Protocol.swift` implements the wire profile and version selection. One JSON-RPC 2.0 object travels per WebSocket text message or local adapter message. Use a fresh request ID for each call. Bootstrap and session messages are limited to 4,096 bytes. Application traffic uses the smallest negotiated limit, up to 1 MiB.
- `Dispatcher` serializes calls on the main actor. It binds a single channel, restricts calls until hello and handles bridge status, scan, explicit connect, disconnect, upload, cancellation, status and console subscriptions. The adapters bound their output queues and close a stalled channel. The dispatcher accepts up to 100 requests per second and retains up to 65,536 request IDs and 64 uploads per logical channel. New work beyond the limits receives -32017.
- `RobotController` owns the transport, timers, confirmation, sample selection and bounded native console. `BLETransport` handles Core Bluetooth. `SimulatedTransport` consumes the same effects and can simulate link loss. `UploadSession` drives file transfer, restart and re-subscription. `Wire` implements the CyberPi frames.
- `UploadLedger` retains exact parameters and state across broker resumption. An identical upload ID and identical parameters return the latest snapshot. Changed parameters are rejected. Only one upload can be active. The embedded Toolbox and diagnostics ask for confirmation on each upload. Pairing a computer authorizes uploads for that broker session, including resumptions. The computer can overwrite a connected robot and start it without another iPad prompt. End the session to revoke this access.

**Protocol exception.** For paired computers this differs from the per-upload consent rule in the [0.2.0 specification](Vendor/mbot2_protocol/spec/program.md). The initial response remains `awaitingConfirmation` for wire compatibility. The bridge immediately emits `preparing` without creating a prompt or timeout. No request parameter can enable this behavior.

### Local adapter

The reference is [Toolbox PR 84 at 15f809f](https://github.com/pmg-meine/pmg_digital_toolbox/tree/15f809f4a8c05b8c07c19550fa6574ceacf94656/src/tools/mbot2). It includes the editors, simulator and Python export. The bundled `Toolbox.js` adds a small robot panel and a send button beside the existing `main.py herunterladen` action. It captures the Blob only during that explicit synchronous export, then restores the original DOM methods. Changes to the button text, selector or export implementation require retesting. No code is read from the visible CodeMirror viewport. Blockly users open their generated program in the existing Python editor.

The adapter negotiates on installation. From the trusted page, `await window.mbot2.request('robot.getStatus')` sends a request. Listen for `mbot2` events and read `event.detail.method` and `event.detail.params`. The client uses `window.webkit.messageHandlers.mbot2.postMessage({nonce, text})`. Native delivery uses structured arguments to `callAsyncJavaScript`. The web view, main frame, security origin, deployment policy, route and document nonce must all match. On navigation, renderer termination or teardown the owner and pending consent are released. Never pass an upload through a URL or evaluate its source.

### Remote adapter

A compatible computer client and [broker](https://github.com/pmg-meine/mbot2_broker) are external prerequisites. The computer creates the session and displays the broker's [pairing v1](Vendor/mbot2_protocol/spec/pairing.md) object. The browser's loopback listener and the advertised LAN listener are independent. Never put the loopback address in the QR code. The QR validity is relative to issue time. The iPad discards an unused scan after at most that interval. Only the broker knows its actual expiry and whether it was already spent.

The scheme in the QR code or manual form determines the WebSocket transport for the entire session.

- Use `wss://` on shared or untrusted networks. Network.framework verifies the TLS certificate against the advertised host or IP. Failure never selects WS.
- Use `ws://` only with explicit approval on a trusted LAN. Traffic is **unencrypted**. An observer can read or alter keys, source, console output and robot commands. The iPad labels this link **Unverschlüsselt** before approval and throughout the session. WS is limited to 10/8, 172.16/12, 192.168/16 and IPv6 fc00::/7. No certificate is required.

Approval covers one exact scheme, host and port for this session, including automatic recovery. Each attempt checks all DNS answers, normalizes IPv4-mapped addresses and dials a checked numeric address. The original authority is used for the WebSocket handshake. A disallowed answer, unverified peer, address outside the checked set or mismatched port blocks credential transmission. A new endpoint needs a new pairing. The UI retains the connection failure across cleanup and offers a fresh scan. Only fixed diagnostic text is shown.

`BrokerSession` correlates join, resume, status and leave responses. Credentials are memory-only. The bridge sends a WebSocket Ping every eight seconds and watches for the matching Pong. It also replies to incoming broker Pings with the original payload, independently of its own keepalive. Reconnection attempts wait 1, 2, 4 and 8 seconds within the grace and lifetime deadlines. An unanswered binding may have consumed the token and requires fresh pairing. During grace stop scans, cancel cancellable uploads, drop subscriptions and invalidate the old channel. Retain the robot reservation and upload snapshots. On recovery repeat hello, reconcile with status queries and subscribe again. Never replay a command. Explicit leave, expiration, backgrounding and mode changes release local control.

## What the robot proves

Student text can be empty, multiline or Unicode. The bridge limit of 65,536 UTF-8 bytes is an application policy. Check free space and firmware compatibility on the actual device. The bridge preserves the submitted bytes and adds only the validated newline padding to reach a length congruent to 4 modulo 80. The reported byte count excludes headers and padding. No heartbeat or instrumentation is injected.

The [reference transport](https://github.com/Coletronix/mbot2-ble/blob/3d010bc59ec34cb93271f410021569d49a0be84b/src/mbot2/device.py) and the validated PoC expose file acknowledgements, a boot frame or reboot text, a possible link interruption and a print-forwarding acknowledgement. None identifies the program that actually started. A boot indication during upload preparation can belong to the previous program. The bridge distinguishes file acceptance, restart evidence and restoration of the monitored connection. After a boot indication the bridge closes the BLE link and waits two seconds before reconnecting to the same robot and restoring print forwarding. After file acceptance a missing restart, failed reconnection or silent program yields `executionUnverified`. A short program can finish before print forwarding returns. Delayed output can belong to another run. Only native diagnostics A and B use a fresh token and a matching full numbered line for confirmation.

The final file block is the irreversible boundary. Before sending it, cancellation can close the link and prevent further writes. After that point cancellation returns -32016. A missing final acknowledgement leaves file acceptance uncertain. Neither cancellation nor disconnect can roll back a partial file or stop an autonomous program. No physical stop command is exposed.

## Validation before classroom use

Run `swift test` and the Xcode commands in [README](README.md). For an optional browser check, make Playwright and its WebKit browser available to Node and run `node Tests/WebKit/toolbox.cjs`. This uses a mock WebKit message handler and the PR 84 export shape. It does not exercise iPad WebKit delegates.

### Physical iPad and PC without broker certificates

1. Put a PC and a physical iPad on the same trusted private LAN with peer traffic enabled. Leave broker certificates uninstalled. Determine the PC's **actual LAN IP** and allow inbound TCP port **8766** for the broker on that LAN.
2. Enable the broker's plaintext LAN listener on port 8766. Advertise `ws://192.168.1.23:8766` **only if** that is the PC's address. Otherwise substitute its real private IP. Use the PC's separate browser listener, for example `ws://127.0.0.1:8765`, to create a fresh session and display the generated QR code.
3. On the iPad select **Mit Computer verbinden**, scan the PC screen and compare the entire address. Verify **Unverschlüsselt** before choosing **Netz vertrauen und verbinden**. Grant local network permission. Confirm the warning remains visible when connected and verify session join, hello and status on the PC. Repeat with fresh manual pairing data.
4. Leave the pairing idle for at least 90 seconds with the default 20-second broker Ping interval. Check for at least four `[Broker] Received Ping, sending Pong` messages in a Debug build. Verify that the broker logs no bridge disconnections or session resumes. Repeat with console output enabled. Briefly disconnect Wi-Fi within the broker grace period. Restore the same trusted LAN. Check that the iPad resumes against the identical WS endpoint and repeats hello. Select a robot during discovery and check that a PC upload begins without an iPad prompt. End the session.
5. Test a closed port, a blocked LAN permission and an expired QR code separately. Check the German cause remains visible after timeout or cleanup and that a fresh scan is possible. Test WSS with an untrusted certificate and confirm **no** WS request follows. With a trusted certificate check WSS success, the original Host header and reconnect, including a DNS name with multiple answers.

Repeat the [A/B hardware pass](README.md#real-hardware-checklist), then record iPadOS, Xcode, firmware, deployment revision, broker revision and results for each item below. Keep credentials, source and console contents out of logs.

- [ ] Verify portrait and landscape, permission denial and recovery, camera-less manual entry, screen sleep restoration and background release.
- [ ] Switch from production to a PMG preview and back. Verify the preview path in the upload confirmation. Deny a sibling path on a separate development host, another port, a subframe and a redirect to an unconfigured origin. Reload, change versions and terminate the renderer during confirmation. Check that obsolete controls cannot act.
- [ ] Exercise Blockly → MicroPython and hand-written source. Compare the preview, robot behavior and byte counts with Unicode, the literal placeholder, empty source, a single print, silent termination, an event handler and a long-running loop.
- [ ] In each mode scan two robots, select one during discovery and subscribe without uploading. In the embedded Toolbox reject and expire consent and verify no file writes. From a paired computer upload twice without a second iPad prompt. Interrupt during transfer, reconnect and explicitly start a new upload. Check late cancellation, repeated IDs and concurrent upload rejection.
- [ ] Pair by QR and by manual entry. Reject expired, replayed and malformed credentials, forbidden destinations and invalid certificates. Confirm session isolation with two computers.
- [ ] Interrupt Wi-Fi before uploading, during transfer and during restart. Check rotated credentials, fresh hello, same upload status, new subscription, no replay and eventual release after grace. End the session from each side.
