import SwiftUI
import UIKit

// MARK: - Server Data

/// What the server knows for scrubbing: its picture sheets per media source, and the chapters.
struct ScrubbingPreviewInfo: Decodable {
    /// Media source id → picture width → sheet layout.
    let trickplay: [String: [String: ScrubbingSheetLayout]]?
    let chapters: [ScrubbingChapter]?

    enum CodingKeys: String, CodingKey {
        case trickplay = "Trickplay"
        case chapters = "Chapters"
    }
}

/// Every sheet is a grid of `tileWidth` × `tileHeight` frames of `width` × `height` pixels,
/// one frame every `interval` milliseconds.
struct ScrubbingSheetLayout: Decodable {
    let width: Int
    let height: Int
    let tileWidth: Int
    let tileHeight: Int
    let thumbnailCount: Int
    let interval: Int

    enum CodingKeys: String, CodingKey {
        case width = "Width", height = "Height", tileWidth = "TileWidth", tileHeight = "TileHeight"
        case thumbnailCount = "ThumbnailCount", interval = "Interval"
    }
}

struct ScrubbingChapter: Decodable {
    let startPositionTicks: Int64
    let name: String?

    enum CodingKeys: String, CodingKey {
        case startPositionTicks = "StartPositionTicks"
        case name = "Name"
    }
}

// MARK: - Loader

/// Pictures and chapter names for the time under the finger while scrubbing.
@Observable
final class ScrubbingPreviews {
    private(set) var hasPictures = false
    /// Width over height of one picture.
    private(set) var aspect: CGFloat = 16 / 9

    @ObservationIgnored private var server: (url: String, token: String) = ("", "")
    @ObservationIgnored private var itemId = ""
    @ObservationIgnored private var mediaSourceId = ""
    @ObservationIgnored private var layout: ScrubbingSheetLayout?
    @ObservationIgnored private var chapters: [(start: Double, name: String)] = []
    /// Sheets decoded and ready, the last used last. A sheet is a few megabytes once decoded.
    @ObservationIgnored private var sheets: [(index: Int, image: CGImage)] = []
    @ObservationIgnored private var loading: Set<Int> = []
    @ObservationIgnored private var failed: Set<Int> = []
    /// Changes when a sheet arrives, so the card asks again.
    private(set) var sheetsArrived = 0

    private static let keptSheets = 3
    /// Sharp enough for the card on a 3× screen without loading more than it shows.
    private static let preferredWidth = 480

    func load(itemId: String, mediaSourceId: String?, appState: AppState) async {
        reset()
        guard !appState.serverURL.isEmpty, !appState.token.isEmpty else { return }
        guard let info = try? await JellyfinAPI.shared.getScrubbingPreviews(
            serverURL: appState.serverURL, itemId: itemId, userId: appState.userId, token: appState.token)
        else { return }
        guard !Task.isCancelled else { return }

        server = (appState.serverURL, appState.token)
        self.itemId = itemId
        chapters = (info.chapters ?? [])
            .compactMap { c in c.name.flatMap { $0.isEmpty ? nil : (Double(c.startPositionTicks) / 10_000_000, $0) } }
            .sorted { $0.start < $1.start }

        let sources = info.trickplay ?? [:]
        guard let source = mediaSourceId.flatMap({ sources[$0] }) != nil ? mediaSourceId : sources.keys.first,
              let widths = sources[source], !widths.isEmpty else { return }
        let all = widths.values.filter { $0.thumbnailCount > 0 && $0.interval > 0 && $0.height > 0 }
        guard let best = all.filter({ $0.width <= Self.preferredWidth }).max(by: { $0.width < $1.width })
                ?? all.min(by: { $0.width < $1.width }) else { return }
        self.mediaSourceId = source
        layout = best
        aspect = CGFloat(best.width) / CGFloat(best.height)
        hasPictures = true
    }

    func reset() {
        hasPictures = false
        layout = nil
        chapters = []
        sheets = []
        loading = []
        failed = []
    }

    /// The name of the chapter playing at `seconds`, when the file has more than one.
    func chapterName(at seconds: Double) -> String? {
        guard chapters.count > 1 else { return nil }
        return chapters.last(where: { $0.start <= seconds + 0.5 })?.name
    }

    /// The picture for `seconds`; nil while its sheet is still on the way (it is asked for here).
    func picture(at seconds: Double) -> UIImage? {
        _ = sheetsArrived
        guard let layout else { return nil }
        let perSheet = layout.tileWidth * layout.tileHeight
        let frame = max(0, min(layout.thumbnailCount - 1, Int(seconds * 1000) / layout.interval))
        let sheet = frame / perSheet
        guard let image = cachedSheet(sheet) else {
            fetch(sheet)
            return nil
        }
        // The next sheet too, so scrubbing forward does not wait at its edge.
        if (frame % perSheet) > perSheet / 2, (sheet + 1) * perSheet < layout.thumbnailCount { fetch(sheet + 1) }

        let cell = frame % perSheet
        let rect = CGRect(x: (cell % layout.tileWidth) * layout.width, y: (cell / layout.tileWidth) * layout.height,
                          width: layout.width, height: layout.height)
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !rect.isEmpty, let cut = image.cropping(to: rect) else { return nil }
        return UIImage(cgImage: cut)
    }

    private func cachedSheet(_ index: Int) -> CGImage? {
        guard let at = sheets.firstIndex(where: { $0.index == index }) else { return nil }
        let entry = sheets.remove(at: at)
        sheets.append(entry)
        return entry.image
    }

    private func fetch(_ index: Int) {
        guard let layout, !loading.contains(index), !failed.contains(index),
              !sheets.contains(where: { $0.index == index }) else { return }
        loading.insert(index)
        let (url, token, item, source) = (server.url, server.token, itemId, mediaSourceId)
        Task {
            let data = try? await JellyfinAPI.shared.scrubbingSheet(
                serverURL: url, itemId: item, mediaSourceId: source, width: layout.width, index: index, token: token)
            // Decoding a whole sheet takes a while: not on the main thread.
            let image = await Task.detached(priority: .userInitiated) {
                data.flatMap { UIImage(data: $0)?.preparingForDisplay() }
            }.value
            guard item == itemId else { return }   // another film started meanwhile
            loading.remove(index)
            guard let cg = image?.cgImage else { failed.insert(index); return }
            sheets.append((index, cg))
            if sheets.count > Self.keptSheets { sheets.removeFirst() }
            sheetsArrived += 1
        }
    }
}

// MARK: - Card

/// The picture under the finger, with the time and the chapter below it.
struct ScrubbingPreviewCard: View {
    let picture: UIImage?
    let aspect: CGFloat
    let width: CGFloat
    let time: String
    let chapter: String?

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Color.black.opacity(0.35)
                if let picture {
                    Image(uiImage: picture).resizable().aspectRatio(contentMode: .fill)
                }
            }
            .frame(width: width, height: width / aspect)
            .clipShape(.rect(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.85), lineWidth: 1.5) }
            .shadow(color: .black.opacity(0.4), radius: 8, y: 2)

            ScrubbingTimeLabel(time: time, chapter: chapter)
        }
    }
}

/// "1:12:40 · Chapter 3": on its own when there are no pictures.
struct ScrubbingTimeLabel: View {
    let time: String
    let chapter: String?

    var body: some View {
        HStack(spacing: 5) {
            Text(time).monospacedDigit()
            if let chapter {
                Text("·")
                Text(chapter).lineLimit(1)
            }
        }
        .scaledFont(13, weight: .semibold, upTo: 20)
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.6), radius: 3)
    }
}
