import SwiftUI
import Combine

// MARK: - Episode label

/// Short "S1 · E2" style season/episode tag in the app's current language (e.g. "S1 · B2" in Turkish).
enum EpisodeLabel {
    static func tag(season: Int?, episode: Int?) -> String {
        let bundle = AppState.currentBundle
        switch (season, episode) {
        case let (s?, e?):
            return String(format: bundle.localizedString(forKey: "S%lld · E%lld", value: nil, table: nil), Int64(s), Int64(e))
        case let (s?, nil):
            return "S\(s)"
        case let (nil, e?):
            return String(format: bundle.localizedString(forKey: "E%lld", value: nil, table: nil), Int64(e))
        default:
            return ""
        }
    }

    /// "3. Name" for an episode row, without numbering twice when the server's name already
    /// carries the number ("1. Bölüm: …", "Episode 3").
    static func numberedTitle(_ number: Int, _ name: String) -> String {
        let title = name.trimmingCharacters(in: .whitespaces)
        let leading = title.prefix(while: \.isNumber)
        if !leading.isEmpty, Int(leading) == number { return title }
        let words = title.split(separator: " ")
        if words.count <= 2, let last = words.last, Int(last) == number { return title }
        return "\(number). \(title)"
    }
}

// MARK: - Page header

/// The large title of a top-level tab on iPhone (Live TV, Downloads, Search): same font, height
/// and margins as the titles Home and Explore draw over their hero, like the Apple TV app.
/// An optional trailing view sits on the title's line.
struct PageHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    /// Space between the title and the page's first content (Apple TV: about 16pt).
    static var bottomGap: CGFloat { 14 }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(title)
                .font(.largeTitle.bold())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Spacer(minLength: 0)
            trailing
        }
        .padding(.horizontal, 20)
        .pageTitleTopPadding()
        .padding(.bottom, Self.bottomGap)
    }
}

extension PageHeader where Trailing == EmptyView {
    init(_ title: String) {
        self.init(title: title) { EmptyView() }
    }
}

// MARK: - Page title inset

/// Top padding for the floating large page titles (Home, Explore, Live TV).
/// On screens whose status bar is not along the top edge (e.g. the iPhone Duo cover screen)
/// the top safe area is almost zero, so the title would hug the edge; keep a minimum gap.
enum PageTitleInset {
    /// The top padding for the current window. Reads UIKit, so never call it while SwiftUI is
    /// evaluating a body: doing that in build 8 forced a layout mid-update and HomeView stopped
    /// re-rendering on iPhone (Home stuck on its skeleton). Use `.pageTitleTopPadding()`.
    static func current() -> CGFloat {
        let safeTop = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?
            .keyWindow?.safeAreaInsets.top ?? 20
        // Every top-status-bar device (Home-button iPhones included) has a top inset of 20pt or more
        // and keeps the original 4pt; only screens without a top status bar get the extra gap.
        return safeTop < 20 ? 24 : 4
    }
}

/// Applies `PageTitleInset` after layout, outside the body update, and again whenever the
/// view's size changes (an iPhone Duo folding or unfolding).
struct PageTitleTopPadding: ViewModifier {
    @State private var top: CGFloat = 4

    func body(content: Content) -> some View {
        content
            .padding(.top, top)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in
                DispatchQueue.main.async {
                    let value = PageTitleInset.current()
                    if value != top { top = value }
                }
            }
    }
}

extension View {
    func pageTitleTopPadding() -> some View {
        modifier(PageTitleTopPadding())
    }
}

// MARK: - Top fade

/// Blur and a little shade, gone toward its lower end: keeps a clock, buttons or a title readable
/// over what scrolls under them.
private struct FadeBand: View {
    /// The length over which it runs out.
    let fade: CGFloat

    var body: some View {
        Rectangle()
            .fill(.ultraThinMaterial)
            .overlay(Color.black.opacity(0.25))
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: fade)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The fade at the top of a page that starts with a picture, once it has scrolled past it.
struct PageTopFade: View {
    /// What it has to keep readable: the clock alone, or also the bar's glass buttons below it.
    /// A title without glass of its own brings its own fade (`HeroPageTitle`).
    enum Cover { case clock, bar }
    var cover = Cover.bar

    var body: some View {
        GeometryReader { geo in
            FadeBand(fade: cover == .bar ? 56 : 32)
                .frame(height: geo.safeAreaInsets.top + (cover == .bar ? 64 : 16))
                .offset(y: -geo.safeAreaInsets.top)
        }
        .frame(height: 0)
    }
}

/// On the scroll view of a page with a hero (Home, Explore, offline Home, a detail page).
/// Over the hero the picture stays clean; from there on `PageTopFade` keeps what scrolls up from
/// running into the clock and the title. Our own, not the bar's edge effect: with the bar's
/// background hidden iOS 26 draws none.
private struct HeroTopFade: ViewModifier {
    @Binding var isPast: Bool
    let viewportHeight: CGFloat
    let cover: PageTopFade.Cover

    func body(content: Content) -> some View {
        content
            .scrollEdgeEffectHidden(true, for: .top)
            .overlay(alignment: .top) {
                if isPast { PageTopFade(cover: cover).transition(.opacity) }
            }
            .animation(.easeInOut(duration: 0.2), value: isPast)
            .onScrollGeometryChange(for: Bool.self) { [viewportHeight] geo in
                geo.contentOffset.y > max(220, viewportHeight * 0.38)
            } action: { _, past in
                isPast = past
            }
    }
}

extension View {
    func heroTopFade(isPast: Binding<Bool>, viewportHeight: CGFloat, cover: PageTopFade.Cover = .bar) -> some View {
        modifier(HeroTopFade(isPast: isPast, viewportHeight: viewportHeight, cover: cover))
    }
}

/// The title and trailing controls Home draws over its hero: large on the picture, small once
/// the page has scrolled past it, away while scrolling down.
struct HeroPageTitle<Trailing: View>: View {
    let title: String
    let isPastHero: Bool
    let isShown: Bool
    @ViewBuilder var trailing: Trailing
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        HStack {
            Text(title)
                .font(isPastHero ? .title3.bold() : .largeTitle.bold())
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .shadow(color: .black.opacity(0.6), radius: 3, x: 0, y: 1)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            trailing
        }
        .padding(.horizontal, PosterGrid.inset(isRegular: horizontalSizeClass == .regular))
        .frame(minHeight: 44)
        .pageTitleTopPadding()
        // As tall as the row is, which grows with the text size. iPad's bar has its own.
        .background {
            if isPastHero, horizontalSizeClass != .regular {
                FadeBand(fade: 36)
                    .padding(.bottom, -36)
                    .ignoresSafeArea(edges: .top)
                    .transition(.opacity)
            }
        }
        .opacity(isShown ? 1 : 0)
        .offset(y: isShown ? 0 : -20)
        .animation(.easeInOut(duration: 0.2), value: isPastHero)
    }
}

