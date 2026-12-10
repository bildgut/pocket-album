import SwiftUI

private struct DeferredContextMenuContent<MenuContent: View>: View {
    let builder: () -> MenuContent
    var body: some View { builder() }
}

extension View {
    func deferredContextMenu<MenuContent: View>(
        @ViewBuilder menuItems: @escaping () -> MenuContent
    ) -> some View {
        self.contextMenu { DeferredContextMenuContent(builder: menuItems) }
    }
}
