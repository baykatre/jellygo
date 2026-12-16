import Foundation

// MARK: - Server

struct JellyfinServerInfo: Codable {
    let serverName: String
    let version: String
    let id: String

    enum CodingKeys: String, CodingKey {
        case serverName = "ServerName"
        case version = "Version"
        case id = "Id"
    }
}

// MARK: - QuickConnect

struct QuickConnectResult: Codable {
    let secret: String
    let code: String
    let authenticated: Bool

    enum CodingKeys: String, CodingKey {
        case secret = "Secret"
        case code = "Code"
        case authenticated = "Authenticated"
    }
}

// MARK: - Auth

struct JellyfinAuthResponse: Codable {
    let user: JellyfinUser
    let accessToken: String
    let serverId: String

    enum CodingKeys: String, CodingKey {
        case user = "User"
        case accessToken = "AccessToken"
        case serverId = "ServerId"
    }
}

struct JellyfinUser: Codable, Identifiable {
    let id: String
    let name: String
    let serverId: String?

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
        case serverId = "ServerId"
    }
}

// MARK: - Libraries

struct JellyfinLibrariesResponse: Codable {
    let items: [JellyfinLibrary]
    let totalRecordCount: Int

    enum CodingKeys: String, CodingKey {
        case items = "Items"
        case totalRecordCount = "TotalRecordCount"
    }
}

struct JellyfinLibrary: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let collectionType: String?

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
        case collectionType = "CollectionType"
    }
}

// MARK: - Media Items

struct JellyfinItemsResponse: Codable {
    let items: [JellyfinItem]
    let totalRecordCount: Int

    enum CodingKeys: String, CodingKey {
        case items = "Items"
        case totalRecordCount = "TotalRecordCount"
    }
}

struct JellyfinItem: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let type: String
    let overview: String?
    let productionYear: Int?
    let communityRating: Double?
    let criticRating: Double?
    let runTimeTicks: Int64?
    let seriesName: String?
    let seriesId: String?
    let seasonName: String?
    let indexNumber: Int?
    let parentIndexNumber: Int?
    var userData: JellyfinUserData?
    let imageBlurHashes: [String: [String: String]]?
    let primaryImageAspectRatio: Double?
    let genres: [String]?
    let officialRating: String?
    let taglines: [String]?
    let people: [JellyfinPerson]?
    let premiereDate: String?
    let mediaStreams: [JellyfinMediaStream]?
    let mediaSources: [JellyfinMediaSource]?
    let childCount: Int?
    let providerIds: [String: String]?
    let endDate: String?
    let productionLocations: [String]?
    let imageTags: [String: String]?
    let backdropImageTags: [String]?
    let channelNumber: String?
    let currentProgram: JellyfinProgram?

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
        case type = "Type"
        case overview = "Overview"
        case productionYear = "ProductionYear"
        case communityRating = "CommunityRating"
        case criticRating = "CriticRating"
        case runTimeTicks = "RunTimeTicks"
        case seriesName = "SeriesName"
        case seriesId = "SeriesId"
        case seasonName = "SeasonName"
        case indexNumber = "IndexNumber"
        case parentIndexNumber = "ParentIndexNumber"
        case userData = "UserData"
        case imageBlurHashes = "ImageBlurHashes"
        case primaryImageAspectRatio = "PrimaryImageAspectRatio"
        case genres = "Genres"
        case officialRating = "OfficialRating"
        case taglines = "Taglines"
        case people = "People"
        case premiereDate = "PremiereDate"
        case mediaStreams = "MediaStreams"
        case mediaSources = "MediaSources"
        case childCount = "ChildCount"
        case providerIds = "ProviderIds"
        case endDate = "EndDate"
        case productionLocations = "ProductionLocations"
        case imageTags = "ImageTags"
        case backdropImageTags = "BackdropImageTags"
        case channelNumber = "ChannelNumber"
        case currentProgram = "CurrentProgram"
    }

    var runtimeMinutes: Int? {
        guard let ticks = runTimeTicks else { return nil }
        return Int(ticks / 10_000_000 / 60)
    }

    var videoResolution: String? {
        guard let stream = mediaStreams?.first(where: { $0.isVideo }),
              let height = stream.height else { return nil }
        if height >= 2160 { return "4K" }
        if height >= 1080 { return "1080p" }
        if height >= 720  { return "720p" }
        return "\(height)p"
    }

    var formattedPremiereDate: String? {
        guard let raw = premiereDate else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) {
            let out = DateFormatter()
            out.dateStyle = .medium
            out.timeStyle = .none
            out.locale = AppState.textLocale
            return out.string(from: date)
        }
        return String(raw.prefix(10))
    }

    var isMovie: Bool { type == "Movie" }
    var isSeries: Bool { type == "Series" }
    var isEpisode: Bool { type == "Episode" }
    var isSeason: Bool { type == "Season" }
    var isChannel: Bool { type == "TvChannel" }

    var hasBackdropImage: Bool {
        if let tags = backdropImageTags, !tags.isEmpty { return true }
        return false
    }

    var hasLogoImage: Bool {
        imageTags?["Logo"] != nil
    }
}

