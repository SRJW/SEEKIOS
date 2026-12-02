import SwiftUI

/// Presents app-wide toast alerts requested via `AppRouter`.
struct RouterPresenters: ViewModifier {
    let active: Bool
    @EnvironmentObject private var router: AppRouter

    func body(content: Content) -> some View {
        content
            .alert(
                router.message ?? "",
                isPresented: Binding(
                    get: { active && router.message != nil },
                    set: { if !$0 { router.message = nil } }
                )
            ) {
                Button("OK", role: .cancel) {}
            }
    }
}
