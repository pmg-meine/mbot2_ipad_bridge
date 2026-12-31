# mBot2 Bridge

Native iPad bridge for the stock Makeblock mBot2 / CyberPi. **Toolbox** loads the PMG Digital Toolbox in WebKit. **Mit Computer verbinden** pairs with a classroom broker. **Diagnose** runs independently of both and includes the original A/B uploads, monitor and simulated transport. The German interface works in portrait and landscape.

The migration baseline is [twyleg-agent/mbot2-ipad-bridge PR 2](https://github.com/twyleg-agent/mbot2-ipad-bridge/pull/2) at [0203e072fe6cd23dc55df2a28c72d3746c2ca869](https://github.com/twyleg-agent/mbot2-ipad-bridge/tree/0203e072fe6cd23dc55df2a28c72d3746c2ca869). All 18 source files were checked against that commit before refactoring. The hardware pass described in issue #1 applies to that baseline. Repeat the checks below for this app.

- [Unterricht, Kopplung und Fehlersuche](Classroom.md)
- [Deployment configuration, protocol, lifecycle and integration checks](Bridge.md)
- [Build and install](#first-ever-ipad-build-on-a-macbook-air)
- [Diagnostic hardware checklist](#real-hardware-checklist)

Example A shows a green LED and “Beispiel A”. Example B shows a blue LED and “Beispiel B”. Both print a numbered heartbeat every second and keep the robot stationary.

Uploading replaces the current user program. Save anything you want to keep before testing. The app writes a program file using the stock firmware's upload protocol.

## First-ever iPad build on a MacBook Air

You need a Mac that can run a version of Xcode supporting your iPad's OS, an iPad on **iPadOS 16 or newer**, a data-capable USB cable and an Apple Account. The project uses the iPadOS 16 deployment target for SwiftUI navigation and Core Bluetooth support. Use Xcode 15 or newer with device support for your installed iPadOS version.

1. Open the **pull request** in GitHub and note its PR number. Download the PR's head branch from its **Code → Download ZIP** menu and unzip it, or use these Terminal commands. Replace `PR_NUMBER` with the actual number.
   ```sh
   git clone https://github.com/pmg-meine/mbot2_ipad_bridge.git
   cd mbot2_ipad_bridge
   git fetch origin pull/PR_NUMBER/head:pr-review
   git switch pr-review
   ```
   For a private repository, sign in with an account that has access. A download of the default branch before merge will lack the app.
2. Install **Xcode** from the Mac App Store or [Apple Developer Downloads](https://developer.apple.com/download/all/). Open it and allow installation of additional components. In **Xcode → Settings → Components** (called **Platforms** in some versions), enable iOS platform support. Download an iOS Simulator runtime if you want to run the demo on the Mac.
3. Double-click `MBot2Bridge.xcodeproj`. In the top toolbar select the shared **MBot2Bridge** scheme.
4. For a physical iPad, sign in under **Xcode → Settings → Accounts** or **Apple Accounts**. In the project navigator select the project, select the **MBot2Bridge** app target, and open **Signing & Capabilities**. Enable **Automatically manage signing**. Choose your **Personal Team** or your authorised development team. Change the placeholder bundle identifier `org.example.MBot2Bridge` to a unique one using your own namespace, for example `de.example.<yourname>.mbot2bridge` with `<yourname>` replaced. Keep signing changes local.
5. Connect the unlocked iPad using the cable. Accept **Trust This Computer?** on the iPad, enter its passcode, and accept any Mac accessory prompt. If it does not appear in the Xcode destination menu, check **Window → Devices and Simulators** (or **Device Hub** in newer Xcode) and finish pairing.
6. On the iPad go to **Settings → Privacy & Security → Developer Mode**, enable it, restart and confirm after reboot. Start pairing with Xcode first if the option is missing. On a school-managed iPad, ask the administrator whether device policy allows pairing, Developer Mode and development-signed apps. Use an authorised test iPad if those settings are restricted. [Apple Developer Mode guide](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device/)
7. Select the **physical iPad** in the scheme's run destination menu and press **Run** (⌘R). Keep the iPad unlocked during installation. In **Diagnose**, tap **Roboter suchen** to request Bluetooth access and grant it when prompted. If you previously denied it, enable the app's access under **Settings → Privacy & Security → Bluetooth**. The app disconnects when sent to the background.
8. With a free **Personal Team**, development provisioning profiles expire after **7 days**. Rebuild and reinstall from Xcode when the app expires. [Apple Personal Team limits](https://developer.apple.com/help/account/basics/about-your-developer-account/)

If Xcode reports “Signing requires a development team”, select a team on the app target. For “Failed to register bundle identifier”, choose a new unique identifier. For “No profiles found”, check your Apple Account, network connection, automatic signing, and pairing with the unlocked physical iPad. Accept any pending agreements for your own Apple Account. If the device is unavailable or the OS is unsupported, install the matching platform/device support or update Xcode and macOS. [Apple's run destination and signing guide](https://developer.apple.com/documentation/xcode/running-your-app-on-simulated-or-physical-devices/)

## Demo and software verification

On an iPad Simulator or physical iPad, open **Diagnose**, turn on **Simulation ohne Roboter**, tap **Roboter suchen**, explicitly select one of the two demo robots, and connect. Preview A, confirm the simulated upload, and check the status and console. Repeat with B. A delayed A heartbeat is observable when you switch from A to B. B should confirm only when B starts printing. Try **Vorgang abbrechen**, **Trennen**, **Nur Monitor**, copying and clearing the log, and both orientations. The simulated transport consumes the same upload effects and returns mock notifications without opening a Core Bluetooth session.

Run these from the repository root:

```sh
swift test
xcodebuild -list -project MBot2Bridge.xcodeproj
xcodebuild -project MBot2Bridge.xcodeproj -scheme MBot2Bridge \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath DerivedData CODE_SIGNING_ALLOWED=NO build
```

`swift test` exercises the shared Swift codec, simulated robot, dispatcher and broker session on macOS or with Swift 5.9+ on Linux. For interactive checks, open the scheme in Xcode and Run on an installed iPad simulator. For hardware, Run on the signed physical iPad. Physical interoperability and Apple builds still need verification.

## Real-hardware checklist

1. Save the existing program, keep the robot stationary and switch the **mBot2 battery** on. Record the stock CyberPi firmware version. Close mBlock, mLink and any Linux or other BLE monitor that could hold the connection.
2. Turn simulation off. With two robots in range, scan and explicitly select the intended robot. Check the advertised name, signal strength and the displayed suffix of its Core Bluetooth identifier. Confirm the same robot is active after connecting.
3. Preview and upload A **once**. Record any stalled step. Observe the green LED and “Beispiel A” on the CyberPi and at least ten increasing A heartbeats in the iPad console.
4. Tap **Trennen**, then **Nur Monitor** on the same selected robot. Check that the already-running sample resumes printing in the console without a new upload.
5. Upload B **once**. Observe the blue LED, “Beispiel B” and increasing B heartbeats. B execution must confirm from a B heartbeat for that upload.
6. Interrupt a fresh upload during a file block by switching off the robot or using **Vorgang abbrechen**. Verify that there is no automatic re-upload. Turn it back on, reconnect to the same robot, and explicitly confirm a fresh upload. Power loss or cancellation near completion can leave a staged or updated program. Check the screen and console before reporting recovery.

```text
iPad model / iPadOS / Xcode:
CyberPi model / stock firmware:
Battery switch on / other clients closed / robot stationary:
Two robots visible / selected name + identifier suffix:
A single upload / screen and LED / first and last of 10+ heartbeats:
Monitor-only reconnect / heartbeat continued:
B single upload / screen and LED / B confirmation:
Interrupted step / reported error / explicit recovery:
Unexpected behavior / console excerpt:
```

## Protocol notes and attribution

The Swift codec and upload sequence, fixtures and example structure adapt MIT-licensed material from [Coletronix/mbot2-ble at 3d010bc](https://github.com/Coletronix/mbot2-ble/tree/3d010bc59ec34cb93271f410021569d49a0be84b). See [LICENSE-Coletronix](LICENSE-Coletronix).

Each diagnostic sample upload substitutes a fresh run identifier into the bundled example and confirms execution from a complete, matching numbered heartbeat after print forwarding is restored. Console output is line-based and bounded to 500 entries. Reconnects reuse the selected Core Bluetooth identifier. After the last file acknowledgement, the app performs the reference finish sequence, waits for an automatic restart, and sends a reset at most once if needed. Post-transfer link loss prompts bounded reconnection and re-subscription. The matching heartbeat is the execution check.

The BLE transport prefers writes with response, caps fragments at 64 bytes or the system maximum, and uses 20-byte fragments for writes without response. An explicit length rejection of the first fragment permits a conservative 20-byte retry. A missing robot acknowledgement during transfer stops the attempt so ambiguous file writes are not repeated. The reference identifies file acknowledgements by the `01 00 5E` prefix and does not provide per-block correlation. The hardware pass should verify the supported write properties, acknowledgement behavior, restart timing and print forwarding on the actual stock firmware.
