import SwiftUI

struct MainWindow: View {
    @Environment(BrewerModel.self) private var model
    @Namespace private var logEnd

    var body: some View {
        NavigationSplitView {
            List(["Activity", "Installed", "Search", "Settings"], id: \.self,
                 selection: Binding(get: { model.selection }, set: { model.selection = $0 ?? "Activity" })) {
                Text($0)
            }
            .navigationTitle("Brewer")
        } detail: {
            VStack(alignment: .leading, spacing: 12) {
                Text(model.selection).font(.title2.bold())
                if model.selection == "Activity" { activityLog }
                else { ContentUnavailableView("Coming in a later milestone", systemImage: "hourglass") }
            }
            .padding()
        }
    }

    private var activityLog: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(model.log)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id(logEnd)
            }
            .onChange(of: model.log) { _, _ in proxy.scrollTo(logEnd, anchor: .bottom) }
        }
    }
}
