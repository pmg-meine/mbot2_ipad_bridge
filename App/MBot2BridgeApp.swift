import SwiftUI

@main
@MainActor
struct MBot2BridgeApp: App {
    var body: some Scene {
        WindowGroup {
            HomeView()
        }
    }
}

@MainActor
struct BridgeView: View {
    @Environment(\.dynamicTypeSize) private var dynamicType
    @ObservedObject var model: BridgeModel
    @State private var followLog = true

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        Toggle("Simulation ohne Roboter", isOn: Binding(
                            get: { model.simulated },
                            set: { model.setSimulation($0) }
                        ))
                        .disabled(model.busy || model.session.ready)
                        if model.simulated {
                            Label("SIMULATION · Keine Verbindung zu echten Robotern", systemImage: "testtube.2")
                                .font(.headline)
                                .foregroundStyle(.orange)
                                .accessibilityAddTraits(.isHeader)
                        }
                        if geometry.size.width >= 950 && !dynamicType.isAccessibilitySize {
                            HStack(alignment: .top, spacing: 20) {
                                controls.frame(maxWidth: 450)
                                console.frame(maxWidth: .infinity)
                            }
                        } else {
                            controls
                            console
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: 1300)
                    .frame(maxWidth: .infinity)
                }
            }
            .navigationTitle("mBot2 Bridge")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 18) {
            GroupBox("Roboter") {
                VStack(alignment: .leading, spacing: 10) {
                    Label(model.bluetooth.rawValue, systemImage: "antenna.radiowaves.left.and.right")
                        .foregroundStyle(.secondary)
                    Button(model.scanning ? "Suche stoppen" : "Roboter suchen") {
                        if model.scanning { model.stopScan() } else { model.scan() }
                    }
                    .disabled(!model.scanning && (!model.bluetooth.canScan || model.busy || model.session.ready))

                    if !model.robots.isEmpty {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(model.robots) { robot in
                                    Button {
                                        model.choose(robot)
                                    } label: {
                                        HStack {
                                            Image(systemName: model.chosen?.id == robot.id ? "checkmark.circle.fill" : "circle")
                                            Text(robot.label)
                                            Spacer()
                                            Text("\(robot.rssi) dBm").monospacedDigit().foregroundStyle(.secondary)
                                        }
                                        .frame(minHeight: 44)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(model.busy || model.session.ready)
                                    .accessibilityAddTraits(model.chosen?.id == robot.id ? [.isSelected] : [])
                                }
                            }
                        }
                        .frame(height: min(CGFloat(model.robots.count) * 50, 165))
                    }

                    if let target = model.target, model.session.link != nil || model.busy {
                        Text("Aktiver Roboter · \(target.label)").font(.headline)
                    } else if let chosen = model.chosen {
                        Text("Ausgewählt · \(chosen.label)").font(.subheadline)
                    }

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .leading)], alignment: .leading) {
                        if model.session.ready || model.busy {
                            Button("Trennen") { model.disconnect() }.disabled(model.busy && model.session.total > 0)
                        } else {
                            Button(model.retryConnection ? "Erneut verbinden" : "Verbinden") { model.connect(monitor: false) }
                                .disabled(!model.canConnect)
                            Button("Nur Monitor") { model.connect(monitor: true) }
                                .disabled(!model.canConnect)
                        }
                    }
                    if model.session.ready {
                        Text("Trennen beendet den Monitor. Das Programm kann auf dem Roboter weiterlaufen.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if let notice = model.notice { Text(notice).font(.footnote) }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("MicroPython") {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Beispiel", selection: $model.sample) {
                        ForEach(BridgeModel.Sample.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .disabled(model.busy)

                    if let source = model.sample.source {
                        ScrollView([.vertical, .horizontal]) {
                            Text(source)
                                .font(.system(.footnote, design: .monospaced))
                                .textSelection(.enabled)
                                .padding(8)
                        }
                        .frame(height: 130)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.background, in: RoundedRectangle(cornerRadius: 8))
                        .accessibilityLabel("Quelltext von \(model.sample.title)")
                    } else {
                        Text("Das gebündelte Beispiel fehlt oder ist nicht als UTF-8 lesbar.").foregroundStyle(.red)
                    }

                    Text(model.status)
                        .font(.subheadline)
                        .accessibilityIdentifier("sessionStatus")
                    if model.session.total > 0 {
                        ProgressView(value: Double(model.session.transferred), total: Double(model.session.total)) {
                            if model.session.transferComplete {
                                Text("Übertragung abgeschlossen")
                            } else {
                                Text("\(model.session.transferred) von \(model.session.total) Dateirahmen bestätigt")
                            }
                        }
                    }

                    if model.busy {
                        Button("Vorgang abbrechen") {
                            if model.session.cancellable { model.cancelTransfer() }
                            else { model.disconnect(cancelled: true) }
                        }
                            .disabled(model.session.total > 0 && !model.session.cancellable)
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                    } else {
                        Button(model.simulated ? "Upload simulieren …" : "Programm hochladen …") {
                            model.requestUpload()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(!model.session.canUpload || model.sample.source == nil)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var console: some View {
        GroupBox("Live-Konsole") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Neuen Zeilen folgen", isOn: $followLog)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            if model.entries.isEmpty {
                                Text("Noch keine Ausgabe").foregroundStyle(.secondary)
                            }
                            ForEach(model.entries) { entry in
                                Text("\(entry.timestamp.formatted(date: .omitted, time: .standard))  \(entry.line)")
                                    .font(.system(.footnote, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                            Color.clear.frame(height: 1).id("end")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                    }
                    .frame(height: 290)
                    .background(.background, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityIdentifier("liveConsole")
                    .onChange(of: model.entries.last?.id) { _ in
                        if followLog { proxy.scrollTo("end", anchor: .bottom) }
                    }
                    .onChange(of: followLog) { on in
                        if on { proxy.scrollTo("end", anchor: .bottom) }
                    }
                }
                HStack {
                    Button("Kopieren") { model.copyLog() }
                    Button("Leeren") { model.clearLog() }
                }
                .disabled(model.entries.isEmpty)
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
        }
    }
}
