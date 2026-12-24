import Foundation
import Network
import Observation
import UIKit

/// Asks the home network who is a Jellyfin server.
@Observable
final class ServerScanner {
    struct Server: Identifiable, Equatable {
        let name: String
        let url: String
        var id: String { url }
    }

    enum Outcome {
        case found, nothingFound
        /// The user has not let JellyGo use the local network.
        case notAllowed
    }

    private(set) var servers: [Server] = []

    /// Listens for five seconds. Servers of an earlier scan stay on the page meanwhile and go only
    /// when they did not answer this time. Returns nil when it was cancelled.
    func scan() async -> Outcome? {
        guard let question = ServerQuestion() else { return .nothingFound }
        defer { question.close() }

        // Browsing makes iOS ask for the local network permission; a plain broadcast may not.
        var isDenied = false
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_jellyfin._tcp.", domain: "local."), using: .init())
        browser.stateUpdateHandler = { state in
            guard case .waiting(.dns(let code)) = state, code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) else { return }
            MainActor.assumeIsolated { isDenied = true }
        }
        browser.start(queue: .main)
        defer { browser.cancel() }

        var answered: Set<String> = []
        var step = 0
        while step < 20 {
            // While iOS asks for the permission the app is not active, and nothing it sends arrives.
            if UIApplication.shared.applicationState == .active {
                if step.isMultiple(of: 4) { question.ask() }
                step += 1
            }
            for server in question.answers() where answered.insert(server.url).inserted {
                if let index = servers.firstIndex(where: { $0.url == server.url }) {
                    if servers[index] != server { servers[index] = server }
                } else {
                    servers.append(server)
                }
            }
            try? await Task.sleep(for: .milliseconds(250))
            if Task.isCancelled { return nil }
        }

        servers.removeAll { !answered.contains($0.url) }
        if !servers.isEmpty { return .found }
        return isDenied ? .notAllowed : .nothingFound
    }
}

/// Jellyfin's own discovery: a question to everyone on UDP port 7359, answered with name and address.
private struct ServerQuestion {
    private let socket: Int32

    init?() {
        socket = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socket >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(socket, F_SETFL, O_NONBLOCK)
    }

    func close() { Darwin.close(socket) }

    func ask() {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(7359).bigEndian
        address.sin_addr.s_addr = Self.wifiBroadcastAddress ?? INADDR_BROADCAST
        let message = Array("Who is JellyfinServer?".utf8)
        withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = sendto(socket, message, message.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    /// Everything that has arrived since the last call.
    func answers() -> [ServerScanner.Server] {
        var servers: [ServerScanner.Server] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            var sender = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &sender) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(socket, &buffer, buffer.count, 0, $0, &length)
                }
            }
            guard count > 0 else { return servers }
            guard let json = try? JSONSerialization.jsonObject(with: Data(buffer[..<count])) as? [String: Any],
                  let name = json["Name"] as? String else { continue }
            // The address in the answer is often one only the server itself can reach (Docker); the
            // sender's is not. Only the port is taken from it.
            let ip = withUnsafeBytes(of: sender.sin_addr.s_addr) { $0.map(String.init).joined(separator: ".") }
            let port = (json["Address"] as? String).flatMap { URLComponents(string: $0)?.port } ?? 8096
            servers.append(.init(name: name, url: "http://\(ip):\(port)"))
        }
    }

    /// The address that reaches everyone on the Wi-Fi network (255.255.255.255 does not work on iOS).
    private static var wifiBroadcastAddress: in_addr_t? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var next = list
        while let interface = next?.pointee {
            next = interface.ifa_next
            guard String(cString: interface.ifa_name) == "en0",
                  let address = interface.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
                  let mask = interface.ifa_netmask else { continue }
            let number = { (pointer: UnsafeMutablePointer<sockaddr>) in
                pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            }
            return number(address) | ~number(mask)
        }
        return nil
    }
}