// MARK: - Large-screen page title

/// On an unfolded iPhone Duo the app is in regular width, so the compact floating page title is
/// hidden, and the side tab bar shows icons only — the page had no visible name at all.
/// Shows the title in the navigation bar in exactly that case; iPad (sidebar with labels) and
/// compact iPhones (floating title) are unchanged.
struct LargeScreenPageTitle: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    let title: String

    func body(content: Content) -> some View {
        content.toolbar {
            if horizontalSizeClass == .regular && !AppDelegate.isPad {
                if #available(iOS 26.0, *) {
                    ToolbarItem(placement: .topBarLeading) { titleText }
                        .sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItem(placement: .topBarLeading) { titleText }
                }
            }
        }
    }

    private var titleText: some View {
        Text(title)
            .font(.title.bold())
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.6), radius: 3, x: 0, y: 1)
            .fixedSize()
    }
}

extension View {
    func largeScreenPageTitle(_ title: String) -> some View {
        modifier(LargeScreenPageTitle(title: title))
    }
}

// MARK: - Fallback Async Image

struct FallbackAsyncImage<Placeholder: View>: View {
    let primaryURL: URL?
    let fallbackURL: URL?
    let placeholder: Placeholder
    var contentMode: ContentMode = .fill

    @State private var useFallback = false
    @State private var loaded: (url: URL, image: UIImage)?
    @State private var failed = false

    var body: some View {
        let url = (useFallback ? fallbackURL : primaryURL) ?? fallbackURL
        let image = image(for: url)

        ZStack {
            if image == nil {
                Group {
                    if failed || url == nil {
                        if failed && !useFallback && fallbackURL != nil {
                            Color.clear.onAppear { useFallback = true }
                        } else {
                            placeholder
                        }
                    } else {
                        placeholder.overlay(LateSpinner())
                    }
                }
                // Stays under the picture until that one has come up.
                .transition(.asymmetric(insertion: .identity, removal: .opacity.animation(.easeOut(duration: 0.1).delay(0.2))))
            }
            if let image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: contentMode)
                    .transition(.opacity)
            }
        }
        .task(id: url) {
            failed = false
            guard let url else { return }
            if let image { loaded = (url, image); return }
            guard let image = await ImageCache.shared.fetch(url: url) else {
                failed = true
                return
            }
            withAnimation(.easeOut(duration: 0.2)) { loaded = (url, image) }
        }
    }

    /// A picture that is in memory is there from the first frame on. Without a server there are no addresses,
    /// but what has been loaded stays while the page makes way for the offline one.
    private func image(for url: URL?) -> UIImage? {
        guard let url else { return loaded?.image }
        if let loaded, loaded.url == url { return loaded.image }
        return ImageCache.shared.memoryCachedImage(for: url)
    }
}

/// A spinner for what takes long; most pictures are there before it would be.
struct LateSpinner: View {
    @State private var isLate = false

    var body: some View {
        ProgressView().tint(.secondary)
            .opacity(isLate ? 1 : 0)
            .task {
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.2)) { isLate = true }
            }
    }
}

// MARK: - Hero Banner

enum HeroBannerLayout {
    /// Unified responsive sizing driven by `horizontalSizeClass` and the container's measured
    /// viewport size (updated reactively on rotation, Split View, and Stage Manager resize).
    static func metrics(
        isRegular: Bool,
        containerWidth: CGFloat,
        viewportHeight: CGFloat
    ) -> (size: CGSize, imageHeight: CGFloat, isWide: Bool) {
        let width = max(containerWidth, 320)
        if isRegular {
            let widthBased = min(max(width * 0.52, 480), 650)
            let heightCap = viewportHeight > 0 ? viewportHeight * 0.58 : 600
            // At least 460pt so editorial copy never crowds the top floating tab bar
            // even on iPad mini landscape or large Dynamic Type sizes.
            let height = max(min(widthBased, heightCap), 460)
            return (CGSize(width: width, height: height), height, true)
        }
        let compactHeight = viewportHeight > 0 ? min(680, max(viewportHeight * 0.70, 480)) : 680
        let compactImageHeight = (compactHeight * (590.0 / 680.0)).rounded()
        return (CGSize(width: width, height: compactHeight), compactImageHeight, false)
    }
}

struct HeroBannerView: View {
    let items: [JellyfinItem]
    let serverURL: String
    var pullDown: CGFloat = 0
    var scrollOffset: CGFloat = 0
    /// Measured size of the hosting scroll viewport (width & height) for live Stage Manager /
    /// Split View / rotation adaptation without reading `UIScreen` or deprecated `coordinateSpace`.
    var viewportSize: CGSize = .zero
    var onPlay: (JellyfinItem) -> Void = { _ in }
    var onTap: ((JellyfinItem) -> Void)? = nil
    /// Fades the bottom of the artwork to transparent so it melts into the page background
    /// instead of ending in a hard edge.
    var fadesIntoBackground = true

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var measuredWidth: CGFloat = 0

    // Two stable layers: A and B. One is "current", the other is "next".
    // On commit we toggle which is current — NO AsyncImage URL changes at snap time.
    @State private var indexA = 0
    @State private var indexB = 0
    @State private var aIsCurrent = true
    @State private var dragOffset: CGFloat = 0
    @State private var isTransitioning = false
    @State private var isDragging = false
    @State private var pauseUntil: Date = .distantPast
    @State private var dominantColor: Color = JGColor.placeholder
    @State private var isVisible = false
    @State private var ambientOwner = UUID()
    @State private var heldForDetail = false

