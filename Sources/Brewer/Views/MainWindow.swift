import SwiftUI
import AppKit

struct MainWindow: View {
    @Environment(BrewerModel.self) private var model
    @Namespace private var logEnd
    @State private var historySearch = ""
    @State private var confirmDeleteAll = false

    var body: some View {
        NavigationSplitView {
            List(["Activity", "History", "Installed", "Search", "Settings"], id: \.self,
                 selection: Binding(get: { model.selection }, set: { model.selection = $0 ?? "Activity" })) {
                Text($0)
            }
            .navigationTitle("Brewer")
        } detail: {
            VStack(alignment: .leading, spacing: 12) {
                Text(model.selection).font(.title2.bold())
                if model.selection == "Activity" { activityLog }
                else if model.selection == "History" { historyView }
                else { ContentUnavailableView("Coming in a later milestone", systemImage: "hourglass") }
            }
            .padding()
        }
        .confirmationDialog("Delete all history?", isPresented: $confirmDeleteAll, titleVisibility: .visible) {
            Button("Delete All", role: .destructive) { model.deleteAllHistory() }
        } message: { Text("This permanently deletes every saved upgrade record.") }
    }

    private var historyView: some View {
        HSplitView {
            VStack(spacing: 8) {
                HStack {
                    TextField("Filter packages", text: $historySearch).textFieldStyle(.roundedBorder)
                    Button("Delete All", role: .destructive) { confirmDeleteAll = true }
                        .disabled(model.history.isEmpty)
                }
                List(selection: Binding(get: { model.selectedHistoryID }, set: { model.selectedHistoryID = $0 })) {
                    ForEach(filteredHistory) { entry in
                        HStack(alignment: .top, spacing: 9) {
                            Image(systemName: resultSymbol(entry.result)).foregroundStyle(resultColor(entry.result))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.packageName).fontWeight(.medium)
                                Text("\(entry.oldVersion) → \(entry.newVersion ?? "—")").font(.caption).foregroundStyle(.secondary)
                                Text(entry.startedAt, format: .dateTime.month().day().hour().minute()).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        .tag(entry.id)
                        .contextMenu { Button("Delete", role: .destructive) { model.deleteHistory(entry) } }
                    }
                }
            }
            .frame(minWidth: 180, idealWidth: 240)
            if let entry = model.history.first(where: { $0.id == model.selectedHistoryID }) {
                HistoryDetailView(entry: entry) { model.deleteHistory(entry) }
                    .id(entry.id)
                    .frame(minWidth: 260)
            } else {
                ContentUnavailableView("Select a history entry", systemImage: "clock.arrow.circlepath")
                    .frame(minWidth: 260)
            }
        }
    }

    private var filteredHistory: [UpgradeHistoryEntry] {
        guard !historySearch.isEmpty else { return model.history }
        return model.history.filter { $0.packageName.localizedCaseInsensitiveContains(historySearch) }
    }

    private func resultSymbol(_ result: UpgradeHistoryEntry.Result) -> String {
        switch result { case .succeeded: "checkmark.circle.fill"; case .failed: "xmark.circle.fill"; case .cancelled: "minus.circle.fill" }
    }

    private func resultColor(_ result: UpgradeHistoryEntry.Result) -> Color {
        switch result { case .succeeded: .green; case .failed: .red; case .cancelled: .secondary }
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

private struct HistoryDetailView: View {
    let entry: UpgradeHistoryEntry
    let delete: () -> Void
    @State private var copiedCommand = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(entry.packageName).font(.title3.bold())
                Spacer()
                Button("Delete", role: .destructive, action: delete)
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                metadataRow("Result", entry.result.rawValue.capitalized)
                metadataRow("Kind", entry.kind.rawValue.capitalized)
                metadataRow("Version", "\(entry.oldVersion) → \(entry.newVersion ?? "—")")
                metadataRow("Started", entry.startedAt.formatted(date: .abbreviated, time: .standard))
                metadataRow("Finished", entry.endedAt.formatted(date: .abbreviated, time: .standard))
                metadataRow("Exit code", entry.exitCode.map(String.init) ?? "—")
            }
            HStack {
                Text(entry.command).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                Spacer()
                Button(copiedCommand ? "Copied" : "Copy command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(entry.command, forType: .string)
                    copiedCommand = true
                }
            }
            Text("Output").font(.headline)
            ScrollView { Text(entry.output).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(8) }
                .background(.quaternary).clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .padding(10)
    }

    private func metadataRow(_ title: String, _ value: String) -> some View {
        GridRow { Text(title).foregroundStyle(.secondary); Text(value) }
    }
}
