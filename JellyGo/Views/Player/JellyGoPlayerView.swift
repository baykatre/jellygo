import SwiftUI
import MediaPlayer
import Combine
import AVFoundation
import AVKit
import os

// MARK: - JellyGoPlayerView

struct JellyGoPlayerView: View {
    let initialItem: JellyfinItem
    var localURL: URL? = nil
    var qualityOverride: VideoQuality? = nil
    let fromStart: Bool
    @ObservedObject var vm: PlayerViewModel
    /// When true the caller owns the VM — we skip load/stop lifecycle.
    let externalVM: Bool
    /// When true we're embedded inline — hide X, no zoom, no ignoresSafeArea
    let isInline: Bool
    /// Takes the full-screen player away.
    let onClose: () -> Void
    @State private var item: JellyfinItem

    init(item: JellyfinItem, localURL: URL? = nil, qualityOverride: VideoQuality? = nil, fromStart: Bool = false,
         vm: PlayerViewModel, externalVM: Bool = false, isInline: Bool = false, onClose: @escaping () -> Void = {}) {
        self.initialItem = item
        self.localURL = localURL
        self.qualityOverride = qualityOverride
        self.fromStart = fromStart
        self.vm = vm
        self.externalVM = externalVM
        self.isInline = isInline
        self.onClose = onClose
        self._item = State(initialValue: item)
        // Open fitted (whole picture, black bars → ambient light); pinch to zoom-fill.
        self._isAspectFilled = State(initialValue: false)
    }

    @EnvironmentObject private var appState: AppState
    @State private var isUnfoldedDisplay: Bool? = nil
    @StateObject private var subtitleManager = SubtitleManager()
    /// Picked by hand in the menu; stands above the setting until the player closes.
    @State private var subtitleChoice: SubtitleChoice?
    /// @State, not @StateObject: new colours must redraw only the backdrop, not this whole view.
    @State private var ambientSampler = AmbientSampler()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var showOverlay = true
    @State private var hideTask: Task<Void, Never>?

    @State private var isScrubbing = false
    /// Unlike `onEnded`, this also ends when the system takes the touch away.
    @GestureState private var isTouchingProgressBar = false
    @State private var scrubbedSeconds: Double = 0
    @State private var scrubTranslation: CGPoint = .zero
    @State private var previews = ScrubbingPreviews()
    /// Intro, recap and credits of the playing episode.
    @State private var skipSegments = SkipSegments()
    /// The episode after this one (across seasons), for the card at the credits.
    @State private var nextEpisode: JellyfinItem?
    /// It is only the next one on this device: an episode in between may be missing.
    @State private var nextMaySkipSome = false
    /// The episode whose next-episode card the viewer put away with "Watch Credits".
    @State private var nextCardDismissedFor: String?

    // Aspect fill — inline (externalVM) starts fit, fullscreen starts fit; pinch to zoom
    @State private var isAspectFilled: Bool
    @State private var videoScale: CGFloat = 1
    @State private var playerContainerSize: CGSize = .zero
    @State private var zoomBadgeText: String? = nil
    @State private var zoomBadgeTask: Task<Void, Never>?