    private let autoTimer = Timer.publish(every: 6, on: .main, in: .common).autoconnect()

    private var effectiveWidth: CGFloat {
        if viewportSize.width > 0 { return viewportSize.width }
        if measuredWidth > 0 { return measuredWidth }
        return horizontalSizeClass == .regular ? 820 : 390
    }

    private var layoutMetrics: (size: CGSize, imageHeight: CGFloat, isWide: Bool) {
        HeroBannerLayout.metrics(
            isRegular: horizontalSizeClass == .regular,
            containerWidth: effectiveWidth,
            viewportHeight: viewportSize.height
        )
    }

    private var progress: CGFloat {
        let size = layoutMetrics.size
        guard size.width > 0 else { return 0 }
        return dragOffset / size.width
    }

    private var currentItemIndex: Int { aIsCurrent ? indexA : indexB }

    /// The page of a title grows out of the info button and shrinks back into it. Out of the banner, as wide
    /// as the screen, there was no card to see: the page only seemed to slide.
    private func zoomId(_ item: JellyfinItem) -> String { "hero-info-" + item.id }

    private func open(_ item: JellyfinItem, with action: (JellyfinItem) -> Void) {
        ZoomContext.announce(itemId: item.id, sourceId: zoomId(item))
        action(item)
    }

    var body: some View {
        // Worked out anew at every step: the pictures and the words do not change over at one speed.
        SteppedView(value: progress) { banner(progress: $0) }
    }

    private func banner(progress: CGFloat) -> some View {
        let metrics = layoutMetrics
        let size = metrics.size
        let imageHeight = metrics.imageHeight
        let isWide = metrics.isWide
        // Normalized progress: -1 (full right swipe) to +1 (full left swipe)
        let norm = min(max(progress, -1), 1)
        // Crossfade: starts at 15% drag, fully swapped by 55%
        let fadeRaw = (abs(norm) - 0.15) / 0.4
        let fadeProg = min(max(fadeRaw, 0), 1)
        // The words change over one after the other: two titles on top of each other can't be read.
        let outWords = 1 - min(abs(norm) / 0.45, 1)
        let inWords = max((abs(norm) - 0.45) / 0.55, 0)
        // Direction sign: -1 when swiping left (next), +1 when swiping right (prev)
        let dir: CGFloat = norm < 0 ? -1 : 1
        // With Reduce Motion one only fades into the other.
        let travel = reduceMotion ? 0 : size.width
        // A wide picture has nothing left at its sides to move in.
        let pictureTravel = isWide ? 0 : travel * 0.3

        // Multi-layer parallax (Disney+ style)
        // Both layers move in the SAME direction, at different speeds
        // Outgoing: moves with the drag
        let outBg   = norm * pictureTravel
        let outLogo = norm * travel * 0.55
        let outBtn  = norm * travel * 0.7
        // Incoming: starts offset on opposite side, slides toward center
        let inBg   = -dir * pictureTravel * (1.0 - fadeProg)
        let inLogo = -dir * travel * 0.3 * (1.0 - inWords)
        let inBtn  = -dir * travel * 0.4 * (1.0 - inWords)
        let shownIndex = abs(norm) > 0.5 ? (aIsCurrent ? indexB : indexA) : currentItemIndex
        let past = PastScreen.length

        return ZStack(alignment: .bottom) {
            ZStack(alignment: .bottom) {
                // The next picture comes up over the current one, which stays: fading both would
                // let the black behind them through half way.
                // Layer A — backdrop
                backdropLayer(item: items[indexA], size: size, imageHeight: imageHeight, isWide: isWide,
                              parallaxOffset: aIsCurrent ? outBg : inBg)
                    .opacity(aIsCurrent ? 1 : fadeProg)
                    .zIndex(aIsCurrent ? 0 : 1)

                // Layer B — backdrop
                backdropLayer(item: items[indexB], size: size, imageHeight: imageHeight, isWide: isWide,
                              parallaxOffset: aIsCurrent ? inBg : outBg)
                    .opacity(aIsCurrent ? fadeProg : 1)
                    .zIndex(aIsCurrent ? 1 : 0)

                // Progressive blur + subtle gradient
                gradientOverlay(size: size, isWide: isWide)
                    .zIndex(2)
            }
            .mask {
                // Artwork (not the logo/buttons on top) dissolves into the page background.
                LinearGradient(
                    stops: fadesIntoBackground
                        ? [.init(color: .white, location: 0), .init(color: .white, location: isWide ? 0.72 : 0.66),
                           .init(color: .clear, location: 1)]
                        : [.init(color: .white, location: 0), .init(color: .white, location: 1)],
                    startPoint: PastScreen.point(y: 0, of: CGSize(width: size.width, height: size.height + pullDown), past: past),
                    endPoint: .bottom
                )
            }
            .backgroundExtensionEffect()
            .padding([.top, .horizontal], -past)

            // Content A
            contentOverlay(item: items[indexA], size: size, isWide: isWide,
                           logoOffset: aIsCurrent ? outLogo : inLogo,
                           btnOffset: aIsCurrent ? outBtn : inBtn)
                .opacity(aIsCurrent ? outWords : inWords)

            // Content B
            contentOverlay(item: items[indexB], size: size, isWide: isWide,
                           logoOffset: aIsCurrent ? inLogo : outLogo,
                           btnOffset: aIsCurrent ? inBtn : outBtn)
                .opacity(aIsCurrent ? inWords : outWords)

            // Dot indicator
            if items.count > 1 {
                HStack(spacing: 6) {
                    ForEach(items.indices, id: \.self) { i in
                        Capsule()
                            .fill(i == shownIndex ? Color.white : Color.white.opacity(0.35))
                            .frame(width: i == shownIndex ? (isWide ? 24 : 20) : (isWide ? 6 : 5), height: isWide ? 6 : 5)
                    }
                }
                .animation(.spring(duration: 0.3), value: shownIndex)
                .frame(maxWidth: .infinity, alignment: isWide ? .trailing : .center)
                .padding(.horizontal, isWide ? 36 : 0)
                .padding(.bottom, isWide ? 44 : 18)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: size.height + pullDown)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
            if newWidth > 0, abs(newWidth - measuredWidth) > 1 {
                measuredWidth = newWidth
            }
        }
        .offset(y: -pullDown)
        .padding(.bottom, -pullDown)
        .contentShape(Rectangle())
        .onTapGesture { open(items[currentItemIndex], with: onTap ?? onPlay) }
        .gesture(items.count > 1 ? dragGesture(size: size) : nil)
        .onReceive(autoTimer) { now in
            // Hold the slide while a detail page is open, and after coming back give the
            // current slide its full time again instead of flipping right away.
            if AmbientStore.shared.openDetailCount > 0 {
                heldForDetail = true
                return
            }
            if heldForDetail {
                heldForDetail = false
                pauseUntil = now.addingTimeInterval(5.5)
                return
            }
            // Nor does it move by itself with Reduce Motion, or while it is scrolled away.
            guard isVisible, items.count > 1, now >= pauseUntil, !isTransitioning, !isDragging,
                  !reduceMotion, scrollOffset < size.height * 0.6 else { return }
            commitTransition(direction: -1, size: size)
        }
        .onAppear {
            isVisible = true
            extractDominantColor(for: items[currentItemIndex])
        }
        .onDisappear {
            isVisible = false
            AmbientStore.shared.pop(owner: ambientOwner)
        }
        .onChange(of: currentItemIndex) { _, newIndex in
            extractDominantColor(for: items[newIndex])
        }
    }

