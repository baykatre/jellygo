import Foundation

// MARK: - Errors

enum JellyfinAPIError: LocalizedError {
    case invalidURL
    case networkError(Error)
    case unauthorized
    case serverError(Int)
    case decodingError(Error)
    case notAJellyfinServer

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return AppState.currentBundle.localizedString(forKey: "Invalid server address", value: nil, table: nil)
        case .networkError(let e):
            return String(format: AppState.currentBundle.localizedString(forKey: "Connection error: %@", value: nil, table: nil), e.localizedDescription)
        case .unauthorized:
            return AppState.currentBundle.localizedString(forKey: "Invalid username or password", value: nil, table: nil)
        case .serverError(let c):
            return String(format: AppState.currentBundle.localizedString(forKey: "Server error: %d", value: nil, table: nil), c)
        case .decodingError:
            return AppState.currentBundle.localizedString(forKey: "Could not read server response", value: nil, table: nil)
        case .notAJellyfinServer:
            return AppState.currentBundle.localizedString(forKey: "This is not a Jellyfin server", value: nil, table: nil)
        }
    }
}

// MARK: - API Client

final class JellyfinAPI {
    static let shared = JellyfinAPI()

    private let clientName = "JellyGo"
    private let clientVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    private let deviceName = "iPhone"

    private lazy var deviceId: String = {
        if let stored = UserDefaults.standard.string(forKey: "jellygo.deviceId") {
            return stored
        }
        let newId = UUID().uuidString
        UserDefaults.standard.set(newId, forKey: "jellygo.deviceId")
        return newId
    }()

    private init() {}

    // MARK: - Helpers

    private func authHeader(token: String? = nil) -> String {
        var h = "MediaBrowser Client=\"\(clientName)\", Device=\"\(deviceName)\", DeviceId=\"\(deviceId)\", Version=\"\(clientVersion)\""
        if let token { h += ", Token=\"\(token)\"" }
        return h
    }

