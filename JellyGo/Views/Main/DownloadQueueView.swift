import SwiftUI

/// Every download that is running, waiting or paused, in the order they run: progress, size,
/// speed and the one control each needs. Opened from the queue row at the top of Downloads.
struct DownloadQueueView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var dm: DownloadManager
    @Environment(\.dismiss) private var dismiss
    @State private var cancelTarget: String?

    var body: some View {
        NavigationStack {
            List {
                if dm.downloadOrder.isEmpty {
                    Text(loc("No Downloads"))
                        .font(.headline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 60)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
                ForEach(dm.downloadOrder, id: \.self) { id in
                    row(id)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .navigationTitle(loc("Download Queue"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                }
            }
            .safeAreaInset(edge: .bottom) { totalLine }
            .alert(loc("Cancel Download?"), isPresented: Binding(
                get: { cancelTarget != nil },
                set: { if !$0 { cancelTarget = nil } }
            )) {
                Button(loc("Cancel Download"), role: .destructive) {
                    if let id = cancelTarget { dm.cancelDownload(id) }
                    cancelTarget = nil
                }
                Button(loc("Keep Downloading"), role: .cancel) { cancelTarget = nil }
            } message: {
                Text(loc("The part already downloaded will be removed."))
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(.regularMaterial)
    }

    // MARK: - Row

    private struct Info {
        let title: String
        let subtitle: String?
    }

    /// The series (or movie) name, and for an episode "S1 · E3 · name".
    private func info(_ id: String) -> Info {
        let meta = dm.pausedItems.first { $0.id == id }?.meta ?? dm.downloadQueue.first { $0.id == id }?.meta
        let saved = DownloadManager.loadItemDetails(itemId: id)
        let task = dm.activeTasks[id]
        let name = meta?.name ?? saved?.name ?? task?.name ?? ""
        guard let series = meta?.seriesName ?? saved?.seriesName ?? task?.seriesName else {
            return Info(title: name, subtitle: nil)
        }
        let tag = EpisodeLabel.tag(season: meta?.seasonNumber ?? saved?.parentIndexNumber,
                                   episode: meta?.episodeNumber ?? saved?.indexNumber)
        return Info(title: series, subtitle: [tag.isEmpty ? nil : tag, name].compactMap { $0 }.joined(separator: " · "))
    }

    private func row(_ id: String) -> some View {
        let task = dm.activeTasks[id]
        let paused = task == nil ? dm.pausedItems.first { $0.id == id } : nil
        let progress = task?.progress ?? paused?.progress ?? 0
        let failed = task?.isFailed == true
        // An original file fetched in an MP4 box (AV1) is not converted: it says "Downloading".
        let state: String = if let task {
            failed ? loc("Failed") : task.isTranscoding && !task.isDirect ? loc("Transcoding") : loc("Downloading")
        } else if paused != nil {
            loc("Paused")
        } else {
            loc("Waiting")
        }
        let details = [state,
                       task?.formattedProgress ?? paused?.formattedProgress,
                       task.flatMap { failed ? nil : $0.formattedSpeed }]
            .compactMap { $0 }.filter { !$0.isEmpty }
        let text = info(id)

        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(text.title)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                if let subtitle = text.subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                ProgressView(value: min(1, max(0, progress)))
                    .tint(failed ? JGColor.danger : task?.isDirect == true ? JGColor.success : .white)
                    .opacity(task == nil && paused == nil ? 0.35 : 1)
                Text(details.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(failed ? JGColor.danger : .secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            control(id: id, task: task, paused: paused)
        }
        .padding(.vertical, 4)
        .listRowBackground(Color.clear)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) { cancelTarget = id } label: {
                Label(loc("Cancel"), systemImage: "xmark")
            }
        }
    }

    /// The symbol says what a tap does: pause, resume, or stop (a conversion can't pause).
    @ViewBuilder
    private func control(id: String, task: ActiveDownload?, paused: PausedDownload?) -> some View {
        Group {
            if let task {
                if task.isFailed || task.isTranscoding {
                    Button { cancelTarget = id } label: { icon(task.isFailed ? "xmark" : "stop.fill") }
                } else {
                    Button { dm.pauseDownload(id) } label: { icon("pause.fill") }
                }
            } else if paused != nil {
                Button { dm.resumeDownload(id, appState: appState) } label: {
                    icon(paused?.isTranscoding == true ? "arrow.clockwise" : "arrow.down")
                }
            } else {
                Button { cancelTarget = id } label: { icon("xmark") }
            }
        }
        .buttonStyle(.borderless)
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 34, height: 34)
            .background(Color.white.opacity(0.14), in: Circle())
    }

    // MARK: - Total

    private var totalLine: some View {
        let speed = dm.activeTasks.values.filter { !$0.isFailed }.reduce(0) { $0 + $1.speedBytesPerSec }
        let parts = [String(format: loc("%lld in Queue"), Int64(dm.downloadOrder.count)),
                     speed > 0 ? Self.speedText(speed) : nil].compactMap { $0 }
        return Text(parts.joined(separator: " · "))
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
    }

    static func speedText(_ bytesPerSec: Double) -> String {
        let mb = bytesPerSec / 1_048_576
        return mb >= 1 ? String(format: "%.1f MB/s", mb) : String(format: "%.0f KB/s", bytesPerSec / 1024)
    }

    private func loc(_ key: String) -> String {
        AppState.currentBundle.localizedString(forKey: key, value: nil, table: nil)
    }
}
