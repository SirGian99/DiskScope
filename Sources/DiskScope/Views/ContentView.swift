import SwiftUI

struct ContentView: View {
    @EnvironmentObject var coordinator: ScanCoordinator
    @State private var selection: [Int32] = []

    var body: some View {
        VStack(spacing: 0) {
            ScanBar(selection: $selection)
            Divider()

            Group {
                if let rootID = coordinator.rootID {
                    MillerColumnsView(rootID: rootID, selection: $selection)
                } else {
                    EmptyStateView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            BottomBar(selection: $selection)
        }
        .frame(minWidth: 860, minHeight: 520)
        .background(Theme.windowBackground)
        .preferredColorScheme(.dark)
        .navigationTitle(title)
        .onChange(of: coordinator.scanTarget) { _, _ in selection = [] }
        .onChange(of: selection) { _, newValue in
            if let tip = newValue.last, coordinator.isDirectory(tip) {
                coordinator.revalidateOnNavigate(tip)
            }
        }
    }

    private var title: String {
        let rootName = coordinator.rootID.flatMap { coordinator.row($0)?.name } ?? "DiskScope"
        guard coordinator.rootID != nil, coordinator.capacityBytes > 0 else {
            return rootName
        }
        let used = max(0, coordinator.capacityBytes - coordinator.freeBytes)
        return "\(rootName) — \(ByteFormat.string(used)) used of \(ByteFormat.string(coordinator.capacityBytes))"
    }
}
