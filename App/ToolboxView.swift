import SwiftUI
import WebKit

extension Deployment {
    static var configured: [Deployment] {
        let config = Bundle.main.infoDictionary ?? [:]
        var list = [Deployment("Produktion", config["ToolboxProduction"] as? String ?? "https://pmg-meine.github.io/pmg_digital_toolbox/")]
        if let address = config["ToolboxTrustedPreview"] as? String {
            list.append(Deployment("Freigegebene Vorschau", address))
        }
        #if DEBUG
        if let address = config["ToolboxDevelopment"] as? String {
            list.append(Deployment("Entwicklung", address))
        }
        #endif
        return list.compactMap { $0 }
    }
}

@MainActor
struct ToolboxView: UIViewRepresentable {
    let model: BridgeModel
    let deployment: Deployment
    let active: Bool
    @Binding var notice: String?

    func makeCoordinator() -> Coordinator { Coordinator(model.dispatcher, $notice) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator, name: "mbot2")
        let view = WKWebView(frame: .zero, configuration: config)
        context.coordinator.observe(view)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.load(URLRequest(url: deployment.start))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        if coordinator.active != active {
            coordinator.active = active
            if active { coordinator.install() } else { coordinator.revoke() }
        }
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.active = false
        coordinator.revoke()
        view.configuration.userContentController.removeScriptMessageHandler(forName: "mbot2")
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
        weak var view: WKWebView?
        var active = true
        private let dispatcher: Dispatcher
        private let notice: Binding<String?>
        private var page: Deployment?
        private var observation: NSKeyValueObservation?
        private var channel: UUID?
        private var nonce = ""
        private var outgoing: [String] = []
        private var sending = false
        private var navigation: WKNavigation?

        init(_ dispatcher: Dispatcher, _ notice: Binding<String?>) {
            self.dispatcher = dispatcher
            self.notice = notice
        }

        // React Router also changes the top-level URL without loading a new
        // document. Retire the channel on leaving the simulator in that case.
        func observe(_ webView: WKWebView) {
            view = webView
            observation = webView.observe(\.url, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, let page = self.page, let view = self.view else { return }
                    if !page.contains(view.url) || view.url?.fragment != Deployment.route {
                        self.revoke()
                        view.evaluateJavaScript("window.mbot2?.dispose?.()")
                    } else if self.nonce.isEmpty && !view.isLoading {
                        self.install()
                    }
                }
            }
        }

        func revoke() {
            if let channel { dispatcher.close(channel) }
            channel = nil
            nonce = ""
            outgoing.removeAll()
            sending = false
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard webView === view, action.targetFrame?.isMainFrame == true,
                  Deployment.configured.contains(where: { $0.contains(action.request.url) }) else {
                decisionHandler(.cancel)
                notice.wrappedValue = "Diese Seite ist nicht freigegeben."
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            guard webView === view, response.isForMainFrame,
                  Deployment.configured.contains(where: { $0.contains(response.response.url) }) else {
                decisionHandler(.cancel)
                failed()
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            revoke()
            page = nil
            self.navigation = navigation
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard webView === view, navigation === self.navigation else { return }
            page = Deployment.configured.first(where: { $0.contains(webView.url) })
            install()
        }

        func install() {
            guard active, nonce.isEmpty, let view, let page, page.contains(view.url), view.url?.fragment == Deployment.route,
                  let url = Bundle.main.url(forResource: "Toolbox", withExtension: "js"),
                  let script = try? String(contentsOf: url, encoding: .utf8) else { return }
            let key = UUID().uuidString
            nonce = key
            notice.wrappedValue = nil
            view.callAsyncJavaScript(script, arguments: ["nonce": key], in: nil, in: .page) { [weak self] result in
                guard let self, self.nonce == key else { return }
                if case .failure = result { self.failed() }
            }
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            let frame = message.frameInfo
            let origin = frame.securityOrigin
            guard active, let view, message.webView === view, controller === view.configuration.userContentController,
                  frame.isMainFrame, let page, page.permits(view.url, scheme: origin.protocol, host: origin.host, port: origin.port),
                  message.name == "mbot2", let data = message.body as? Object,
                  !nonce.isEmpty, data["nonce"] as? String == nonce else { return }
            guard let text = data["text"] as? String, text.utf8.count <= RPC.maximum else { return }
            if channel == nil {
                // Identify the loaded preview in the native upload confirmation.
                guard let url = view.url, var source = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
                source.query = nil
                source.fragment = nil
                guard let address = source.string else { return }
                channel = dispatcher.open(origin: address) { [weak self] text in self?.enqueue(text) }
            }
            if let channel { dispatcher.receive(text, from: channel) }
        }

        private func enqueue(_ text: String) {
            guard outgoing.count < RPC.queueLimit - 1 else { return failed() }
            outgoing.append(text)
            drain()
        }

        private func drain() {
            guard !sending, !outgoing.isEmpty, let view, let page,
                  page.contains(view.url), view.url?.fragment == Deployment.route else { return }
            sending = true
            let key = nonce
            view.callAsyncJavaScript("window.mbot2?.deliver(nonce, text)",
                                     arguments: ["nonce": key, "text": outgoing.removeFirst()],
                                     in: nil, in: .page) { [weak self] result in
                guard let self, self.nonce == key else { return }
                self.sending = false
                if case .failure = result { self.failed() } else { self.drain() }
            }
        }

        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
            guard frame.isMainFrame, page?.contains(webView.url) == true, let root = webView.window?.rootViewController,
                  root.presentedViewController == nil else { return completionHandler(false) }
            let alert = UIAlertController(title: "Toolbox", message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Abbrechen", style: .cancel) { _ in completionHandler(false) })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
            root.present(alert, animated: true)
        }

        private func failed() {
            revoke()
            page = nil
            notice.wrappedValue = "Toolbox nicht erreichbar. Verbindung prüfen und neu laden."
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { failed() }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if navigation === self.navigation { failed() }
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if navigation === self.navigation { failed() }
        }
    }
}