// MARK: - Live TV Program

struct JellyfinProgram: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let overview: String?
    let startDate: String?
    let endDate: String?
    let episodeTitle: String?
    let channelId: String?

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
        case overview = "Overview"
        case startDate = "StartDate"
        case endDate = "EndDate"
        case episodeTitle = "EpisodeTitle"
        case channelId = "ChannelId"
    }

    var formattedTimeRange: String? {
        guard let start = startDate, let end = endDate else { return nil }
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let s = fmt.date(from: start), let e = fmt.date(from: end) else { return nil }
        let tf = DateFormatter()
        tf.dateFormat = "HH:mm"
        tf.locale = AppState.textLocale
        return "\(tf.string(from: s)) - \(tf.string(from: e))"
    }

    var progress: Double? {
        guard let start = startDate, let end = endDate else { return nil }
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let s = fmt.date(from: start), let e = fmt.date(from: end) else { return nil }
        let now = Date()
        let total = e.timeIntervalSince(s)
        guard total > 0 else { return nil }
        let elapsed = now.timeIntervalSince(s)
        return max(0, min(1, elapsed / total))
    }
}

struct JellyfinPerson: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let role: String?
    let type: String
    let primaryImageTag: String?

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
        case role = "Role"
        case type = "Type"
        case primaryImageTag = "PrimaryImageTag"
    }
}

struct JellyfinUserData: Codable, Hashable {
    var playbackPositionTicks: Int64?
    var played: Bool?
    var isFavorite: Bool?
    let playCount: Int?
    /// ISO 8601, as the server sends it (see `lastPlayed`).
    var lastPlayedDate: String? = nil

    enum CodingKeys: String, CodingKey {
        case lastPlayedDate = "LastPlayedDate"
        case playbackPositionTicks = "PlaybackPositionTicks"
        case played = "Played"
        case isFavorite = "IsFavorite"
        case playCount = "PlayCount"
    }

    /// When the server last saw this item played, on any device (whole seconds).
    var lastPlayed: Date? {
        // .NET sends seven fraction digits, which ISO8601DateFormatter does not read.
        guard let lastPlayedDate, lastPlayedDate.count >= 19 else { return nil }
        return ISO8601DateFormatter().date(from: lastPlayedDate.prefix(19) + "Z")
    }

    var resumePositionSeconds: Double? {
        guard let ticks = playbackPositionTicks, ticks > 0 else { return nil }
        return Double(ticks) / 10_000_000
    }
}

// MARK: - Playback

struct JellyfinPlaybackInfo: Codable {
    let mediaSources: [JellyfinMediaSource]
    let playSessionId: String?

    enum CodingKeys: String, CodingKey {
        case mediaSources = "MediaSources"
        case playSessionId = "PlaySessionId"
    }
}