    // Brightness / Volume swipe
    @State private var isSwipeActive = false
    @State private var swipeStartBrightness: CGFloat = 0
    @State private var swipeStartVolume: Float = 0
    @State private var adjustMode: AdjustMode?
    @State private var adjustHideTask: Task<Void, Never>?
    private static var activeScreen: UIScreen? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first?.screen
    }

    @State private var brightnessValue: CGFloat = JellyGoPlayerView.activeScreen?.brightness ?? 0.5
    @State private var volumeValue: Float = 0.5
    @State private var mpVolView: MPVolumeView?
    enum AdjustMode { case brightness, volume }

    // Subtitle delay bar
    @State private var showDelayBar = false
    @State private var showHUD = false

    /// The player draws under the safe area, so the window's insets are kept here.
    @State private var screenInsets = EdgeInsets()

    /// Where the last ±10 button went, so quick taps add up before the engine gets there.
    @State private var skipTarget: Double?
    @State private var skipTargetTask: Task<Void, Never>?

    // Skip accumulator (double-tap)
    @State private var skipAccum: Int = 0
    @State private var skipCommitTask: Task<Void, Never>?
    @State private var skipBounceCount: Int = 0
    @State private var doubleTapSide: DoubleTapSide?
    @State private var doubleTapLocation: CGPoint = .zero
    enum DoubleTapSide { case left, right }

    // Long press 2× speed
    @State private var isLongPressSpeed = false
    @State private var preHoldSpeed: Float = 1.0

    /// Playback stops by itself then.
    @State private var sleepTimer: SleepTimer?

    // Episode list
    @State private var showEpisodeList = false
    @State private var episodeListItems: [JellyfinItem] = []


    /// Apple's own screen takes over: its controls, menus and subtitles instead of ours.
    private var usesAppleScreen: Bool { appState.playerEngine == .apple && !vm.keepsOwnScreen && !isInline }
    private var applePlayer: AVPlayer? { isInline ? nil : vm.applePlayer }

    /// Loading for Apple's screen: the film's picture and a close button where Apple's will be, nothing
    /// that Apple's controls would replace a moment later.
    private var isLoadingForApple: Bool {
        usesAppleScreen && vm.isLoading && vm.error == nil
    }

    private var isSlowScrubbing: Bool {
        isScrubbing && scrubTranslation.y >= 60
    }

    private var shouldDim: Bool {
        showOverlay && !isScrubbing
    }

    /// Returns the active horizontal fold (hinge) rect when iPhone Duo is partially folded
    /// into Tabletop Mode (iOS 27.1+). Nil on flat/closed Duo, standard iPhone, and iPad.
    private func tabletopFoldRect(in geo: GeometryProxy) -> CGRect? {
        guard !isInline else { return nil }
        if #available(iOS 27.1, *) {
            let divisions = geo.reservedRegions(kind: .division)
            return divisions.first { region in
                region.isActive
                    && region.frame.width > region.frame.height
                    && region.frame.minY > 120
                    && (geo.size.height - region.frame.maxY) > 120
            }?.frame
        }
        return nil
    }

    /// Returns the active vertical fold (hinge) rect when iPhone Duo is in Book Mode (iOS 27.1+).
    private func verticalFoldRect(in geo: GeometryProxy) -> CGRect? {
        guard !isInline else { return nil }
        if #available(iOS 27.1, *) {
            let divisions = geo.reservedRegions(kind: .division)
            return divisions.first { region in
                region.isActive
                    && region.frame.height > region.frame.width
                    && region.frame.minX > 180
                    && (geo.size.width - region.frame.maxX) > 180
            }?.frame
        }
        return nil
    }

    /// Computes extra top/leading/trailing clearance for punch-hole camera cutouts (`.occlusion`)
    /// on unfolded foldable screens (iPhone Duo, iOS 27.1+). Skipped on standard iPhones and iPads
    /// where `geo.safeAreaInsets` already handles Dynamic Island / status bar positioning.
    private func occlusionTopBarClearance(in geo: GeometryProxy) -> (top: CGFloat, leading: CGFloat, trailing: CGFloat) {
        guard !isInline, !AppDelegate.isPad, min(geo.size.width, geo.size.height) >= 600 else {
            return (0, 0, 0)
        }
        if #available(iOS 27.1, *) {
            let occlusions = geo.reservedRegions(kind: .occlusion).filter(\.isActive)
            var extraLeading: CGFloat = 0
            var extraTrailing: CGFloat = 0
            var extraTop: CGFloat = 0
            for region in occlusions {
                let f = region.frame
                // Only adjust for small punch-hole camera cutouts sitting inside the top bar band
                guard f.height < 64, f.width < 140, f.maxY < 96 else { continue }
                if f.midX < geo.size.width * 0.25 {
                    extraLeading = max(extraLeading, max(0, f.maxX + 8))
                } else if f.midX > geo.size.width * 0.75 {
                    extraTrailing = max(extraTrailing, max(0, (geo.size.width - f.minX) + 8))
                } else {
                    extraTop = max(extraTop, max(0, f.maxY + 6))
                }
            }
            return (extraTop, extraLeading, extraTrailing)
        }
        return (0, 0, 0)
    }

    var body: some View {
        GeometryReader { geo in
            let tabletopFold = tabletopFoldRect(in: geo)
            let verticalFold = verticalFoldRect(in: geo)
            let videoRegionHeight = tabletopFold?.minY
            let drawerWidth: CGFloat = {
                if let vFold = verticalFold {
                    return max(260, geo.size.width - vFold.maxX)
                }
                return episodeDrawerWidth(for: geo.size.width)
            }()
            let videoRegionWidth: CGFloat = {
                guard showEpisodeList else { return geo.size.width }
                if let vFold = verticalFold {
                    return max(0, vFold.minX)
                }
                return max(0, geo.size.width - drawerWidth)
            }()
            let videoAreaSize = CGSize(
                width: videoRegionWidth,
                height: videoRegionHeight ?? geo.size.height
            )
            let effectiveDim = tabletopFold == nil && shouldDim
            HStack(spacing: 0) {
                // Video area
                ZStack(alignment: .top) {
                    Color.black.modifier(SafeAreaIgnoreModifier(enabled: !isInline))

                    let ambientOn = ambientActive(in: videoAreaSize)
                    if vm.supportsAmbientLight && !isInline {
                        // Always in the tree so it can fade in and out; samples only while on.
                        PlayerAmbientBackdrop(sampler: ambientSampler,
                                              opacity: ambientOn ? appState.ambientLight.opacity : 0)
                            .animation(.easeInOut(duration: 0.8), value: ambientOn)
                            .animation(.easeInOut(duration: 0.8), value: appState.ambientLight)
                            .frame(maxWidth: .infinity, maxHeight: videoRegionHeight ?? .infinity)
                            .clipped()
                            .modifier(SafeAreaIgnoreModifier(enabled: !isInline && tabletopFold == nil))
                            .onChange(of: ambientOn, initial: true) { _, on in updateAmbientSampling(on) }
                            .onDisappear { updateAmbientSampling(false) }
                    }

                    if applePlayer == nil {
                        vm.makeVideoSurface()
                            .scaleEffect(videoScale)
                            .opacity(vm.isLoading || vm.isOnTelevision ? 0 : 1)
                            .modifier(GammaBoostModifier(
                                boost: vm.needsViewBrightnessBoost ? vm.brightnessBoost : 1.0))
                            .frame(maxWidth: .infinity, maxHeight: videoRegionHeight ?? .infinity)
                            .clipped()
                            .modifier(SafeAreaIgnoreModifier(enabled: !isInline && tabletopFold == nil))
                    }

                    // Where the controls are when they show.
                    if vm.isOnTelevision, applePlayer == nil, !vm.isLoading {
                        VStack(spacing: 8) {
                            Image(systemName: "tv").font(.system(size: 44, weight: .light))
                            Text(vm.televisionName ?? "AirPlay").font(.headline)
                            Text(String(localized: "Playing on TV", bundle: AppState.currentBundle))
                                .font(.subheadline).foregroundStyle(.white.opacity(0.6))
                        }
                        .foregroundStyle(.white)
                        .opacity(showOverlay ? 0 : 1)
                        .frame(maxWidth: .infinity, maxHeight: videoRegionHeight ?? .infinity)
                        .modifier(SafeAreaIgnoreModifier(enabled: !isInline && tabletopFold == nil))
                        .allowsHitTesting(false)
                    }

                    // Changing the quality: the last picture stays until the new one plays.
                    ZStack {
                        if let picture = vm.heldPicture {
                            HeldPicture(picture: picture)
                                .scaleEffect(videoScale)
                                .transition(.asymmetric(insertion: .identity, removal: .opacity))
                        }
                    }
                    .animation(.easeInOut(duration: 0.3), value: vm.heldPicture == nil)
                    .frame(maxWidth: .infinity, maxHeight: videoRegionHeight ?? .infinity)
                    .clipped()
                    .modifier(SafeAreaIgnoreModifier(enabled: !isInline && tabletopFold == nil))
                    .allowsHitTesting(false)

                    // Dim overlay: 0.5 when overlay visible & not scrubbing (not needed in Tabletop Mode)
                    Color.black
                        .opacity(effectiveDim ? 0.5 : showsPreviewCard ? 0.25 : 0)
                        .animation(.easeInOut(duration: 0.3), value: effectiveDim)
                        .modifier(SafeAreaIgnoreModifier(enabled: !isInline))
                        .contentShape(Rectangle())
                        .simultaneousGesture(isLive ? nil :
                            SpatialTapGesture(count: 2)
                                .onEnded { val in
                                    let x = val.location.x
                                    let w = geo.size.width
                                    guard x < w * 0.35 || x > w * 0.65 else { return }
                                    let isLeft = x < w * 0.35
                                    doubleTapLocation = val.location
                                    accumulateSkip(isLeft ? -10 : 10)
                                    withAnimation(.easeInOut(duration: 0.15)) {
                                        doubleTapSide = isLeft ? .left : .right
                                    }
                                }
                        )
                        .onLongPressGesture(minimumDuration: 0.5, pressing: { pressing in
                            guard !isLive else { return }
                            if !pressing && isLongPressSpeed {
                                vm.setPlaybackSpeed(preHoldSpeed)
                                withAnimation { isLongPressSpeed = false }
                            }
                        }, perform: {
                            guard !isLive else { return }
                            preHoldSpeed = vm.playbackSpeed
                            vm.setPlaybackSpeed(2.0)
                            withAnimation { isLongPressSpeed = true }
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        })
                        .onTapGesture(count: 1) {
                            if showEpisodeList { withAnimation(.spring(duration: 0.4, bounce: 0.15)) { showEpisodeList = false } }
                            else if showDelayBar { showDelayBar = false }
                            else { toggleOverlay() }
                        }

                    // Double-tap skip indicator — appears at tap location
                    if doubleTapSide != nil {
                        VStack(spacing: 4) {
                            Image(systemName: doubleTapSide == .left ? "gobackward.10" : "goforward.10")
                                .font(.system(size: 32, weight: .medium))
                            if skipAccum != 0 {
                                Text((skipAccum > 0 ? "+" : "") + Duration.seconds(skipAccum).formatted(.units(allowed: [.seconds], width: .narrow).locale(AppState.textLocale)))
                                    .scaledFont(13, weight: .bold, design: .rounded, upTo: 22)
                                    .contentTransition(.numericText(value: Double(skipAccum)))
                            }
                        }
                        .foregroundStyle(.white)
                        .symbolEffect(.bounce, value: skipBounceCount)
                        .position(x: doubleTapLocation.x, y: doubleTapLocation.y - 90)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                        .animation(.smooth(duration: 0.2), value: skipAccum)
                    }

                    // Long press 2× speed indicator
                    if isLongPressSpeed {
                        Text("2\u{00D7}")
                            .scaledFont(28, weight: .bold, design: .rounded, upTo: 40)
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, maxHeight: videoRegionHeight ?? .infinity, alignment: .top)
                            .padding(.top, tabletopFold != nil ? 20 : 60)
                            .transition(.scale.combined(with: .opacity))
                            .allowsHitTesting(false)
                    }

                    // Brief pinch-to-zoom feedback pill
                    if let zoomText = zoomBadgeText {
                        Text(zoomText)
                            .scaledFont(13, weight: .semibold, design: .rounded, upTo: 21)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .glassEffect(.regular.tint(Color.black.opacity(0.25)), in: .capsule)
                            .frame(maxWidth: .infinity, maxHeight: videoRegionHeight ?? .infinity, alignment: .top)
                            .padding(.top, tabletopFold != nil ? 16 : max(geo.safeAreaInsets.top, 16) + 12)
                            .transition(.opacity.combined(with: .scale(scale: 0.92)))
                            .allowsHitTesting(false)
                    }

                    // Custom subtitle overlay (independent of video scale)
                    // Hidden during PiP — engine renders subtitles in PiP window instead.
                    // In iPhone Duo Tabletop Mode, stays inside the top half above the hinge.
                    if let applePlayer {
                        ApplePlayerScreen(player: applePlayer, item: vm.item ?? item, onPictureInPicture: { vm.applePipChanged($0) }, onClose: onClose)
                            .modifier(SafeAreaIgnoreModifier(enabled: !isInline))
                    } else if !vm.isPipActive, !vm.isOnTelevision {
                        SubtitleOverlayView(manager: subtitleManager,
                                            clearance: tabletopFold == nil ? subtitleClearance(height: geo.size.height) : 0)
                            .frame(maxWidth: .infinity, maxHeight: videoRegionHeight ?? .infinity)
                            .modifier(SafeAreaIgnoreModifier(enabled: !isInline && tabletopFold == nil))
                    }

                    ZStack {
                        if vm.isLoading {
                            // Show backdrop image while loading (local cache first, then server)
                            let activeItem = resolvedItem ?? item
                            let backdropId = activeItem.seriesId ?? activeItem.id
                            GeometryReader { loadGeo in
                                ZStack {
                                    if vm.heldPicture != nil {
                                        Color.clear
                                    } else if activeItem.isChannel {
                                        // Channels have no backdrop.
                                        ChannelLoadingPicture(channel: activeItem, serverURL: appState.serverURL)
                                            .id(activeItem.id)
                                    } else if let localURL = DownloadManager.localBackdropURL(itemId: backdropId) {
                                        Image(uiImage: UIImage(contentsOfFile: localURL.path) ?? UIImage())
                                            .resizable().scaledToFill()
                                            .frame(width: loadGeo.size.width, height: loadGeo.size.height)
                                            .clipped()
                                    } else {
                                        FallbackAsyncImage(
                                            primaryURL: JellyfinAPI.shared.backdropURL(serverURL: appState.serverURL, itemId: backdropId),
                                            fallbackURL: nil,
                                            placeholder: Color.black
                                        )
                                        .aspectRatio(contentMode: .fill)
                                        .frame(width: loadGeo.size.width, height: loadGeo.size.height)
                                        .clipped()
                                    }
                                    if vm.heldPicture == nil, !activeItem.isChannel { Color.black.opacity(0.5) }
                                    ProgressView().tint(.white).scaleEffect(activeItem.isChannel ? 1 : 1.5)
                                        .overlay(alignment: .top) {
                                            if vm.statsIsTranscoding {
                                                Text(String(localized: "Transcoding", bundle: AppState.currentBundle))
                                                    .font(.caption)
                                                    .foregroundStyle(.white.opacity(0.7))
                                                    .fixedSize()
                                                    .offset(y: 36)
                                            }
                                        }
                                        .offset(y: activeItem.isChannel && vm.heldPicture == nil ? ChannelLoadingPicture.spinnerOffset : 0)
                                }
                                .frame(width: loadGeo.size.width, height: loadGeo.size.height)
                            }
                            .frame(maxWidth: .infinity, maxHeight: videoRegionHeight ?? .infinity)
                            .clipped()
                            .modifier(SafeAreaIgnoreModifier(enabled: !isInline && tabletopFold == nil))
                            .allowsHitTesting(false)
                            .transition(.asymmetric(insertion: .identity, removal: .opacity))
                        }
                    }
                    .animation(.easeInOut(duration: 0.4), value: vm.isLoading)

                    if let err = vm.error {
                        errorView(message: err)
                    }

                    if isLoadingForApple {
                        appleCloseButton
                    } else if applePlayer == nil || vm.isLoading || vm.error != nil {
                        controlsOverlay(geo: geo, tabletopFold: tabletopFold)
                    }

                    if !isInline, !isLive, !vm.isLoading, vm.error == nil, !vm.isPipActive, tabletopFold == nil {
                        skipPrompts
                    }

                    // Brightness bar (left — confined above hinge in Tabletop Mode)
                    Group {
                        if adjustMode == .brightness {
                            brightnessBar
                                .transition(slide(.leading))
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: videoRegionHeight ?? .infinity, alignment: .leading)
                    .padding(.leading, geo.safeAreaInsets.leading + geo.size.width * 0.10)
                    .animation(.spring(duration: 0.4, bounce: 0.15), value: adjustMode)

                    // Volume bar (right — confined above hinge in Tabletop Mode)
                    Group {
                        if adjustMode == .volume {
                            volumeBar
                                .transition(slide(.trailing))
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: videoRegionHeight ?? .infinity, alignment: .trailing)
                    .padding(.trailing, geo.safeAreaInsets.trailing + geo.size.width * 0.10)
                    .animation(.spring(duration: 0.4, bounce: 0.15), value: adjustMode)

                    // Subtitle delay bar (bottom, above progress bar)
                    Group {
                        if showDelayBar {
                            subtitleDelayBar
                                .transition(slide(.bottom))
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(.bottom, controlMargins.bottom + Self.controlHeight + Self.controlSpacing)
                    .padding(.trailing, controlMargins.trailing)
                    .animation(.spring(duration: 0.4, bounce: 0.15), value: showDelayBar)

                    // Stats HUD (bottom-left above the progress bar, always visible when enabled)
                    // Between two qualities there is nothing to report.
                    if showHUD, applePlayer == nil, vm.heldPicture == nil {
                        LivePlaybackView(live: vm.live) { statsHUD }
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                            .padding(.bottom, controlMargins.bottom + Self.controlHeight + Self.controlSpacing)
                            .padding(.leading, controlMargins.leading)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                            .animation(.easeInOut(duration: 0.2), value: showHUD)
                    }
                }
                .frame(width: videoRegionWidth)
                .clipShape(RoundedRectangle(cornerRadius: showEpisodeList ? 16 : 0))

                // In Book Mode (active vertical fold), leave the physical crease gap clear
                if showEpisodeList, let vFold = verticalFold {
                    Color.black
                        .frame(width: max(0, vFold.width))
                }

                // Episode list panel (snaps to right half of hinge in Book Mode)
                if showEpisodeList {
                    episodeListPanel(geo: geo)
                        .frame(width: drawerWidth)
                        .transition(reduceMotion ? .opacity : .move(edge: .trailing))
                }
            }
            .contentShape(Rectangle())
            // 1) Pinch: smart aspect fill toggle (clamped to prevent over-cropping on Duo / iPad)
            .simultaneousGesture(
                MagnificationGesture()
                    .onChanged { val in
                        if val > 1.15, !isAspectFilled {
                            isAspectFilled = true
                            applyAspectFill(true, in: videoAreaSize)
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        } else if val < 0.85, isAspectFilled {
                            isAspectFilled = false
                            applyAspectFill(false, in: videoAreaSize)
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        }
                    },
                including: applePlayer == nil ? .all : .subviews
            )
            // 2) Vertical swipe: brightness (left) / volume (right)
            .simultaneousGesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { val in
                        guard !showEpisodeList, !isLongPressSpeed, !isScrubbing else { return }
                        // Edge buffer: ignore swipes that start in top/bottom 60pt
                        // (avoids conflict with system swipe-to-close gestures)
                        let edgeBuffer: CGFloat = 60
                        guard val.startLocation.y > edgeBuffer,
                              val.startLocation.y < geo.size.height - edgeBuffer else { return }
                        let h = abs(val.translation.width)
                        let v = abs(val.translation.height)
                        if !isSwipeActive {
                            guard v > h * 1.2 else { return }
                            isSwipeActive = true
                            // If boost is active, start from effective brightness (1 + boost fraction)
                            swipeStartBrightness = vm.brightnessBoost > 1.0
                                ? 1.0 + CGFloat(vm.brightnessBoost - 1.0) / 0.5
                                : (Self.activeScreen?.brightness ?? brightnessValue)
                            let sysVol = AVAudioSession.sharedInstance().outputVolume
                            // If boost is active, start from effective volume (1 + boost fraction)
                            swipeStartVolume = vm.volumeBoost > 100
                                ? 1.0 + Float(vm.volumeBoost - 100) / 100.0
                                : sysVol
                            volumeValue = swipeStartVolume
                            brightnessValue = swipeStartBrightness
                        }
                        if val.startLocation.x < geo.size.width / 2 {
                            adjustMode = .brightness
                            let delta = -val.translation.height / geo.size.height
                            let raw = swipeStartBrightness + delta
                            if raw <= 1 {
                                // Normal system brightness range 0–1
                                let bri = max(0, min(1, raw))
                                Self.activeScreen?.brightness = bri; brightnessValue = bri
                                if vm.brightnessBoost > 1.0 { vm.setBrightnessBoost(1.0) }
                            } else {
                                // Boost range: system stays at 1, VLC filter goes 1.0–1.5
                                Self.activeScreen?.brightness = 1; brightnessValue = 1
                                let boost = Float(1.0 + min(0.5, max(0, (raw - 1) * 0.5)))
                                vm.setBrightnessBoost(boost)
                            }
                        } else {
                            adjustMode = .volume
                            // Use 1.0× sensitivity so a full-screen swipe covers ~1.0 range (enough for 0→2)
                            let delta = -val.translation.height / geo.size.height
                            let raw = Float(swipeStartVolume) + Float(delta)
                            if raw <= 1 {
                                // Normal system volume range 0–1
                                let vol = max(0, min(1, raw))
                                setSystemVolume(vol)
                                if vm.volumeBoost > 100 { vm.setVolumeBoost(100) }
                            } else {
                                // Boost range: system stays at 1, VLC goes 100–200
                                setSystemVolume(1)
                                let boost = Int32(100 + min(100, max(0, (raw - 1) * 100)))
                                vm.setVolumeBoost(boost)
                            }
                        }
                        adjustHideTask?.cancel()
                    }
                    .onEnded { _ in
                        isSwipeActive = false
                        adjustHideTask = Task {
                            try? await Task.sleep(for: .milliseconds(1400))
                            guard !Task.isCancelled else { return }
                            withAnimation { adjustMode = nil }
                        }
                    },
                including: applePlayer == nil ? .all : .subviews
            )
            .onChange(of: vm.videoSize) { _, _ in
                if isAspectFilled { videoScale = aspectFillScale }
            }
            // Sync custom subtitles with playback
            .onReceive(vm.live.$position.removeDuplicates()) { _ in
                subtitleManager.update(currentSeconds: vm.currentSeconds)
                // Update PiP subtitle layer if PiP is active
                if vm.isPipActive {
                    vm.updatePipSubtitleText(subtitleManager.currentText)
                }
            }
            // PiP subtitle overlay: add/remove CATextLayer on the video display layer
            .onChange(of: vm.isPipActive) { _, pipActive in
                if pipActive {
                    // Small delay to let PiP's display layer activate
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(300))
                        vm.addPipSubtitleLayer()
                        // Push current subtitle text immediately
                        vm.updatePipSubtitleText(subtitleManager.currentText)
                    }
                } else {
                    vm.removePipSubtitleLayer()
                }
            }
        .modifier(SafeAreaIgnoreModifier(enabled: !isInline))
        }
        .modifier(SafeAreaIgnoreModifier(enabled: !isInline))
        .environment(\.colorScheme, .dark)
        .statusBarHidden(!isInline)
        .animation(.linear(duration: 0.1), value: isScrubbing)
        .animation(.bouncy(duration: 0.25), value: showOverlay)
        .onChange(of: vm.isLoading) { _, loading in
            if loading {
                hideTask?.cancel()
                showOverlay = true
            } else {
                scheduleHide()
            }
        }
        .background(Color.black.modifier(SafeAreaIgnoreModifier(enabled: !isInline)))
        .background {
            Color.clear.onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { screenInsets = $0 }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
            if newSize != playerContainerSize {
                playerContainerSize = newSize
                if isAspectFilled { videoScale = aspectFillScale }
            }
            guard !isInline, newSize.width > 0, newSize.height > 0 else { return }
            let unfolded = min(newSize.width, newSize.height) >= 600
            if let previous = isUnfoldedDisplay, previous != unfolded {
                PlayerContainerView.syncOrientationSupport(
                    isPlayerActive: true,
                    isUnfolded: unfolded
                )
            }
            isUnfoldedDisplay = unfolded
        }
        .background {
            if !isInline, applePlayer == nil { // Apple's screen has its own
                // Hardware keyboard shortcuts via UIKeyCommand responder chain — avoids
                // `.focusable()` / `@FocusState` which causes UIKit to summon the software
                // keyboard when opening menus (e.g. the `...` options popover).
                ZStack {
                    Button("") {
                        vm.togglePlayPause()
                        showOverlay = true
                        scheduleHide()
                    }
                    .keyboardShortcut(.space, modifiers: [])

                    Button("") {
                        vm.skip(seconds: -10)
                        showOverlay = true
                        scheduleHide()
                    }
                    .keyboardShortcut(.leftArrow, modifiers: [])

                    Button("") {
                        vm.skip(seconds: 10)
                        showOverlay = true
                        scheduleHide()
                    }
                    .keyboardShortcut(.rightArrow, modifiers: [])

                    Button("") {
                        vm.forceStop()
                        onClose()
                    }
                    .keyboardShortcut(.escape, modifiers: [])
                }
                .frame(width: 0, height: 0)
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .animation(.spring(duration: 0.4, bounce: 0.15), value: showEpisodeList)
        .task(id: sleepTimer) { await waitForSleepTimer() }
        .onChange(of: item.id) { _, _ in
            // The person went on to another episode: the end meant was this one's.
            if sleepTimer == .endOfItem { sleepTimer = nil }
        }
        .task(id: item.id) {
            nextEpisode = nil
            skipSegments.reset()
            guard !isLive, !ExternalLiveTvID.isExternal(item.id) else { return }
            guard !isOffline else { offerNextDownload(); return }
            async let segments: () = skipSegments.load(itemId: item.id, appState: appState)
            async let next: () = loadNextEpisode()
            _ = await (segments, next)
        }
        .task(id: item.id) {
            // Downloaded films play without the server; channels have no previews.
            guard localURL == nil, !isLive, !ExternalLiveTvID.isExternal(item.id) else { previews.reset(); return }
            await previews.load(itemId: item.id, mediaSourceId: item.mediaSources?.first?.id, appState: appState)
        }
        .task {
            if !externalVM {
                vm.disableEngineSubtitles()
                // Start subtitle fetch and episode list in parallel with video load
                async let subtitleTask: () = autoSelectSubtitle()
                async let episodeTask: () = loadEpisodeList()
                if let url = localURL {
                    await vm.loadLocal(url: url, item: item, appState: appState, fromStart: fromStart)
                } else {
                    await vm.load(item: item, appState: appState, qualityOverride: qualityOverride, fromStart: fromStart)
                }
                // Ensure subtitle fetch completes before we consider player ready
                _ = await (subtitleTask, episodeTask)
            } else {
                // External VM: still load episode/channel list for navigation
                await loadEpisodeList()
            }
        }
        // Full-screen player hides the animated page backgrounds: pause them meanwhile.
        .onAppear { if !isInline { BackgroundMotion.shared.cover() } }
        .onDisappear { if !isInline { BackgroundMotion.shared.uncover() } }
        .onDisappear {
            vm.stop()  // no-op when PiP is active — preserves playback if backgrounded into PiP
        }
        .onAppear {
            scheduleHide()
            if let bri = Self.activeScreen?.brightness {
                brightnessValue = bri
            }
            volumeValue = AVAudioSession.sharedInstance().outputVolume
            // Init MPVolumeView off-screen in background to avoid first-tap stutter
            if mpVolView == nil {
                let v = MPVolumeView(frame: .init(x: -1000, y: -1000, width: 1, height: 1))
                v.alpha = 0.01
                UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }
                    .first?.windows.first?.addSubview(v)
                mpVolView = v
            }
        }
    }

    /// In from an edge; with Reduce Motion it only fades in.
    private func slide(_ edge: Edge) -> AnyTransition {
        reduceMotion ? .opacity : .move(edge: edge).combined(with: .opacity)
    }

    // MARK: - Controls Overlay

    /// Round buttons, the menu bar and the progress bar are all this high, as on Apple's screen.
    private static let controlHeight: CGFloat = 44
    private static let controlSpacing: CGFloat = 13

    /// The margins of Apple's screen.
    private var controlMargins: EdgeInsets {
        guard !isInline else { return EdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 10) }
        let side: CGFloat = AppDelegate.isPad ? 10 : 21
        return EdgeInsets(top: max(screenInsets.top, 24), leading: max(screenInsets.leading, side),
                          bottom: max(screenInsets.bottom, 24),
                          // The episode list is between the picture and the edge of the screen.
                          trailing: showEpisodeList ? side : max(screenInsets.trailing, side))
    }

    /// How far the subtitles have to move up to stay clear of the controls.
    private func subtitleClearance(height: CGFloat) -> CGFloat {
        guard !vm.isLoading, showOverlay || isScrubbing else { return 0 }
        let bar = controlMargins.bottom + Self.controlHeight + Self.controlSpacing
        if isScrubbing { return isSlowScrubbing ? bar + 20 : bar }
        let menus = bar + Self.controlHeight + Self.controlSpacing
        // No room for two lines between the menus and the play button: above the buttons, like Apple.
        let playButton = height / 2 + 46
        return playButton - 92 - menus > 80 ? menus : playButton + 8
    }

    @ViewBuilder
    private func controlsOverlay(geo: GeometryProxy, tabletopFold: CGRect?) -> some View {
        let margins = controlMargins

        if let fold = tabletopFold {
            // iPhone Duo Tabletop Mode: unobstructed video plays in the top half above the hinge,
            // while all playback controls live cleanly in the bottom touch deck below the hinge.
            VStack(spacing: 0) {
                sfNavigationBar
                    .sfVisible(!isScrubbing)
                    .padding(.top, 12)

                Spacer(minLength: 4)

                sfPlaybackButtons
                    .sfVisible(!isScrubbing && !vm.isLoading)

                Spacer(minLength: 4)

                VStack(spacing: Self.controlSpacing) {
                    sfActionButtons
                        .sfVisible(!isScrubbing && !vm.isLoading)

                    sfPlaybackProgress
                        .sfVisible(!vm.isLoading)
                }
            }
            .padding(.top, fold.maxY)
            .padding(.bottom, margins.bottom)
            .padding(.leading, margins.leading)
            .padding(.trailing, margins.trailing)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else {
            let occ = occlusionTopBarClearance(in: geo)
            ZStack {
                VStack(spacing: 0) {
                    sfNavigationBar
                        .sfVisible(!isScrubbing && (showOverlay || vm.isLoading))
                        .offset(y: showOverlay || vm.isLoading || reduceMotion ? 0 : -20)
                        .padding(.top, max(margins.top, occ.top))
                        .padding(.leading, max(margins.leading, occ.leading))
                        .padding(.trailing, max(margins.trailing, occ.trailing))

                    Spacer().allowsHitTesting(false)

                    VStack(spacing: Self.controlSpacing) {
                        sfActionButtons
                            .sfVisible(!isScrubbing && showOverlay && !vm.isLoading)

                        sfPlaybackProgress
                            .sfVisible(showOverlay && !vm.isLoading)
                    }
                    .padding(.bottom, margins.bottom)
                    .padding(.leading, margins.leading)
                    .padding(.trailing, margins.trailing)
                    .background(alignment: .bottom) {
                        LinearGradient(colors: [.clear, .black.opacity(0.5)], startPoint: .top, endPoint: .bottom)
                            .sfVisible(isScrubbing)
                            .frame(height: 120)
                    }
                }

                sfPlaybackButtons
                    .sfVisible(!isScrubbing && showOverlay && !vm.isLoading)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    /// Same size and place as the one of Apple's screen.
    private var appleCloseButton: some View {
        sfGlassButton("xmark") { vm.forceStop(); onClose() }
            .padding(.top, controlMargins.top)
            .padding(.leading, controlMargins.leading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Navigation Bar

    private var sfNavigationBar: some View {
        HStack(spacing: 12) {
            if !isInline {
                sfGlassButton("xmark") { vm.forceStop(); onClose() }
            }

            mediaInfoCard
                .contentShape(RoundedRectangle(cornerRadius: 14))
                .onTapGesture {
                    guard isEpisode || isLive else { return }
                    toggleEpisodeList()
                }
                .padding(.vertical, -8) // higher than the buttons, which stay where Apple's are
                .frame(maxWidth: .infinity, alignment: .leading)

            if !isInline, isEpisode || isLive {
                sfGlassButton(isLive ? "tv.and.mediabox" : "rectangle.stack.fill", action: toggleEpisodeList)
            }

            if !isInline, vm.canUseAirPlay {
                AirPlayButton()
                    .frame(width: Self.controlHeight, height: Self.controlHeight)
                    .glassEffect(.clear.interactive(), in: .circle)
            }

            if vm.isPipSupported, !vm.isOnTelevision {
                sfGlassButton(vm.isPipActive ? "pip.exit" : "pip.enter") { vm.togglePip() }
            }
        }
    }

    private func toggleEpisodeList() {
        withAnimation(.spring(duration: 0.4, bounce: 0.15)) { showEpisodeList.toggle() }
        if showEpisodeList { stopTimer() } else { pokeTimer() }
    }

    private var localQualityText: String {
        if let dl = DownloadManager.shared.downloads.first(where: { $0.id == item.id }) {
            return dl.qualityDisplayName
        }
        return VideoQuality.direct.displayName
    }

    private var sfQualityLabel: some View {
        HStack(spacing: 4) {
            Text(localURL != nil ? localQualityText : vm.selectedQuality.displayName)
                .scaledFont(12, weight: .bold, design: .rounded, upTo: 17)
                .foregroundStyle(.white.opacity(0.5))
            Circle()
                .fill(vm.statsIsTranscoding ? JGColor.warning.opacity(0.7) : ((vm.selectedQuality == .direct || vm.selectedQuality == .auto || (localURL != nil && localQualityText == "Direct")) ? JGColor.success.opacity(0.7) : Color.white.opacity(0.3)))
                .frame(width: 5, height: 5)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var sfQualityButton: some View {
        if localURL != nil {
            sfQualityLabel
                .glassEffect(.regular.tint(Color.black.opacity(0.05)), in: .capsule)
        } else {
            Menu {
                ForEach(VideoQuality.choices(for: item)) { q in
                    Button {
                        Task {
                            subtitleManager.reset()
                            await vm.changeQuality(to: q)
                            await autoSelectSubtitle()
                        }
                    } label: {
                        if vm.selectedQuality == q {
                            Label(q.displayName, systemImage: "checkmark")
                        } else {
                            Text(q.displayName)
                        }
                    }
                }
            } label: {
                sfQualityLabel
                    .glassEffect(.regular.tint(Color.black.opacity(0.05)), in: .capsule)
            }
            .buttonStyle(.plain)
            .menuStyle(.borderlessButton)
        }
    }

    private func sfGlassButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button {
            pokeTimer()
            action()
        } label: {
            Image(systemName: icon)
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: Self.controlHeight, height: Self.controlHeight)
                .contentShape(Circle())
        }
        .glassEffect(.clear.interactive(), in: .circle)
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }

    // MARK: - Playback Buttons

    private func accumulateSkip(_ seconds: Int) {
        skipAccum += seconds
        skipBounceCount += 1
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        skipCommitTask?.cancel()
        skipCommitTask = Task {
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            let total = skipAccum
            vm.skip(seconds: total)
            // Keep showing the total for a moment before fading
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.5)) { skipAccum = 0; doubleTapSide = nil }
            skipBounceCount = 0
        }
    }

    /// Without the server only what is on the device can play.
    private var isOffline: Bool {
        !NetworkMonitor.shared.isConnected || appState.manualOffline || appState.serverUnreachable
    }

    /// `finished`: the viewer goes on from the end of this one, not away from the middle of it.
    private func switchToEpisode(_ episode: JellyfinItem, finished: Bool = false) {
        // The server counts it as watched itself. Here a short one would still seem unfinished: the card
        // comes 30 seconds before the end.
        let watched = finished && isOffline ? (id: item.id, seconds: vm.totalSeconds) : nil
        let download = localURL == nil ? nil : DownloadManager.shared.downloads.first { $0.id == episode.id }
        // The list is as old as the player: one watched to its end since would open there again.
        let episode = isOffline ? download?.offlineItem() ?? episode : episode
        let otherSeason = episode.isEpisode && episode.parentIndexNumber != item.parentIndexNumber
        withAnimation(.spring(duration: 0.4, bounce: 0.15)) {
            showEpisodeList = false
            item = episode
        }
        if otherSeason { Task { await loadEpisodeList() } }
        Task {
            vm.stop()
            if let watched { LocalPlaybackStore.savePosition(watched.seconds, for: watched.id) }
            subtitleManager.reset()
            async let subtitle: () = autoSelectSubtitle()
            if let file = download?.localURL, FileManager.default.fileExists(atPath: file.path) {
                await vm.loadLocal(url: file, item: episode, appState: appState)
            } else {
                await vm.load(item: episode, appState: appState)
            }
            await subtitle   // leaving the scope without this would cancel it
        }
    }

    private var canGoPrev: Bool {
        guard let idx = episodeListItems.firstIndex(where: { $0.id == item.id }) else { return false }
        return idx > 0
    }
    private var canGoNext: Bool {
        guard let idx = episodeListItems.firstIndex(where: { $0.id == item.id }) else { return false }
        return idx < episodeListItems.count - 1
    }

    private var isEpisode: Bool { item.type == "Episode" }
    private var isLive: Bool { item.isChannel }
    /// Shows prev/next navigation buttons (episodes or live channels) — hidden inline
    private var hasListNavigation: Bool { !isInline && (isEpisode || isLive) }

    private func goToNeighbour(_ step: Int) {
        guard let index = episodeListItems.firstIndex(where: { $0.id == item.id }),
              episodeListItems.indices.contains(index + step) else { return }
        switchToEpisode(episodeListItems[index + step])
    }

    private func skipWithButton(_ seconds: Double) {
        guard vm.totalSeconds > 0 else { vm.skip(seconds: Int(seconds)); return }
        let target = max(0, min(vm.totalSeconds, (skipTarget ?? vm.currentSeconds) + seconds))
        skipTarget = target
        vm.seek(to: Float(target / vm.totalSeconds))
        skipTargetTask?.cancel()
        skipTargetTask = Task {
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { skipTarget = nil }
        }
    }

    private func sfCentreButton(_ icon: String, label: String, size: CGFloat, iconSize: CGFloat,
                                weight: Font.Weight = .medium, isOn: Bool = true,
                                action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: iconSize, weight: weight))
                .frame(width: size, height: size)
                .glassEffect(.clear.interactive(), in: .circle)
        }
        .opacity(isOn ? 1 : 0.3)
        .disabled(!isOn)
        .accessibilityLabel(label)
    }

    /// Like Apple's: back, play, forward. Channels cannot skip and go to their neighbours instead.
    private var sfPlaybackButtons: some View {
        HStack(spacing: isInline ? 16 : 52) {
            if isLive {
                if hasListNavigation {
                    sfCentreButton("backward.fill", label: String(localized: "Previous", bundle: Self.bundle), size: 64, iconSize: 24, isOn: canGoPrev) { goToNeighbour(-1) }
                }
            } else {
                sfCentreButton("gobackward.10", label: String(localized: "Back 10 seconds", bundle: Self.bundle), size: 64, iconSize: 29) { skipWithButton(-10) }
            }

            sfCentreButton(vm.isPlaying ? "pause.fill" : "play.fill", label: vm.isPlaying ? String(localized: "Pause", bundle: Self.bundle) : String(localized: "Play", bundle: Self.bundle),
                           size: 92, iconSize: 46) { vm.togglePlayPause() }

            if isLive {
                if hasListNavigation {
                    sfCentreButton("forward.fill", label: String(localized: "Next", bundle: Self.bundle), size: 64, iconSize: 24, isOn: canGoNext) { goToNeighbour(1) }
                }
            } else {
                sfCentreButton("goforward.10", label: String(localized: "Forward 10 seconds", bundle: Self.bundle), size: 64, iconSize: 29) { skipWithButton(10) }
            }
        }
        .buttonStyle(JGOverlayButtonStyle(onPressed: { p in
            if p { stopTimer() } else { pokeTimer() }
        }))
        .environment(\.layoutDirection, .leftToRight) // time runs to the right in every language
    }

    // MARK: - Playback Progress

    /// One glass capsule with the times on both sides of the bar, like Apple's.
    private var sfPlaybackProgress: some View {
        HStack(spacing: 13) {
            if isLive {
                liveBadge
                Capsule().fill(.white).frame(height: 8)
            } else {
                timeLabel { fmtTime(shownSeconds) }
                sfCapsuleSlider
                timeLabel(alignment: .trailing) {
                    showTotalTime ? fmtTime(vm.totalSeconds) : "\u{2212}" + fmtTime(max(0, vm.totalSeconds - shownSeconds))
                }
            }
        }
        .padding(.horizontal, 17)
        .frame(height: Self.controlHeight)
        .glassEffect(.clear, in: .capsule)
        .environment(\.layoutDirection, .leftToRight)
        .overlay(alignment: .top) {
            if isSlowScrubbing && !showsScrubbingLabel {
                slowScrubbingLabel.offset(y: -26)
                    .transition(.opacity.animation(.linear(duration: 0.1)))
            }
        }
    }

    private var slowScrubbingLabel: some View {
        HStack {
            Image(systemName: "backward.fill")
            Text(String(localized: "Slow Scrubbing", bundle: AppState.currentBundle))
            Image(systemName: "forward.fill")
        }.font(.caption)
    }

    /// The picture under the finger, when the server made pictures for this film.
    private var showsPreviewCard: Bool { isScrubbing && !isLive && previews.hasPictures }

    /// Without pictures, the time and the chapter alone (when the film has chapters).
    private var showsScrubbingLabel: Bool {
        showsPreviewCard || isScrubbing && !isLive && previews.chapterName(at: scrubbedSeconds) != nil
    }

    /// Above the bar, following the finger; it stops where it would leave the time labels.
    @ViewBuilder
    private var scrubbingPreview: some View {
        if showsScrubbingLabel {
            let barWidth = max(1, sliderContentSize.width)
            let cardWidth = min(260, max(150, barWidth * 0.34))
            let reach: CGFloat = 56
            let centre = min(max(displayProgress * barWidth, cardWidth / 2 - reach), barWidth - cardWidth / 2 + reach)
            let time = fmtTime(scrubbedSeconds)
            let chapter = previews.chapterName(at: scrubbedSeconds)
            VStack(spacing: 8) {
                if isSlowScrubbing { slowScrubbingLabel.foregroundStyle(.white) }
                if showsPreviewCard {
                    ScrubbingPreviewCard(picture: previews.picture(at: scrubbedSeconds), aspect: previews.aspect,
                                         width: cardWidth, time: time, chapter: chapter)
                } else {
                    ScrubbingTimeLabel(time: time, chapter: chapter)
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .glassEffect(.clear, in: .capsule)
                }
            }
            .frame(width: cardWidth + 2 * reach)
            .fixedSize(horizontal: false, vertical: true)
            .offset(x: centre - barWidth / 2,
                    y: -((Self.controlHeight - sliderContentSize.height) / 2 + 12))
            .allowsHitTesting(false)
            .transition(.opacity.animation(.linear(duration: 0.12)))
        }
    }

    private var shownSeconds: Double { isScrubbing ? scrubbedSeconds : vm.currentSeconds }

    /// As wide as the longest time of this film, so the bar keeps its length. A tap switches between
    /// the remaining and the total time.
    private func timeLabel(alignment: Alignment = .leading, _ text: @escaping () -> String) -> some View {
        Button {
            showTotalTime.toggle()
            pokeTimer()
        } label: {
            Text((alignment == .trailing ? "\u{2212}" : "") + fmtTime(vm.totalSeconds).map { $0.isNumber ? "0" : String($0) }.joined())
                .hidden()
                .overlay(alignment: alignment) { LivePlaybackView(live: vm.live) { Text(text()).fixedSize() } }
                .scaledFont(13, weight: .medium, upTo: 18).monospacedDigit()
                .foregroundStyle(.white)
                .frame(height: Self.controlHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// A tap loads the channel anew to catch up with the broadcast.
    private var liveBadge: some View {
        Button {
            Task {
                vm.stop()
                await vm.load(item: item, appState: appState)
            }
            pokeTimer()
        } label: {
            HStack(spacing: 6) {
                Circle().fill(JGColor.brand).frame(width: 7, height: 7)
                    .shadow(color: JGColor.brand.opacity(0.8), radius: 3)
                Text(String(localized: "LIVE", bundle: AppState.currentBundle))
                    .scaledFont(13, weight: .bold, upTo: 19)
                    .foregroundStyle(.white)
            }
            .frame(height: Self.controlHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Action Buttons (above progress bar)

    private var selectableAudioTracks: [JGAudioTrack] {
        if vm.usesServerAudioTracks {
            return vm.serverAudioStreams.map {
                JGAudioTrack(index: Int32($0.index), name: $0.languageName ?? $0.audioLabel)
            }
        }
        let sourceAudio = (resolvedItem ?? item).mediaStreams?.filter(\.isAudio) ?? []
        return vm.audioTracks.filter { $0.index >= 0 }.enumerated().map { offset, track in
            let name = sourceAudio.indices.contains(offset) ? sourceAudio[offset].languageName : nil
            return JGAudioTrack(index: track.index, name: name ?? track.name)
        }
    }

    private var sfActionButtons: some View {
        let cleanAudio = selectableAudioTracks
        let allSubs = (resolvedItem ?? item).mediaStreams?.filter(\.isSubtitle) ?? []
        let availableSubs: [JellyfinMediaStream] = localURL != nil
            ? allSubs.filter { Self.findLocalSubtitle(itemId: item.id, stream: $0) != nil }
            : allSubs

        return HStack(spacing: 0) {
            // The statistics take this place.
            if !isInline, !showHUD { endTimeLabel }
            Spacer(minLength: 12)
            if !isInline {
                JGActionBarView(
                    subtitleStreams: availableSubs,
                    audioTracks: cleanAudio,
                    currentSubIdx: vm.currentSubtitleIndex,
                    currentAudioIdx: vm.currentAudioIndex,
                    currentQuality: vm.selectedQuality,
                    qualities: VideoQuality.choices(for: item),
                    isTranscoding: vm.statsIsTranscoding,
                    isLocalFile: localURL != nil,
                    localQualityText: localQualityText,
                    currentSpeed: vm.playbackSpeed,
                    subtitleDelay: vm.subtitleDelaySecs,
                    showHUD: showHUD,
                    isLive: isLive,
                    isEpisode: isEpisode,
                    sleepTimer: sleepTimer,
                    onSubtitleChanged: { selectSubtitle(index: $0) },
                    onAudioChanged: { vm.setAudio(index: $0) },
                    onQualityChanged: { q in Task {
                        subtitleManager.reset()
                        await vm.changeQuality(to: q)
                        await autoSelectSubtitle()
                    }},
                    onSpeedChanged: { vm.setPlaybackSpeed($0) },
                    onShowDelayBar: { showDelayBar = true },
                    onSleepTimer: { sleepTimer = $0; pokeTimer() },
                    onToggleHUD: { showHUD.toggle() }
                ).equatable()
                .sfVisible(!showDelayBar) // the delay bar takes its place
            }
        }
    }

    // Action bar buttons are in JGActionBarView (isolated Equatable struct)

    // MARK: - Capsule Slider

    @State private var sliderContentSize: CGSize = .zero
    @State private var dragStartLocation: CGPoint = .zero
    @State private var currentDampingStart: CGPoint = .zero
    @State private var currentDampingValue: Double = 0
    @State private var currentDamping: Double = 1.0
    @State private var needsSetStart = true

    private var valueDamping: Double { isSlowScrubbing ? 0.1 : 1.0 }

    private var displayProgress: Double {
        if isScrubbing {
            return max(0, min(1, scrubbedSeconds / max(1, vm.totalSeconds)))
        }
        return max(0, min(1, Double(vm.position)))
    }

    private var sfCapsuleSlider: some View {
        LivePlaybackView(live: vm.live) {
            JGProgressBar(progress: displayProgress, buffered: vm.bufferedPosition,
                          marks: skipSegments.marks(total: vm.totalSeconds))
        }
            .frame(height: isScrubbing ? 14 : 8)
            .animation(.bouncy(duration: 0.4, extraBounce: 0.1), value: isScrubbing)
            .overlay(alignment: .top) {
                // A line with no height on the bar's top edge: the preview stands on it.
                Color.clear.frame(height: 0)
                    .overlay(alignment: .bottom) { scrubbingPreview }
            }
            .background(GeometryReader { g in
                Color.clear.onAppear { sliderContentSize = g.size }
                    .onChange(of: g.size) { _, s in sliderContentSize = s }
            })
            .overlay {
                Color.clear
                    .frame(height: Self.controlHeight)
                    .contentShape(Rectangle())
                    .highPriorityGesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .local)
                            .updating($isTouchingProgressBar) { _, touching, _ in touching = true }
                            .onChanged { val in
                                let width = max(1, sliderContentSize.width)
                                let total = max(1, vm.totalSeconds)
                                if !isScrubbing {
                                    scrubbedSeconds = vm.currentSeconds
                                    isScrubbing = true
                                    dragStartLocation = val.location
                                    currentDamping = valueDamping
                                    currentDampingStart = val.location
                                    currentDampingValue = vm.currentSeconds
                                    needsSetStart = false
                                    stopTimer()
                                }
                                if valueDamping != currentDamping {
                                    currentDamping = valueDamping
                                    currentDampingStart = val.location
                                    currentDampingValue = scrubbedSeconds
                                }
                                scrubTranslation = CGPoint(
                                    x: dragStartLocation.x - val.location.x,
                                    y: dragStartLocation.y - val.location.y)
                                let dx = (currentDampingStart.x - val.location.x) * currentDamping
                                let newSec = currentDampingValue - (dx / width) * total
                                scrubbedSeconds = max(0, min(total, newSec))
                                if scrubbedSeconds == 0 || scrubbedSeconds >= total {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                }
                            }
                            .onEnded { val in
                                let width = max(1, sliderContentSize.width)
                                let total = max(1, vm.totalSeconds)
                                let targetPos: Float
                                if abs(val.translation.width) < 4 && abs(val.translation.height) < 4 {
                                    // Direct tap on the progress bar: jump to tapped position
                                    targetPos = Float(max(0, min(1, val.location.x / width)))
                                } else {
                                    targetPos = Float(max(0, min(1, scrubbedSeconds / total)))
                                }
                                vm.seek(to: targetPos)
                                scrubTranslation = .zero
                                isScrubbing = false
                                needsSetStart = true
                                pokeTimer()
                            }
                    )
            }
            .frame(height: Self.controlHeight)
            .disabled(vm.isLoading)
            .animation(.linear(duration: 0.05), value: scrubbedSeconds)
            .onChange(of: isTouchingProgressBar) { _, touching in
                guard !touching else { return }
                // Swiping home from the progress bar: no onEnded, and the buttons stayed hidden.
                Task { @MainActor in
                    guard isScrubbing, !isTouchingProgressBar else { return }
                    scrubTranslation = .zero
                    isScrubbing = false
                    needsSetStart = true
                    pokeTimer()
                }
            }
            .onChange(of: isSlowScrubbing) { _, _ in
                guard isScrubbing else { return }
                UIImpactFeedbackGenerator(style: .soft).impactOccurred()
            }
    }

    @State private var showTotalTime = false

    // MARK: - Stats HUD

    /// "AVPlayer · Hardware": what plays the video and what really decodes it.
    private var playerRow: some View {
        let route = vm.statsRoute
        let player = [route.engine, route.player, vm.statsEngineLabel].first { !$0.isEmpty } ?? ""
        let name = route.fellBackFrom.map { "\($0) → \(player)" } ?? player
        let (decoder, color): (String?, Color) = switch route.decoder {
        case .hardware: (String(localized: "Hardware", bundle: Self.bundle), JGColor.success)
        case .software(let codec): ("\(String(localized: "Software", bundle: Self.bundle)) (\(codec))", JGColor.warning)
        case .unknown, .notReported: (nil, .white)
        }
        return HStack(spacing: 4) {
            Text(name).foregroundStyle(route.fellBackFrom == nil ? Color.white.opacity(0.75) : JGColor.warning)
            if let decoder { Text("· \(decoder)").foregroundStyle(color) }
        }
    }

    /// "AC3 5.1 English", or "DTS → AAC 5.1 English" if the server converts the sound.
    private var audioRow: String {
        // Channels rarely name a language.
        let language = vm.statsAudioLabel == String(localized: "Unknown", bundle: Self.bundle) ? "" : vm.statsAudioLabel
        let playing = language.isEmpty ? vm.statsAudioCodec : "\(vm.statsAudioCodec) \(language)"
        let source = vm.statsSourceAudioCodec
        let decoded = vm.statsAudioCodec.components(separatedBy: " ").first?.uppercased() ?? ""
        guard localURL == nil, vm.statsPlayMethod == .remux, !source.isEmpty, !decoded.isEmpty, decoded != "\u{2014}",
              DeviceDecodeCapabilities.normalized(source) != DeviceDecodeCapabilities.normalized(decoded) else { return playing }
        return "\(source) → \(playing)"
    }

    @ViewBuilder
    private func playMethodBadge(isLocal: Bool) -> some View {
        switch isLocal ? .local : vm.statsPlayMethod {
        case .local:
            Text(String(localized: "LOCAL PLAY", bundle: Self.bundle)).foregroundStyle(Color.white.opacity(0.75)).bold()
        case .originalFile:
            Text(String(localized: "ORIGINAL FILE", bundle: Self.bundle)).foregroundStyle(JGColor.success).bold()
        case .directPlay:
            Text(String(localized: "DIRECT PLAY", bundle: Self.bundle)).foregroundStyle(JGColor.success).bold()
        case .remux, .deviceRemux:
            Text(String(localized: "DIRECT STREAM", bundle: Self.bundle)).foregroundStyle(JGColor.info).bold()
        case .transcode:
            Text(String(localized: "TRANSCODE", bundle: Self.bundle)).foregroundStyle(JGColor.warning).bold()
        }
    }

    private var statsHUD: some View {
        let isLocal = localURL != nil
        return VStack(alignment: .leading, spacing: 3) {
            playerRow

            // ── Media info ──
            Text([vm.statsVideoCodec, vm.statsVideoResolution,
                  vm.statsVideoBitDepth, vm.statsVideoRange].filter { !$0.isEmpty }.joined(separator: " "))
            Text(audioRow)
                .foregroundStyle(.white.opacity(0.7))

            // ── Playback ──
            HStack(spacing: 4) {
                playMethodBadge(isLocal: isLocal)
                if !vm.statsContainer.isEmpty && vm.statsContainer != "—" {
                    Text("· \(vm.statsContainer)").foregroundStyle(.white.opacity(0.5))
                }
            }
            if !isLocal, !vm.statsAddress.isEmpty {
                Text(vm.statsAddress)
                    .foregroundStyle(.white.opacity(0.5))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            // Jellyfin also gives reasons for a remux, but those explain why direct play failed.
            if !isLocal && vm.statsPlayMethod == .transcode {
                if vm.statsIsManualQuality {
                    Text("\(String(localized: "Manual", bundle: Self.bundle)): \(vm.selectedQuality.displayName)")
                        .foregroundStyle(JGColor.warning.opacity(0.9))
                } else if !vm.statsTranscodeReasons.isEmpty {
                    Text(vm.statsTranscodeReasons.map { Self.readableReason($0) }.joined(separator: ", "))
                        .foregroundStyle(JGColor.warning.opacity(0.9))
                }
            }

            // ── Network ──
            if !isLocal {
                let quality = Self.networkQuality(
                    inputBitrate: vm.statsBitrateMbps,
                    demuxBitrate: vm.statsDemuxBitrateMbps,
                    dropped: vm.statsDroppedFrames,
                    decoded: vm.statsDecodedFrames
                )
                HStack(spacing: 6) {
                    Circle().fill(quality.color).frame(width: 6, height: 6)
                    // The dot says enough while all is well.
                    if let problem = quality.problem { Text(problem).foregroundStyle(quality.color) }
                    // The stream's own bitrate; download speed is not shown, it spikes far above
                    // the stream while the buffer fills.
                    if vm.statsDemuxBitrateMbps > 0 {
                        Text(String(format: "%.1f Mbps", locale: appState.currentLocale, vm.statsDemuxBitrateMbps))
                    }
                    if vm.statsReadBytes > 0 {
                        Text("\u{00B7} \(Self.formatBytes(vm.statsReadBytes))")
                            .foregroundStyle(.white.opacity(0.6))
                    }
                }
            }
            if vm.statsDroppedFrames > 0 {
                let dropColor: Color = {
                    let rate = vm.statsDecodedFrames > 100
                        ? Double(vm.statsDroppedFrames) / Double(vm.statsDecodedFrames) : 0
                    if rate > 0.03 { return JGColor.danger }
                    if rate > 0.005 { return JGColor.warning }
                    return JGColor.warning
                }()
                Text(String(format: String(localized: "Dropped: %lld frames", bundle: Self.bundle), Int64(vm.statsDroppedFrames)))
                    .foregroundStyle(dropColor.opacity(0.8))
            }

            // ── Performance ──
            HStack(spacing: 6) {
                let cpuColor: Color = vm.statsCpuUsage > 80 ? JGColor.danger : vm.statsCpuUsage > 40 ? JGColor.warning : JGColor.success
                Text(String(format: "CPU %.0f%%", vm.statsCpuUsage))
                    .foregroundStyle(cpuColor)
                if vm.statsFps > 0 {
                    Text(String(format: "\u{00B7} %.0f fps", vm.statsFps))
                        .foregroundStyle(.white.opacity(0.7))
                }
                if vm.statsThermal == .serious || vm.statsThermal == .critical {
                    Text("\u{00B7} " + (vm.statsThermal == .critical ? String(localized: "Very Hot", bundle: Self.bundle) : String(localized: "Hot", bundle: Self.bundle)))
                        .foregroundStyle(vm.statsThermal == .critical ? JGColor.danger : JGColor.warning)
                }
            }
        }
        .scaledFont(11, weight: .medium, design: .monospaced, upTo: 14)
        .foregroundStyle(.white)
        .padding(8)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
    }

    /// Network quality based on current input bitrate.
    /// inputBitrate = how fast data arrives from network. 0 means buffer is full (good) or no data (bad).
    /// demuxBitrate = how fast player consumes data. If input < demux consistently, buffering will happen.
    private static func networkQuality(inputBitrate: Double, demuxBitrate: Double, dropped: Int32, decoded: Int32) -> (problem: String?, color: Color) {
        let b = AppState.currentBundle
        // No data flowing yet
        if inputBitrate == 0 && demuxBitrate == 0 && decoded == 0 {
            return (String(localized: "Connecting", bundle: b), JGColor.warning)
        }
        // No decoded frame count (AVPlayer): judge by its measured download speed against the
        // stream's bitrate — slower than the stream means it will stall.
        if decoded == 0 {
            if demuxBitrate > 0 && inputBitrate > 0 && inputBitrate < demuxBitrate {
                return (String(localized: "Slow", bundle: b), JGColor.warning)
            }
            return (nil, JGColor.success)
        }
        // Full analysis available (VLC / KSMEPlayer)
        let dropRate = decoded > 100 ? Double(dropped) / Double(decoded) : 0
        if dropRate > 0.03 { return (String(localized: "Poor", bundle: b), JGColor.danger) }
        if demuxBitrate > 0 && inputBitrate > 0 && inputBitrate < demuxBitrate * 0.5 {
            return (String(localized: "Slow", bundle: b), JGColor.warning)
        }
        if dropRate > 0.005 { return (String(localized: "Fair", bundle: b), JGColor.warning) }
        return (nil, JGColor.success)
    }

    private static func formatBytes(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024
        if kb < 1024 { return String(format: "%.0f KB", kb) }
        let mb = kb / 1024
        if mb < 1024 { return String(format: "%.1f MB", mb) }
        let gb = mb / 1024
        return String(format: "%.2f GB", gb)
    }

    private static var bundle: Bundle { AppState.currentBundle }
    private static func readableReason(_ reason: String) -> String {
        switch reason {
        case "VideoCodecNotSupported": return String(localized: "Video codec not supported", bundle: bundle)
        case "AudioCodecNotSupported": return String(localized: "Audio codec not supported", bundle: bundle)
        case "ContainerNotSupported": return String(localized: "Container not supported", bundle: bundle)
        case "VideoBitDepthNotSupported": return String(localized: "Bit depth not supported", bundle: bundle)
        case "VideoRangeTypeNotSupported": return String(localized: "HDR → SDR conversion", bundle: bundle)
        case "VideoProfileNotSupported": return String(localized: "Video profile not supported", bundle: bundle)
        case "VideoLevelNotSupported": return String(localized: "Video level not supported", bundle: bundle)
        case "AudioProfileNotSupported": return String(localized: "Audio profile not supported", bundle: bundle)
        case "ContainerBitrateExceedsLimit": return String(localized: "Bitrate limit exceeded", bundle: bundle)
        case "VideoBitrateNotSupported": return String(localized: "Video bitrate too high", bundle: bundle)
        case "AudioBitrateNotSupported": return String(localized: "Audio bitrate too high", bundle: bundle)
        case "AudioChannelsNotSupported": return String(localized: "Audio channels not supported", bundle: bundle)
        case "SubtitleCodecNotSupported": return String(localized: "Subtitle codec not supported", bundle: bundle)
        case "DirectPlayError": return String(localized: "Direct play error", bundle: bundle)
        case "VideoResolutionNotSupported": return String(localized: "Resolution not supported", bundle: bundle)
        case "AudioSampleRateNotSupported": return String(localized: "Sample rate not supported", bundle: bundle)
        default: return reason
        }
    }

    // MARK: - More Menu (native Menu with accordion sub-menus)

    private var sfMoreMenu: some View {
        let cleanAudio = selectableAudioTracks
        let allSubs = (resolvedItem ?? item).mediaStreams?.filter(\.isSubtitle) ?? []
        let availableSubs: [JellyfinMediaStream] = localURL != nil
            ? allSubs.filter { Self.findLocalSubtitle(itemId: item.id, stream: $0) != nil }
            : allSubs
        return JGMoreMenuView(
            subtitleStreams: availableSubs,
            audioTracks: cleanAudio,
            currentSubIdx: vm.currentSubtitleIndex,
            currentAudioIdx: vm.currentAudioIndex,
            currentQuality: vm.selectedQuality,
            qualities: VideoQuality.choices(for: item),
            subtitleDelay: vm.subtitleDelaySecs,
            onSubtitleChanged: { selectSubtitle(index: $0) },
            onAudioChanged: { vm.setAudio(index: $0) },
            onQualityChanged: { q in Task {
                subtitleManager.reset()
                await vm.changeQuality(to: q)
                await autoSelectSubtitle()
            } },
            onDelayChanged: { vm.setSubtitleDelay($0); subtitleManager.delaySecs = vm.subtitleDelaySecs },
            onShowDelayBar: { showDelayBar = true },
            currentSpeed: vm.playbackSpeed,
            onSpeedChanged: { vm.setPlaybackSpeed($0) },
            showHUD: showHUD,
            onToggleHUD: { showHUD.toggle() },
            onPressed: { p in if p { stopTimer() } else { pokeTimer() } }
        ).equatable()
    }

    // MARK: - Episode List Panel

    private func episodeDrawerWidth(for containerWidth: CGFloat) -> CGFloat {
        containerWidth >= 760 ? min(max(containerWidth * 0.32, 300), 380) : containerWidth * 0.42
    }

    private func episodeListPanel(geo: GeometryProxy) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack {
                if item.isChannel {
                    Text(String(localized: "Channels", bundle: Self.bundle))
                        .scaledFont(16, weight: .bold, upTo: 24)
                        .foregroundStyle(.white)
                } else if let se = item.parentIndexNumber {
                    Text(String(format: String(localized: "Season %lld", bundle: Self.bundle), Int64(se)))
                        .scaledFont(16, weight: .bold, upTo: 24)
                        .foregroundStyle(.white)
                }
                Spacer()
                Button {
                    withAnimation(.spring(duration: 0.4, bounce: 0.15)) {
                        showEpisodeList = false
                    }
                    pokeTimer()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, geo.safeAreaInsets.top + 12)
            .padding(.bottom, 10)

            // List
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: item.isChannel ? 2 : 12) {
                        ForEach(episodeListItems) { listItem in
                            Group {
                                if item.isChannel {
                                    channelRow(channel: listItem)
                                } else {
                                    episodeRow(episode: listItem)
                                }
                            }
                            .id(listItem.id)
                            .onTapGesture {
                                guard listItem.id != item.id else {
                                    withAnimation(.spring(duration: 0.4, bounce: 0.15)) { showEpisodeList = false }
                                    return
                                }
                                guard item.isChannel else { switchToEpisode(listItem); return }
                                withAnimation(.spring(duration: 0.4, bounce: 0.15)) {
                                    showEpisodeList = false
                                    item = listItem
                                }
                                Task {
                                    vm.stop()
                                    subtitleManager.reset()
                                    await vm.load(item: listItem, appState: appState)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, geo.safeAreaInsets.bottom + 16)
                }
                .onAppear {
                    proxy.scrollTo(item.id, anchor: .center)
                }
            }
        }
        .background(Color.black.opacity(0.95))
    }

    private func channelRow(channel: JellyfinItem) -> some View {
        let isCurrent = channel.id == item.id
        return HStack(spacing: 10) {
            // Channel logo
            FallbackAsyncImage(
                primaryURL: LiveTvChannelArt.logoURL(for: channel, serverURL: appState.serverURL, maxWidth: 80),
                fallbackURL: nil,
                placeholder: Image(systemName: "tv")
                    .font(.system(size: 14))
                    .foregroundStyle(.white.opacity(0.4)),
                contentMode: .fit
            )
            .frame(width: 36, height: 36)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .background(RoundedRectangle(cornerRadius: 6).fill(.white.opacity(0.1)))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if let num = channel.channelNumber {
                        Text(num)
                            .scaledFont(11, weight: .bold, upTo: 16).monospacedDigit()
                            .foregroundStyle(isCurrent ? Color.accentColor : .white.opacity(0.5))
                    }
                    Text(channel.name)
                        .scaledFont(13, weight: isCurrent ? .bold : .medium, upTo: 21)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                if let program = channel.currentProgram {
                    Text(program.name)
                        .scaledFont(11, upTo: 17)
                        .foregroundStyle(.white.opacity(0.45))
                        .lineLimit(1)
                }
            }

            Spacer()

            if isCurrent {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 4)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isCurrent ? Color.accentColor.opacity(0.15) : .clear)
        )
        .contentShape(Rectangle())
    }

    private func episodeRow(episode: JellyfinItem) -> some View {
        let isCurrent = episode.id == item.id
        let thumbURL: URL? = {
            if let cached = DownloadManager.localPosterURL(itemId: episode.id) {
                return cached
            }
            return JellyfinAPI.shared.imageURL(
                serverURL: appState.serverURL,
                itemId: episode.id,
                imageType: "Primary",
                maxWidth: 300
            )
        }()

        return HStack(alignment: .top, spacing: 10) {
            // Thumbnail
            ZStack(alignment: .bottomLeading) {
                FallbackAsyncImage(
                    primaryURL: thumbURL,
                    fallbackURL: nil,
                    placeholder: Color.white.opacity(0.1)
                )
                .frame(width: 96, height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(isCurrent ? Color.accentColor : .clear, lineWidth: 2)
                )

                // Progress bar
                if let pos = episode.userData?.resumePositionSeconds,
                   let ticks = episode.runTimeTicks, ticks > 0 {
                    let progress = min(pos / (Double(ticks) / 10_000_000), 1.0)
                    GeometryReader { g in
                        VStack {
                            Spacer()
                            Capsule().fill(.white)
                                .frame(width: (g.size.width - 8) * progress, height: 2)
                                .padding(.horizontal, 4)
                                .padding(.bottom, 3)
                        }
                    }
                    .frame(width: 96, height: 54)
                }

                // Watched badge
                if episode.userData?.played == true {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.white)
                        .background(JGColor.success, in: Circle())
                        .offset(x: 80, y: -40)
                }
            }

            // Info
            VStack(alignment: .leading, spacing: 3) {
                Text(episode.name)
                    .scaledFont(13, weight: isCurrent ? .bold : .medium, upTo: 21)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                HStack(spacing: 4) {
                    if let ep = episode.indexNumber {
                        Text("E\(ep)")
                            .scaledFont(11, weight: .semibold, design: .rounded, upTo: 16)
                            .foregroundStyle(isCurrent ? Color.accentColor : .white.opacity(0.5))
                    }
                    if let ticks = episode.runTimeTicks {
                        let mins = Int(ticks / 600_000_000)
                        Text("\u{00B7} " + String(format: String(localized: "%lld min", bundle: Self.bundle), Int64(mins)))
                            .scaledFont(11, weight: .medium, upTo: 16)
                            .foregroundStyle(.white.opacity(0.35))
                    }
                }
                if let overview = episode.overview, !overview.isEmpty {
                    Text(overview)
                        .scaledFont(11, upTo: 17)
                        .foregroundStyle(.white.opacity(0.4))
                        .lineLimit(2)
                }
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    // MARK: - Sleep Timer

    private func waitForSleepTimer() async {
        guard case .at(let date) = sleepTimer else { return }
        do {
            try await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow)))
            // Between two episodes there is nothing to pause yet.
            while vm.isLoading, vm.error == nil { try await Task.sleep(for: .milliseconds(300)) }
        } catch { return }
        sleepTimer = nil
        if isLive {
            // A paused channel would keep its connection, and with it the tuner.
            vm.forceStop()
            onClose()
            return
        }
        // The card of the next episode waits while the film is paused, but not at its very end.
        if vm.totalSeconds - vm.currentSeconds < 2 { nextCardDismissedFor = item.id }
        if vm.isPlaying { vm.togglePlayPause() }
    }

    /// "Ends at 22:41", and what is left of the sleep timer. In the row of the menus, on the other side.
    private var endTimeLabel: some View {
        // The timeline moves the end on while the film is paused.
        TimelineView(.periodic(from: .now, by: 10)) { _ in
            LivePlaybackView(live: vm.live) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { endTime; sleepState }
                    VStack(alignment: .leading, spacing: 3) { sleepState; endTime }
                }
                .scaledFont(13, weight: .medium, upTo: 18).monospacedDigit()
                .foregroundStyle(.white.opacity(0.9))
                .shadow(color: .black.opacity(0.6), radius: 3) // there is no glass behind it
                .lineLimit(1)
            }
        }
        .padding(.leading, 17) // in line with the time below
    }

    @ViewBuilder
    private var endTime: some View {
        if !isLive, vm.totalSeconds > 0 {
            let left = max(0, vm.totalSeconds - vm.currentSeconds) / Double(max(vm.playbackSpeed, 0.1))
            Text(String(format: String(localized: "Ends at %@", bundle: Self.bundle),
                        SleepTimer.clock(.now.addingTimeInterval(left))))
        }
    }

    @ViewBuilder
    private var sleepState: some View {
        if let sleepTimer {
            let text = switch sleepTimer {
            case .at(let date): SleepTimer.minutesText(max(1, Int((date.timeIntervalSinceNow / 60).rounded(.up))))
            case .endOfItem: SleepTimer.endText(isEpisode: isEpisode)
            }
            HStack(spacing: 4) {
                Image(systemName: "moon.zzz.fill")
                Text(text)
            }
            .accessibilityElement()
            .accessibilityLabel(Text(verbatim: String(localized: "Sleep Timer", bundle: Self.bundle) + ", " + text))
        }
    }

    // MARK: - Skip Intro / Next Episode

    private var skipPrompts: some View {
        let margins = controlMargins
        // Apple's screen shows and hides its controls itself: stay above where they would be.
        let ownControlsUp = applePlayer == nil && showOverlay && !isScrubbing
        let controlsUp = applePlayer != nil || ownControlsUp
        return SkipPromptLayer(
            live: vm.live,
            segments: skipSegments,
            seconds: { vm.currentSeconds },
            total: vm.totalSeconds,
            isPlaying: vm.isPlaying,
            controlsShown: ownControlsUp,
            next: nextEpisode,
            nextDismissed: nextCardDismissedFor == item.id,
            startsNext: sleepTimer != .endOfItem && !nextMaySkipSome,
            serverURL: appState.serverURL,
            onSkip: { end in
                pokeTimer()
                vm.seek(seconds: end)
            },
            onPlayNext: {
                guard let next = nextEpisode else { return }
                switchToEpisode(next, finished: true)
            },
            onWatchCredits: { nextCardDismissedFor = item.id }
        )
        .padding(.trailing, margins.trailing)
        .padding(.bottom, margins.bottom + (controlsUp ? 2 * (Self.controlHeight + Self.controlSpacing) : 0))
        .animation(.spring(duration: 0.4, bounce: 0.15), value: controlsUp)
        .sfVisible(!isScrubbing && !showEpisodeList && !showDelayBar)
    }

    /// The episode after this one: the next in the list when it is loaded, else the server's.
    private func loadNextEpisode() async {
        guard item.isEpisode, let seriesId = item.seriesId else { return }
        nextMaySkipSome = false
        if let idx = episodeListItems.firstIndex(where: { $0.id == item.id }), idx + 1 < episodeListItems.count {
            nextEpisode = episodeListItems[idx + 1]
            return
        }
        let current = item.id
        do {
            let next = try await JellyfinAPI.shared.getEpisodeAfter(
                serverURL: appState.serverURL, seriesId: seriesId, itemId: current,
                userId: appState.userId, token: appState.token)
            guard !Task.isCancelled, item.id == current else { return }
            nextEpisode = next
        } catch {
            guard !Task.isCancelled, item.id == current else { return }
            offerNextDownload()
        }
    }

    /// Without the server: the next one on the device, when this one plays from there too.
    private func offerNextDownload() {
        guard localURL != nil, item.isEpisode,
              let next = DownloadManager.shared.episode(after: item.id) else { return }
        nextMaySkipSome = !next.followsDirectly
        nextEpisode = next.download.offlineItem()
    }

    private func loadEpisodeList() async {
        // Live TV: load channel list
        if item.isChannel {
            await loadChannelList()
            return
        }

        guard item.type == "Episode",
              let seriesId = item.seriesId else { return }

        // Try API first (even for downloaded episodes, if online)
        if isOffline, localURL != nil {
            // Offline fallback: load only downloaded episodes
            let downloaded = DownloadManager.shared.downloads
                .filter { $0.seriesId == seriesId && $0.seasonNumber == item.parentIndexNumber }
                .sorted { ($0.episodeNumber ?? 0) < ($1.episodeNumber ?? 0) }
            episodeListItems = downloaded.map { $0.offlineItem() }
            return
        }

        // Online: fetch from API
        do {
            let seasonsResp = try await JellyfinAPI.shared.getItems(
                serverURL: appState.serverURL,
                userId: appState.userId,
                token: appState.token,
                parentId: seriesId,
                itemTypes: ["Season"],
                sortBy: "IndexNumber",
                sortOrder: "Ascending",
                limit: 100
            )
            if let currentSeason = seasonsResp.items.first(where: { $0.indexNumber == item.parentIndexNumber }) {
                let epsResp = try await JellyfinAPI.shared.getItems(
                    serverURL: appState.serverURL,
                    userId: appState.userId,
                    token: appState.token,
                    parentId: currentSeason.id,
                    itemTypes: ["Episode"],
                    sortBy: "IndexNumber",
                    sortOrder: "Ascending",
                    limit: 200
                )
                episodeListItems = epsResp.items
            }
        } catch {
            Logger(subsystem: "JellyGo", category: "JellyGoPlayerView").error("loadEpisodeList failed: \(error)")
        }
    }

    private func loadChannelList() async {
        // External list channel: offer the external channels (they never come from the server).
        if ExternalLiveTvID.isExternal(item.id) {
            var channels = ExternalLiveTvStore.shared.visibleItems()
            if UserDefaults.standard.bool(forKey: "jellygo.liveTvFavoritesOnly") {
                channels = channels.filter { $0.userData?.isFavorite == true }
            }
            episodeListItems = channels
            return
        }
        do {
            var channels = try await JellyfinAPI.shared.getLiveTvChannels(
                serverURL: appState.serverURL,
                userId: appState.userId,
                token: appState.token
            )
            // If launched from favorites view, show only favorites in player channel list
            if UserDefaults.standard.bool(forKey: "jellygo.liveTvFavoritesOnly") {
                channels = channels.filter { $0.userData?.isFavorite == true }
            }
            episodeListItems = channels
        } catch {
            Logger(subsystem: "JellyGo", category: "JellyGoPlayerView").error("loadChannelList failed: \(error)")
        }
    }

    // MARK: - Media Info Card

    private var mediaInfoCard: some View {
        let isEpisode = item.type == "Episode"
        let isChannel = item.isChannel

        let logoId = isEpisode ? (item.seriesId ?? item.id) : item.id
        let logoURL: URL? = isChannel
            ? LiveTvChannelArt.logoURL(for: item, serverURL: appState.serverURL, maxWidth: 120)
            : (DownloadManager.localLogoURL(itemId: logoId)
                ?? JellyfinAPI.shared.logoURL(serverURL: appState.serverURL, itemId: logoId, maxWidth: 300))

        return HStack(spacing: 12) {
            if isChannel {
                // Channel logo — square, smaller
                FallbackAsyncImage(
                    primaryURL: logoURL,
                    fallbackURL: nil,
                    placeholder: Image(systemName: "tv")
                        .font(.system(size: 16))
                        .foregroundStyle(.white.opacity(0.5)),
                    contentMode: .fit
                )
                .frame(width: 32, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            } else {
                FallbackAsyncImage(
                    primaryURL: logoURL,
                    fallbackURL: nil,
                    placeholder: Text(isEpisode ? (item.seriesName ?? item.name) : item.name)
                        .scaledFont(15, weight: .bold, upTo: 20)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7),
                    contentMode: .fit
                )
                .frame(maxWidth: 100, maxHeight: 40)
            }

            if isChannel {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        if let num = item.channelNumber {
                            Text(num)
                                .scaledFont(11, weight: .bold, upTo: 15).monospacedDigit()
                                .foregroundStyle(.white.opacity(0.5))
                        }
                        Text(item.name)
                            .scaledFont(13, weight: .semibold, upTo: 19)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    if let program = item.currentProgram {
                        Text(program.name)
                            .scaledFont(11, weight: .medium, upTo: 15)
                            .foregroundStyle(.white.opacity(0.5))
                            .lineLimit(1)
                    }
                }
            } else if isEpisode {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.name)
                        .scaledFont(13, weight: .semibold, upTo: 19)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let se = item.parentIndexNumber, let ep = item.indexNumber {
                        Text("S\(se) \u{00B7} E\(ep)")
                            .scaledFont(11, weight: .medium, design: .rounded, upTo: 15)
                            .foregroundStyle(.white.opacity(0.5))
                    }
                }
            } else {
                if let year = item.productionYear {
                    Text(String(year))
                        .scaledFont(12, weight: .medium, upTo: 17)
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .glassEffect(.regular.tint(Color.black.opacity(0.15)), in: .rect(cornerRadius: 14))
    }

    // MARK: - Subtitle Delay Bar

    @State private var delayDragStart: Double = 0

    private var subtitleDelayBar: some View {
        HStack(spacing: 14) {
            Image(systemName: "timer")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(.white.opacity(0.6))

            // Horizontal slider track
            GeometryReader { geo in
                let range: Double = 20 // -10 to +10
                let pct = (vm.subtitleDelaySecs + 10) / range
                let barW = geo.size.width

                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.15))
                    Capsule().fill(.white)
                        .frame(width: max(4, barW * CGFloat(pct)))
                }
                .frame(height: 6)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { val in
                            let frac = val.location.x / barW
                            let clamped = max(0, min(1, frac))
                            let newVal = (clamped * range) - 10
                            let snapped = (newVal * 10).rounded() / 10
                            vm.setSubtitleDelay(snapped)
                            subtitleManager.delaySecs = vm.subtitleDelaySecs
                        }
                )
            }
            .frame(width: 220, height: 36)

            Text(vm.subtitleDelaySecs == 0
                 ? "0s"
                 : String(format: "%+.1fs", vm.subtitleDelaySecs))
                .scaledFont(13, weight: .bold, design: .monospaced, upTo: 18)
                .foregroundStyle(.white)
                .frame(minWidth: 50)
                .contentTransition(.numericText())
                .animation(.smooth(duration: 0.15), value: vm.subtitleDelaySecs)

            Button {
                vm.setSubtitleDelay(0)
                subtitleManager.delaySecs = 0
            } label: {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(vm.subtitleDelaySecs != 0 ? 0.8 : 0.2))
            }
            .disabled(vm.subtitleDelaySecs == 0)
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
        .contentShape(Rectangle())
        .onTapGesture { }
        .glassEffect(in: .rect(cornerRadius: 18))
    }

    // MARK: - Brightness Bar (Left)

    private var brightnessBar: some View {
        let isBoost = vm.brightnessBoost > 1.0
        let sysZone: CGFloat = 0.75
        let boostZone: CGFloat = 0.25
        let boostFrac = CGFloat(max(0, vm.brightnessBoost - 1.0)) / 0.5
        let barHeight: CGFloat = 140 + 30 * boostFrac
        let sysBri = CGFloat(min(1, max(0, brightnessValue)))
        return VStack(spacing: 10) {
            Image(systemName: briIcon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(isBoost ? (vm.brightnessBoost > 1.3 ? JGColor.goldBottom : JGColor.goldTop) : .white.opacity(0.6))
                .contentTransition(.symbolEffect(.replace))

            GeometryReader { geo in
                let barH = geo.size.height
                let sysH = barH * sysZone
                let normalFillH = sysH * sysBri
                let boostFillH = barH * boostZone * boostFrac
                let fillH = isBoost ? sysH + boostFillH : normalFillH
                ZStack(alignment: .bottom) {
                    Capsule().fill(.white.opacity(0.15))
                        .frame(width: 6)
                    // 100% marker dot
                    Circle().fill(.white.opacity(0.3))
                        .frame(width: 4, height: 4)
                        .offset(y: -(sysH - 2))
                    // Unified fill capsule with gradient for boost zone
                    Capsule()
                        .fill(
                            LinearGradient(
                                stops: [
                                    .init(color: .white, location: 0),
                                    .init(color: .white, location: isBoost ? sysH / max(1, fillH) : 1),
                                    .init(color: JGColor.warning, location: isBoost ? sysH / max(1, fillH) + 0.01 : 1),
                                    .init(color: JGColor.warning, location: 1)
                                ],
                                startPoint: .bottom,
                                endPoint: .top
                            )
                        )
                        .frame(width: 6, height: max(4, fillH))
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { val in
                            var tx = Transaction()
                            tx.disablesAnimations = true
                            withTransaction(tx) {
                                let frac = 1.0 - (val.location.y / barH)
                                if frac <= sysZone {
                                    let bri = max(0, min(1, frac / sysZone))
                                    Self.activeScreen?.brightness = bri
                                    brightnessValue = bri
                                    if vm.brightnessBoost > 1.0 { vm.setBrightnessBoost(1.0) }
                                } else {
                                    Self.activeScreen?.brightness = 1
                                    brightnessValue = 1
                                    let bf = (frac - sysZone) / boostZone
                                    vm.setBrightnessBoost(Float(1.0 + min(0.5, max(0, bf * 0.5))))
                                }
                            }
                        }
                )
            }
            .frame(width: 36, height: barHeight)

            Text("\(Int(vm.brightnessBoost * 100))%")
                .scaledFont(11, weight: .semibold, design: .rounded, upTo: 13)
                .foregroundStyle(vm.brightnessBoost > 1.3 ? JGColor.goldBottom : JGColor.goldTop)
                .opacity(isBoost ? 1 : 0)
                .frame(height: isBoost ? nil : 0)
        }
        .animation(.easeInOut(duration: 0.3), value: vm.brightnessBoost)
        .animation(.smooth(duration: 0.15), value: brightnessValue)
        .padding(.horizontal, 2).padding(.vertical, 14)
        .glassEffect(in: .rect(cornerRadius: 16))
    }

    // MARK: - Volume Bar (Right)

    private var volumeBar: some View {
        let isBoost = vm.volumeBoost > 100
        let sysZone: CGFloat = 0.75
        let boostZone: CGFloat = 0.25
        let boostFrac = CGFloat(max(0, vm.volumeBoost - 100)) / 100.0
        let barHeight: CGFloat = 140 + 30 * boostFrac
        let sysVol = CGFloat(min(1, max(0, volumeValue)))
        return VStack(spacing: 10) {
            Image(systemName: volIcon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(isBoost ? JGColor.warning : .white.opacity(0.6))
                .contentTransition(.symbolEffect(.replace))

            GeometryReader { geo in
                let barH = geo.size.height
                let sysH = barH * sysZone
                let normalFillH = sysH * sysVol
                let boostFillH = barH * boostZone * boostFrac
                // Single unified fill height
                let fillH = isBoost ? sysH + boostFillH : normalFillH
                ZStack(alignment: .bottom) {
                    Capsule().fill(.white.opacity(0.15))
                        .frame(width: 6)
                    // 100% marker dot
                    Circle().fill(.white.opacity(0.3))
                        .frame(width: 4, height: 4)
                        .offset(y: -(sysH - 2))
                    // Unified fill capsule with gradient for boost zone
                    Capsule()
                        .fill(
                            LinearGradient(
                                stops: [
                                    .init(color: .white, location: 0),
                                    .init(color: .white, location: isBoost ? sysH / max(1, fillH) : 1),
                                    .init(color: JGColor.warning, location: isBoost ? sysH / max(1, fillH) + 0.01 : 1),
                                    .init(color: JGColor.warning, location: 1)
                                ],
                                startPoint: .bottom,
                                endPoint: .top
                            )
                        )
                        .frame(width: 6, height: max(4, fillH))
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { val in
                            var tx = Transaction()
                            tx.disablesAnimations = true
                            withTransaction(tx) {
                                let frac = Float(1.0 - (val.location.y / barH))
                                if frac <= Float(sysZone) {
                                    let vol = max(0, frac / Float(sysZone))
                                    setSystemVolume(vol)
                                    if vm.volumeBoost > 100 { vm.setVolumeBoost(100) }
                                } else {
                                    setSystemVolume(1)
                                    let bf = (frac - Float(sysZone)) / Float(boostZone)
                                    vm.setVolumeBoost(Int32(100 + min(100, max(0, bf * 100))))
                                }
                            }
                        }
                )
            }
            .frame(width: 36, height: barHeight)

            Text("\(vm.volumeBoost)%")
                .scaledFont(11, weight: .semibold, design: .rounded, upTo: 13)
                .foregroundStyle(JGColor.warning)
                .opacity(isBoost ? 1 : 0)
                .frame(height: isBoost ? nil : 0)
        }
        .animation(.easeInOut(duration: 0.3), value: vm.volumeBoost)
        .animation(.smooth(duration: 0.15), value: volumeValue)
        .padding(.horizontal, 2).padding(.vertical, 14)
        .glassEffect(in: .rect(cornerRadius: 16))
    }

    private var briIcon: String {
        if vm.brightnessBoost > 1.0 { return "sun.max.fill" }
        return brightnessValue > 0.66 ? "sun.max.fill" : brightnessValue > 0.33 ? "sun.min.fill" : "moon.fill"
    }
    private var volIcon: String {
        if vm.volumeBoost > 100 { return "speaker.wave.3.fill" }
        return volumeValue > 0.66 ? "speaker.wave.3.fill" : volumeValue > 0.33 ? "speaker.wave.2.fill"
            : volumeValue > 0 ? "speaker.wave.1.fill" : "speaker.slash.fill"
    }

    // MARK: - Error

    private func errorView(message: String) -> some View {
        VStack(spacing: 20) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 44)).foregroundStyle(JGColor.warning)
            Text(message).font(.subheadline).foregroundStyle(.white)
                .multilineTextAlignment(.center).padding(.horizontal, 32)
            Button(String(localized: "Dismiss", bundle: AppState.currentBundle)) { onClose() }.buttonStyle(.bordered).tint(.white)
        }
    }

    // MARK: - Timer

    private func dismissAllPanels() {
    }

    private func toggleOverlay() {
        hideTask?.cancel()
        if showOverlay {
            withAnimation(.spring(duration: 0.3, bounce: 0.2)) { dismissAllPanels() }
            withAnimation { showOverlay = false }
        } else {
            withAnimation { showOverlay = true }; scheduleHide()
        }
    }

    private func stopTimer() { hideTask?.cancel() }
    private func pokeTimer() { scheduleHide() }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            guard !vm.isLoading else { return } // Don't hide while loading
            withAnimation(.spring(duration: 0.3, bounce: 0.2)) { dismissAllPanels() }
            withAnimation { showOverlay = false }
        }
    }

    // MARK: - Ambient light

    /// The glow shows only where there are black bars: video fitted (not zoomed to fill),
    /// its shape different from the screen's, on screen (not PiP / loading / inline).
    private func ambientActive(in size: CGSize) -> Bool {
        guard appState.ambientLight != .off, vm.supportsAmbientLight,
              !isInline, applePlayer == nil, !isAspectFilled, !vm.isPipActive, !vm.isOnTelevision, !vm.isLoading,
              !ProcessInfo.processInfo.isLowPowerModeEnabled else { return false }
        let v = vm.videoSize
        guard v.width > 0, v.height > 0, size.width > 0, size.height > 0 else { return false }
        let videoAR = v.width / v.height
        let screenAR = size.width / size.height
        return abs(videoAR - screenAR) / screenAR > 0.04
    }

    private func updateAmbientSampling(_ active: Bool) {
        if active {
            let vm = self.vm
            ambientSampler.start { vm.ambientFrame() }
        } else {
            ambientSampler.stop()
        }
    }

    // MARK: - Helpers

    private var aspectFillScale: CGFloat {
        aspectFillScale(for: playerContainerSize)
    }

    /// Computes a safe zoom-to-fill scale for the given video region.
    /// On wide phones (2.17:1), 16:9 / 2.39:1 raw fill is 1.10×–1.22× (unchanged).
    /// On squarish unfolded iPhone Duo (1.42:1) / iPad (4:3) or portrait views, raw fill can
    /// reach 1.68×–3.40× (cutting off 41%–71% of the frame), so we cap zoom at 1.42× in
    /// landscape and 1.30× in portrait to trim black bars without destroying framing.
    private func aspectFillScale(for region: CGSize) -> CGFloat {
        let v = vm.videoSize
        guard v.width > 0, v.height > 0 else { return 1.25 }
        let container = region.width > 0 && region.height > 0
            ? region
            : (Self.activeScreen?.bounds.size ?? .zero)
        guard container.width > 0, container.height > 0 else { return 1.25 }
        let videoAR = v.width / v.height
        let containerAR = container.width / container.height
        let rawFill = videoAR > containerAR ? videoAR / containerAR : containerAR / videoAR
        let maxSafeZoom: CGFloat = container.width >= container.height ? 1.42 : 1.30
        return min(rawFill, maxSafeZoom)
    }

    private func applyAspectFill(_ fill: Bool, in region: CGSize? = nil) {
        let targetScale = fill ? aspectFillScale(for: region ?? playerContainerSize) : 1
        withAnimation(.easeInOut(duration: 0.2)) {
            videoScale = targetScale
        }
        let label = fill
            ? String(format: "%.2f\u{00D7}", targetScale)
            : String(localized: "Fit", bundle: AppState.currentBundle)
        showZoomBadge(label)
    }

    private func showZoomBadge(_ text: String) {
        zoomBadgeTask?.cancel()
        withAnimation(.easeOut(duration: 0.18)) {
            zoomBadgeText = text
        }
        zoomBadgeTask = Task {
            try? await Task.sleep(for: .milliseconds(1100))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeIn(duration: 0.22)) {
                    zoomBadgeText = nil
                }
            }
        }
    }

    private func setSystemVolume(_ value: Float) {
        let clamped = max(0, min(1, value))
        volumeValue = clamped
        if let slider = mpVolView?.subviews.compactMap({ $0 as? UISlider }).first {
            DispatchQueue.main.async { slider.value = clamped }
        }
    }

    private func fmtTime(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        let h = s / 3600; let m = (s % 3600) / 60; let sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }

    // MARK: - Custom Subtitle Management

    private enum SubtitleChoice {
        case off, on(JellyfinMediaStream)
    }

    @State private var resolvedItem: JellyfinItem?

    /// The subtitles to try for the film or episode that opens, best first.
    private func subtitlesToStart(in streams: [JellyfinMediaStream]) -> [JellyfinMediaStream] {
        switch subtitleChoice {
        case .off: return []
        case nil: return appState.preferredSubtitles(in: streams)
        case .on(let picked):
            // The same track after a change of quality; in another episode the one most like it.
            func likeness(_ stream: JellyfinMediaStream) -> Int {
                ((stream.isForced == true) == (picked.isForced == true) ? 4 : 0)
                    + (stream.isSDH == picked.isSDH ? 2 : 0) + (stream.index == picked.index ? 1 : 0)
            }
            let alike = streams.filter { $0.language?.lowercased() == picked.language?.lowercased() }
                .sorted { likeness($0) > likeness($1) }
            return alike + appState.preferredSubtitles(in: streams).filter { other in !alike.contains { $0.index == other.index } }
        }
    }

    private var startsWithSubtitles: Bool {
        switch subtitleChoice {
        case .off: false
        case .on: true
        case nil: appState.subtitlesEnabledByDefault
        }
    }

    private func autoSelectSubtitle() async {
        // External list channels have no Jellyfin item to ask about.
        if ExternalLiveTvID.isExternal(item.id) { return }
        // item from list views may not have mediaStreams — fetch full details if needed
        var richItem = item
        if (richItem.mediaStreams ?? []).isEmpty {
            // Try cached details first (works offline)
            if let cached = DownloadManager.loadItemDetails(itemId: item.id),
               !(cached.mediaStreams ?? []).isEmpty {
                richItem = cached
                resolvedItem = cached
            } else {
                // Try up to 3 times with delay — server may not be ready yet
                for attempt in 1...3 {
                    if let detailed = try? await JellyfinAPI.shared.getItemDetails(
                        serverURL: appState.serverURL, itemId: item.id,
                        userId: appState.userId, token: appState.token
                    ), !(detailed.mediaStreams ?? []).isEmpty {
                        richItem = detailed
                        resolvedItem = detailed
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(500 * attempt))
                }
            }
        }
        let subtitleStreams = richItem.mediaStreams?.filter(\.isSubtitle) ?? []
        guard !subtitleStreams.isEmpty else {
            // Fallback: if no mediaStreams but local SRT files exist, load the first one
            if localURL != nil, startsWithSubtitles {
                let downloadsDir = DownloadManager.downloadsDirectory
                let prefix = "\(item.id)_"
                if let files = try? FileManager.default.contentsOfDirectory(atPath: downloadsDir.path),
                   let srtFile = files.first(where: { $0.hasPrefix(prefix) && $0.hasSuffix(".srt") }) {
                    subtitleManager.loadLocal(from: downloadsDir.appendingPathComponent(srtFile))
                }
            }
            return
        }

        var candidates = subtitlesToStart(in: subtitleStreams)
        // Pictures cannot be shown as text, and asking for them makes the server read the whole file.
        if localURL == nil { candidates.removeAll(where: \.isImageSubtitle) }
        guard !candidates.isEmpty else {
            // The menu still named the one of the last episode.
            vm.currentSubtitleIndex = -1
            return
        }

        let request = subtitleManager.beginRequest()
        // Try each candidate until one loads successfully
        for candidate in candidates {
            guard subtitleManager.isCurrent(request) else { return }
            vm.currentSubtitleIndex = Int32(candidate.index)

            // Local playback
            if localURL != nil {
                if let srtURL = Self.findLocalSubtitle(itemId: item.id, stream: candidate) {
                    subtitleManager.loadLocal(from: srtURL)
                    return
                }
                continue
            }

            if await loadRemoteSubtitle(candidate, of: richItem, request: request) {
                return
            }
        }
    }

    /// Streaming: a subtitle file next to the video is fetched at once. One inside the video is
    /// read from the file being played when the engine can; otherwise the server extracts it,
    /// which takes minutes of disk reading for a large film, so that waits for the picture.
    @discardableResult
    private func loadRemoteSubtitle(_ stream: JellyfinMediaStream, of activeItem: JellyfinItem, request: Int) async -> Bool {
        guard !stream.isImageSubtitle else { return false }
        let isInsideVideo = stream.isExternal != true
        if isInsideVideo {
            guard await vm.waitUntilPlaying(itemId: activeItem.id), subtitleManager.isCurrent(request) else { return false }
            if let reader = vm.embeddedSubtitleReader(for: stream, in: activeItem.mediaStreams ?? []) {
#if DEBUG
                routeLog("subtitle \(stream.index) \(stream.codec ?? "-"): read from the playing file")
#endif
                subtitleManager.attach(reader)
                return true
            }
            await vm.waitForBuffer()
            guard subtitleManager.isCurrent(request) else { return false }
        }
        let loaded = await fetchSubtitleWithFallback(
            itemId: activeItem.id, mediaSourceId: activeItem.mediaSources?.first?.id ?? activeItem.id,
            streamIndex: stream.index, timeout: isInsideVideo ? 600 : 30, request: request)
#if DEBUG
        routeLog("subtitle \(stream.index) \(stream.codec ?? "-"): from the server, loaded=\(loaded)")
#endif
        return loaded
    }

    /// Try fetching subtitle as SRT, fall back to VTT if server returns error.
    /// Returns true if subtitle was loaded successfully.
    private func fetchSubtitleWithFallback(itemId: String, mediaSourceId: String, streamIndex: Int,
                                           timeout: TimeInterval, request: Int) async -> Bool {
        let formats = ["srt", "vtt", "ass"]
        for format in formats where subtitleManager.isCurrent(request) {
            guard let url = DownloadManager.subtitleURL(
                serverURL: appState.serverURL, itemId: itemId,
                mediaSourceId: mediaSourceId,
                streamIndex: streamIndex, token: appState.token,
                format: format
            ) else { continue }
            let success = await subtitleManager.load(
                from: url, token: appState.token, timeout: timeout, request: request)
            if success {
                return true
            }
        }
        return false
    }

    private func selectSubtitle(index: Int32) {
        vm.currentSubtitleIndex = index

        if index == -1 {
            subtitleChoice = .off
            subtitleManager.clear()
            return
        }

        let activeItem = resolvedItem ?? item
        let subtitleStreams = activeItem.mediaStreams?.filter(\.isSubtitle) ?? []
        guard let stream = subtitleStreams.first(where: { Int32($0.index) == index }) else {
            subtitleManager.clear()
            return
        }
        subtitleChoice = .on(stream)

        // Local playback — check for local SRT file
        if localURL != nil {
            if let srtURL = Self.findLocalSubtitle(itemId: item.id, stream: stream) {
                subtitleManager.loadLocal(from: srtURL)
                return
            }
            subtitleManager.clear()
            return
        }

        let request = subtitleManager.beginRequest()
        Task { await loadRemoteSubtitle(stream, of: activeItem, request: request) }
    }

    /// Finds a local subtitle file matching the given stream.
    /// Tries: exact match (lang + index), then lang-only, then index-only.
    private static func findLocalSubtitle(itemId: String, stream: JellyfinMediaStream) -> URL? {
        let downloadsDir = DownloadManager.downloadsDirectory
        let prefix = "\(itemId)_"
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: downloadsDir.path) else { return nil }
        let srtFiles = files.filter { $0.hasPrefix(prefix) && $0.hasSuffix(".srt") }
        guard !srtFiles.isEmpty else { return nil }

        let lang = stream.language ?? "und"

        // 1. Exact match: {itemId}_{lang}_{index}.srt
        if let exact = srtFiles.first(where: { $0.contains("_\(lang)_\(stream.index).srt") }) {
            return downloadsDir.appendingPathComponent(exact)
        }
        // 2. Match by stream index only (lang may differ between cache and download)
        if let byIndex = srtFiles.first(where: { $0.hasSuffix("_\(stream.index).srt") }) {
            return downloadsDir.appendingPathComponent(byIndex)
        }
        // 3. Match by language only
        if let byLang = srtFiles.first(where: { $0.contains("_\(lang)_") }) {
            return downloadsDir.appendingPathComponent(byLang)
        }
        // 4. Any subtitle for this item
        if let any = srtFiles.first {
            return downloadsDir.appendingPathComponent(any)
        }
        return nil
    }

}

