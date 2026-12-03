import Foundation

/// A subtitle offered to AVPlayer as part of an HLS stream, so Apple's own player screen lists it
/// in its menu and draws it.
nonisolated struct HLSSubtitle: Sendable {
    var name: String
    var language: String?
    var isHearingImpaired: Bool
    /// The one to show from the start.
    var isChosen: Bool
    /// Position among the subtitle tracks inside the file, if `LocalRemux` reads it from there.
    var fileTrack: Int?
    /// Where the server hands it out, in the order to try.
    var requests: [URLRequest]
}

/// The choices under "Audio" in Apple's player screen: sound track, quality and subtitle delay.
/// Apple builds that menu from the stream ("custom media selection scheme" in the HLS draft): each
/// choice is a characteristic of the audio renditions listed here. They all stand for the sound that is
/// playing, so nothing changes by itself when one is picked; `LocalRemuxItem` hears of it.
nonisolated struct AppleMenu: Sendable {
    enum Pick: Equatable, Sendable { case audio(Int), quality(String), delay(Double) }

    struct Choice: Sendable {
        var id: String
        var name: String
        var language: String? = nil
    }

    struct Selector: Sendable {
        /// "audio", "quality" or "delay".
        var key: String
        var title: String
        var choices: [Choice]
        var current: String

        func characteristic(_ choice: Choice) -> String { AppleMenu.prefix + key + "." + choice.id }
    }

    /// Seconds; positive is later. Apple opens the list at its top, so it is short enough to show "off".
    static let delays: [Double] = [-5, -2, -1, -0.5, 0, 0.5, 1, 2, 5]

    private static let prefix = "com.baykatre.jellygo."

    static func pick(_ characteristic: String) -> Pick? {
        guard characteristic.hasPrefix(prefix) else { return nil }
        let parts = characteristic.dropFirst(prefix.count).split(separator: ".", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        switch parts[0] {
        case "audio": return Int(parts[1]).map { .audio($0) }
        case "quality": return .quality(parts[1])
        case "delay": return Double(parts[1]).map { .delay($0 / 1000) }
        default: return nil
        }
    }

    var selectors: [Selector]
    /// Of the sound that is playing.
    var language: String?
    /// The languages Apple may ask the names in. They are the same in all of them: the app's.
    var locales: [String]

    var delay: Double { selectors.first { $0.key == "delay" }.flatMap { Double($0.current) }.map { $0 / 1000 } ?? 0 }

    /// The lines for the master playlist.
    var media: String {
        func line(_ name: String, _ language: String?, _ characteristics: [String], isPlaying: Bool) -> String {
            var line = "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"audio\",NAME=\"\(name.replacingOccurrences(of: "\"", with: "'"))\""
            if let language { line += ",LANGUAGE=\"\(language)\"" }
            line += ",CHARACTERISTICS=\"\(characteristics.joined(separator: ","))\""
            // Never picked by iOS on its own.
            return line + (isPlaying ? ",DEFAULT=YES,AUTOSELECT=YES\n" : ",DEFAULT=NO,AUTOSELECT=NO\n")
        }
        func current(of selectors: [Selector]) -> [String] {
            selectors.compactMap { selector in
                selector.choices.first { $0.id == selector.current }.map(selector.characteristic)
            }
        }
        var lines = "#EXT-X-SESSION-DATA:DATA-ID=\"_hls.media-presentation-settings\",FORMAT=JSON,URI=\"menu.json\"\n"
        let others = selectors.filter { $0.key != "delay" }
        // The delay changes while the film plays on, so every one needs its own.
        if let delay = selectors.first(where: { $0.key == "delay" }) {
            for choice in delay.choices {
                lines += line("delay \(choice.name)", language, current(of: others) + [delay.characteristic(choice)],
                              isPlaying: choice.id == delay.current)
            }
        } else {
            lines += line("playing", language, current(of: others), isPlaying: true)
        }
        // The rest opens the film anew. One each is enough: it goes with every choice of the others.
        for selector in others {
            let rest = selectors.filter { $0.key != selector.key }.flatMap { other in other.choices.map(other.characteristic) }
            for choice in selector.choices where choice.id != selector.current {
                lines += line("\(selector.key) \(choice.name)", selector.key == "audio" ? choice.language : language,
                              [selector.characteristic(choice)] + rest, isPlaying: false)
            }
        }
        return lines
    }

    var json: Data? {
        func names(_ name: String) -> [String: String] {
            Dictionary(locales.map { ($0, name) }, uniquingKeysWith: { first, _ in first })
        }
        return try? JSONSerialization.data(withJSONObject: [[
            "TYPE": "AUDIO", "LANGUAGE-DISPLAY": "NONE",
            "MEDIA-PRESENTATION-SETTINGS": selectors.map { selector in [
                "SELECTOR": selector.key, "DISPLAY-NAMES": names(selector.title),
                "SETTINGS": selector.choices.map { [
                    "CHARACTERISTIC": selector.characteristic($0), "DISPLAY-NAMES": names($0.name)] as [String: Any] },
            ] as [String: Any] },
        ] as [String: Any]])
    }
}

