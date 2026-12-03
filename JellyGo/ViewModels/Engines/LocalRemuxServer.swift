import Foundation
import Network

/// The tiny HTTP server AVPlayer reads `LocalRemux` through. It listens on this device only
/// (loopback), or for AirPlay on the local network: there the television fetches the film itself.
/// Every path starts with a random key so nobody else can read it.
nonisolated final class LocalRemuxServer: @unchecked Sendable {
    /// Answers one path through `send(type, data)`:
    /// a complete body (`data` with its media type); or "begin" ("begin text"), "segment" parts and "end";
    /// "failed" breaks the connection off, so AVPlayer does not take a cut segment for a whole one.
    typealias Handler = (_ path: String, _ send: (_ type: String, _ data: Data?) -> Bool) -> Void

    private let handler: Handler
    private let host: String
    private let key = UUID().uuidString
    private let queue = DispatchQueue(label: "jellygo.remux.http", qos: .userInitiated, attributes: .concurrent)
    private let lock = NSLock()
    private var listener: NWListener?
    private var port: NWEndpoint.Port = .any
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var stopped = false

    struct NotListening: Error {}

    init(forAirPlay: Bool = false, handler: @escaping Handler) throws {
        guard let host = forAirPlay ? Self.networkAddress : "127.0.0.1" else { throw NotListening() }
        self.host = host
        self.handler = handler
        try listen()
    }

    func url(for path: String) -> URL { URL(string: "http://\(host):\(port.rawValue)/\(key)/\(path)")! }

    /// This device in the Wi-Fi (or Ethernet). Not the address of a VPN, where no television is.
    private static var networkAddress: String? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return nil }
        defer { freeifaddrs(first) }
        var found: [String: String] = [:]
        for entry in sequence(first: first, next: { $0?.pointee.ifa_next }) {
            guard let interface = entry?.pointee, let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  interface.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let name = String(cString: interface.ifa_name)
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard name.hasPrefix("en"), getnameinfo(address, socklen_t(address.pointee.sa_len), &text, socklen_t(text.count),
                                                    nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let number = String(cString: text)
            if !number.hasPrefix("169.254.") { found[name] = number }
        }
        return found["en0"] ?? found.min { $0.key < $1.key }?.value
    }

    func stop() {
        lock.lock()
        stopped = true
        let open = Array(connections.values)
        connections = [:]
        let listener = listener
        self.listener = nil
        lock.unlock()
        listener?.cancel()
        open.forEach { $0.cancel() }
    }

    /// Connects to itself and listens anew on the same port if that does not work.
    func checkListening() {
        queue.async { [self] in
            lock.lock(); let skip = stopped; lock.unlock()
            guard !skip else { return }
            let reached = DispatchSemaphore(value: 0)
            let probe = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
            probe.stateUpdateHandler = { if case .ready = $0 { reached.signal() } }
            probe.start(queue: queue)
            let works = reached.wait(timeout: .now() + 1) == .success
            probe.cancel()
            guard !works else { return }
            lock.lock(); let old = listener; listener = nil; lock.unlock()
            old?.cancel()
            try? listen()
        }
    }

    private func listen() throws {
        let parameters = NWParameters.tcp
        if host == "127.0.0.1" { parameters.requiredInterfaceType = .loopback }
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters, on: port)
        let settled = DispatchSemaphore(value: 0)
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: settled.signal()
            default: break
            }
        }
        listener.start(queue: queue)
        guard settled.wait(timeout: .now() + 3) == .success, case .ready = listener.state, let port = listener.port else {
            listener.cancel()
            throw NotListening()
        }
        lock.lock()
        self.port = port
        let unwanted = stopped
        if !unwanted { self.listener = listener }
        lock.unlock()
        if unwanted { listener.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        lock.lock()
        let refuse = stopped
        if !refuse { connections[ObjectIdentifier(connection)] = connection }
        lock.unlock()
        guard !refuse else { connection.cancel(); return }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let connection else { return }
            switch state {
            case .failed: connection.cancel()
            case .cancelled:
                self?.lock.lock()
                self?.connections[ObjectIdentifier(connection)] = nil
                self?.lock.unlock()
            default: break
            }
        }
        connection.start(queue: queue)
        receive(connection, Data())
    }

    private func receive(_ connection: NWConnection, _ earlier: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, finished, error in
            guard let self, let data, error == nil, earlier.count < 256 * 1024 else { connection.cancel(); return }
            let request = earlier + data
            guard let end = request.range(of: Data("\r\n\r\n".utf8)) else {
                if finished { connection.cancel() } else { receive(connection, request) }
                return
            }
            let line = String(decoding: request[..<end.lowerBound], as: UTF8.self).prefix { $0 != "\r\n" && $0 != "\r" }
            let words = line.split(separator: " ")
            // Segments block while they are produced, so each answer gets its own block.
            queue.async {
                if self.answer(connection, words.count > 1 ? String(words[1]) : "/") { self.receive(connection, Data()) }
            }
        }
    }

    /// True if the connection can take another request.
    private func answer(_ connection: NWConnection, _ path: String) -> Bool {
        let prefix = "/\(key)/"
        guard path.hasPrefix(prefix) else {
            return send(connection, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n".utf8))
        }
        var usable = true
        handler(String(path.dropFirst(prefix.count))) { type, data in
            switch type {
            case "begin", "begin text":
                // Subtitles are asked for again when their delay changes.
                let media = type == "begin" ? "video/mp4" : "text/vtt\r\nCache-Control: no-store"
                usable = send(connection, Data("HTTP/1.1 200 OK\r\nContent-Type: \(media)\r\nTransfer-Encoding: chunked\r\n\r\n".utf8))
            case "segment":
                let body = data ?? Data()
                usable = send(connection, Data((String(body.count, radix: 16) + "\r\n").utf8) + body + Data("\r\n".utf8))
            case "end":
                usable = send(connection, Data("0\r\n\r\n".utf8))
                if !usable { connection.cancel() }
            case "failed":
                usable = false
                connection.cancel()
            default:
                guard let data else {
                    usable = send(connection, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n".utf8))
                    break
                }
                usable = send(connection, Data("HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(data.count)\r\n\r\n".utf8) + data)
            }
            return usable
        }
        return usable
    }

    private func send(_ connection: NWConnection, _ data: Data) -> Bool {
        let sent = DispatchSemaphore(value: 0)
        let outcome = Outcome()
        connection.send(content: data, completion: .contentProcessed { error in
            outcome.ok = error == nil
            sent.signal()
        })
        sent.wait()
        return outcome.ok
    }

    private final class Outcome: @unchecked Sendable { var ok = false }
}
