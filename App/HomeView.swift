import SwiftUI

@MainActor
struct HomeView: View {
    private enum Mode: String, CaseIterable {
        case local = "Toolbox"
        case remote = "Mit Computer verbinden"
        case diagnostics = "Diagnose"
    }

    @StateObject private var model = BridgeModel()
    @StateObject private var broker = BrokerModel()
    @State private var mode = Mode.local
    @State private var awake = true
    @State private var selected = 0
    @State private var generation = UUID()
    @State private var notice: String?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(spacing: 0) {
            Picker("Betriebsart", selection: Binding(get: { mode }, set: switchMode)) {
                ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).padding()
            .disabled(model.busy && model.session.total > 0 && !model.session.cancellable)
            if model.simulated && mode != .diagnostics {
                Text("SIMULATION · Keine Verbindung zu echten Robotern").foregroundStyle(.orange)
            }
            switch mode {
            case .diagnostics: BridgeView(model: model)
            case .local: toolbox
            case .remote:
                if let endpoint = broker.endpoint {
                    BrokerIdentity(endpoint: endpoint).padding(.horizontal)
                }
                remote
            }
        }
        .sheet(item: Binding(get: { model.confirmation }, set: { _ in })) { request in
            ConfirmationView(model: model, request: request).interactiveDismissDisabled()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background { release() }
            updateIdleTimer()
        }
        .onChange(of: broker.joined) { _ in updateIdleTimer() }
        .onChange(of: awake) { _ in updateIdleTimer() }
        .onDisappear { release() }
    }

    @ViewBuilder private var toolbox: some View {
        let sources = Deployment.configured
        if sources.indices.contains(selected) {
            HStack {
                if sources.count > 1 {
                    Picker("Toolbox-Version", selection: $selected) {
                        ForEach(sources.indices, id: \.self) { index in Text(sources[index].name).tag(index) }
                    }
                }
                if let notice { Text(notice).foregroundStyle(.red) }
                Spacer()
                Button("Neu laden") { generation = UUID() }
            }.padding(.horizontal)
            ToolboxView(model: model, deployment: sources[selected], active: scenePhase != .background, notice: $notice)
                .id(sources[selected].id + generation.uuidString)
        } else { Text("Keine gültige Toolbox-Adresse konfiguriert.") }
    }

    private var remote: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Mit Computer verbinden").font(.title.bold())
                Label(broker.status, systemImage: "network")
                if broker.endpoint != nil {
                    if let failure = broker.diagnostics.failure {
                        Label(failure.message, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                    }
                    if let client = model.dispatcher.client { Text("Computer · \(client)") }
                    Toggle("Bildschirm während der Sitzung eingeschaltet lassen", isOn: $awake)
                    Button("Broker-Sitzung beenden", role: .destructive) { broker.leave() }
                        .buttonStyle(.bordered)
                } else {
                    PairingView(model: model, broker: broker)
                }
                Divider()
                Label(model.bluetooth.rawValue, systemImage: "antenna.radiowaves.left.and.right")
                Text(model.target?.label ?? "Kein Roboter verbunden").font(.headline)
                Text(model.status)
                if model.session.total > 0 {
                    ProgressView(value: Double(model.session.transferred), total: Double(model.session.total))
                    Text("\(model.session.acknowledgedBytes) von \(model.session.sourceBytes) Byte bestätigt")
                }
                HStack {
                    Button("Upload abbrechen") { model.dispatcher.cancel() }
                        .disabled(!model.session.cancellable)
                    Button("Bluetooth trennen") { model.dispatcher.disconnect() }
                        .disabled(model.busy || !model.session.ready)
                }.buttonStyle(.bordered)
                Text("Ein Abbruch beendet die Übertragung. Beim Beenden der Sitzung wird auch Bluetooth getrennt. Das Programm kann auf dem Roboter weiterlaufen.")
                    .foregroundStyle(.secondary)
                Text("Letzte Ausgaben").font(.headline)
                ForEach(model.entries.suffix(25)) { entry in
                    Text(verbatim: entry.line).font(.body.monospaced())
                }
            }.frame(maxWidth: 720, alignment: .leading).padding()
        }.frame(maxWidth: .infinity)
    }

    private func switchMode(_ next: Mode) {
        guard mode != next else { return }
        release()
        mode = next
    }

    private func release() {
        if mode == .remote { broker.leave() }
        if let key = model.dispatcher.owner { model.dispatcher.close(key) }
        else { model.disconnect(); model.clearLog() }
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = mode == .remote && awake && broker.joined && scenePhase == .active
    }
}

@MainActor
private struct ConfirmationView: View {
    @ObservedObject var model: BridgeModel
    let request: RobotController.Confirmation

    var body: some View {
        NavigationStack {
            Form {
                Section("Ziel") {
                    Text(verbatim: request.robot.label)
                    Text(verbatim: request.robot.id.uuidString).font(.caption.monospaced())
                    if request.simulated { Text("Simulation ohne echten Roboter") }
                    else { Text("Das vorhandene Programm kann ersetzt werden. Stelle sicher, dass der Roboter gefahrlos starten kann.").foregroundStyle(.red) }
                }
                Section("Anfrage von") {
                    Text(verbatim: request.origin)
                    if request.origin.hasPrefix("ws://") {
                        Label("Unverschlüsselt", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    }
                }
                Section("Programm") {
                    Text(verbatim: request.name)
                    Text("\(request.source.utf8.count) Byte")
                    DisclosureGroup("Quelltext anzeigen") {
                        Text(verbatim: request.source).font(.footnote.monospaced()).textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("Programm übertragen?")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Ablehnen") { model.answer(request.id, accept: false) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(request.simulated ? "Upload simulieren" : "Programm ersetzen", role: .destructive) {
                        model.answer(request.id, accept: true)
                    }
                }
            }
        }
    }
}
