import Foundation
@preconcurrency import FilemanRust

extension LiveFilemanCore {
    public func reviewTransfer(_ request: FileRequest) async throws -> ReviewedTransfer {
        guard [.copy, .move].contains(request.operation), let destination = request.destination else {
            throw CoreError.protocolError("Expected a transfer destination")
        }
        do {
            let review = try await FilemanRust.reviewTransfer(
                sourceDeviceId: request.deviceID, targetDeviceId: request.targetDeviceID,
                paths: request.paths, destination: destination, moving: request.operation == .move)
            return ReviewedTransfer(review, core: self)
        } catch { throw translated(error) }
    }
}

// UniFFI serializes commit with a mutex and exposes immutable conflict details.
public final class ReviewedTransfer: @unchecked Sendable {
    private let raw: FilemanRust.TransferReview
    private let core: LiveFilemanCore
    public let conflicts: [String]
    public let canReplace: Bool

    fileprivate init(_ review: FilemanRust.TransferReview, core: LiveFilemanCore) {
        raw = review
        self.core = core
        conflicts = review.conflicts()
        canReplace = review.canReplace()
    }

    public func commit(_ strategy: ConflictStrategy, returningPartialMoves: Bool = false) async throws -> FileResult {
        let choice: FilemanRust.ConflictStrategy = switch strategy {
        case .skip: .skip
        case .rename: .rename
        case .overwrite: .overwrite
        }
        do {
            let id = try await raw.commit(choice: choice)
            return try await core.completedTask(id, returningPartialMoves: returningPartialMoves)
        } catch { throw translated(error) }
    }
}
