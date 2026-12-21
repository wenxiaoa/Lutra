import SwiftUI
import Foundation

// Direct propertyWrapper alias to SwiftUI.State<Value>, avoiding the Xcode-only SwiftUIMacros plugin
// when building with macOS Command Line Tools.
typealias ViewState<Value> = SwiftUI.State<Value>

extension Notification.Name {
    static let embyOpenSearch = Notification.Name("com.local.embytv.openSearch")
    static let embyNavigateBack = Notification.Name("com.local.embytv.navigateBack")
}
