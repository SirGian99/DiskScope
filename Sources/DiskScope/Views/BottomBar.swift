import SwiftUI

struct BottomBar: View {
    @EnvironmentObject var coordinator: ScanCoordinator
    @Binding var selection: [Int32]
    @State private var confirmTrash = false
    @State private var trashError: String?
    @State private var didCopy = false

    private var tip: Int32? { selection.last }

    private var tipRow: NodeRow? {
        tip.flatMap { coordinator.row($0) }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            diskSummary
                .frame(width: 200, alignment: .leading)

            Spacer(minLength: 8)

            if let tip, let row = tipRow {
                VStack(spacing: 1) {
                    Text(row.name)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    Text((row.calculating ? "≥ " : "") + ByteFormat.string(row.size))
                        .font(.system(size: 14, weight: .semibold).monospacedDigit())
                        .help(row.calculating ? "Still calculating" : "")
                    Text(coordinator.path(of: tip))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 380)
                }
            } else {
                Text("No selection")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                Button {
                    copyPath()
                } label: {
                    Label(didCopy ? "Copied" : "Copy Path",
                          systemImage: didCopy ? "checkmark" : "doc.on.doc")
                }
                .disabled(tip == nil)
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .help("Copy the full path to the clipboard")

                Button {
                    if let tip {
                        FileActions.reveal(URL(fileURLWithPath: coordinator.path(of: tip)))
                    }
                } label: {
                    Label("Reveal", systemImage: "magnifyingglass")
                }
                .disabled(tip == nil)

                Button(role: .destructive) {
                    confirmTrash = true
                } label: {
                    Label("Move to Trash", systemImage: "trash")
                }
                .disabled(tip == nil)
                .keyboardShortcut(.delete, modifiers: .command)
            }
            .frame(width: 340, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .confirmationDialog(trashPrompt, isPresented: $confirmTrash, titleVisibility: .visible) {
            Button("Move to Trash", role: .destructive) { performTrash() }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Couldn’t move to Trash",
               isPresented: Binding(get: { trashError != nil },
                                    set: { if !$0 { trashError = nil } })) {
            Button("OK") { trashError = nil }
        } message: {
            Text(trashError ?? "")
        }
    }

    @ViewBuilder private var diskSummary: some View {
        if coordinator.capacityBytes > 0 {
            let used = max(0, coordinator.capacityBytes - coordinator.freeBytes)
            VStack(alignment: .leading, spacing: 4) {
                Text("\(ByteFormat.string(used)) used • \(ByteFormat.string(coordinator.freeBytes)) free")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                CapacityBar(used: used, total: coordinator.capacityBytes)
                    .frame(height: 6)
            }
        }
    }

    private func copyPath() {
        guard let tip else { return }
        FileActions.copyPath(URL(fileURLWithPath: coordinator.path(of: tip)))
        didCopy = true
        Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            didCopy = false
        }
    }

    private var trashPrompt: String {
        guard let row = tipRow else { return "" }
        return "Move “\(row.name)” (\(ByteFormat.string(row.size))) to the Trash?"
    }

    private func performTrash() {
        guard let id = tip else { return }
        let url = URL(fileURLWithPath: coordinator.path(of: id))
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try FileActions.moveToTrash(url)
                DispatchQueue.main.async {
                    coordinator.removeFromTree(id)
                    if !selection.isEmpty { selection.removeLast() }
                }
            } catch {
                DispatchQueue.main.async { trashError = error.localizedDescription }
            }
        }
    }
}

private struct CapacityBar: View {
    let used: Int64
    let total: Int64

    var body: some View {
        GeometryReader { geo in
            let fraction = total > 0 ? min(1, Double(used) / Double(total)) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.12))
                Capsule()
                    .fill(LinearGradient(
                        colors: [Theme.barColor, Theme.barColor.opacity(0.7)],
                        startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(2, geo.size.width * fraction))
            }
        }
    }
}