    // MARK: - Drag Gesture

    private func dragGesture(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 20)
            .onChanged { value in
                guard !isTransitioning else { return }
                isDragging = true
                dragOffset = value.translation.width
                // Update the "next" slot's index
                let nextItemIdx: Int
                if dragOffset < 0 {
                    nextItemIdx = (currentItemIndex + 1) % items.count
                } else {
                    nextItemIdx = (currentItemIndex - 1 + items.count) % items.count
                }
                if aIsCurrent { indexB = nextItemIdx } else { indexA = nextItemIdx }
            }
            .onEnded { value in
                guard !isTransitioning else { return }
                let threshold = size.width * 0.2
                let velocity = value.predictedEndTranslation.width - value.translation.width
                if abs(dragOffset) > threshold || abs(velocity) > 200 {
                    commitTransition(direction: dragOffset < 0 ? -1 : 1, size: size)
                } else {
                    withAnimation(.spring(duration: 0.3)) { dragOffset = 0 }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.31) {
                        isDragging = false
                    }
                }
                pauseUntil = Date().addingTimeInterval(8)
            }
    }

    private func commitTransition(direction: CGFloat, size: CGSize) {
        isTransitioning = true
        isDragging = true

        // Compute the pending next index
        let pending: Int
        if direction < 0 {
            pending = (currentItemIndex + 1) % items.count
        } else {
            pending = (currentItemIndex - 1 + items.count) % items.count
        }

        // Auto-advance: seed the next slot and animate crossfade
        if dragOffset == 0 {
            if aIsCurrent { indexB = pending } else { indexA = pending }
            dragOffset = direction < 0 ? -1 : 1

            let target = direction < 0 ? -size.width : size.width
            withAnimation(.easeInOut(duration: 0.6)) { dragOffset = target }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.62) {
                finishTransition()
            }
            return
        }

        // User drag: animate remaining distance to complete the transition
        let target = direction < 0 ? -size.width : size.width
        let remaining = abs(target - dragOffset) / size.width
        let duration = max(0.15, Double(remaining) * 0.4)
        withAnimation(.easeOut(duration: duration)) { dragOffset = target }
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.02) {
            finishTransition()
        }
    }

    private func finishTransition() {
        var t = Transaction(animation: nil)
        withTransaction(t) {
            aIsCurrent.toggle()
            dragOffset = 0
        }
        isTransitioning = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            isDragging = false
        }
    }

    // MARK: - Extracted Layers

    @ViewBuilder
    private func backdropLayer(item: JellyfinItem, size: CGSize, imageHeight: CGFloat, isWide: Bool, parallaxOffset: CGFloat = 0) -> some View {
        // Scroll parallax: image moves at 40% of scroll speed → feels sticky
        let scrollParallax = scrollOffset * 0.4
        let past = PastScreen.length
        let imgView = FallbackAsyncImage(
            primaryURL: bannerBackdropURL(item: item),
            fallbackURL: nil,
            placeholder: JGColor.placeholder
        )
        .offset(x: parallaxOffset)

        GeometryReader { geo in
            if isWide {
                // Full-bleed widescreen artwork on iPad (no mirrored reflection strip)
                PastScreenPicture(width: geo.size.width, height: size.height + pullDown, past: past,
                                  drop: scrollParallax) { imgView }
            } else {
                // Reflection
                imgView
                    .offset(y: scrollParallax)
                    .frame(width: geo.size.width, height: imageHeight)
                    .clipped()
                    .scaleEffect(y: -1)
                    .offset(y: past + imageHeight + pullDown)

                // Original
                PastScreenPicture(width: geo.size.width, height: imageHeight + pullDown, past: past,
                                  drop: scrollParallax) { imgView }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: size.height + pullDown + past)
        .clipped()
    }

    @ViewBuilder
    private func gradientOverlay(size: CGSize, isWide: Bool) -> some View {
        let past = PastScreen.length
        let area = CGSize(width: size.width, height: size.height + pullDown)
        let top = PastScreen.point(y: 0, of: area, past: past)
        ZStack(alignment: .bottom) {
            if isWide {
                // Editorial left + bottom vignette so left-aligned hero copy stays crisp on any backdrop
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.72), location: 0.0),
                        .init(color: .black.opacity(0.35), location: 0.38),
                        .init(color: .clear, location: 0.68),
                    ],
                    startPoint: PastScreen.point(x: 0, of: area, past: past),
                    endPoint: PastScreen.point(x: 1, of: area, past: past)
                )

                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .clear, location: 0.50),
                        .init(color: .black.opacity(0.55), location: 0.84),
                        .init(color: .black.opacity(0.85), location: 1.0),
                    ],
                    startPoint: top,
                    endPoint: .bottom
                )
            } else {
                // Camsı blur — force dark scheme so it stays cinematic in light mode
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .environment(\.colorScheme, .dark)
                    .mask(
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.48),
                                .init(color: .white, location: 0.75),
                            ],
                            startPoint: top,
                            endPoint: .bottom
                        )
                    )

                // Hafif siyah fade (alttan)
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.65),
                        .init(color: .black.opacity(0.4), location: 0.82),
                        .init(color: .black.opacity(0.6), location: 1.0),
                    ],
                    startPoint: top,
                    endPoint: .bottom
                )
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: area.height + past)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func contentOverlay(item: JellyfinItem, size: CGSize, isWide: Bool,
                                logoOffset: CGFloat = 0, btnOffset: CGFloat = 0) -> some View {
        if isWide {
            // Apple TV+ / Disney+ editorial bottom-leading layout on iPad
            VStack(alignment: .leading, spacing: 12) {
                LogoTitleView(
                    title: item.name,
                    logoURL: bannerLogoURL(item: item),
                    alignment: .leading
                )
                .frame(maxWidth: 420, alignment: .leading)
                .multilineTextAlignment(.leading)
                .offset(x: logoOffset)

                wideMetaLine(item: item)
                    .offset(x: logoOffset)

                if let overview = item.overview, !overview.isEmpty {
                    Text(overview)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(2)
                        .lineSpacing(3)
                        .frame(maxWidth: 480, alignment: .leading)
                        .shadow(color: .black.opacity(0.45), radius: 4, y: 1)
                        .offset(x: logoOffset)
                }

                HStack(spacing: 12) {
                    Button {
                        open(item, with: onPlay)
                    } label: {
                        Label(String(localized: "Play", bundle: AppState.currentBundle), systemImage: "play.fill")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 36)
                            .padding(.vertical, 14)
                            .background(.white, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.lift)

                    Button {
                        open(item, with: onTap ?? onPlay)
                    } label: {
                        Label(String(localized: "Details", bundle: AppState.currentBundle), systemImage: "info.circle")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 22)
                            .padding(.vertical, 14)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 0.5))
                            .zoomSource(zoomId(item))
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.lift)
                }
                .padding(.top, 4)
                .offset(x: btnOffset)
            }
            .padding(.top, 76)
            .padding(.horizontal, 36)
            .padding(.bottom, 36)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .center, spacing: 10) {
                LogoTitleView(
                    title: item.name,
                    logoURL: bannerLogoURL(item: item)
                )
                .frame(maxWidth: 280, alignment: .center)
                .multilineTextAlignment(.center)
                .offset(x: logoOffset)

                // Genre line: Type · Genre1 · Genre2
                genreLine(item: item)
                    .multilineTextAlignment(.center)
                    .offset(x: logoOffset)

                HStack(spacing: 10) {
                    Button {
                        open(item, with: onPlay)
                    } label: { bannerPlayLabel }

                    Button {
                        // Info opens the detail page (same as tapping the banner); only where a
                        // screen gives no detail action does it fall back to the play action.
                        open(item, with: onTap ?? onPlay)
                    } label: {
                        Image(systemName: "info.circle")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 48, height: 48)
                            .background(.ultraThinMaterial, in: Circle())
                            .zoomSource(zoomId(item))
                    }
                    .buttonStyle(.plain)
                }
                .offset(x: btnOffset)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 38)
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private func wideMetaText(for item: JellyfinItem) -> String {
        var parts: [String] = []
        if item.isMovie {
            parts.append(String(localized: "Movie", bundle: AppState.currentBundle))
        } else if item.isEpisode {
            parts.append(String(localized: "Episode", bundle: AppState.currentBundle))
        } else if item.isSeries {
            parts.append(String(localized: "Series", bundle: AppState.currentBundle))
        }
        parts.append(contentsOf: (item.genres ?? []).prefix(2))
        if let year = item.productionYear { parts.append(String(year)) }
        if let rating = item.communityRating { parts.append(String(format: "★ %.1f", rating)) }
        return parts.joined(separator: " \u{00B7} ")
    }

    @ViewBuilder
    private func wideMetaLine(item: JellyfinItem) -> some View {
        let meta = wideMetaText(for: item)
        if !meta.isEmpty {
            Text(meta)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))
                .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func genreLine(item: JellyfinItem) -> some View {
        let typeLabel: String = if item.isMovie {
            String(localized: "Movie", bundle: AppState.currentBundle)
        } else if item.isEpisode {
            String(localized: "Episode", bundle: AppState.currentBundle)
        } else {
            String(localized: "Series", bundle: AppState.currentBundle)
        }
        let genres = item.genres ?? []
        let parts = [typeLabel] + genres.prefix(2)
        Text(parts.joined(separator: " \u{00B7} "))
            .font(.caption.weight(.medium))
            .foregroundStyle(.white.opacity(0.75))
            .allowsHitTesting(false)
    }

    private var bannerPlayLabel: some View {
        Label(String(localized: "Play", bundle: AppState.currentBundle), systemImage: "play.fill")
            .font(.body.weight(.semibold))
            .foregroundStyle(.black)
            .padding(.horizontal, 52)
            .padding(.vertical, 14)
            .background(.white, in: Capsule())
    }

    // MARK: - Dominant Color

    private func extractDominantColor(for item: JellyfinItem) {
        guard let url = bannerBackdropURL(item: item) else { return }
        let itemId = item.id
        Task {
            // Local (downloaded) artwork is a file URL; remote goes through the image cache,
            // which the banner has already warmed, so this rarely hits the network.
            let uiImage: UIImage?
            if url.isFileURL {
                uiImage = UIImage(contentsOfFile: url.path)
            } else {
                uiImage = await ImageCache.shared.fetch(url: url)
            }
            guard let uiImage else { return }
            let (color, palette) = await Task.detached(priority: .utility) {
                (uiImage.averageBottomColor(), uiImage.ambientPalette())
            }.value
            // The banner may have moved on while this was loading.
            guard items.indices.contains(currentItemIndex), items[currentItemIndex].id == itemId else { return }
            withAnimation(.easeInOut(duration: 0.5)) {
                dominantColor = Color(color)
            }
            // Tint the shared background while this banner is the page on screen.
            if let palette, isVisible { AmbientStore.shared.push(palette, owner: ambientOwner) }
        }
    }

    // MARK: - URLs

    private func bannerBackdropURL(item: JellyfinItem) -> URL? {
        if let local = DownloadManager.localBackdropURL(itemId: item.id)
            ?? DownloadManager.localPosterURL(itemId: item.id) {
            return local
        }
        // Driven by size class (not live pixel width) so Split View never double-downloads
        // the same backdrop at both 1920px and 1280px during initial layout.
        let maxW = horizontalSizeClass == .regular ? 1920 : 1280
        return JellyfinAPI.shared.backdropURL(serverURL: serverURL, itemId: item.id, maxWidth: maxW)
    }

    private func bannerPrimaryURL(item: JellyfinItem) -> URL? {
        JellyfinAPI.shared.imageURL(serverURL: serverURL, itemId: item.id, imageType: "Primary", maxWidth: 1280)
    }

    private func bannerLogoURL(item: JellyfinItem) -> URL? {
        DownloadManager.localLogoURL(itemId: item.id)
            ?? JellyfinAPI.shared.logoURL(serverURL: serverURL, itemId: item.id)
    }
}

