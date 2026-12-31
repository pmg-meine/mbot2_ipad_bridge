import AVFoundation
import SwiftUI

@MainActor
struct PairingView: View {
    @ObservedObject var model: BridgeModel
    @ObservedObject var broker: BrokerModel
    @State private var endpoint = ""
    @State private var sessionID = ""
    @State private var token = ""
    @State private var seconds = ""
    @State private var camera = false
    @State private var pairing: Pairing?
    @State private var error: String?
    @State private var expiry: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            if let pairing {
                Text("Diesem Broker vertrauen?").font(.headline)
                Text(verbatim: pairing.endpoint.absoluteString).font(.title3.monospaced())
                Text("Vergleiche die Adresse mit dem Computer. Der Broker kann Programme und Konsolentext lesen. Der Code war bei der Ausgabe \(pairing.validity) Sekunden gültig.")
                HStack {
                    Button("Verbinden") {
                        broker.join(pairing, dispatcher: model.dispatcher)
                        clear()
                    }.buttonStyle(.borderedProminent)
                    Button("Abbrechen") { clear() }
                }
            } else {
                Button("QR-Code scannen") {
                    Task {
                        if await AVCaptureDevice.requestAccess(for: .video) { camera = true }
                        else { error = "Kamera in den iPad-Einstellungen erlauben oder Daten manuell eingeben." }
                    }
                }.buttonStyle(.borderedProminent)
                DisclosureGroup("Manuell verbinden") {
                    VStack(spacing: 10) {
                        TextField("Broker-Adresse (wss://Host:Port)", text: $endpoint)
                        TextField("Sitzungskennung", text: $sessionID)
                        SecureField("Kopplungsschlüssel", text: $token)
                        TextField("Gültigkeit in Sekunden", text: $seconds).keyboardType(.numberPad)
                        Button("Daten prüfen") {
                            validate(try? RPC.encode(["version": 1, "type": "mbot2-pairing", "endpoint": endpoint,
                                                      "sessionId": sessionID, "pairingToken": token, "expiresIn": Int(seconds) ?? 0]))
                        }
                    }
                    .textInputAutocapitalization(.never).autocorrectionDisabled().textFieldStyle(.roundedBorder)
                    .padding(.top)
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .sheet(isPresented: $camera) {
            NavigationStack {
                CameraScanner { value in
                    camera = false
                    if let value { validate(value) }
                    else { error = "Kamera nicht verfügbar. Daten manuell eingeben." }
                }
                .navigationTitle("QR-Code am Computer scannen")
                .toolbar { Button("Abbrechen") { camera = false } }
            }
        }
        .onDisappear { clear() }
    }

    private func clear() {
        expiry?.cancel()
        pairing = nil
        token = ""
        sessionID = ""
        seconds = ""
        endpoint = ""
    }

    private func validate(_ text: String?) {
        clear()
        guard let text, let result = try? Pairing(text) else {
            error = "Kopplungsdaten ungültig. Neuen Code am Computer anzeigen."
            return
        }
        error = nil
        pairing = result
        let ttl = result.validity
        expiry = Task {
            do { try await Task.sleep(nanoseconds: UInt64(ttl) * 1_000_000_000) } catch { return }
            pairing = nil
            error = "Code abgelaufen. Neuen Code anfordern."
        }
    }
}

private struct CameraScanner: UIViewControllerRepresentable {
    let result: (String?) -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        let scanner = ScannerController()
        scanner.result = result
        return scanner
    }

    func updateUIViewController(_ controller: ScannerController, context: Context) {}
    static func dismantleUIViewController(_ controller: ScannerController, coordinator: ()) { controller.stop() }
}

private final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var result: ((String?) -> Void)?
    private let capture = AVCaptureSession()
    private let queue = DispatchQueue(label: "mbot2.camera")
    private lazy var preview = AVCaptureVideoPreviewLayer(session: capture)

    override func viewDidLoad() {
        super.viewDidLoad()
        let output = AVCaptureMetadataOutput()
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              capture.canAddInput(input), capture.canAddOutput(output) else {
            DispatchQueue.main.async { self.result?(nil) }
            return
        }
        capture.addInput(input)
        capture.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]
        preview.videoGravity = .resizeAspectFill
        view.layer.addSublayer(preview)
        queue.async { [capture] in capture.startRunning() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview.frame = view.bounds
        if let orientation = view.window?.windowScene?.interfaceOrientation {
            preview.connection?.videoOrientation = AVCaptureVideoOrientation(rawValue: orientation.rawValue) ?? .portrait
        }
    }

    func stop() {
        result = nil
        queue.async { [capture] in capture.stopRunning() }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard let code = objects.first as? AVMetadataMachineReadableCodeObject, let value = code.stringValue else { return }
        result?(value)
        stop()
    }
}
