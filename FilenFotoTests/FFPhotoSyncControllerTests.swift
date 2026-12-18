import Foundation
import Photos
import Testing
@testable import FilenFoto

/// Record work before pausing it, so a second appearance can overlap a known active run.
private actor SyncProbe {
    private let arrivals = AsyncStream<Void>.makeStream()
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var paused = true
    private(set) var starts: [Int] = []
    private(set) var successes: [Int] = []
    private(set) var finishes = 0
    private(set) var peak = 0
    private var active = 0

    nonisolated func controller(count: Int, failingIndex: Int? = nil) -> PhotoSyncController {
        PhotoSyncController(authorizationStatus: .authorized) { controller in
            .init(count: count) { index in
                {
                    await self.enter(index)
                    // Like a failed retrieval, a failed job returns without advancing progress.
                    guard index != failingIndex else { return }
                    controller.completeWorkingSetAssetRetrieval()
                    await self.succeed(index)
                }
            } finish: {
                await self.finish()
            }
        }
    }

    private func enter(_ index: Int) async {
        starts.append(index)
        active += 1
        peak = max(peak, active)
        arrivals.continuation.yield()
        if paused {
            await withCheckedContinuation { waiting.append($0) }
        }
        active -= 1
    }

    private func succeed(_ index: Int) { successes.append(index) }
    private func finish() { finishes += 1 }

    func waitForWorkers(_ count: Int) async {
        let timeout = Task { [arrivals] in
            do {
                try await Task.sleep(for: .seconds(5))
                arrivals.continuation.finish()
            } catch { }
        }
        defer { timeout.cancel() }
        var iterator = arrivals.stream.makeAsyncIterator()
        for _ in 0..<count {
            if await iterator.next() == nil {
                Issue.record("Timed out waiting for \(count) sync jobs")
                return
            }
        }
    }

    func release() {
        paused = false
        for continuation in waiting { continuation.resume() }
        waiting.removeAll()
    }
}

struct FFPhotoSyncControllerTests {
    @Test(arguments: [2, 8])
    func repeatedAppearancesWhileUploadIsSuspended(requests: Int) async throws {
        let probe = SyncProbe()
        let controller = probe.controller(count: 1)
        let first = try #require(try controller.beginSync())
        await probe.waitForWorkers(1)
        let repeats = Result { try (1..<requests).compactMap { _ in try controller.beginSync() } }
        await probe.release()
        await first.value
        for task in try repeats.get() { await task.value }
        #expect(await probe.starts == [0])
        #expect(await probe.finishes == 1)
    }

    @Test func backToBackRunsRespectGlobalWorkerLimit() async throws {
        let probe = SyncProbe()
        let controller = probe.controller(count: 6)
        let first = try #require(try controller.beginSync())
        let second = Result { try controller.beginSync() }
        await probe.waitForWorkers(3)
        await probe.release()
        await first.value
        await (try second.get())?.value
        #expect(await probe.peak <= 3)
        #expect(await probe.starts.sorted() == Array(0..<6))
        #expect(await probe.finishes == 1)
    }

    @Test func fullPoolDrainsQueueAfterFailedJob() async throws {
        let probe = SyncProbe()
        let controller = probe.controller(count: 11, failingIndex: 1)
        let run = try #require(try controller.beginSync())
        await probe.waitForWorkers(3)
        await probe.release()
        await run.value
        #expect(await probe.peak == 3)
        #expect(await probe.starts.sorted() == Array(0..<11))
        #expect(await probe.successes.sorted() == [0, 2, 3, 4, 5, 6, 7, 8, 9, 10])
        #expect(await probe.finishes == 1)
    }

    @Test func emptyLibraryStillFinishes() async throws {
        let probe = SyncProbe()
        let controller = probe.controller(count: 0)
        let run = try #require(try controller.beginSync())
        await run.value
        #expect(await probe.starts.isEmpty)
        #expect(await probe.finishes == 1)
        #expect(controller.progress.totalUnitCount == 0)
        #expect(controller.progress.completedUnitCount == 0)
    }

    @Test func nextRunHasFreshProgress() async throws {
        let probe = SyncProbe()
        await probe.release()
        let controller = probe.controller(count: 1)
        for _ in 0..<2 {
            let run = try #require(try controller.beginSync())
            await run.value
            #expect(controller.progress.completedUnitCount == WORKING_SET_ASSET_RETRIEVAL_UNITS)
        }
        #expect(await probe.finishes == 2)
        #expect(await probe.starts == [0, 0])
    }

    @Test func simultaneousRetrievalsDoNotLoseProgress() {
        let controller = PhotoSyncController()
        controller.progress = ConcurrentReadProgress()
        controller.progress.totalUnitCount = 2 * WORKING_SET_ASSET_RETRIEVAL_UNITS
        DispatchQueue.concurrentPerform(iterations: 2) { _ in
            controller.completeWorkingSetAssetRetrieval()
        }
        #expect(controller.progress.completedUnitCount == controller.progress.totalUnitCount)
    }
}

/// Hold the first read until the second worker has read its own snapshot.
/// A serialized implementation can proceed after the bounded wait.
private final class ConcurrentReadProgress: Progress, @unchecked Sendable {
    private let condition = NSCondition()
    private var reads = 0

    override var completedUnitCount: Int64 {
        get {
            let snapshot = super.completedUnitCount
            condition.lock()
            defer { condition.unlock() }
            reads += 1
            condition.broadcast()
            let deadline = Date(timeIntervalSinceNow: 1)
            while reads < 2 && condition.wait(until: deadline) {}
            return snapshot
        }
        set { super.completedUnitCount = newValue }
    }
}