/// Builds its content for every step of an animated number, for what does not follow it in a straight line.
private struct SteppedView<Content: View>: View, Animatable {
    var value: CGFloat
    let content: (CGFloat) -> Content

    init(value: CGFloat, @ViewBuilder content: @escaping (CGFloat) -> Content) {
        self.value = value
        self.content = content
    }

    var animatableData: CGFloat {
        get { value }
        set { value = newValue }
    }

    var body: some View { content(value) }
}

// MARK: - Cached Backdrop Image

/// Caches UIImage in @State so it persists across SwiftUI view rebuilds (e.g. returning from player).
private struct CachedBackdropImage: View {
    let url: URL?
    var parallaxX: CGFloat = 0
    var parallaxY: CGFloat = 0

    @State private var image: UIImage?
    @State private var loadedURL: URL?

    var body: some View {
        if let image {
            Image(uiImage: image)
                .resizable().aspectRatio(contentMode: .fill)
                .offset(x: parallaxX, y: parallaxY)
        } else {
            JGColor.placeholder
                .onAppear { loadImage() }
        }
    }

    private func loadImage() {
        guard let url, url != loadedURL else { return }
        loadedURL = url
        Task.detached(priority: .utility) {
            guard let data = try? Data(contentsOf: url),
                  let img = UIImage(data: data) else { return }
            await MainActor.run { image = img }
        }
    }
}

