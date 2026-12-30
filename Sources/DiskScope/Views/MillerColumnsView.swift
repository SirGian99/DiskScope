import SwiftUI

struct MillerColumnsView: View {
    @EnvironmentObject var coordinator: ScanCoordinator
    let rootID: Int32
    @Binding var selection: [Int32]

    private var columns: [(parent: Int32, depth: Int)] {
        var result: [(Int32, Int)] = [(rootID, 0)]
        for (i, id) in selection.enumerated() {
            if coordinator.isDirectory(id) { result.append((id, i + 1)) } else { break }
        }
        return result.map { (parent: $0.0, depth: $0.1) }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: true) {
                HStack(spacing: 0) {
                    ForEach(Array(columns.enumerated()), id: \.offset) { index, column in
                        ColumnView(parent: column.parent, depth: column.depth, selection: $selection)
                            .id(index)
                        if index < columns.count - 1 {
                            Divider()
                        }
                    }
                }
            }
            .onChange(of: columns.count) { _, count in
                withAnimation(.easeOut(duration: 0.15)) {
                    proxy.scrollTo(count - 1, anchor: .trailing)
                }
            }
        }
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.upArrow) { moveSelection(by: -1); return .handled }
        .onKeyPress(.downArrow) { moveSelection(by: 1); return .handled }
        .onKeyPress(.rightArrow) { descend(); return .handled }
        .onKeyPress(.leftArrow) { ascend(); return .handled }
    }

    // MARK: - Keyboard navigation

    private func moveSelection(by delta: Int) {
        let depth = max(0, selection.count - 1)
        let parent: Int32
        if let last = selection.last {
            parent = coordinator.parent(of: last) ?? rootID
        } else {
            parent = rootID
        }
        let siblings = coordinator.sortedChildren(of: parent)
        guard !siblings.isEmpty else { return }

        let currentIndex = selection.isEmpty
            ? (delta > 0 ? -1 : 0)
            : (siblings.firstIndex(where: { $0.id == selection.last }) ?? 0)
        let newIndex = min(max(currentIndex + delta, 0), siblings.count - 1)
        selection = Array(selection.prefix(depth)) + [siblings[newIndex].id]
    }

    private func descend() {
        guard let tip = selection.last else { moveSelection(by: 1); return }
        guard coordinator.isDirectory(tip), let first = coordinator.sortedChildren(of: tip).first else { return }
        selection.append(first.id)
    }

    private func ascend() {
        if !selection.isEmpty { selection.removeLast() }
    }
}
