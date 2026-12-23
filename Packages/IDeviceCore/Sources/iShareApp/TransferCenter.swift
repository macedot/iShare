import SwiftUI
import FileChannel
import TransferEngine

/// App-side adapter: maps the engine's snapshot stream into observable state
/// (ADR-7: no ObservableObject inside the engine module).
@MainActor
final class TransferCenter: ObservableObject {
    @Published private(set) var transfers: [Transfer] = []
    /// A conflict awaiting a decision, presented as an alert.
    @Published var pendingConflict: TransferConflict?
    @Published private(set) var engineRef: TransferEngine?
    private weak var store: DeviceStore?
    // The UIConflictResponder parks/resumes this on the main actor.
    var pendingContinuation: CheckedContinuation<ConflictResolution, Never>?
    private var task: Task<Void, Never>?

    func attach(store: DeviceStore) {
        guard engineRef == nil else { return }
        self.store = store
        let created = TransferEngine { [weak store] root in
            guard let store else { throw DeviceFileError.deviceDisconnected }
            guard let channel = try await store.channel(for: root) else {
                throw DeviceFileError.deviceDisconnected
            }
            return channel
        }
        engineRef = created
        task = Task { [weak self] in
            for await board in created.updates() {
                self?.transfers = board
            }
        }
    }

    var engine: TransferEngine {
        guard let engineRef else {
            fatalError("TransferCenter.attach(store:) must run before transfers")
        }
        return engineRef
    }

    func respond(_ resolution: ConflictResolution) {
        pendingConflict = nil
        pendingContinuation?.resume(returning: resolution)
        pendingContinuation = nil
    }
}

/// Popover listing live and recent transfers with per-batch cancel.
struct TransferListPopover: View {
    @ObservedObject var transfers: TransferCenter

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Transfers")
                .font(.headline)
                .padding([.horizontal, .top], 10)
            let live = transfers.transfers.filter(\.isActive)
            let recent = transfers.transfers.filter { !$0.isActive }.prefix(5)
            if live.isEmpty && recent.isEmpty {
                Text("No transfers")
                    .foregroundStyle(.secondary)
                    .padding(10)
            }
            ForEach(live + recent) { transfer in
                TransferRow(transfer: transfer) {
                    transfers.engine.cancel(transfer.id)
                }
            }
            Spacer(minLength: 4)
        }
        .frame(width: 320, height: min(360, CGFloat(80 + 42 * max(1, transfers.transfers.count))))
        .padding(.bottom, 8)
    }
}

struct TransferRow: View {
    let transfer: Transfer
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(transfer.phase == .failed ? Color.red : Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(transfer.label).font(.callout).lineLimit(1)
                HStack(spacing: 6) {
                    if let fraction = transfer.percent {
                        ProgressView(value: fraction).frame(width: 110)
                        Text("\(Int(fraction * 100))%")
                            .font(.caption.monospacedDigit())
                    }
                    if transfer.bytesPerSecond > 0 {
                        Text(String(format: "%.1f MB/s", transfer.bytesPerSecond / 1_000_000))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if transfer.phase == .finished {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                    if case .failed = transfer.phase {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
            }
            Spacer()
            if transfer.isActive {
                Button("Stop") { onCancel() }
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 10)
    }

    private var icon: String {
        switch transfer.kind {
        case .download: return "arrow.down.circle"
        case .upload: return "arrow.up.circle"
        case .copy: return "doc.on.doc"
        case .move: return "arrow.right.circle"
        case .delete: return "trash"
        case .rename: return "character.cursor.ibeam"
        case .createFolder: return "folder.badge.plus"
        }
    }
}

/// Bridges the engine's ConflictResponder protocol to TransferCenter's alert.
final class UIConflictResponder: ConflictResponder, @unchecked Sendable {
    private weak var center: TransferCenter?

    init(center: TransferCenter) { self.center = center }

    func resolve(_ conflict: TransferConflict) async -> ConflictResolution {
        await withCheckedContinuation { continuation in
            Task { @MainActor in
                guard let center = self.center else {
                    continuation.resume(returning: .keepBoth)
                    return
                }
                center.pendingContinuation = continuation
                center.pendingConflict = conflict
            }
        }
    }
}