/// The hero while it is loading: the same parts in the same places, so that nothing moves when it comes.
struct HeroBannerPlaceholder: View {
    var viewportSize: CGSize = .zero
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var measuredWidth: CGFloat = 0

    var body: some View {
        let width = viewportSize.width > 0 ? viewportSize.width : (measuredWidth > 0 ? measuredWidth : (horizontalSizeClass == .regular ? 820 : 390))
        let metrics = HeroBannerLayout.metrics(
            isRegular: horizontalSizeClass == .regular,
            containerWidth: width,
            viewportHeight: viewportSize.height
        )
        ZStack(alignment: .bottom) {
            LinearGradient(
                colors: [JGColor.placeholder, JGColor.placeholder.opacity(0)],
                startPoint: .top, endPoint: .bottom
            )

            Group {
                if metrics.isWide {
                    VStack(alignment: .leading, spacing: 12) {
                        PlaceholderBar(width: 280, height: 72)
                        PlaceholderBar(width: 220, height: 14)
                        PlaceholderBar(width: 480, height: 14)
                        PlaceholderBar(width: 400, height: 14)
                        HStack(spacing: 12) {
                            Capsule().frame(width: 158, height: 48)
                            Capsule().frame(width: 152, height: 48)
                        }
                        .padding(.top, 4)
                    }
                    .padding(.horizontal, 36)
                    .padding(.bottom, 36)
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    VStack(spacing: 10) {
                        PlaceholderBar(width: 220, height: 64)
                        PlaceholderBar(width: 110, height: 12)
                        HStack(spacing: 10) {
                            Capsule().frame(width: 176, height: 48)
                            Circle().frame(width: 48, height: 48)
                        }
                    }
                    .padding(.bottom, 38)
                }
            }
            .foregroundStyle(.white.opacity(0.09))
            .modifier(Pulse())
        }
        .frame(maxWidth: .infinity)
        .frame(height: metrics.size.height)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
            if newWidth > 0, abs(newWidth - measuredWidth) > 1 {
                measuredWidth = newWidth
            }
        }
        .accessibilityHidden(true)
    }
}

/// A row of wide cards while it is loading.
struct CardRowPlaceholder: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        let isRegular = horizontalSizeClass == .regular
        let width: CGFloat = isRegular ? 340 : 280 // `BackdropCardView`
        VStack(alignment: .leading, spacing: 12) {
            PlaceholderBar(width: 130, height: 22)
            HStack(spacing: isRegular ? 18 : 14) {
                ForEach(0..<4, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 12).frame(width: width, height: width * 9 / 16)
                }
            }
        }
        .placeholderRow(inset: isRegular ? 36 : 20)
    }
}

struct PlaceholderBar: View {
    let width: CGFloat
    let height: CGFloat

    var body: some View { RoundedRectangle(cornerRadius: 6).frame(width: width, height: height) }
}

extension View {
    /// A row of what is still loading. It takes the page's width, however wide its cards are together.
    func placeholderRow(inset: CGFloat) -> some View {
        foregroundStyle(.white.opacity(0.09))
            .modifier(Pulse())
            .padding(.leading, inset)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .clipped()
            .accessibilityHidden(true)
    }
}

