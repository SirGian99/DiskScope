import SwiftUI

struct ColumnView: View {
    @EnvironmentObject var coordinator: ScanCoordinator
    let parent: Int32
    let depth: Int
    @Binding var selection: [Int32]

    var body: some View {
        let nodes = coordinator.sortedChildren(of: parent)
        let maxSize = nodes.first?.size ?? 0
        let parentRow = coordinator.row(parent)

        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(nodes) { node in
                        RowView(
                            node: node,
                            fraction: fraction(of: node, max: maxSize),
                            isSelected: depth < selection.count && selection[depth] == node.id,
                            isTip: selection.last == node.id
                        )
                        .id(node.id)
                        .contentShape(Rectangle())
                        .onTapGesture { select(node) }
                        .contextMenu {
                            Button("Copy Path") {
                                FileActions.copyPath(URL(fileURLWithPath: coordinator.path(of: node.id)))
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .onChange(of: selection) { _, _ in
                guard depth < selection.count else { return }
                withAnimation(.easeOut(duration: 0.12)) {
                    proxy.scrollTo(selection[depth], anchor: .center)
                }
            }
            .overlay(alignment: .center) {
                if nodes.isEmpty {
                    let inaccessible = parentRow?.inaccessible ?? false
                    let listed = parentRow?.listed ?? true
                    let scanned = parentRow?.scanned ?? true
                    Text(inaccessible ? "No access" : (!listed ? "Loading…" : (scanned ? "Empty" : "Scanning…")))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 250)
        .background(Theme.columnBackground)
    }

    private func fraction(of node: NodeRow, max: Int64) -> Double {
        guard max > 0, node.size > 0 else { return 0 }
        return log(Double(node.size) + 1) / log(Double(max) + 1)
    }

    private func select(_ node: NodeRow) {
        selection = Array(selection.prefix(depth)) + [node.id]
    }
}
