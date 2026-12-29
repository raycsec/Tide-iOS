import SwiftUI

/// Route state owns visibility. A cancelled swipe, a nested page or a refresh
/// must not reset a global flag. Keep the top tabs/sidebar in wide iPad windows.
private struct TabRootVisibility:ViewModifier {
    @Environment(\.horizontalSizeClass) private var width
    let isRoot:Bool
    func body(content:Content)->some View {
        let usesSidebar=UIDevice.current.userInterfaceIdiom == .pad && width == .regular
        content.toolbarVisibility(usesSidebar ? .automatic : isRoot ? .visible:.hidden,for:.tabBar)
    }
}
extension View {
    func tabRoot(_ isRoot:Bool)->some View {modifier(TabRootVisibility(isRoot:isRoot))}
}

enum SettingsPage:Hashable {
    case guide,storage,records,permissions,youtube,about,license,logs,logDetail(UUID)
    @MainActor @ViewBuilder var destination:some View {
        switch self {
        case .guide: AutomationGuide()
        case .logs: DiagnosticLogView()
        case .logDetail(let id): DiagnosticDetailView(id:id)
        case .storage: StorageView()
        case .records: RecordBackupView()
        case .permissions: PermissionsView()
        case .youtube: YouTubeAccountView()
        case .about: AboutView()
        case .license: LicenseView()
        }
    }
}