/// Slow breathing of what is still loading; still with Reduce Motion.
struct Pulse: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.phaseAnimator(reduceMotion ? [1] : [1, 0.55]) { $0.opacity($1) } animation: { _ in .easeInOut(duration: 0.9) }
    }
}


// MARK: - Watched badge

/// The green check on a watched title's picture. VoiceOver would call the bare symbol
/// "Selected", so it is hidden and the card's title says it instead (`spoken`).
struct WatchedBadge: View {
    var body: some View {
        Image(systemName: "checkmark.circle.fill")
            .font(.caption)
            .foregroundStyle(.white)
            .background(JGColor.success, in: Circle())
            .accessibilityHidden(true)
    }

    /// "Name, Watched" for a watched title, else the name alone.
    static func spoken(_ name: String, watched: Bool) -> String {
        watched ? name + ", " + String(localized: "Watched", bundle: AppState.currentBundle) : name
    }
}

// MARK: - Poster grid

/// The columns of every poster grid. Their cards use `fillsWidth`.
enum PosterGrid {
    static func maxColumn(isRegular: Bool) -> CGFloat { isRegular ? 190 : 140 }

    static func columns(isRegular: Bool) -> [GridItem] {
        // From 100pt a small iPhone still fits three.
        [GridItem(.adaptive(minimum: isRegular ? 156 : 100, maximum: maxColumn(isRegular: isRegular)),
                  spacing: isRegular ? 18 : 12, alignment: .top)]
    }

    /// Side margins, the same as the page's title and rows.
    static func inset(isRegular: Bool) -> CGFloat { isRegular ? 36 : 20 }
}

// MARK: - Poster Card (2:3) — title and year below

struct PosterCardView: View {
    let item: JellyfinItem
    let serverURL: String
    var width: CGFloat? = nil
    var showYear: Bool = true
    var showShadow: Bool = true
    /// The id this card's picture is registered under as a zoom source. A row that shows an
    /// item also shown elsewhere on the same page gives its own, so the ids stay unique.
    var zoomId: String? = nil
    /// In a grid (see `PosterGrid`): as wide as its column instead of a width of its own, which
    /// ran over the neighbouring cards on phones whose columns are narrower.
    var fillsWidth = false

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var resolvedWidth: CGFloat {
        width ?? (horizontalSizeClass == .regular ? 156 : 120)
    }

    /// Asked from the server at twice the width the card can have.
    private var imageWidth: Int {
        let points = fillsWidth ? PosterGrid.maxColumn(isRegular: horizontalSizeClass == .regular) : resolvedWidth
        return Int(points * 2)
    }

    @ViewBuilder
    var body: some View {
        // In a row the card has its own size; in a grid it takes the column's.
        let cardW: CGFloat? = fillsWidth ? nil : resolvedWidth
        VStack(alignment: .leading, spacing: 6) {
            Color.clear
                .aspectRatio(2 / 3, contentMode: .fit)
                .frame(width: cardW, height: cardW.map { $0 * 3 / 2 })
                .overlay { posterImage }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .zoomSource(zoomId)
                .overlay(alignment: .topTrailing) {
                    if isWatched { WatchedBadge().padding(7) }
                }
                .shadow(color: showShadow ? .black.opacity(0.3) : .clear, radius: 6, y: 3)

            // One line, like the wide cards: a longer name would push the year down on that card only.
            VStack(alignment: .leading, spacing: 2) {
                Text(displayName)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .nameLines()
                    .accessibilityLabel(Text(verbatim: WatchedBadge.spoken(displayName, watched: isWatched)))
                if showYear {
                    Text(displayYear)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .frame(width: cardW, alignment: .leading)
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .hoverEffect(.lift)
    }

    private var isWatched: Bool { item.userData?.played == true }

    // For episodes in Latest Shows, show the parent series poster + name
    private var displayId: String { item.isEpisode ? (item.seriesId ?? item.id) : item.id }
    private var displayName: String { item.isEpisode ? (item.seriesName ?? item.name) : item.name }
    private var displayYear: String {
        if let y = item.productionYear { return String(y) }
        if let raw = item.premiereDate, raw.count >= 4 { return String(raw.prefix(4)) }
        return " "
    }

    @ViewBuilder
    private var posterImage: some View {
        FallbackAsyncImage(
            primaryURL: DownloadManager.localPosterURL(itemId: displayId)
                ?? JellyfinAPI.shared.imageURL(serverURL: serverURL, itemId: displayId, imageType: "Primary", maxWidth: imageWidth),
            fallbackURL: nil,
            placeholder: RoundedRectangle(cornerRadius: 10)
                .fill(.quaternary)
                .overlay(
                    Image(systemName: item.isMovie ? "film" : "tv")
                        .font(.title2)
                        .foregroundStyle(.tertiary)
                )
        )
    }
}

// MARK: - Backdrop Card (16:9)

struct BackdropCardView<MenuContent: View>: View {
    let item: JellyfinItem
    let serverURL: String
    var width: CGFloat? = nil
    var showPlayOverlay: Bool = false
    /// The card's name as the origin of the zoom into its page.
    var zoomId: String? = nil
    var overlayMenu: (() -> MenuContent)?

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var resolvedWidth: CGFloat {
        width ?? (horizontalSizeClass == .regular ? 340 : 280)
    }

    var height: CGFloat { resolvedWidth * 9 / 16 }
}

extension BackdropCardView where MenuContent == EmptyView {
    init(item: JellyfinItem, serverURL: String, width: CGFloat? = nil, showPlayOverlay: Bool = false, zoomId: String? = nil) {
        self.item = item
        self.serverURL = serverURL
        self.width = width
        self.showPlayOverlay = showPlayOverlay
        self.zoomId = zoomId
        self.overlayMenu = nil
    }
}

extension BackdropCardView {

    private var displayName: String { item.isEpisode ? (item.seriesName ?? item.name) : item.name }

    private var progressValue: Double? {
        guard let userData = item.userData,
              let position = userData.resumePositionSeconds,
              let totalTicks = item.runTimeTicks else { return nil }
        let total = Double(totalTicks) / 10_000_000
        guard total > 0 else { return nil }
        return min(position / total, 1.0)
    }

    private var remainingTimeString: String {
        guard let totalTicks = item.runTimeTicks else { return "" }
        let totalSeconds = Double(totalTicks) / 10_000_000
        let resumeSeconds = item.userData?.resumePositionSeconds ?? 0
        let remaining = max(totalSeconds - resumeSeconds, 0)
        let hours = Int(remaining) / 3600
        let minutes = (Int(remaining) % 3600) / 60
        let bundle = AppState.currentBundle
        if hours > 0 {
            return String(format: bundle.localizedString(forKey: "%lld h %lld m", value: nil, table: nil), Int64(hours), Int64(minutes))
        } else {
            return String(format: bundle.localizedString(forKey: "%lld min", value: nil, table: nil), Int64(minutes))
        }
    }

    @ViewBuilder
    var body: some View {
        let cardW = resolvedWidth
        let cardH = height
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottom) {
                backdropImage
                    .frame(width: cardW, height: cardH)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .zoomSource(zoomId)
                    .shadow(color: .black.opacity(0.25), radius: 6, y: 3)

                if showPlayOverlay {
                    // Play overlay with blur
                    playOverlay
                } else {
                    // Bottom gradient
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.65)],
                        startPoint: .center, endPoint: .bottom
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 12))

                    // Progress bar
                    if let progress = progressValue {
                        VStack {
                            Spacer()
                            ProgressView(value: progress)
                                .tint(.white)
                                .padding(.horizontal, 8)
                                .padding(.bottom, 6)
                        }
                        .frame(width: cardW, height: cardH)
                    }
                }