// MARK: - OverlayButtonStyle (JellyGo player)

private struct JGOverlayButtonStyle: ButtonStyle {
    let onPressed: (Bool) -> Void
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isEnabled ? AnyShapeStyle(HierarchicalShapeStyle.primary) : AnyShapeStyle(Color.gray))
            .labelStyle(.iconOnly)
            .scaleEffect(configuration.isPressed ? 0.85 : 1)
            .opacity(configuration.isPressed ? 0.7 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
            .padding(8)
            .contentShape(Rectangle())
            .onChange(of: configuration.isPressed) { _, p in onPressed(p) }
    }
}

// MARK: - Progress Bar (capsule, no thumb — JellyGo player)

private struct JGProgressBar: View {
    let progress: Double
    var buffered: Double = 0
    /// Intro and credits, as fractions of the film.
    var marks: [ClosedRange<Double>] = []
    @State private var sz: CGSize = .zero

    var body: some View {
        Capsule().fill(.white.opacity(0.25))
            .overlay(alignment: .leading) {
                ForEach(Array(marks.enumerated()), id: \.offset) { _, mark in
                    Capsule()
                        .fill(JGColor.brandText.opacity(0.55))
                        .frame(width: max(sz.height, sz.width * (mark.upperBound - mark.lowerBound)))
                        .offset(x: sz.width * mark.lowerBound)
                }
            }
            .overlay(alignment: .leading) {
                // Buffer indicator (light gray, behind playback)
                if buffered > 0 {
                    let bw = sz.width * max(0, min(1, buffered)) + sz.height
                    Capsule()
                        .frame(width: bw).offset(x: -sz.height)
                        .foregroundStyle(.white.opacity(0.3))
                }
            }
            .overlay(alignment: .leading) {
                // Playback progress (primary, on top)
                let w = sz.width * max(0, min(1, progress)) + sz.height
                Rectangle()
                    .clipShape(JGRoundedCorner(radius: sz.height / 2, corners: [.topLeft, .bottomLeft]))
                    .frame(width: w).offset(x: -sz.height)
                    .foregroundStyle(.white)
            }
            .background(GeometryReader { g in
                Color.clear.onAppear { sz = g.size }
                    .onChange(of: g.size) { _, s in sz = s }
            })
            .mask { Capsule() }
    }
}

