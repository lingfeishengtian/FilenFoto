import CoreData
import CryptoKit
import Foundation
import Photos
import Testing
import os

@testable import FilenFoto

private enum TransferFailure: Error, Equatable { case interrupted, timeout }

/// One-shot countdown. A timeout releases every waiter, including cancelled callers.
private final class Countdown: @unchecked Sendable {
    private struct State {
        var remaining: Int
        var waiters: [CheckedContinuation<Bool, Never>] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    init(_ count: Int = 1) {
        state = OSAllocatedUnfairLock(initialState: State(remaining: count))
    }

    func arrive() {
        let ready = state.withLock { state -> [CheckedContinuation<Bool, Never>] in
            guard state.remaining > 0 else { return [] }
            state.remaining -= 1
            guard state.remaining == 0 else { return [] }
            defer { state.waiters.removeAll() }
            return state.waiters
        }
        ready.forEach { $0.resume(returning: true) }
    }

    func wait() async throws {
        let completed = await withCheckedContinuation { continuation in
            let remaining = state.withLock { state in
                if state.remaining > 0 { state.waiters.append(continuation) }
                return state.remaining
            }
            if remaining <= 0 {
                continuation.resume(returning: remaining == 0)
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self else { return }
                let expired = self.state.withLock { state -> [CheckedContinuation<Bool, Never>] in
                    guard state.remaining > 0 else { return [] }
                    state.remaining = -1
                    defer { state.waiters.removeAll() }
                    return state.waiters
                }
                expired.forEach { $0.resume(returning: false) }
            }
        }
        if !completed { throw TransferFailure.timeout }
    }
}

private actor Transfers {
    static let contents = Data("complete resource".utf8)
    nonisolated let requests: Countdown
    nonisolated let started: Countdown
    nonisolated let release = Countdown()
    private(set) var downloads = 0
    private(set) var cached: [Data] = []
    private let partial: Bool
    private let failFirst: Bool

    init(callers: Int = 1, simultaneous: Int = 1, partial: Bool = false, failFirst: Bool = false) {
        requests = Countdown(callers)
        started = Countdown(simultaneous)
        self.partial = partial
        self.failFirst = failFirst
    }

    nonisolated var io: WorkingSetIO {
        WorkingSetIO(
            requestStarted: requests.arrive,
            cacheOut: { _, _ in false },
            insert: { _, url in await self.record(try Data(contentsOf: url)) },
            download: { resource, folder, _ in
                let url = resource.fileURL(in: folder)
                try await self.write(to: url)
            },
            cancel: { _ in }
        )
    }

    private func record(_ data: Data) { cached.append(data) }

    private func write(to url: URL) async throws {
        downloads += 1
        let first = downloads == 1
        if partial { try Self.contents.prefix(4).write(to: url) }
        started.arrive()
        try await release.wait()
        if first && failFirst { throw TransferFailure.interrupted }
        try Self.contents.write(to: url, options: .atomic)
    }
}

// Let a request reach its first suspension point after its signal fires.
private func reachedSuspension(_ working: isolated WorkingSetFotoAsset) {}

// The signal and the write request both run on the working set actor. The test
// can reach that actor again only after the request has entered the write gate.
private func requestWrite(
    on working: isolated WorkingSetFotoAsset,
    requested: Countdown,
    operation: @Sendable @escaping (URL) async throws -> Void
) async throws {
    requested.arrive()
    try await working.withCoordinatedWrite(operation)
}

@MainActor
@Suite(.serialized)
struct FFWorkingSetConcurrencyTests {
    private func withAsset(_ transfers: Transfers, body: (WorkingSetFotoAsset, URL) async throws -> Void) async throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let context = store.manager.mainContext
        let asset = FotoAsset(context: context)
        asset.uuid = UUID()
        asset.dateCreated = .now
        asset.dateModified = .now
        let photoID = UUID()
        for type in [PHAssetResourceType.photo, .video] {
            let resource = RemoteResource(context: context)
            resource.uuid = type == .photo ? photoID : UUID()
            resource.filenUuid = UUID()
            resource.assetResourceType = type
            resource.parentAsset = asset
        }
        try context.save()
        let working = WorkingSetFotoAsset(asset: typedID(asset), manager: store.manager,
            directory: store.directory, io: transfers.io)
        let path = working.workingSetRootFolder.appending(path: photoID.uuidString)
        try await body(working, path)
    }

    @Test(arguments: [2, 50])
    func concurrentRequestsShareOneTransfer(callers: Int) async throws {
        let transfers = Transfers(callers: callers)
        try await withAsset(transfers) { working, expected in
            let tasks = (0..<callers).map { _ in Task { try await working.resource(for: .photo) } }
            try await transfers.started.wait()
            try await transfers.requests.wait()
            await reachedSuspension(working)
            transfers.release.arrive()
            for task in tasks {
                let url = try await task.value
                #expect(url == expected)
                let digest = try FileManager.getSHA256(forFile: url)
                #expect(digest == SHA256.hash(data: Transfers.contents))
            }
            #expect(await transfers.downloads == 1)
        }
    }

    @Test func partialBytesStayPrivate() async throws {
        let transfers = Transfers(callers: 2, partial: true)
        try await withAsset(transfers) { working, path in
            let first = Task { try await working.resource(for: .photo) }
            try await transfers.started.wait()
            #expect(!FileManager.default.fileExists(atPath: path.path))
            let second = Task { try Data(contentsOf: await working.resource(for: .photo)) }
            try await transfers.requests.wait()
            await reachedSuspension(working)
            transfers.release.arrive()
            _ = try await first.value
            #expect(try await second.value == Transfers.contents)
            let cached = await transfers.cached
            #expect(cached.allSatisfy { $0 == Transfers.contents })
        }
    }

