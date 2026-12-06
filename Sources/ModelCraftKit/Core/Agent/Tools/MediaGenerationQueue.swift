import Foundation

/// Image jobs in one batch can share admission. Videos and model switches stay exclusive.
@MainActor
enum MediaGenerationQueue {
    enum Slot { case primary, secondary }

    struct Reservation {
        let id: UUID
        let start: AsyncStream<Slot>

        func wait() async throws -> Slot {
            for await slot in start {
                await ModelEvolution.shared.yieldToForeground()
                try Task.checkCancellation()
                return slot
            }
            throw CancellationError()
        }
    }

    private struct Entry {
        let id: UUID
        let imageBatch: UUID?
        let start: AsyncStream<Slot>.Continuation
        var slot: Slot?
        var readyForSibling = false
    }

    private static var entries: [Entry] = []
    private static var loadedModel: String?
    private static var secondaryEvaluator: StableDiffusionEvaluator?
    static var hasWork: Bool { !entries.isEmpty }

    static func reserve(imageBatch: UUID? = nil) -> Reservation {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: Slot.self)
        entries.append(Entry(id: id, imageBatch: imageBatch, start: continuation))
        admitNext()
        return Reservation(id: id, start: stream)
    }

    private static func admitNext() {
        guard let index = entries.firstIndex(where: { $0.slot == nil }) else { return }
        let slot: Slot
        if index == 0 {
            slot = .primary
        } else {
            guard index == 1, let batch = entries[index].imageBatch,
                  batch == entries[0].imageBatch, entries[0].readyForSibling else { return }
            slot = entries[0].slot == .primary ? .secondary : .primary
        }
        entries[index].slot = slot
        entries[index].start.yield(slot)
    }

    // The first render has selected the image model and resolved its download.
    static func imageModelAvailable(_ reservation: Reservation) {
        guard let index = entries.firstIndex(where: { $0.id == reservation.id }),
              !entries[index].readyForSibling else { return }
        entries[index].readyForSibling = true
        admitNext()
    }

    static func release(_ reservation: Reservation) {
        guard let index = entries.firstIndex(where: { $0.id == reservation.id }) else { return }
        let finished = entries.remove(at: index)
        finished.start.finish()
        if finished.slot != nil, finished.imageBatch != entries.first?.imageBatch {
            secondaryEvaluator = nil
        }
        admitNext()
    }

    static func imageEvaluator(for slot: Slot) -> StableDiffusionEvaluator {
        guard slot == .secondary else { return .shared }
        if let secondaryEvaluator { return secondaryEvaluator }
        let evaluator = StableDiffusionEvaluator()
        secondaryEvaluator = evaluator
        return evaluator
    }

    static func selectModel(_ model: String) async throws {
        try Task.checkCancellation()
        if loadedModel != model {
            switch loadedModel {
            case ImageTool.modelID: await StableDiffusionEvaluator.shared.evict()
            case let id?: await VideoTool.evict(modelID: id)
            case nil: break
            }
            loadedModel = model
        }
        try Task.checkCancellation()
    }

    static func run<Output>(model: String, operation: () async throws -> Output) async throws -> Output {
        let reservation = reserve()
        defer { release(reservation) }
        _ = try await reservation.wait()
        try await selectModel(model)
        return try await operation()
    }
}