nonisolated enum HLSSubtitles {
    /// The lines for the master playlist.
    static func media(_ subtitles: [HLSSubtitle]) -> String {
        // Apple's list shows a subtitle in a foreign language by that language alone, whatever its name is, and
        // adds "Closed Captions" to those marked as such. So only one of each language states it; the others
        // go by their names ("English (SDH)"), and iOS does not pick them by itself.
        var main: [String?: Int] = [:]
        for (i, subtitle) in subtitles.enumerated().reversed() where !subtitle.isHearingImpaired || main[subtitle.language] == nil {
            main[subtitle.language] = i
        }
        for (i, subtitle) in subtitles.enumerated() where subtitle.isChosen { main[subtitle.language] = i }
        return subtitles.enumerated().map { i, subtitle in
            // Without a language Apple calls the one it may pick "Unknown".
            let isMain = main[subtitle.language] == i && (subtitle.language != nil || subtitle.isChosen)
            var line = "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"subs\",NAME=\"\(subtitle.name.replacingOccurrences(of: "\"", with: "'"))\""
            if isMain, let language = subtitle.language { line += ",LANGUAGE=\"\(language)\"" }
            return line + ",DEFAULT=\(subtitle.isChosen ? "YES" : "NO"),AUTOSELECT=\(isMain ? "YES" : "NO"),FORCED=NO,URI=\"sub\(i).m3u8\"\n"
        }.joined()
    }

    /// "sub2.m3u8", "sub2.vtt", "sub2_17.vtt": subtitle and segment.
    static func numbers(in path: String) -> (subtitle: Int, segment: Int?)? {
        guard path.hasPrefix("sub") else { return nil }
        let numbers = path.dropFirst(3).prefix { $0 != "." }.split(separator: "_").compactMap { Int($0) }
        return numbers.isEmpty ? nil : (numbers[0], numbers.count > 1 ? numbers[1] : nil)
    }

    static func playlist(_ segments: [(uri: String, seconds: Double)]) -> Data {
        let target = Int((segments.map(\.seconds).max() ?? 0).rounded(.up))
        return Data(("#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:\(target)\n#EXT-X-PLAYLIST-TYPE:VOD\n"
            + segments.map { String(format: "#EXTINF:%.6f,\n", $0.seconds) + $0.uri + "\n" }.joined()
            + "#EXT-X-ENDLIST\n").utf8)
    }

    /// `mediaStart`: the time stamp the film's first second has inside the video segments.
    static func header(mediaStart: Double) -> Data {
        Data("WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:\(Int(mediaStart * 90_000)),LOCAL:00:00:00.000\n\n".utf8)
    }

    static func cues(_ lines: [SubtitleEntry], delay: Double = 0) -> Data {
        func time(_ seconds: Double) -> String {
            let ms = Int((max(0, seconds) * 1000).rounded())
            return String(format: "%02d:%02d:%02d.%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
        }
        return Data(lines.map { line in
            // AVPlayer stops the film over a line that takes no time.
            let start = max(0, line.start + delay), end = line.end + delay
            guard end - start >= 0.001 else { return "" }
            let text = line.text.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
                // An empty line would end the cue.
                .split(whereSeparator: \.isNewline).joined(separator: "\n")
            return "\(time(start)) --> \(time(end))\n\(text)\n\n"
        }.joined().utf8)
    }
}