    @Test func failedTransferLeavesNothingReusable() async throws {
        let transfers = Transfers(partial: true, failFirst: true)
        transfers.release.arrive()
        try await withAsset(transfers) { working, path in
            do {
                _ = try await working.resource(for: .photo)
                Issue.record("Expected simulated interruption")
            } catch TransferFailure.interrupted {}
            #expect(!FileManager.default.fileExists(atPath: path.path))
            #expect(await transfers.cached.isEmpty)
            let retry = try await working.resource(for: .photo)
            #expect(try Data(contentsOf: retry) == Transfers.contents)
            #expect(await transfers.downloads == 2)
        }
    }

    @Test(arguments: [false, true])
    func galleryCancellation(cancelBoth: Bool) async throws {
        let transfers = Transfers(callers: 2)
        try await withAsset(transfers) { working, path in
            let gallery = Task { try await working.resource(for: .photo, cancellable: true) }
            try await transfers.started.wait()
            let thumbnail = Task { try await working.resource(for: .photo, cancellable: cancelBoth) }
            try await transfers.requests.wait()
            await reachedSuspension(working)
            gallery.cancel()
            if cancelBoth { thumbnail.cancel() }
            transfers.release.arrive()
            let first = await gallery.result
            let second = await thumbnail.result
            #expect(throws: CancellationError.self) { try first.get() }
            if cancelBoth {
                #expect(throws: CancellationError.self) { try second.get() }
                #expect(!FileManager.default.fileExists(atPath: path.path))
                #expect(await transfers.cached.isEmpty)
            } else {
                #expect(try Data(contentsOf: second.get()) == Transfers.contents)
            }
            #expect(await transfers.downloads == 1)
        }
    }

    @Test(arguments: [false, true])
    func coordinatedWriteDrainsAndReleasesTransfers(writeFails: Bool) async throws {
        let transfers = Transfers(callers: 2)
        try await withAsset(transfers) { working, path in
            let writeRequested = Countdown()
            let duplicateRequested = Countdown()
            let writeEntered = Countdown()
            let releaseWrite = Countdown()
            defer {
                transfers.release.arrive()
                releaseWrite.arrive()
            }

            let previousRead = Task { try await working.resource(for: .photo) }
            try await transfers.started.wait()
            let write = Task {
                try await requestWrite(on: working, requested: writeRequested) { directory in
                    writeEntered.arrive()
                    #expect(directory.path == path.deletingLastPathComponent().path)
                    #expect(try Data(contentsOf: path) == Transfers.contents)
                    try await releaseWrite.wait()
                    if writeFails { throw TransferFailure.interrupted }
                }
            }
            try await writeRequested.wait()
            await reachedSuspension(working)

            let duplicate = Task {
                try await requestWrite(on: working, requested: duplicateRequested) { _ in
                    Issue.record("Expected the concurrent write to share the active result")
                }
            }
            let waitingRead = Task { try await working.resource(for: .video) }
            try await duplicateRequested.wait()
            try await transfers.requests.wait()
            await reachedSuspension(working)
            #expect(await transfers.downloads == 1)

            transfers.release.arrive()
            try await writeEntered.wait()
            #expect(try await previousRead.value == path)
            #expect(await transfers.downloads == 1)
            releaseWrite.arrive()

            for task in [write, duplicate] {
                let result = await task.result
                if writeFails {
                    #expect(throws: TransferFailure.interrupted) { try result.get() }
                } else {
                    try result.get()
                }
            }
            let video = try await waitingRead.value
            #expect(try Data(contentsOf: video) == Transfers.contents)
            #expect(await transfers.downloads == 2)

            let nextWrite = Countdown()
            try await working.withCoordinatedWrite { _ in nextWrite.arrive() }
            try await nextWrite.wait()
        }
    }

    @Test func retiringInstanceCannotDeleteReplacementFiles() throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let context = store.manager.mainContext
        let asset = FotoAsset(context: context)
        asset.uuid = UUID()
        asset.dateCreated = .now
        asset.dateModified = .now
        let resource = RemoteResource(context: context)
        resource.parentAsset = asset
        resource.uuid = UUID()
        resource.assetResourceType = .photo
        try context.save()

        let id = typedID(asset)
        let transfers = Transfers()
        var replacement: WorkingSetFotoAsset?
        var oldIO = transfers.io
        // The last strong reference is gone, so a new caller can create another
        // instance for this ID while the old one is cleaning up its files.
        oldIO.willRetire = {
            let next = WorkingSetFotoAsset(asset: id, manager: store.manager,
                directory: store.directory, io: transfers.io)
            replacement = next
            try FileManager.default.createDirectory(at: next.workingSetRootFolder, withIntermediateDirectories: true)
            try Transfers.contents.write(to: next.workingSetRootFolder.appending(path: "replacement"))
        }
        var original: WorkingSetFotoAsset? = WorkingSetFotoAsset(asset: id, manager: store.manager,
            directory: store.directory, io: oldIO)
        weak var retiring = original
        original = nil
        #expect(retiring == nil)
        let next = try #require(replacement)
        let url = next.workingSetRootFolder.appending(path: "replacement")
        #expect(try Data(contentsOf: url) == Transfers.contents)
    }

    @Test func independentResourcesCanOverlap() async throws {
        let transfers = Transfers(callers: 2, simultaneous: 2)
        try await withAsset(transfers) { working, _ in
            async let photo = working.resource(for: .photo)
            async let video = working.resource(for: .video)
            try await transfers.started.wait()
            transfers.release.arrive()
            let urls = try await [photo, video]
            #expect(urls[0] != urls[1])
            for url in urls { #expect(try Data(contentsOf: url) == Transfers.contents) }
            #expect(await transfers.downloads == 2)
        }
    }
}
