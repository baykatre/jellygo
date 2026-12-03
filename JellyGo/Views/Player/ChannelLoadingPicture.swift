import SwiftUI

/// Shown while a channel opens: its logo and what is on, over the logo's own colours.
struct ChannelLoadingPicture: View {
    let channel: JellyfinItem
    let serverURL: String

    @State private var logo: UIImage?

    /// Where the spinner goes, below the middle.
    static let spinnerOffset: CGFloat = 92

    var body: some View {
        ZStack {
            Color.black
            if let logo {
                Color.clear
                    .overlay { Image(uiImage: logo).resizable().scaledToFill() }
                    .clipped()
                    .blur(radius: 70, opaque: true)
                    .opacity(0.45)
                    .transition(.opacity)
            }
            VStack(spacing: 14) {
                if let logo {
                    Image(uiImage: logo).resizable().scaledToFit()
                        .frame(maxWidth: 200, maxHeight: 92)
                        .transition(.opacity)
                }
                VStack(spacing: 4) {
                    Text(channel.name)
                        .font(logo == nil ? .title.bold() : .headline)
                    if let program = channel.currentProgram?.name {
                        Text(program)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
                .lineLimit(1)
                .foregroundStyle(.white)
            }
            .padding(.horizontal, 32)
            .offset(y: -12)
        }
        .animation(.easeOut(duration: 0.2), value: logo)
        .task {
            // The list has just shown the small one.
            if let small = LiveTvChannelArt.logoURL(for: channel, serverURL: serverURL, maxWidth: 240) {
                logo = ImageCache.shared.memoryCachedImage(for: small)
            }
            if let url = LiveTvChannelArt.logoURL(for: channel, serverURL: serverURL, maxWidth: 400),
               let image = await ImageCache.shared.fetch(url: url) { logo = image }
        }
    }
}
