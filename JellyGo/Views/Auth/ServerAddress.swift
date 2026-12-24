import Foundation

/// The address on the entry screen: http or https, the server's name, and its port.
nonisolated struct ServerAddress: Equatable {
    static let plainPort = "8096"
    static let securePort = "443"

    /// Name or IP, with the path when the server has one ("film.example.net/jellyfin").
    var host = ""
    var port = plainPort
    var isSecure = false

    init() {}

    /// Reads an address that was pasted, saved or found. What it leaves out is guessed from the name.
    init(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let mark = text.range(of: "://") {
            isSecure = text[..<mark.lowerBound].lowercased() == "https"
            let parts = Self.parts(of: String(text[mark.upperBound...]))
            host = parts.host
            port = parts.port ?? (isSecure ? Self.securePort : "80")
        } else {
            let parts = Self.parts(of: text)
            host = parts.host
            isSecure = Self.looksPublic(host)
            port = parts.port ?? (isSecure ? Self.securePort : Self.plainPort)
        }
    }

    var isEmpty: Bool { host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var url: String {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = port.trimmingCharacters(in: .whitespacesAndNewlines)
        let slash = host.firstIndex(of: "/") ?? host.endIndex
        var name = String(host[..<slash])
        // An IPv6 address needs brackets before a port.
        if name.contains(":"), !name.hasPrefix("[") { name = "[\(name)]" }
        let isUsualPort = port.isEmpty || port == (isSecure ? Self.securePort : "80")
        return (isSecure ? "https://" : "http://") + name + (isUsualPort ? "" : ":\(port)") + host[slash...]
    }

    mutating func setSecure(_ secure: Bool) {
        isSecure = secure
        port = secure ? Self.securePort : Self.plainPort
    }

    /// http for the home network, https for a name on the internet. The port changes only with it.
    mutating func guessConnection() {
        let secure = Self.looksPublic(host)
        if secure != isSecure { setSecure(secure) }
    }

    /// "server:8096" typed in the name field: the port moves to its own field.
    mutating func tidy() {
        let parts = Self.parts(of: host.trimmingCharacters(in: .whitespacesAndNewlines))
        host = parts.host
        if let port = parts.port { self.port = port }
    }

    private static func parts(of text: String) -> (host: String, port: String?) {
        let slash = text.firstIndex(of: "/") ?? text.endIndex
        var name = String(text[..<slash])
        // An address copied from the browser goes on with Jellyfin's own page ("/web/#/home").
        let path = text[slash...].split(separator: "/").prefix { $0 != "web" && !$0.hasPrefix("#") }

        var port: String?
        let nameEnd = name.lastIndex(of: "]") ?? name.startIndex
        if let colon = name[nameEnd...].lastIndex(of: ":"),
           name.hasPrefix("[") || name.firstIndex(of: ":") == colon {
            let digits = name[name.index(after: colon)...]
            if digits.allSatisfy(\.isNumber) {
                if !digits.isEmpty { port = String(digits) }
                name = String(name[..<colon])
            }
        }
        return (([Substring(name)] + path).joined(separator: "/"), port)
    }

    /// A name with a dot, unless it is an IP address (also one that is still being typed) or a home network name.
    private static func looksPublic(_ host: String) -> Bool {
        let name = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().prefix { $0 != "/" }
        guard name.contains("."), !name.contains(":") else { return false }
        if [".local", ".lan", ".internal", ".home.arpa"].contains(where: { name.hasSuffix($0) }) { return false }
        return !name.split(separator: ".").allSatisfy { $0.allSatisfy(\.isNumber) }
    }
}