// MARK: - Helpers

private struct SafeAreaIgnoreModifier: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled { content.ignoresSafeArea() }
        else { content }
    }
}

private extension View {
    @ViewBuilder
    func sfVisible(_ condition: Bool) -> some View {
        self.opacity(condition ? 1 : 0).allowsHitTesting(condition)
    }
}

private struct JGAudioTrack: Identifiable, Equatable {
    let index: Int32
    let name: String
    var id: Int32 { index }
}

// MARK: - Gamma Boost Modifier (for engines without native gamma support)

/// Simulates VLC-style gamma correction using contrast + brightness combination.
/// Pure `.brightness()` washes out highlights. This preserves dark tones while lifting midtones.
/// The effects are always applied (neutral at 100%) so the video surface keeps its identity.
/// An `if boost > 1 { content.contrast… } else { content }` switch re-created the player's
/// UIViewRepresentable every time the brightness crossed 100%, which blinked the picture.
private struct GammaBoostModifier: ViewModifier {
    let boost: Float

    func body(content: Content) -> some View {
        let t = max(0, min(1, Double(boost - 1.0) / 0.5)) // 0 at 100%, 1 at 150%
        content
            .contrast(1.0 + t * 0.5)       // strong contrast lift to keep blacks punchy
            .brightness(t * 0.35)           // noticeable brightness push
            .saturation(1.0 - t * 0.15)     // slight desaturation to prevent color shift
    }
}