/// Subtitles the server hands out as files. Each is fetched once, when AVPlayer first wants it.
nonisolated final class SubtitleFiles: @unchecked Sendable {
    private let requests: [[URLRequest]]
    private let condition = NSCondition()
    private var shownLater: Double
    private var lines: [Int: [SubtitleEntry]] = [:]
    private var loading: [Int: Task<Void, Never>] = [:]
    private var stopped = false

    init(_ subtitles: [HLSSubtitle], delay: Double) {
        requests = subtitles.map(\.requests)
        shownLater = delay
    }

    /// Seconds; positive is later. Goes for what AVPlayer asks for from now on, see `LocalRemuxItem`.
    var delay: Double {
        get { condition.lock(); defer { condition.unlock() }; return shownLater }
        set { condition.lock(); shownLater = newValue; condition.unlock() }
    }

    func stop() {
        condition.lock()
        stopped = true
        loading.values.forEach { $0.cancel() }
        condition.broadcast()
        condition.unlock()
    }

    /// Sends the whole subtitle. The server may need minutes to take it out of a large film.
    func send(_ i: Int, mediaStart: Double, _ send: (String, Data?) -> Bool) {
        guard send("begin text", nil), send("segment", HLSSubtitles.header(mediaStart: mediaStart)) else { return }
        condition.lock()
        if lines[i] == nil, loading[i] == nil, !stopped { loading[i] = Task { await self.load(i) } }
        while lines[i] == nil, !stopped {
            if condition.wait(until: Date().addingTimeInterval(1)) { continue }
            condition.unlock()
            let wanted = send("segment", Data("\n".utf8))
            condition.lock()
            if !wanted { condition.unlock(); return }
        }
        let found = lines[i] ?? [], delay = shownLater
        condition.unlock()
        if found.isEmpty || send("segment", HLSSubtitles.cues(found, delay: delay)) { _ = send("end", nil) }
    }

    private func load(_ i: Int) async {
        var found: [SubtitleEntry] = []
        for request in requests[i] where found.isEmpty && !Task.isCancelled {
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  request.url?.isFileURL == true || (response as? HTTPURLResponse)?.statusCode == 200 else { continue }
            let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
            found = SRTParser.parse(text)
            if found.isEmpty { found = VTTParser.parse(text) }
            if found.isEmpty { found = ASSParser.parse(text) }
        }
        finish(i, found)
    }

    private func finish(_ i: Int, _ found: [SubtitleEntry]) {
        condition.lock(); lines[i] = found; condition.broadcast(); condition.unlock()
    }
}