    /// Internal (not private) so `JellyfinAPI+LiveTvAdmin.swift` can reuse the auth header.
    func baseRequest(url: URL, token: String? = nil) -> URLRequest {
        var req = URLRequest(url: url)
        req.setValue(authHeader(token: token), forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return req
    }

    private func buildURL(_ base: URL, path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        guard var comps = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false) else {
            throw JellyfinAPIError.invalidURL
        }
        if !queryItems.isEmpty { comps.queryItems = queryItems }
        guard let url = comps.url else { throw JellyfinAPIError.invalidURL }
        return url
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw JellyfinAPIError.decodingError(error)
        }
    }

    private func perform(_ request: URLRequest, cacheTTL: TimeInterval? = nil) async throws -> Data {
        // Block all API calls when manual offline mode is active
        if await MainActor.run(body: { AppState.shared?.manualOffline ?? false }) {
            throw JellyfinAPIError.networkError(URLError(.notConnectedToInternet))
        }

        // Cache lookup — sadece GET istekleri için
        let isGet = request.httpMethod == nil || request.httpMethod == "GET"
        if let ttl = cacheTTL, isGet, let url = request.url,
           let cached = APICache.shared.get(for: url) {
            return cached
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw JellyfinAPIError.networkError(URLError(.badServerResponse))
            }
            switch http.statusCode {
            case 200...299:
                // Cache'e yaz
                if let ttl = cacheTTL, isGet, let url = request.url {
                    APICache.shared.set(data, for: url, ttl: ttl)
                }
                return data
            case 401, 403:  throw JellyfinAPIError.unauthorized
            default:        throw JellyfinAPIError.serverError(http.statusCode)
            }
        } catch let error as JellyfinAPIError {
            throw error
        } catch {
            throw JellyfinAPIError.networkError(error)
        }
    }

    // MARK: - Auth

    func checkServer(url: String) async throws -> JellyfinServerInfo {
        guard let base = URL(string: url) else { throw JellyfinAPIError.invalidURL }
        let endpoint = base.appendingPathComponent("System/Info/Public")
        var req = baseRequest(url: endpoint)
        // A wrong address must not leave the entry screen waiting for the usual minute.
        req.timeoutInterval = 15
        do {
            let data = try await perform(req)
            return try decode(JellyfinServerInfo.self, from: data)
        } catch JellyfinAPIError.decodingError {
            throw JellyfinAPIError.notAJellyfinServer
        } catch JellyfinAPIError.serverError {
            throw JellyfinAPIError.notAJellyfinServer
        }
    }

    // MARK: - QuickConnect

    func quickConnectEnabled(serverURL: String) async throws -> Bool {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        let url = base.appendingPathComponent("QuickConnect/Enabled")
        let req = baseRequest(url: url)
        let data = try await perform(req)
        // Response is a plain JSON boolean: true or false
        return (try? JSONDecoder().decode(Bool.self, from: data)) ?? false
    }

    func quickConnectInitiate(serverURL: String) async throws -> QuickConnectResult {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        let url = base.appendingPathComponent("QuickConnect/Initiate")
        var req = baseRequest(url: url)
        req.httpMethod = "POST"
        let data = try await perform(req)
        return try decode(QuickConnectResult.self, from: data)
    }

    func quickConnectCheck(serverURL: String, secret: String) async throws -> Bool {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        let url = try buildURL(base, path: "QuickConnect/Connect", queryItems: [
            URLQueryItem(name: "Secret", value: secret)
        ])
        let req = baseRequest(url: url)
        let data = try await perform(req)
        let result = try decode(QuickConnectResult.self, from: data)
        return result.authenticated
    }

    func quickConnectAuthenticate(serverURL: String, secret: String) async throws -> JellyfinAuthResponse {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        let url = base.appendingPathComponent("Users/AuthenticateWithQuickConnect")
        var req = baseRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = try? JSONEncoder().encode(["Secret": secret])
        let data = try await perform(req)
        return try decode(JellyfinAuthResponse.self, from: data)
    }

    func quickConnectAuthorize(serverURL: String, code: String, token: String) async throws {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        let url = try buildURL(base, path: "QuickConnect/Authorize", queryItems: [
            URLQueryItem(name: "Code", value: code)
        ])
        var req = baseRequest(url: url, token: token)
        req.httpMethod = "POST"
        _ = try await perform(req)
    }

    func login(serverURL: String, username: String, password: String) async throws -> JellyfinAuthResponse {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        let endpoint = base.appendingPathComponent("Users/AuthenticateByName")
        var req = baseRequest(url: endpoint)
        req.httpMethod = "POST"
        req.httpBody = try? JSONEncoder().encode(["Username": username, "Pw": password])
        let data = try await perform(req)
        return try decode(JellyfinAuthResponse.self, from: data)
    }

    // MARK: - Scrubbing Previews

    /// The picture sheets the server made for scrubbing, and the chapters, asked apart from the
    /// item so that nothing else waits on them.
    func getScrubbingPreviews(serverURL: String, itemId: String, userId: String, token: String) async throws -> ScrubbingPreviewInfo {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        let url = try buildURL(base, path: "Users/\(userId)/Items/\(itemId)", queryItems: [
            URLQueryItem(name: "Fields", value: "Trickplay,Chapters")
        ])
        let data = try await perform(baseRequest(url: url, token: token), cacheTTL: 600)
        return try decode(ScrubbingPreviewInfo.self, from: data)
    }

    /// The parts of an episode the server marked (intro, recap, credits, preview); empty when
    /// no plugin on the server finds them.
    func getMediaSegments(serverURL: String, itemId: String, token: String) async throws -> [MediaSegmentDTO] {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        let url = try buildURL(base, path: "MediaSegments/\(itemId)", queryItems: [])
        let data = try await perform(baseRequest(url: url, token: token), cacheTTL: 600)
        return try decode(MediaSegmentsResponse.self, from: data).items ?? []
    }

    /// The episode after `itemId` in the whole series, across seasons; nil after the last one.
    func getEpisodeAfter(serverURL: String, seriesId: String, itemId: String, userId: String, token: String) async throws -> JellyfinItem? {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        let url = try buildURL(base, path: "Shows/\(seriesId)/Episodes", queryItems: [
            URLQueryItem(name: "UserId", value: userId),
            URLQueryItem(name: "StartItemId", value: itemId),
            URLQueryItem(name: "Limit", value: "2"),
            URLQueryItem(name: "Fields", value: "Overview,PrimaryImageAspectRatio,UserData,RunTimeTicks,MediaStreams,MediaSources,ImageTags,BackdropImageTags")
        ])
        let data = try await perform(baseRequest(url: url, token: token))
        let items = try decode(JellyfinItemsResponse.self, from: data).items
        guard items.first?.id == itemId else { return nil }
        return items.dropFirst().first
    }

    /// One sheet of pictures, as the server stores it (a grid of small frames in one image).
    func scrubbingSheet(serverURL: String, itemId: String, mediaSourceId: String, width: Int,
                        index: Int, token: String) async throws -> Data {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        let url = try buildURL(base, path: "Videos/\(itemId)/Trickplay/\(width)/\(index).jpg", queryItems: [
            URLQueryItem(name: "MediaSourceId", value: mediaSourceId)
        ])
        return try await perform(baseRequest(url: url, token: token))
    }

    // MARK: - Item Details

    func getItemDetails(serverURL: String, itemId: String, userId: String, token: String) async throws -> JellyfinItem {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        let url = try buildURL(base, path: "Users/\(userId)/Items/\(itemId)", queryItems: [
            URLQueryItem(name: "Fields", value: "Genres,People,Taglines,OfficialRating,CommunityRating,CriticRating,Overview,UserData,RunTimeTicks,PremiereDate,EndDate,ProductionLocations,MediaStreams,MediaSources,ChildCount,ProviderIds,ImageTags,BackdropImageTags")
        ])
        let req = baseRequest(url: url, token: token)
        let data = try await perform(req)
        return try decode(JellyfinItem.self, from: data)
    }

    func setFavorite(serverURL: String, itemId: String, userId: String, token: String, isFavorite: Bool) async throws {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        let url = base.appendingPathComponent("Users/\(userId)/FavoriteItems/\(itemId)")
        var req = baseRequest(url: url, token: token)
        req.httpMethod = isFavorite ? "POST" : "DELETE"
        _ = try await perform(req)
        APICache.shared.invalidate(itemId: itemId)
    }

    func setPlayed(serverURL: String, itemId: String, userId: String, token: String, played: Bool) async throws {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        let url = base.appendingPathComponent("Users/\(userId)/PlayedItems/\(itemId)")
        var req = baseRequest(url: url, token: token)
        req.httpMethod = played ? "POST" : "DELETE"
        _ = try await perform(req)

        // When marking as unwatched, also reset playback position
        if !played {
            try? await resetPlaybackPosition(serverURL: serverURL, itemId: itemId, userId: userId, token: token)
        }

        APICache.shared.invalidate(itemId: itemId)
    }

    func resetPlaybackPosition(serverURL: String, itemId: String, userId: String, token: String) async throws {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }

        // 1. Report playback start
        let startURL = base.appendingPathComponent("Sessions/Playing")
        var startReq = baseRequest(url: startURL, token: token)
        startReq.httpMethod = "POST"
        startReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        startReq.httpBody = try JSONSerialization.data(withJSONObject: [
            "ItemId": itemId,
            "PositionTicks": 0
        ])
        _ = try? await perform(startReq)

        // 2. Report playback stopped at 0
        let stopURL = base.appendingPathComponent("Sessions/Playing/Stopped")
        var stopReq = baseRequest(url: stopURL, token: token)
        stopReq.httpMethod = "POST"
        stopReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        stopReq.httpBody = try JSONSerialization.data(withJSONObject: [
            "ItemId": itemId,
            "PositionTicks": 0
        ])
        _ = try? await perform(stopReq)
    }

    func personImageURL(serverURL: String, person: JellyfinPerson, maxWidth: Int = 200) -> URL? {
        JellyfinMediaRequestBuilder.url(serverURL: serverURL, path: "Items/\(person.id)/Images/Primary",
                                        queryItems: [URLQueryItem(name: "maxWidth", value: "\(maxWidth)")])
    }

    // MARK: - Libraries

    func getLibraries(serverURL: String, userId: String, token: String) async throws -> [JellyfinLibrary] {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        let url = try buildURL(base, path: "Users/\(userId)/Views", queryItems: [
            URLQueryItem(name: "fields", value: "PrimaryImageAspectRatio")
        ])
        let req = baseRequest(url: url, token: token)
        let data = try await perform(req, cacheTTL: 24 * 3600)  // 24 saat
        let response = try decode(JellyfinLibrariesResponse.self, from: data)
        return response.items
    }

    // MARK: - Items

    func getItems(
        serverURL: String,
        userId: String,
        token: String,
        parentId: String? = nil,
        itemTypes: [String]? = nil,
        sortBy: String = "SortName",
        sortOrder: String = "Ascending",
        startIndex: Int = 0,
        limit: Int = 50,
        recursive: Bool = false,
        filters: String? = nil,
        genres: [String]? = nil,
        nameLessThan: String? = nil
    ) async throws -> JellyfinItemsResponse {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "SortBy", value: sortBy),
            URLQueryItem(name: "SortOrder", value: sortOrder),
            URLQueryItem(name: "StartIndex", value: "\(startIndex)"),
            URLQueryItem(name: "Limit", value: "\(limit)"),
            URLQueryItem(name: "Recursive", value: recursive ? "true" : "false"),
            URLQueryItem(name: "Fields", value: "Overview,PrimaryImageAspectRatio,UserData,RunTimeTicks,MediaStreams,MediaSources,Genres,OfficialRating,ImageTags,BackdropImageTags,PremiereDate,ProductionYear")
        ]
        if let parentId { queryItems.append(URLQueryItem(name: "ParentId", value: parentId)) }
        if let types = itemTypes { queryItems.append(URLQueryItem(name: "IncludeItemTypes", value: types.joined(separator: ","))) }
        if let filters { queryItems.append(URLQueryItem(name: "Filters", value: filters)) }
        if let nameLessThan { queryItems.append(URLQueryItem(name: "NameLessThan", value: nameLessThan)) }
        if let genres, !genres.isEmpty { queryItems.append(URLQueryItem(name: "Genres", value: genres.joined(separator: "|"))) }
        let url = try buildURL(base, path: "Users/\(userId)/Items", queryItems: queryItems)
        let req = baseRequest(url: url, token: token)
        let data = try await perform(req)
        return try decode(JellyfinItemsResponse.self, from: data)
    }

    func getContinueWatching(serverURL: String, userId: String, token: String) async throws -> [JellyfinItem] {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        let url = try buildURL(base, path: "Users/\(userId)/Items/Resume", queryItems: [
            URLQueryItem(name: "Limit", value: "12"),
            URLQueryItem(name: "Fields", value: "Overview,PrimaryImageAspectRatio,UserData,RunTimeTicks,MediaStreams,MediaSources,Genres,OfficialRating,ImageTags,BackdropImageTags,PremiereDate,ProductionYear"),
            URLQueryItem(name: "MediaTypes", value: "Video")
        ])
        let req = baseRequest(url: url, token: token)
        let data = try await perform(req)
        return try decode(JellyfinItemsResponse.self, from: data).items
    }

    func getNextUp(serverURL: String, userId: String, token: String) async throws -> [JellyfinItem] {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        let url = try buildURL(base, path: "Shows/NextUp", queryItems: [
            URLQueryItem(name: "UserId", value: userId),
            URLQueryItem(name: "Limit", value: "12"),
            URLQueryItem(name: "Fields", value: "Overview,PrimaryImageAspectRatio,UserData,RunTimeTicks,MediaStreams,MediaSources,Genres,OfficialRating,ImageTags,BackdropImageTags,PremiereDate,ProductionYear")
        ])
        let req = baseRequest(url: url, token: token)
        let data = try await perform(req)
        return try decode(JellyfinItemsResponse.self, from: data).items
    }

    func getLatestMedia(serverURL: String, userId: String, token: String, libraryId: String? = nil, includeItemTypes: [String]? = nil) async throws -> [JellyfinItem] {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "Limit", value: "16"),
            URLQueryItem(name: "Fields", value: "Overview,PrimaryImageAspectRatio,UserData,RunTimeTicks,MediaStreams,MediaSources,Genres,OfficialRating,ImageTags,BackdropImageTags,PremiereDate,ProductionYear")
        ]
        if let libraryId { queryItems.append(URLQueryItem(name: "ParentId", value: libraryId)) }
        if let types = includeItemTypes { queryItems.append(URLQueryItem(name: "IncludeItemTypes", value: types.joined(separator: ","))) }
        let url = try buildURL(base, path: "Users/\(userId)/Items/Latest", queryItems: queryItems)
        let req = baseRequest(url: url, token: token)
        let data = try await perform(req, cacheTTL: 30 * 60)    // 30 dakika
        return try decode([JellyfinItem].self, from: data)
    }

    // MARK: - Genres

    /// The library's film and series genres with how many titles each has (for the search tab's tiles).
    /// The genres of the whole server, or of one library.
    func getGenres(serverURL: String, userId: String, token: String, parentId: String? = nil,
                   itemTypes: [String] = ["Movie", "Series"]) async throws -> [JellyfinGenre] {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        var queryItems = [
            URLQueryItem(name: "UserId", value: userId),
            URLQueryItem(name: "IncludeItemTypes", value: itemTypes.joined(separator: ",")),
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "Fields", value: "ItemCounts"),
            URLQueryItem(name: "SortBy", value: "SortName")
        ]
        if let parentId { queryItems.append(URLQueryItem(name: "ParentId", value: parentId)) }
        let url = try buildURL(base, path: "Genres", queryItems: queryItems)
        let req = baseRequest(url: url, token: token)
        let data = try await perform(req, cacheTTL: 6 * 60 * 60)
        return try decode(JellyfinGenresResponse.self, from: data).items
    }

    // MARK: - Search

    func search(serverURL: String, userId: String, token: String, query: String) async throws -> [JellyfinSearchHint] {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        let url = try buildURL(base, path: "Search/Hints", queryItems: [
            URLQueryItem(name: "SearchTerm", value: query),
            URLQueryItem(name: "UserId", value: userId),
            URLQueryItem(name: "Limit", value: "30"),
            URLQueryItem(name: "IncludeItemTypes", value: "Movie,Series")
        ])
        let req = baseRequest(url: url, token: token)
        let data = try await perform(req)
        return try decode(JellyfinSearchResponse.self, from: data).searchHints
    }

    // MARK: - Playback

    func getPlaybackInfo(serverURL: String, itemId: String, userId: String, token: String, startTimeTicks: Int64 = 0, maxBitrate: Int? = nil, externalSubtitles: Bool = false, audioStreamIndex: Int? = nil, mediaSourceId: String? = nil, forceTranscode: Bool = false, isLiveTV: Bool = false, videoCodecs: String = JellyfinMediaRequestBuilder.preferredTranscodingVideoCodecs, directPlayProfiles: [[String: String]], codecProfiles: [[String: Any]]) async throws -> JellyfinPlaybackInfo {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        var queryItems: [URLQueryItem] = [URLQueryItem(name: "UserId", value: userId)]
        if startTimeTicks > 0 {
            queryItems.append(URLQueryItem(name: "StartTimeTicks", value: "\(startTimeTicks)"))
        }
        if let idx = audioStreamIndex {
            queryItems.append(URLQueryItem(name: "AudioStreamIndex", value: "\(idx)"))
        }
        if externalSubtitles {
            queryItems.append(URLQueryItem(name: "SubtitleStreamIndex", value: "-1"))
        }
        let url = try buildURL(base, path: "Items/\(itemId)/PlaybackInfo", queryItems: queryItems)
        var req = baseRequest(url: url, token: token)
        req.httpMethod = "POST"

        // Auto: the server picks direct play, remux or transcode from the profile below.
        // A manual bitrate always goes through the server, which still copies the video when
        // the source fits under the cap. `forceTranscode` (Dolby Vision) must re-encode.
        let requiresTranscode = forceTranscode || maxBitrate != nil
        // Offer ordered codec alternatives in fMP4 HLS. AV1 cannot use MPEG-TS;
        // retain the TS/H264 profile for sources requiring the compatible profile.
        var profile: [String: Any] = [
            "UserId": userId,
            "AutoOpenLiveStream": isLiveTV,
            "EnableDirectPlay": !requiresTranscode,
            "EnableDirectStream": !requiresTranscode,
            "EnableTranscoding": true,
            "AllowVideoStreamCopy": !forceTranscode,
            "DeviceProfile": [
                "MaxStaticBitrate": 100_000_000,
                "MaxStreamingBitrate": maxBitrate ?? 120_000_000,
                "DirectPlayProfiles": requiresTranscode ? [] as [[String: String]] : directPlayProfiles,
                "TranscodingProfiles": [
                    [
                        "Container": "mp4",
                        "Type": "Video",
                        "VideoCodec": videoCodecs,
                        // AVPlayer plays these inside fMP4 HLS, so the server copies them; AAC
                        // stays first as the target when it must convert (DTS, TrueHD...).
                        "AudioCodec": JellyfinMediaRequestBuilder.hlsAudioCodecs,
                        "Protocol": "hls",
                        "Context": "Streaming",
                        "MaxAudioChannels": "6",
                        "MinSegments": "2",
                        "BreakOnNonKeyFrames": true
                    ],
                    [
                        "Container": "ts",
                        "Type": "Video",
                        "VideoCodec": "h264",
                        "AudioCodec": "aac",
                        "Protocol": "hls",
                        "Context": "Streaming",
                        "MaxAudioChannels": "6"
                    ]
                ],
                "CodecProfiles": codecProfiles,
                "SubtitleProfiles": externalSubtitles
                    // JellyGo draws subtitles itself (fetched separately). An empty list made Jellyfin
                    // refuse direct play whenever a file had a default subtitle ("SubtitleCodecNot-
                    // Supported") and send it through an HLS stream instead. Embed = "leave it in the
                    // file", External = "serve it as a side file": neither touches the video.
                    ? JellyfinMediaRequestBuilder.selfRenderedSubtitleProfiles
                    : [
                        ["Format": "vtt", "Method": "Hls"],
                        ["Format": "ass", "Method": "Hls"],
                        ["Format": "ssa", "Method": "Hls"],
                        ["Format": "srt", "Method": "Hls"],
                        ["Format": "pgssub", "Method": "Encode"],
                        ["Format": "dvdsub", "Method": "Encode"],
                        ["Format": "dvbsub", "Method": "Encode"],
                        ["Format": "sub", "Method": "Encode"]
                    ],
                "ResponseProfiles": [
                    ["Type": "Video", "Container": "m4v", "MimeType": "video/mp4"]
                ]
            ]
        ]
        // AutoOpenLiveStream forwards this top-level value to the opened tuner.
        // The nested device-profile limit alone is not forwarded on that path.
        if let maxBitrate { profile["MaxStreamingBitrate"] = maxBitrate }
        // Jellyfin applies AudioStreamIndex to the matching source, not every source.
        if let mediaSourceId { profile["MediaSourceId"] = mediaSourceId }
        // The POST body is what Jellyfin reads; the query copies above are ignored there. Without
        // this the server picked the user's default subtitle and, with no SubtitleProfiles to
        // deliver it, burned it into the video — re-encoding files that could be copied.
        if externalSubtitles { profile["SubtitleStreamIndex"] = -1 }
        if let audioStreamIndex { profile["AudioStreamIndex"] = audioStreamIndex }
        req.httpBody = try JSONSerialization.data(withJSONObject: profile)
        let data = try await perform(req)
        if isLiveTV {
            let raw = String(data: data, encoding: .utf8) ?? ""
            // PlaybackInfo carries server-issued TranscodingUrls with ApiKey — mask before logging.
            let maskedRaw = JellyfinMediaRequestBuilder.masked(raw)
            print("[LIVETV] PlaybackInfo raw: \(maskedRaw.prefix(2000))")
            // Dump to file for debugging
            let logPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("livetv_debug.json")
            try? Data(maskedRaw.utf8).write(to: logPath)
            print("[LIVETV] Wrote debug to: \(logPath.path)")
        }
        return try decode(JellyfinPlaybackInfo.self, from: data)
    }

    /// Direct-play URL handed to the player engine → token travels as `ApiKey` query.
    func streamURL(serverURL: String, itemId: String, mediaSourceId: String, token: String) -> URL? {
        JellyfinMediaRequestBuilder.mediaURL(
            serverURL: serverURL, path: "Videos/\(itemId)/stream",
            queryItems: [
                URLQueryItem(name: "static", value: "true"),
                URLQueryItem(name: "mediaSourceId", value: mediaSourceId),
            ],
            token: token)
    }

    // MARK: - Progress Reporting

    /// True only if the server accepted the report.
    private func delivered(_ request: URLRequest) async -> Bool {
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return (200...299).contains(http.statusCode)
    }

    func reportPlaybackStart(serverURL: String, itemId: String, playSessionId: String? = nil, token: String) async {
        guard let base = URL(string: serverURL) else { return }
        var req = baseRequest(url: base.appendingPathComponent("Sessions/Playing"), token: token)
        req.httpMethod = "POST"
        var body = ["ItemId": itemId]
        if let playSessionId { body["PlaySessionId"] = playSessionId }
        req.httpBody = try? JSONEncoder().encode(body)
        _ = try? await URLSession.shared.data(for: req)
    }

    /// `playSessionId` ties the report to the server's stream, so a paused remux/transcode is
    /// kept alive instead of timing out.
    func reportPlaybackProgress(serverURL: String, itemId: String, positionTicks: Int64, isPaused: Bool, playSessionId: String? = nil, token: String) async -> Bool {
        guard let base = URL(string: serverURL) else { return false }
        var req = baseRequest(url: base.appendingPathComponent("Sessions/Playing/Progress"), token: token)
        req.httpMethod = "POST"
        var body: [String: Any] = [
            "ItemId": itemId,
            "PositionTicks": positionTicks,
            "IsPaused": isPaused
        ]
        if let playSessionId { body["PlaySessionId"] = playSessionId }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return await delivered(req)
    }

    func reportLivePlaybackProgress(serverURL: String, itemId: String, playSessionId: String?, liveStreamId: String?, mediaSourceId: String?, token: String) async {
        guard let base = URL(string: serverURL) else { return }

        // 1) Progress report with all live TV fields
        var req = baseRequest(url: base.appendingPathComponent("Sessions/Playing/Progress"), token: token)
        req.httpMethod = "POST"
        var body: [String: Any] = [
            "ItemId": itemId,
            "IsPaused": false,
            "CanSeek": false,
            "PlayMethod": "Transcode",
        ]
        if let psid = playSessionId { body["PlaySessionId"] = psid }
        if let lsid = liveStreamId { body["LiveStreamId"] = lsid }
        if let msid = mediaSourceId { body["MediaSourceId"] = msid }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await URLSession.shared.data(for: req)

        // 2) Dedicated ping to reset the transcode kill timer (60s for HLS)
        if let psid = playSessionId {
            let pingURL = try? buildURL(base, path: "Sessions/Playing/Ping", queryItems: [
                URLQueryItem(name: "playSessionId", value: psid)
            ])
            if let pingURL {
                var pingReq = baseRequest(url: pingURL, token: token)
                pingReq.httpMethod = "POST"
                _ = try? await URLSession.shared.data(for: pingReq)
            }
        }
    }

    func closeLiveStream(serverURL: String, liveStreamId: String, token: String) async {
        guard let base = URL(string: serverURL) else { return }
        guard let url = try? buildURL(base, path: "LiveStreams/Close", queryItems: [
            URLQueryItem(name: "liveStreamId", value: liveStreamId)
        ]) else { return }
        var req = baseRequest(url: url, token: token)
        req.httpMethod = "POST"
        req.timeoutInterval = 5 // the next channel waits for this
        _ = try? await URLSession.shared.data(for: req)
    }

    /// Ends the server's remux/transcode of a play session and deletes its segments. Without it
    /// a finished job's segments stay in Jellyfin's transcode folder until its daily clean-up;
    /// a remux writes at disk speed (many GB per film), which filled a server's disk and made
    /// every later stream fail with "No space left on device".
    func stopEncoding(serverURL: String, playSessionId: String, token: String) async {
        guard let base = URL(string: serverURL),
              let url = try? buildURL(base, path: "Videos/ActiveEncodings", queryItems: [
                  URLQueryItem(name: "deviceId", value: deviceId),
                  URLQueryItem(name: "playSessionId", value: playSessionId)
              ]) else { return }
        var req = baseRequest(url: url, token: token)
        req.httpMethod = "DELETE"
        _ = try? await URLSession.shared.data(for: req)
    }

    func reportPlaybackStopped(serverURL: String, itemId: String, positionTicks: Int64, playSessionId: String? = nil, token: String) async -> Bool {
        guard let base = URL(string: serverURL) else { return false }
        var req = baseRequest(url: base.appendingPathComponent("Sessions/Playing/Stopped"), token: token)
        req.httpMethod = "POST"
        var body: [String: Any] = ["ItemId": itemId, "PositionTicks": positionTicks]
        if let playSessionId { body["PlaySessionId"] = playSessionId }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return await delivered(req)
    }

    func subtitleURL(serverURL: String, itemId: String, mediaSourceId: String, subtitleIndex: Int, format: String = "vtt") -> URL? {
        JellyfinMediaRequestBuilder.url(serverURL: serverURL,
                                        path: "Videos/\(itemId)/\(mediaSourceId)/Subtitles/\(subtitleIndex)/Stream.\(format)")
    }

    // MARK: - Image URLs

    /// Returns nil when manual offline is active — prevents AsyncImage from hitting the network.
    private var isOffline: Bool {
        AppState.shared?.manualOffline ?? false
    }

    func imageURL(serverURL: String, itemId: String, imageType: String = "Primary", maxWidth: Int = 400) -> URL? {
        guard !isOffline else { return nil }
        return JellyfinMediaRequestBuilder.url(serverURL: serverURL, path: "Items/\(itemId)/Images/\(imageType)",
                                               queryItems: [URLQueryItem(name: "maxWidth", value: "\(maxWidth)")])
    }

    func backdropURL(serverURL: String, itemId: String, maxWidth: Int = 1280) -> URL? {
        guard !isOffline else { return nil }
        return JellyfinMediaRequestBuilder.url(serverURL: serverURL, path: "Items/\(itemId)/Images/Backdrop",
                                               queryItems: [URLQueryItem(name: "maxWidth", value: "\(maxWidth)")])
    }

    func logoURL(serverURL: String, itemId: String, maxWidth: Int = 600) -> URL? {
        guard !isOffline else { return nil }
        return JellyfinMediaRequestBuilder.url(serverURL: serverURL, path: "Items/\(itemId)/Images/Logo",
                                               queryItems: [URLQueryItem(name: "maxWidth", value: "\(maxWidth)")])
    }

    func refreshItemMetadata(serverURL: String, itemId: String, token: String) async {
        guard let base = URL(string: serverURL) else { return }
        var components = URLComponents(url: base.appendingPathComponent("Items/\(itemId)/Refresh"), resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "MetadataRefreshMode", value: "FullRefresh"),
            URLQueryItem(name: "ImageRefreshMode", value: "FullRefresh"),
            URLQueryItem(name: "ReplaceAllImages", value: "false"),
            URLQueryItem(name: "ReplaceAllMetadata", value: "false"),
        ]
        guard let url = components?.url else { return }
        var req = baseRequest(url: url, token: token)
        req.httpMethod = "POST"
        _ = try? await perform(req)
    }

    /// Requests a person item so Jellyfin fetches its metadata and photo on demand.
    /// Jellyfin downloads person images lazily, the first time the person item itself is requested;
    /// this works for regular users, unlike `refreshItemMetadata` which needs an administrator.
    func ensurePersonMetadata(serverURL: String, personId: String, userId: String, token: String) async -> Bool {
        guard let base = URL(string: serverURL),
              let url = try? buildURL(base, path: "Users/\(userId)/Items/\(personId)", queryItems: [
                  URLQueryItem(name: "Fields", value: "ImageTags"),
              ]) else { return false }
        let req = baseRequest(url: url, token: token)
        return (try? await perform(req)) != nil
    }

    func getPersonFilmography(serverURL: String, personId: String, userId: String, token: String) async throws -> [JellyfinItem] {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        let url = try buildURL(base, path: "Users/\(userId)/Items", queryItems: [
            URLQueryItem(name: "PersonIds", value: personId),
            URLQueryItem(name: "IncludeItemTypes", value: "Movie,Series,Episode"),
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "SortBy", value: "PremiereDate"),
            URLQueryItem(name: "SortOrder", value: "Descending"),
            URLQueryItem(name: "Fields", value: "PrimaryImageAspectRatio,ProductionYear,CommunityRating"),
            URLQueryItem(name: "Limit", value: "100"),
        ])
        let req = baseRequest(url: url, token: token)
        let data = try await perform(req, cacheTTL: 6 * 3600)   // 6 saat
        let all = try decode(JellyfinItemsResponse.self, from: data).items

        // De-duplicate: prefer Series/Movie over individual episodes
        var seen = Set<String>()
        var result: [JellyfinItem] = []
        for item in all {
            let key = item.seriesId ?? item.id
            if seen.insert(key).inserted {
                result.append(item)
            }
        }
        return result
    }

    // MARK: - Live TV

    func getLiveTvChannels(serverURL: String, userId: String, token: String, limit: Int = 500, startIndex: Int = 0) async throws -> [JellyfinItem] {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        let url = try buildURL(base, path: "LiveTv/Channels", queryItems: [
            URLQueryItem(name: "UserId", value: userId),
            URLQueryItem(name: "StartIndex", value: "\(startIndex)"),
            URLQueryItem(name: "Limit", value: "\(limit)"),
            URLQueryItem(name: "AddCurrentProgram", value: "true"),
            URLQueryItem(name: "EnableImages", value: "true"),
            URLQueryItem(name: "EnableImageTypes", value: "Primary,Thumb,Backdrop"),
            URLQueryItem(name: "Fields", value: "PrimaryImageAspectRatio,ChannelNumber,UserData"),
            URLQueryItem(name: "EnableUserData", value: "true"),
            URLQueryItem(name: "SortBy", value: "SortName"),
            URLQueryItem(name: "SortOrder", value: "Ascending"),
        ])
        let req = baseRequest(url: url, token: token)
        let data = try await perform(req)
        return try decode(JellyfinItemsResponse.self, from: data).items
    }

    func getLiveTvPrograms(serverURL: String, userId: String, token: String, channelIds: [String], minStartDate: String, maxEndDate: String) async throws -> [JellyfinItem] {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        let url = try buildURL(base, path: "LiveTv/Programs", queryItems: [
            URLQueryItem(name: "UserId", value: userId),
            URLQueryItem(name: "ChannelIds", value: channelIds.joined(separator: ",")),
            URLQueryItem(name: "MinStartDate", value: minStartDate),
            URLQueryItem(name: "MaxEndDate", value: maxEndDate),
            URLQueryItem(name: "Fields", value: "Overview,ChannelInfo"),
            URLQueryItem(name: "EnableImages", value: "true"),
            URLQueryItem(name: "SortBy", value: "StartDate"),
            URLQueryItem(name: "SortOrder", value: "Ascending"),
        ])
        let req = baseRequest(url: url, token: token)
        let data = try await perform(req)
        return try decode(JellyfinItemsResponse.self, from: data).items
    }

    func getSimilarItems(serverURL: String, itemId: String, userId: String, token: String, limit: Int = 12) async throws -> [JellyfinItem] {
        guard let base = URL(string: serverURL) else { throw JellyfinAPIError.invalidURL }
        let url = try buildURL(base, path: "Items/\(itemId)/Similar", queryItems: [
            URLQueryItem(name: "UserId", value: userId),
            URLQueryItem(name: "Limit", value: "\(limit)"),
            URLQueryItem(name: "Fields", value: "PrimaryImageAspectRatio,ProductionYear,CommunityRating"),
        ])
        let req = baseRequest(url: url, token: token)
        let data = try await perform(req, cacheTTL: 6 * 3600)   // 6 saat
        return try decode(JellyfinItemsResponse.self, from: data).items
    }
}
