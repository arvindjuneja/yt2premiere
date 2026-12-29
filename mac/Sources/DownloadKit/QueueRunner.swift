import Foundation
import FrostCore
import FrostUI

/// Works through the panel's download requests, one clip at a time.
///
/// Links added while downloads run arrive as extra requests that share the
/// run's token; they are worked through one after another, never in parallel.
@MainActor
public final class QueueRunner {
    public struct NotReady {
        /// Shown on every clip of the request.
        public let reason: String
        /// Shown under the queue.
        public let notice: String

        public init(reason: String, notice: String) {
            self.reason = reason
            self.notice = notice
        }
    }

    /// Checks (or installs) what downloads need. Returns nil when ready.
    public typealias Prepare = @MainActor () async -> NotReady?
    public typealias Download = @MainActor (Clip, ExportOptions, UUID, RunScope) async -> Downloader.Outcome

    private let model: FrostModel
    private let prepare: Prepare
    private let download: Download
    /// The request being worked on (and everything queued behind it).
    private var pipeline: Task<Void, Never>?
    /// One scope per run token: every request of the run shares it.
    private var scope: (run: UUID, scope: RunScope)?

    public init(model: FrostModel, prepare: @escaping Prepare = { nil }, download: @escaping Download) {
        self.model = model
        self.prepare = prepare
        self.download = download
    }

    public func enqueue(_ request: FrostModel.Request) {
        if scope?.run != request.run { scope = (request.run, RunScope()) }
        let scope = scope!.scope
        let previous = pipeline
        pipeline = Task { [weak self] in
            await previous?.value
            await self?.run(request, scope: scope)
        }
    }

    /// Stop the run with this token: the process it is running now and any it
    /// would start later.
    public func cancel(_ run: UUID) {
        if scope?.run == run { scope?.scope.cancel() }
    }

    /// Wait until every request handed in so far has been dealt with.
    public func idle() async {
        await pipeline?.value
    }

    private func run(_ request: FrostModel.Request, scope: RunScope) async {
        let token = request.run
        // A cancel or a newer run replaces the token; stop quietly.
        var live: Bool { model.batch.run == token && !scope.isCancelled }
        func waiting(_ clip: Clip) -> Bool {
            model.batch.items.first { $0.id == clip.id }?.status == .waiting
        }

        guard live, request.clips.contains(where: waiting) else { return }
        if let problem = await prepare() {
            guard live else { return }
            for clip in request.clips { model.report(clip.id, run: token, status: .failed(problem.reason)) }
            model.notice = problem.notice
            return
        }

        for clip in request.clips {
            guard live else { return }
            // Settled already: an earlier request of this run hit a problem
            // that applies to every clip.
            guard waiting(clip) else { continue }
            model.report(clip.id, run: token, status: .working(0))

            let outcome = await download(clip, request.options, token, scope)
            guard live else { return }

            switch outcome {
            case .saved:
                model.report(clip.id, run: token, status: .saved)
            case .failed(let reason):
                model.report(clip.id, run: token, status: .failed(reason))
                if model.updateAvailable {
                    model.notice = "yt-dlp is outdated, the usual cause. Choose Update below, then retry."
                }
            case .cancelled:
                model.report(clip.id, run: token, status: .failed("Cancelled"))
            case .signIn:
                // An IP-level block: every remaining clip would fail the same way.
                settleRun(token, as: .signIn)
                return
            case .failedForAll(let reason):
                settleRun(token, as: .failed(reason))
                return
            }
        }
    }

    /// End the run: everything still in flight gets `status`, including clips
    /// of requests queued behind the current one.
    private func settleRun(_ token: UUID, as status: Clip.Status) {
        for clip in model.batch.items where clip.status.busy {
            model.report(clip.id, run: token, status: status)
        }
    }
}
