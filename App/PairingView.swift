import AVFoundation
import SwiftUI

struct BrokerIdentity: View {
    let endpoint: BrokerEndpoint

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: endpoint.address).font(.body.monospaced())
            if endpoint.transport == .ws {
                Label(endpoint.transport.label, systemImage: "exclamationmark.triangle.fill")
                    .font(.headline).foregroundStyle(.red)
            } else {
                Label(endpoint.transport.label, systemImage: "lock.fill")
            }
        }
        .accessibilityElement(children: .combine)
    }
}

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
                BrokerIdentity(endpoint: pairing.endpoint)
                if pairing.endpoint.transport == .ws {
                    Text("Nur in einem vertrauenswürdigen Netz verbinden. Andere können Schlüssel, Programme, Ausgaben und Roboterbefehle mitlesen oder verändern.")
                }
                Text("Der gekoppelte Computer kann während dieser Sitzung ohne weitere Rückfrage Programme ersetzen und den Roboter starten. Das gilt auch nach einer Wiederverbindung.")
                    .fontWeight(.semibold)
                Text("Vergleiche die Adresse mit dem Computer. Der Broker kann Programme und Konsolentext lesen. Der Code war bei der Ausgabe \(pairing.validity) Sekunden gültig.")
                HStack {
                    Button(pairing.endpoint.transport == .ws ? "Netz vertrauen und verbinden" : "Verbinden") {
                        broker.join(pairing, dispatcher: model.dispatcher)
                        clear()
                    }.buttonStyle(.borderedProminent)
                    Button("Abbrechen") { clear() }
                }
            } else {
                if let failure = broker.diagnostics.failure, error == nil {
                    Label(failure.message, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                }
                Button(broker.diagnostics.failure == nil && error == nil ? "QR-Code scannen" : "Neuen QR-Code scannen") {
                    Task {
                        if await AVCaptureDevice.requestAccess(for: .video) { camera = true }
                        else { error = "Kamera in den iPad-Einstellungen erlauben oder Daten manuell eingeben." }
                    }
                }.buttonStyle(.borderedProminent)
                DisclosureGroup("Manuell verbinden") {
                    VStack(spacing: 10) {
                        TextField("Broker-Adresse (ws:// oder wss:// mit Port)", text: $endpoint).keyboardType(.URL)
                        TextField("Sitzungskennung", text: $sessionID)
                        SecureField("Kopplungsschlüssel", text: $token)
                        TextField("Gültigkeit in Sekunden", text: $seconds).keyboardType(.numberPad)
                        Button("Daten prüfen") {
                            validate { try Pairing(endpoint: endpoint, sessionID: sessionID, token: token, seconds: seconds) }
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
                    if let value { validate { try Pairing(value) } }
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

    private func validate(_ parse: () throws -> Pairing) {
        let result: Pairing
        do {
            result = try parse()
        } catch {
            clear()
            self.error = (error as? BrokerFailure ?? .invalidPairing).message
            return
        }
        clear()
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