// MARK: - Isolated More Menu (won't re-render from vm.position changes)

private struct JGMoreMenuView: View {
    let subtitleStreams: [JellyfinMediaStream]
    let audioTracks: [JGAudioTrack]
    let currentSubIdx: Int32
    let currentAudioIdx: Int32
    let currentQuality: VideoQuality
    let qualities: [VideoQuality]
    let subtitleDelay: Double
    let onSubtitleChanged: (Int32) -> Void
    let onAudioChanged: (Int32) -> Void
    let onQualityChanged: (VideoQuality) -> Void
    let onDelayChanged: (Double) -> Void
    let onShowDelayBar: () -> Void
    let currentSpeed: Float
    let onSpeedChanged: (Float) -> Void
    let showHUD: Bool
    let onToggleHUD: () -> Void
    let onPressed: (Bool) -> Void

    @State private var selectedSub: Int32 = -1
    @State private var selectedAudio: Int32 = 0

    var body: some View {
        Menu {
            subtitleSection
            subtitleDelaySection
            audioSection
            speedSection

            Divider()

            Button {
                onToggleHUD()
            } label: {
                Label(
                    String(localized: "Stats", bundle: AppState.currentBundle),
                    systemImage: showHUD ? "info.circle.fill" : "info.circle"
                )
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.white)
                .padding(10)
                .glassEffect(.clear.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .menuStyle(.borderlessButton)
        .onAppear {
            selectedSub = currentSubIdx
            selectedAudio = currentAudioIdx
        }
        .onChange(of: currentSubIdx) { _, val in selectedSub = val }
        .onChange(of: selectedSub) { _, val in
            guard val != currentSubIdx else { return }
            onSubtitleChanged(val)
        }
        .onChange(of: currentAudioIdx) { _, val in selectedAudio = val }
        .onChange(of: selectedAudio) { _, val in
            guard val != currentAudioIdx else { return }
            onAudioChanged(val)
        }
    }

    @ViewBuilder
    private var subtitleSection: some View {
        if !subtitleStreams.isEmpty {
            let label = selectedSub >= 0
                ? (subtitleStreams.first(where: { Int32($0.index) == selectedSub })?.languageName ?? String(localized: "On", bundle: AppState.currentBundle))
                : String(localized: "Off", bundle: AppState.currentBundle)
            Menu {
                Picker(String(localized: "Subtitles", bundle: AppState.currentBundle), selection: $selectedSub) {
                    Text(String(localized: "Off", bundle: AppState.currentBundle)).tag(Int32(-1))
                    ForEach(subtitleStreams.sorted { ($0.languageName ?? "").localizedCompare($1.languageName ?? "") == .orderedDescending }, id: \.index) { s in
                        Text(s.languageName ?? String(localized: "Track \(s.index)", bundle: AppState.currentBundle))
                            .tag(Int32(s.index))
                    }
                }
            } label: {
                Label("\(String(localized: "Subtitles", bundle: AppState.currentBundle)) \u{2022} \(label)", systemImage: "captions.bubble")
            }
        }
    }

    @ViewBuilder
    private var subtitleDelaySection: some View {
        if selectedSub >= 0 {
            Button {
                onShowDelayBar()
            } label: {
                let delayStr = subtitleDelay == 0
                    ? "0s"
                    : String(format: "%+.1fs", subtitleDelay)
                Label("\(String(localized: "Subtitle Delay", bundle: AppState.currentBundle)) \u{2022} \(delayStr)", systemImage: "timer")
            }
        }
    }

    @ViewBuilder
    private var audioSection: some View {
        if audioTracks.count > 1 {
            let label = audioTracks.first(where: { $0.index == selectedAudio })?.name ?? ""
            Menu {
                Picker(String(localized: "Audio", bundle: AppState.currentBundle), selection: $selectedAudio) {
                    ForEach(audioTracks) { t in
                        Text(t.name).tag(t.index)
                    }
                }
            } label: {
                Label("\(String(localized: "Audio", bundle: AppState.currentBundle)) \u{2022} \(label)", systemImage: "waveform")
            }
        }
    }

    private var speedSection: some View {
        let speeds: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]
        let label = currentSpeed == 1.0 ? "1\u{00D7}" : String(format: "%.2g\u{00D7}", currentSpeed)
        return Menu {
            ForEach(speeds, id: \.self) { s in
                Button {
                    onSpeedChanged(s)
                } label: {
                    let sLabel = s == 1.0 ? "1\u{00D7}" : String(format: "%.2g\u{00D7}", s)
                    if currentSpeed == s {
                        Label(sLabel, systemImage: "checkmark")
                    } else {
                        Text(sLabel)
                    }
                }
            }
        } label: {
            Label("\(String(localized: "Speed", bundle: AppState.currentBundle)) \u{2022} \(label)", systemImage: "gauge.with.dots.needle.67percent")
        }
    }

    private var qualitySection: some View {
        Menu {
            ForEach(qualities) { q in
                Button {
                    onQualityChanged(q)
                } label: {
                    if currentQuality == q {
                        Label(q.displayName, systemImage: "checkmark")
                    } else {
                        Text(q.displayName)
                    }
                }
            }
        } label: {
            Label("\(String(localized: "Quality", bundle: AppState.currentBundle)) \u{2022} \(currentQuality.displayName)", systemImage: "sparkles")
        }
    }
}

// MARK: - Equatable conformance for isolation
extension JGMoreMenuView: Equatable {
    static func == (lhs: JGMoreMenuView, rhs: JGMoreMenuView) -> Bool {
        lhs.currentSubIdx == rhs.currentSubIdx &&
        lhs.currentAudioIdx == rhs.currentAudioIdx &&
        lhs.currentQuality == rhs.currentQuality &&
        lhs.qualities == rhs.qualities &&
        lhs.subtitleDelay == rhs.subtitleDelay &&
        lhs.subtitleStreams.count == rhs.subtitleStreams.count &&
        lhs.audioTracks == rhs.audioTracks &&
        lhs.currentSpeed == rhs.currentSpeed &&
        lhs.showHUD == rhs.showHUD
    }
}

extension JGMoreMenuView {
    func equatable() -> EquatableView<JGMoreMenuView> {
        EquatableView(content: self)
    }
}

private struct JGRoundedCorner: Shape {
    var radius: CGFloat; var corners: UIRectCorner
    func path(in rect: CGRect) -> Path {
        Path(UIBezierPath(roundedRect: rect, byRoundingCorners: corners,
                          cornerRadii: CGSize(width: radius, height: radius)).cgPath)
    }
}

// MARK: - Isolated Subtitle Menu (prevents re-render from player state changes)

private struct JGSubtitleMenuView: View {
    let subtitleStreams: [JellyfinMediaStream]
    let currentSubIdx: Int32
    let onSubtitleChanged: (Int32) -> Void

