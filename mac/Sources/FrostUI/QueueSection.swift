import SwiftUI
import FrostCore

@MainActor
struct QueueSection: View {
    @ObservedObject var model: FrostModel
    let compact: Bool
    private var batch: Batch { model.batch }

    private func count(_ n: Int, _ one: String, _ many: String) -> String {
        n == 1 ? "1 \(one)" : "\(n) \(many)"
    }
    private var heading: String {
        if batch.busy { return "\(batch.saved) of \(batch.items.count) saved" }
        if !batch.paused.isEmpty { return "Sign in to YouTube" }
        if !batch.failed.isEmpty { return count(batch.failed.count, "download failed", "downloads failed") }
        if !batch.queued.isEmpty { return count(batch.queued.count, "video ready", "videos ready") }
        return count(batch.saved, "video saved", "videos saved")
    }
    private var needsAttention: Bool {
        !batch.busy && (!batch.paused.isEmpty || !batch.failed.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if needsAttention {
                    Circle().fill(.orange).frame(width: 8, height: 8).accessibilityHidden(true)
                }
                Text(heading).font(.system(size: 15, weight: .semibold)).monospacedDigit()
                Spacer()
                if !batch.busy {
                    Button("Clear") { model.clear() }
                        .buttonStyle(TextAction())
                        .help("Remove every video from the list")
                }
            }
            if batch.busy {
                ProgressView(value: batch.progress).progressViewStyle(.linear).controlSize(.small)
            } else if !batch.paused.isEmpty {
                Text(model.signInBrowser.map { "Sign in on \($0), then retry the paused videos." }
                     ?? "Choose a browser with an active YouTube session.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if batch.items.count <= 3 {
                rows
            } else {
                ScrollView { rows.padding(.trailing, 8) }
                    .frame(height: compact ? 171 : 195)
            }
        }
    }

    private var rows: some View {
        LazyVStack(spacing: 10) {
            ForEach(batch.items) { item in
                HStack(spacing: 12) {
                    Group {
                        if let preview = model.thumbnails[item.id] {
                            Image(nsImage: preview).resizable().scaledToFill()
                        } else {
                            Color.primary.opacity(0.07)
                        }
                    }
                    .frame(width: 88, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title).font(.system(size: 14, weight: .medium))
                            .lineLimit(1).truncationMode(.middle).help(item.url.absoluteString)
                        Text(description(item)).font(.system(size: 12))
                            .foregroundStyle(.secondary).monospacedDigit()
                            .lineLimit(1).help(description(item))
                    }
                    Spacer(minLength: 0)
                    trailing(item)
                }.frame(height: 48)
            }
        }
    }

    @ViewBuilder private func trailing(_ item: Clip) -> some View {
        switch item.status {
        case .failed:
            Button { model.retry([item]) } label: {
                Image(systemName: "arrow.clockwise").font(.system(size: 15))
                    .frame(width: 26, height: 32)
            }.buttonStyle(TextAction()).disabled(batch.busy)
                .accessibilityLabel("Retry \(item.title)")
                .help("Retry this video")
        case .queued:
            Button { model.remove(item) } label: {
                Image(systemName: "xmark").font(.system(size: 12, weight: .medium))
                    .frame(width: 26, height: 32)
            }.buttonStyle(TextAction())
                .accessibilityLabel("Remove \(item.title)")
                .help("Remove from the list")
        case .saved:
            Image(systemName: "checkmark").foregroundStyle(.secondary)
        case .waiting, .working, .signIn:
            EmptyView()
        }
    }

    private func description(_ item: Clip) -> String {
        switch item.status {
        case .queued: return "Ready to download"
        case .waiting: return "Queued"
        case .working(let p): return p.isFinite ? min(max(p, 0), 1).formatted(.percent.precision(.fractionLength(0))) : "Downloading"
        case .failed(let reason): return reason
        case .signIn: return "Waiting for sign-in"
        case .saved: return "Saved"
        }
    }
}
