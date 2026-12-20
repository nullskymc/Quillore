import SwiftUI

#if os(iOS)
@main
public struct QuilloreMobileApp: App {
    public init() {}

    public var body: some Scene {
        WindowGroup {
            LibraryView()
        }
    }
}
#endif