                // Watched badge
                if item.userData?.played == true {
                    VStack {
                        HStack {
                            Spacer()
                            WatchedBadge()
                                .padding(7)
                        }
                        Spacer()
                    }
                    .frame(width: cardW, height: cardH)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(displayName)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .frame(width: cardW, alignment: .leading)
                    .accessibilityLabel(Text(verbatim: WatchedBadge.spoken(displayName, watched: item.userData?.played == true)))

                if item.isEpisode, let season = item.parentIndexNumber, let ep = item.indexNumber {
                    Text(verbatim: "\(EpisodeLabel.tag(season: season, episode: ep)) \u{2014} \(item.name)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if let mins = item.runtimeMinutes {
                    Text(String(format: AppState.currentBundle.localizedString(forKey: "%lld min", value: nil, table: nil), Int64(mins)))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var playOverlay: some View {
        let cardW = resolvedWidth
        let cardH = height
        return VStack {
            Spacer()

            // Blur background with fade
            VariableBlurView(startPoint: 0, endPoint: 0.5, style: .systemUltraThinMaterialDark)
                .frame(width: cardW, height: 44)
                .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 12, bottomTrailingRadius: 12))
                .overlay(alignment: .bottom) {
                    // Content — pinned to bottom of blur
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill")
                            .font(.caption)
                            .foregroundStyle(.white)

                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.3))
                            Capsule().fill(.white)
                                .frame(width: 32 * (progressValue ?? 0))
                        }
                        .frame(width: 32, height: 4)

                        Text(remainingTimeString)
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.8))
                            .fixedSize()

                        Spacer()

                        if let overlayMenu {
                            Menu {
                                overlayMenu()
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.8))
                                    .frame(width: 24, height: 24)
                                    .contentShape(Rectangle())
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
                }
        }
        .frame(width: cardW, height: cardH)
    }

    private var backdropPrimaryURL: URL? {
        // Prefer local cache for offline support
        if let local = DownloadManager.localBackdropURL(itemId: item.id)
            ?? DownloadManager.localPosterURL(itemId: item.id) {
            return local
        }
        let maxW = Int(resolvedWidth * 2)
        if item.isEpisode {
            // Episode thumbnail = "Thumb" image type in Jellyfin
            return JellyfinAPI.shared.imageURL(serverURL: serverURL, itemId: item.id, imageType: "Thumb", maxWidth: maxW)
        }
        return JellyfinAPI.shared.backdropURL(serverURL: serverURL, itemId: item.id, maxWidth: maxW)
            ?? JellyfinAPI.shared.imageURL(serverURL: serverURL, itemId: item.id, maxWidth: maxW)
    }

    private var backdropFallbackURL: URL? {
        let maxW = Int(resolvedWidth * 2)
        if item.isEpisode {
            // Fallback: try Primary, then series backdrop
            return JellyfinAPI.shared.imageURL(serverURL: serverURL, itemId: item.id, imageType: "Primary", maxWidth: maxW)
        }
        return JellyfinAPI.shared.imageURL(serverURL: serverURL, itemId: item.id, maxWidth: maxW)
    }

    private var backdropImage: some View {
        FallbackAsyncImage(
            primaryURL: backdropPrimaryURL,
            fallbackURL: backdropFallbackURL,
            placeholder: RoundedRectangle(cornerRadius: 12)
                .fill(.quaternary)
                .overlay(
                    Image(systemName: "play.rectangle")
                        .font(.title)
                        .foregroundStyle(.tertiary)
                )
        )
    }
}

// MARK: - Library Card

struct LibraryCardView: View {
    let library: JellyfinLibrary

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: iconName)
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 36)

            Text(library.name)
                .font(.subheadline.weight(.medium))

            Spacer()

            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
    }

    private var iconName: String {
        switch library.collectionType {
        case "movies":    return "film.stack"
        case "tvshows":   return "tv"
        case "music":     return "music.note"
        case "photos":    return "photo.on.rectangle"
        case "books":     return "book"
        default:          return "folder"
        }
    }
}

// MARK: - Section Header

struct SectionHeaderView: View {
    let title: LocalizedStringKey
    var action: (() -> Void)? = nil
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        HStack {
            Text(title)
                .font(.title3.bold())
            Spacer()
            if let action {
                Button(action: action) {
                    HStack(spacing: 3) {
                        Text(String(localized: "All", bundle: AppState.currentBundle))
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, horizontalSizeClass == .regular ? 36 : 20)
    }
}