/// The server's HLS stream with our subtitles added: AVPlayer gets the master playlist from this
/// device, and everything else straight from the server. For AirPlay all of it comes through this
/// device: the television may not reach the server, and does not get to see the token.
nonisolated final class SubtitledStream: @unchecked Sendable {
    private let master: URL
    private let subtitles: [HLSSubtitle]
    private let files: SubtitleFiles
    private let duration: Double
    private let menu: AppleMenu?
    private let forAirPlay: Bool
    private var server: LocalRemuxServer?
    private let lock = NSLock()
    /// What the television was told to ask this device for.
    private var remote: [URL] = []
    private var places: [URL: Int] = [:]
    /// The parts of the film, and those this device already has or is fetching for the television.
    private var segments: [URL] = []
    private var ahead: [URL: Download] = [:]
    private var header: (url: URL, data: Data?, type: String?)?
    private let opening = DispatchGroup()
    private var stopped = false

    init?(master: URL, subtitles: [HLSSubtitle], menu: AppleMenu?, duration: Double, startSeconds: Double, forAirPlay: Bool) {
        guard !subtitles.isEmpty || menu != nil || forAirPlay, duration > 0 else { return nil }
        self.forAirPlay = forAirPlay
        self.menu = menu
        self.master = master
        self.subtitles = subtitles
        self.duration = duration
        files = SubtitleFiles(subtitles, delay: menu?.delay ?? 0)
        server = try? LocalRemuxServer(forAirPlay: forAirPlay) { [weak self] path, send in
            guard let self else { _ = send("", nil); return }
            self.respond(to: path, send)
        }
        if server == nil { return nil }
        if forAirPlay { DispatchQueue.global(qos: .userInitiated).async(group: opening) { self.open(at: startSeconds) } }
    }

    /// Asks for the part to start with before the television does. A television asks for the header first,
    /// and for that alone the server would begin to convert at the start of the film, only to begin again.
    private func open(at seconds: Double) {
        func lines(_ url: URL) -> [String] {
            String(decoding: Self.load(url).0 ?? Data(), as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
        }
        guard let variant = lines(master).first(where: { !$0.hasPrefix("#") }),
              let playlist = URL(string: variant, relativeTo: master)?.absoluteURL else { return }
        var found: [URL] = [], first = 0, end = 0.0, map: URL?
        for line in lines(playlist) {
            if line.hasPrefix("#EXTINF:") {
                if end <= seconds { first = found.count }
                end += Double(line.dropFirst(8).prefix { $0 != "," }) ?? 0
            } else if line.hasPrefix("#EXT-X-MAP:"), let uri = line.range(of: "URI=\"[^\"]+", options: .regularExpression) {
                map = URL(string: String(line[uri].dropFirst(5)), relativeTo: playlist)?.absoluteURL
            } else if !line.hasPrefix("#"), let url = URL(string: line, relativeTo: playlist)?.absoluteURL {
                found.append(url)
            }
        }
        guard found.indices.contains(first) else { return }
        lock.lock(); segments = found; lock.unlock()
        guard download(first)?.wait().0 != nil, let map else { return }
        let (data, type) = Self.load(map)
        lock.lock(); header = (map, data, type); lock.unlock()
    }

    /// Fetches the part after it too, while the television takes this one. Never before this one is here:
    /// the server would begin with whichever it hears of first.
    private func load(segment i: Int) -> (Data?, String?) {
        guard let found = download(i)?.wait(), found.0 != nil else { return (nil, nil) }
        lock.lock(); defer { lock.unlock() }
        if !stopped, ahead[segments[i]] != nil, i + 1 < segments.count, ahead[segments[i + 1]]?.hasFailed ?? true {
            ahead[segments[i + 1]] = Download(segments[i + 1])
        }
        return found
    }

    private func download(_ i: Int) -> Download? {
        lock.lock(); defer { lock.unlock() }
        guard !stopped, segments.indices.contains(i) else { return nil }
        // The television may still be taking the one before.
        let near = segments[max(i - 1, 0)...].prefix(i == 0 ? 2 : 3)
        for (url, download) in ahead where !near.contains(url) {
            download.cancel()
            ahead[url] = nil
        }
        if ahead[segments[i]]?.hasFailed ?? true { ahead[segments[i]] = Download(segments[i]) }
        return ahead[segments[i]]
    }

    var masterURL: URL { server!.url(for: "master.m3u8") }
    func appCameBack() { server?.checkListening() }
    func stop() {
        files.stop()
        server?.stop()
        lock.lock(); defer { lock.unlock() }
        stopped = true
        ahead.values.forEach { $0.cancel() }
        ahead = [:]
    }
    func delaySubtitles(_ seconds: Double) { files.delay = seconds }

    private func respond(to path: String, _ send: (String, Data?) -> Bool) {
        if path == "master.m3u8" {
            _ = send("application/vnd.apple.mpegurl", masterPlaylist())
        } else if path == "menu.json" {
            _ = send("application/json", menu?.json)
        } else if let (i, _) = HLSSubtitles.numbers(in: path), subtitles.indices.contains(i) {
            if path.hasSuffix(".m3u8") {
                _ = send("application/vnd.apple.mpegurl", HLSSubtitles.playlist([("sub\(i).vtt", duration)]))
            } else {
                // FFmpeg starts transport streams at ten seconds (as Jellyfin asks it to), MP4 at zero.
                let isTransportStream = master.query()?.lowercased().contains("segmentcontainer=ts") == true
                files.send(i, mediaStart: isTransportStream ? 10 : 0, send)
            }
        } else if path.hasPrefix("remote"), let url = remoteURL(path) {
            let (data, type) = loadForTelevision(url)
            if let data, data.starts(with: Data("#EXTM3U".utf8)) {
                let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
                _ = send("application/vnd.apple.mpegurl", Data((lines.map { address(in: String($0), of: url) }.joined(separator: "\n") + "\n").utf8))
            } else if let data {
                _ = send(type ?? "video/mp4", data)
            } else {
                _ = send("failed", nil)
            }
        } else {
            _ = send("", nil)
        }
    }

    private func loadForTelevision(_ url: URL) -> (Data?, String?) {
        guard url.pathExtension != "m3u8" else { return Self.load(url) }
        opening.wait()
        lock.lock(); let i = segments.firstIndex(of: url), header = header; lock.unlock()
        if let header, header.url == url, header.data != nil { return (header.data, header.type) }
        // Not once more if it was called off: the server would go back there.
        if let i { return load(segment: i) }
        return Self.load(url)
    }

    private static func load(_ url: URL) -> (Data?, String?) { Download(url).wait() }

    private final class Download: @unchecked Sendable {
        private let done = DispatchGroup()
        private var found: (Data?, String?)
        private var task: URLSessionTask?

        init(_ url: URL) {
            done.enter()
            task = URLSession.shared.dataTask(with: url) { [self] data, response, _ in
                if (response as? HTTPURLResponse)?.statusCode == 200 { found = (data, response?.mimeType) }
                done.leave()
            }
            task?.resume()
        }

        var hasFailed: Bool { done.wait(timeout: .now()) == .success && found.0 == nil }
        func wait() -> (Data?, String?) { done.wait(); return found }
        func cancel() { task?.cancel() }
    }

    /// "remote12.mp4"
    private func remoteURL(_ path: String) -> URL? {
        lock.lock(); defer { lock.unlock() }
        guard let i = Int(path.dropFirst(6).prefix { $0 != "." }), remote.indices.contains(i) else { return nil }
        return remote[i]
    }

    private func address(_ uri: String, of playlist: URL) -> String {
        guard let url = URL(string: uri, relativeTo: playlist)?.absoluteURL else { return uri }
        guard forAirPlay else { return url.absoluteString }
        lock.lock(); defer { lock.unlock() }
        let i = places[url] ?? remote.count
        if i == remote.count { remote.append(url); places[url] = i }
        return "remote\(i).\(url.pathExtension)"
    }

    private func address(in line: String, of playlist: URL) -> String {
        if let range = line.range(of: "URI=\"[^\"]+", options: .regularExpression) {
            return line.replacingCharacters(in: range, with: "URI=\"" + address(String(line[range].dropFirst(5)), of: playlist))
        }
        return line.hasPrefix("#") ? line : address(line, of: playlist)
    }

    private func masterPlaylist() -> Data? {
        guard let data = Self.load(master).0 else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        guard text.hasPrefix("#EXTM3U") else { return nil }
        var lines: [String] = []
        for line in text.split(whereSeparator: \.isNewline).map(String.init) {
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                lines.append(line + (subtitles.isEmpty ? "" : ",SUBTITLES=\"subs\"") + (menu == nil ? "" : ",AUDIO=\"audio\""))
            } else {
                lines.append(address(in: line, of: master))
            }
        }
        let media = (menu?.media ?? "") + HLSSubtitles.media(subtitles)
        return Data((lines[0] + "\n" + media + lines.dropFirst().joined(separator: "\n") + "\n").utf8)
    }
}
