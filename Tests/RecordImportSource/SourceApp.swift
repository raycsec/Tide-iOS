import SwiftUI

// Simulator-only test fixture, not a product dependency. The acceptance
// script places synthetic backups in THIS app's Files-exposed Documents.
@main struct TideImportSourceApp: App {
    var body: some Scene { WindowGroup { Text("Tide Import Source") } }
}
