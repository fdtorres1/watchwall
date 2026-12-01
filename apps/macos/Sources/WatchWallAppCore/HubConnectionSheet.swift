import SwiftUI

struct HubConnectionSheet: View {
    let model: WatchWallAppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            SettingsView(model: model, onConnected: { dismiss() })
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(minWidth: 580, minHeight: 520)
    }
}