    var body: some View {
        Menu {
            if subtitleStreams.isEmpty {
                Text(String(localized: "No Subtitles", bundle: AppState.currentBundle))
            } else {
                Button {
                    onSubtitleChanged(-1)
                } label: {
                    if currentSubIdx < 0 {
                        Label(String(localized: "Off", bundle: AppState.currentBundle), systemImage: "checkmark")
                    } else {
                        Text(String(localized: "Off", bundle: AppState.currentBundle))
                    }
                }

                Divider()

                ForEach(subtitleStreams.sorted { ($0.languageName ?? "").localizedCompare($1.languageName ?? "") == .orderedAscending }, id: \.index) { s in
                    Button {
                        onSubtitleChanged(Int32(s.index))
                    } label: {
                        let name = s.languageName ?? String(localized: "Track \(s.index)", bundle: AppState.currentBundle)
                        if currentSubIdx == Int32(s.index) {
                            Label(name, systemImage: "checkmark")
                        } else {
                            Text(name)
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "captions.bubble")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(minWidth: 18, minHeight: 18)
                .padding(12)
                .glassEffect(.clear.interactive(), in: .circle)
        }
        .menuStyle(.borderlessButton)
        .menuOrder(.fixed)
    }
}

extension JGSubtitleMenuView: Equatable {
    static func == (lhs: JGSubtitleMenuView, rhs: JGSubtitleMenuView) -> Bool {
        lhs.currentSubIdx == rhs.currentSubIdx &&
        lhs.subtitleStreams.count == rhs.subtitleStreams.count
    }
}

extension JGSubtitleMenuView {
    func equatable() -> EquatableView<JGSubtitleMenuView> {
        EquatableView(content: self)
    }
}

// MARK: - Sleep Timer

private enum SleepTimer: Hashable {
    case at(Date)
    /// Lets the film or episode end, and the next one does not start on its own.
    case endOfItem

    /// For the menu, which is not drawn anew every minute: when it stops, not how long is left.
    func menuText(isEpisode: Bool) -> String {
        switch self {
        case .at(let date): Self.clock(date)
        case .endOfItem: Self.endText(isEpisode: isEpisode)
        }
    }

    /// 12 or 24 hours as set on the phone, whatever the app's language.
    static func clock(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }

    static func minutesText(_ minutes: Int) -> String {
        String(format: AppState.currentBundle.localizedString(forKey: "%lld min", value: nil, table: nil), Int64(minutes))
    }

    static func endText(isEpisode: Bool) -> String {
        isEpisode ? String(localized: "End of Episode", bundle: AppState.currentBundle)
            : String(localized: "End of Movie", bundle: AppState.currentBundle)
    }
}

// MARK: - Isolated Action Bar (glass capsule, prevents re-render flash)

private struct JGActionBarView: View {
    let subtitleStreams: [JellyfinMediaStream]
    let audioTracks: [JGAudioTrack]
    let currentSubIdx: Int32
    let currentAudioIdx: Int32
    let currentQuality: VideoQuality
    let qualities: [VideoQuality]
    let isTranscoding: Bool
    let isLocalFile: Bool
    let localQualityText: String
    let currentSpeed: Float
    let subtitleDelay: Double
    let showHUD: Bool
    var isLive: Bool = false
    let isEpisode: Bool
    let sleepTimer: SleepTimer?
    let onSubtitleChanged: (Int32) -> Void
    let onAudioChanged: (Int32) -> Void
    let onQualityChanged: (VideoQuality) -> Void
    let onSpeedChanged: (Float) -> Void
    let onShowDelayBar: () -> Void
    let onSleepTimer: (SleepTimer?) -> Void
    let onToggleHUD: () -> Void

    @State private var selectedAudio: Int32 = 0

    private func pill(icon: String) -> some View {
        Image(systemName: icon)
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 48, height: 44)
            .contentShape(Rectangle())
    }

    private var divider: some View {
        Rectangle().fill(.white.opacity(0.2)).frame(width: 1, height: 20)
    }

    var body: some View {
        HStack(spacing: 0) {
            if isLive {
                qualityMenu
                divider
                moreMenu
            } else {
                audioMenu
                divider
                subtitleMenu
                divider
                qualityMenu
                divider
                moreMenu
            }
        }
        .background {
            Capsule()
                .fill(.clear)
                .glassEffect(.clear, in: .capsule)
                .allowsHitTesting(false)
        }
    }


    // MARK: - Audio

    private var audioMenu: some View {
        Menu {
            if audioTracks.count <= 1 {
                Text(audioTracks.first?.name ?? String(localized: "No Audio", bundle: AppState.currentBundle))
            } else {
                Picker(String(localized: "Audio", bundle: AppState.currentBundle), selection: $selectedAudio) {
                    ForEach(audioTracks) { t in
                        Text(t.name).tag(t.index)
                    }
                }
            }
        } label: {
            pill(icon: "waveform")
        }
        .menuStyle(.borderlessButton)
        .onAppear { selectedAudio = currentAudioIdx }
        .onChange(of: currentAudioIdx) { _, val in selectedAudio = val }
        .onChange(of: selectedAudio) { _, val in
            guard val != currentAudioIdx else { return }
            onAudioChanged(val)
        }
    }

    // MARK: - Subtitle

    private var subtitleMenu: some View {
        Menu {
            if subtitleStreams.isEmpty {
                Text(String(localized: "No Subtitles", bundle: AppState.currentBundle))
            } else {
                Button {
                    onSubtitleChanged(-1)
                } label: {
                    if currentSubIdx < 0 {
                        Label(String(localized: "Off", bundle: AppState.currentBundle), systemImage: "checkmark")
                    } else {
                        Text(String(localized: "Off", bundle: AppState.currentBundle))
                    }
                }
                Divider()
                ForEach(subtitleStreams.sorted { ($0.languageName ?? "").localizedCompare($1.languageName ?? "") == .orderedAscending }, id: \.index) { s in
                    Button {
                        onSubtitleChanged(Int32(s.index))
                    } label: {
                        let name = s.languageName ?? String(localized: "Track \(s.index)", bundle: AppState.currentBundle)
                        if currentSubIdx == Int32(s.index) {
                            Label(name, systemImage: "checkmark")
                        } else {
                            Text(name)
                        }
                    }
                }
            }
        } label: {
            pill(icon: "captions.bubble")
        }
        .menuStyle(.borderlessButton)
        .menuOrder(.fixed)
    }

    // MARK: - Quality

    private var qualityMenu: some View {
        Menu {
            if isLocalFile {
                Text(localQualityText)
            } else {
                ForEach(qualities) { q in
                    Button {
                        onQualityChanged(q)
                    } label: {
                        if currentQuality == q {
                            Label(q.displayName, systemImage: "checkmark")
                        } else {
                            Text(q.displayName)
                        }
                    }
                }
            }
        } label: {
            pill(icon: "slider.horizontal.3")
        }
        .menuStyle(.borderlessButton)
    }

    // MARK: - Sleep Timer

    private var sleepMenu: some View {
        let title = String(localized: "Sleep Timer", bundle: AppState.currentBundle)
        return Menu {
            if sleepTimer != nil {
                Button(String(localized: "Off", bundle: AppState.currentBundle)) { onSleepTimer(nil) }
            }
            ForEach([15, 30, 45, 60], id: \.self) { minutes in
                Button(SleepTimer.minutesText(minutes)) {
                    onSleepTimer(.at(.now.addingTimeInterval(Double(minutes) * 60)))
                }
            }
            if !isLive {
                Button(SleepTimer.endText(isEpisode: isEpisode)) { onSleepTimer(.endOfItem) }
            }
        } label: {
            Label(sleepTimer.map { "\(title) \u{2022} \($0.menuText(isEpisode: isEpisode))" } ?? title,
                  systemImage: sleepTimer == nil ? "moon.zzz" : "moon.zzz.fill")
        }
    }

    // MARK: - More

    private var moreMenu: some View {
        let speeds: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]
        let speedLabel = currentSpeed == 1.0 ? "1\u{00D7}" : String(format: "%.2g\u{00D7}", currentSpeed)
        return Menu {
            Menu {
                ForEach(speeds, id: \.self) { s in
                    Button {
                        onSpeedChanged(s)
                    } label: {
                        let sLabel = s == 1.0 ? "1\u{00D7}" : String(format: "%.2g\u{00D7}", s)
                        if currentSpeed == s {
                            Label(sLabel, systemImage: "checkmark")
                        } else {
                            Text(sLabel)
                        }
                    }
                }
            } label: {
                Label("\(String(localized: "Speed", bundle: AppState.currentBundle)) \u{2022} \(speedLabel)", systemImage: "gauge.with.dots.needle.67percent")
            }

            if currentSubIdx >= 0 {
                Button {
                    onShowDelayBar()
                } label: {
                    let delayStr = subtitleDelay == 0
                        ? "0s"
                        : String(format: "%+.1fs", subtitleDelay)
                    Label("\(String(localized: "Subtitle Delay", bundle: AppState.currentBundle)) \u{2022} \(delayStr)", systemImage: "timer")
                }
            }

            sleepMenu

            Divider()

            Button {
                onToggleHUD()
            } label: {
                Label(
                    String(localized: "Stats", bundle: AppState.currentBundle),
                    systemImage: showHUD ? "info.circle.fill" : "info.circle"
                )
            }
        } label: {
            pill(icon: "ellipsis")
        }
        .menuStyle(.borderlessButton)
    }
}

extension JGActionBarView: Equatable {
    static func == (lhs: JGActionBarView, rhs: JGActionBarView) -> Bool {
        lhs.currentSubIdx == rhs.currentSubIdx &&
        lhs.currentAudioIdx == rhs.currentAudioIdx &&
        lhs.currentQuality == rhs.currentQuality &&
        lhs.qualities == rhs.qualities &&
        lhs.isTranscoding == rhs.isTranscoding &&
        lhs.currentSpeed == rhs.currentSpeed &&
        lhs.subtitleDelay == rhs.subtitleDelay &&
        lhs.showHUD == rhs.showHUD &&
        lhs.isEpisode == rhs.isEpisode &&
        lhs.sleepTimer == rhs.sleepTimer &&
        lhs.isLive == rhs.isLive &&
        lhs.subtitleStreams.count == rhs.subtitleStreams.count &&
        lhs.audioTracks == rhs.audioTracks
    }
}

extension JGActionBarView {
    func equatable() -> EquatableView<JGActionBarView> {
        EquatableView(content: self)
    }
}

/// The system's list of televisions and speakers.
private struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.prioritizesVideoDevices = true
        view.tintColor = .white
        view.activeTintColor = .white
        return view
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}

/// Shows a still view of the video (`PlayerEngineBackend.stillPicture`).
private struct HeldPicture: UIViewRepresentable {
    let picture: UIView

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        show(in: view)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        if picture.superview !== view { show(in: view) }
    }

    private func show(in view: UIView) {
        view.subviews.forEach { $0.removeFromSuperview() }
        picture.frame = view.bounds
        picture.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(picture)
    }
}