struct JellyfinMediaSource: Codable, Identifiable, Hashable {
    let id: String
    let name: String?
    let path: String?
    let container: String?
    let size: Int64?
    let mediaStreams: [JellyfinMediaStream]?
    let supportsDirectPlay: Bool?
    let supportsDirectStream: Bool?
    let transcodingUrl: String?
    let transcodeReasons: [String]?
    let liveStreamId: String?
    let openToken: String?
    let defaultAudioStreamIndex: Int?

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
        case path = "Path"
        case container = "Container"
        case size = "Size"
        case mediaStreams = "MediaStreams"
        case supportsDirectPlay = "SupportsDirectPlay"
        case supportsDirectStream = "SupportsDirectStream"
        case transcodingUrl = "TranscodingUrl"
        case transcodeReasons = "TranscodeReasons"
        case liveStreamId = "LiveStreamId"
        case openToken = "OpenToken"
        case defaultAudioStreamIndex = "DefaultAudioStreamIndex"
    }
}

struct JellyfinMediaStream: Codable, Hashable {
    let type: String
    let index: Int
    let language: String?
    let displayTitle: String?
    let codec: String?
    let isDefault: Bool?
    let isForced: Bool?
    let isExternal: Bool?
    let supportsExternalStream: Bool?
    let deliveryMethod: String?
    let height: Int?
    let width: Int?
    let bitRate: Int?
    let bitDepth: Int?
    let videoRange: String?
    let videoRangeType: String?
    let colorSpace: String?
    let colorTransfer: String?
    let profile: String?
    /// Sample-entry tag of the stream ("hvc1", "hev1", "avc1" ...).
    let codecTag: String?

    enum CodingKeys: String, CodingKey {
        case type = "Type"
        case index = "Index"
        case language = "Language"
        case displayTitle = "DisplayTitle"
        case codec = "Codec"
        case isDefault = "IsDefault"
        case isForced = "IsForced"
        case isExternal = "IsExternal"
        case supportsExternalStream = "SupportsExternalStream"
        case deliveryMethod = "DeliveryMethod"
        case height = "Height"
        case width = "Width"
        case bitRate = "BitRate"
        case bitDepth = "BitDepth"
        case videoRange = "VideoRange"
        case videoRangeType = "VideoRangeType"
        case colorSpace = "ColorSpace"
        case colorTransfer = "ColorTransfer"
        case profile = "Profile"
        case codecTag = "CodecTag"
    }

    var isAudio: Bool { type == "Audio" }
    var isSubtitle: Bool { type == "Subtitle" }
    var isVideo: Bool { type == "Video" }

    /// Human-readable language name, preserving accessibility/special tags but stripping codec info.
    /// e.g. "English - SRT External" → "English", "Japanese - Audio Description - AAC" → "Japanese (AD)"
    var languageName: String? {
        let tags = Self.extractTags(from: displayTitle)
        // Resolve base language name from ISO code
        var base: String?
        if let lang = language {
            let locale = AppState.textLocale
            if let name = locale.localizedString(forLanguageCode: lang), name != lang {
                base = name
            }
        }
        // Fallback: take text before first " - " from displayTitle
        if base == nil, let dt = displayTitle, let dash = dt.range(of: " - ") {
            let prefix = String(dt[dt.startIndex..<dash.lowerBound]).trimmingCharacters(in: .whitespaces)
            if !prefix.isEmpty { base = prefix }
        }
        if base == nil { base = displayTitle ?? language }
        guard let name = base else { return nil }
        return tags.isEmpty ? name : "\(name) (\(tags.joined(separator: ", ")))"
    }

    /// Detects accessibility/special tags from displayTitle.
    private static func extractTags(from title: String?) -> [String] {
        guard let t = title?.lowercased() else { return [] }
        var tags: [String] = []
        if t.contains("audio description") || t.contains("descriptive") { tags.append("AD") }
        if t.contains("commentary") { tags.append(String(localized: "Commentary", bundle: AppState.currentBundle)) }
        if t.contains("sdh") { tags.append("SDH") }
        if t.contains("forced") { tags.append(String(localized: "Forced", bundle: AppState.currentBundle)) }
        if t.contains("hearing impaired") || t.contains("hi)") || t.contains("[hi]") { tags.append("HI") }
        if t.contains("dubb") { tags.append(String(localized: "Dub", bundle: AppState.currentBundle)) }
        return tags
    }

