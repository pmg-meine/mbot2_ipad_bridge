import Foundation

struct Deployment: Identifiable {
    static let route = "/werkzeuge/mbot2-simulator"
    let name: String
    let base: URL
    var id: String { base.absoluteString }
    var start: URL { URL(string: "#" + Self.route, relativeTo: base)!.absoluteURL }

    init?(_ name: String, _ address: String) {
        guard let url = URL(string: address), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              address.hasSuffix("/"), url.standardized == url else { return nil }
        self.name = name
        base = url
    }

    // The Toolbox switches between deployments on this one HTTPS origin.
    // Other configured hosts still grant access to one exact directory.
    private static func isPMGOrigin(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.lowercased() == "pmg-meine.github.io" &&
            (url.port ?? 443) == 443 && url.user == nil && url.password == nil
    }

    func contains(_ url: URL?) -> Bool {
        guard let url else { return false }
        if Self.isPMGOrigin(base) { return Self.isPMGOrigin(url) }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        components.fragment = nil
        return components.url == base
    }

    func permits(_ url: URL?, scheme: String, host: String, port: Int) -> Bool {
        contains(url) && url?.fragment == Self.route && scheme == base.scheme && host == base.host &&
            (port == 0 ? 443 : port) == (base.port ?? 443)
    }
}
