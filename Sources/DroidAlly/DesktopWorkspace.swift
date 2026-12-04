import AppKit

enum DesktopWorkspaceSection: String, CaseIterable {
    case phoneScreen, apps, sessions, handoff, notifications, devices, deviceSettings, diagnostics, delivery
    static let shortcutOrder: [Self] = [.apps, .sessions, .handoff, .notifications, .devices, .phoneScreen]
    static let primary: [Self] = [.phoneScreen, .apps, .sessions, .handoff, .notifications, .devices]
    var title: String {
        switch self {
        case .phoneScreen: return "Phone Screen"
        case .apps: return "Apps"
        case .sessions: return "Sessions"
        case .handoff: return "Handoff"
        case .notifications: return "Notifications"
        case .devices: return "Devices"
        case .deviceSettings: return "Device Settings"
        case .diagnostics: return "Diagnostics"
        case .delivery: return "Release Information"
        }
    }
    var symbol: String {
        switch self {
        case .phoneScreen: return "iphone.gen3"
        case .apps: return "square.grid.2x2"
        case .sessions: return "macwindow.on.rectangle"
        case .handoff: return "arrow.left.arrow.right"
        case .notifications: return "bell"
        case .devices: return "iphone"
        case .deviceSettings: return "slider.horizontal.3"
        case .diagnostics: return "stethoscope"
        case .delivery: return "info.circle"
        }
    }
    var companionPage: CompanionPage? {
        switch self {
        case .phoneScreen: return nil
        case .apps: return .apps
        case .sessions: return .sessions
        case .handoff: return .handoff
        case .notifications: return .notifications
        case .devices: return .connection
        case .deviceSettings: return .performance
        case .diagnostics: return .diagnostics
        case .delivery: return .delivery
        }
    }
}