    /// Label for audio stream selection (e.g. "English", "Japanese (AD)", "Turkish - 5.1")
    var audioLabel: String {
        let name = languageName ?? displayTitle ?? language ?? String(localized: "Unknown", bundle: AppState.currentBundle)
        if codec?.lowercased().contains("truehd") == true {
            return "\(name) (TrueHD)"
        }
        return name
    }

    /// True if this subtitle is SDH or Hearing Impaired (detected from displayTitle).
    var isSDH: Bool {
        let t = (displayTitle ?? "").lowercased()
        return t.contains("sdh") || t.contains("hearing impaired") || t.contains("hi)") || t.contains("[hi]")
    }

    /// Picture based (PGS, VobSub, DVB): there is no text to fetch. Jellyfin answers a text request
    /// with an error, after extracting every subtitle of the file first.
    var isImageSubtitle: Bool {
        let codec = (codec ?? "").lowercased()
        return isSubtitle && ["pgs", "vobsub", "dvdsub", "dvd_sub", "dvbsub", "dvb_sub", "xsub"].contains { codec.contains($0) }
    }

    /// True if Jellyfin can serve this subtitle as an external SRT file.
    var canDownloadAsSRT: Bool {
        guard isSubtitle else { return false }
        // If the server explicitly says it supports external stream, trust that.
        if let sup = supportsExternalStream { return sup }
        // Otherwise exclude known image-based codecs that can't be converted to SRT.
        let imageBased = ["hdmv_pgs_subtitle", "pgs", "vobsub", "dvd_subtitle", "dvbsub"]
        if let codec = codec?.lowercased(), imageBased.contains(codec) { return false }
        return true
    }
}

// MARK: - Search

struct JellyfinSearchResponse: Codable {
    let searchHints: [JellyfinSearchHint]
    let totalRecordCount: Int

    enum CodingKeys: String, CodingKey {
        case searchHints = "SearchHints"
        case totalRecordCount = "TotalRecordCount"
    }
}

struct JellyfinSearchHint: Codable, Identifiable, Hashable {
    let itemId: String
    let name: String
    let type: String
    let productionYear: Int?
    let series: String?

    var id: String { itemId }

    enum CodingKeys: String, CodingKey {
        case itemId = "ItemId"
        case name = "Name"
        case type = "Type"
        case productionYear = "ProductionYear"
        case series = "Series"
    }
}

extension JellyfinItem {
    init(fromHint hint: JellyfinSearchHint) {
        self.id = hint.itemId
        self.name = hint.name
        self.type = hint.type
        self.overview = nil
        self.productionYear = hint.productionYear
        self.communityRating = nil
        self.criticRating = nil
        self.runTimeTicks = nil
        self.seriesName = hint.series
        self.seriesId = nil
        self.seasonName = nil
        self.indexNumber = nil
        self.parentIndexNumber = nil
        self.userData = nil
        self.imageBlurHashes = nil
        self.primaryImageAspectRatio = nil
        self.genres = nil
        self.officialRating = nil
        self.taglines = nil
        self.people = nil
        self.premiereDate = nil
        self.mediaStreams = nil
        self.mediaSources = nil
        self.childCount = nil
        self.providerIds = nil
        self.endDate = nil
        self.productionLocations = nil
        self.imageTags = nil
        self.backdropImageTags = nil
        self.channelNumber = nil
        self.currentProgram = nil
    }
}


// MARK: - Genres

struct JellyfinGenre: Codable, Hashable, Identifiable {
    let id: String
    let name: String
    let movieCount: Int?
    let seriesCount: Int?
    let childCount: Int?

    var titleCount: Int { (movieCount ?? 0) + (seriesCount ?? 0) + (movieCount == nil && seriesCount == nil ? (childCount ?? 0) : 0) }

    enum CodingKeys: String, CodingKey {
        case id = "Id", name = "Name", movieCount = "MovieCount", seriesCount = "SeriesCount", childCount = "ChildCount"
    }
}

struct JellyfinGenresResponse: Codable {
    let items: [JellyfinGenre]
    enum CodingKeys: String, CodingKey { case items = "Items" }
}
