import SwiftUI

/// Settings content rendered inside the main window (not a separate Settings scene).
struct SettingsPane: View {
    enum Section: String, Hashable, CaseIterable {
        case discover, schedule, connections, sync, data

        var label: String {
            switch self {
            case .discover: return "Discover"
            case .schedule: return "Schedule"
            case .connections: return "Connections"
            case .sync: return "Sync"
            case .data: return "Data"
            }
        }

        var icon: String {
            switch self {
            case .discover: return "sparkles"
            case .schedule: return "clock.arrow.2.circlepath"
            case .connections: return "link"
            case .sync: return "icloud"
            case .data: return "externaldrive"
            }
        }
    }

    @State private var windowState = MainWindowState.shared

    var body: some View {
        TabView(selection: Binding(
            get: { windowState.settingsSection },
            set: { windowState.settingsSection = $0 }
        )) {
            DiscoverView()
                .tabItem { Label(Section.discover.label, systemImage: Section.discover.icon) }
                .tag(Section.discover)
            RotationView()
                .tabItem { Label(Section.schedule.label, systemImage: Section.schedule.icon) }
                .tag(Section.schedule)
            ConnectionsView()
                .tabItem { Label(Section.connections.label, systemImage: Section.connections.icon) }
                .tag(Section.connections)
            SyncView()
                .tabItem { Label(Section.sync.label, systemImage: Section.sync.icon) }
                .tag(Section.sync)
            DataView()
                .tabItem { Label(Section.data.label, systemImage: Section.data.icon) }
                .tag(Section.data)
        }
    }
}
