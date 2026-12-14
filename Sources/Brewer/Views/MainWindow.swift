import SwiftUI
import AppKit

struct MainWindow: View {
    @Environment(BrewerModel.self) private var model
    @Namespace private var logEnd
    @State private var historySearch = ""
    @State private var confirmDeleteAll = false
    @State private var installedKind: PackageReference.Kind = .formula
    @State private var installedSearch = ""
    @State private var directOnly = false
    @State private var selectedInstalledID: String?
    @State private var searchText = ""
    @State private var selectedSearchID: String?
    @State private var uninstallTarget: InstalledPackage?
    @State private var historyOperation: UpgradeHistoryEntry.Operation?
    @State private var searchDebounceTask: Task<Void, Never>?
    @State private var confirmCleanup = false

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
                else if model.selection == "Installed" { installedView }
                else if model.selection == "Search" { searchView }
                else { settingsView }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding()
        }
        .confirmationDialog("Delete all history?", isPresented: $confirmDeleteAll, titleVisibility: .visible) {
            Button("Delete All", role: .destructive) { model.deleteAllHistory() }
        } message: { Text("This permanently deletes every saved upgrade record.") }
        .confirmationDialog(uninstallTitle, isPresented: Binding(get: { uninstallTarget != nil }, set: { if !$0 { uninstallTarget = nil } }), titleVisibility: .visible) {
            Button("Uninstall", role: .destructive) { if let target = uninstallTarget { model.uninstall(target.reference) }; uninstallTarget = nil }
            Button("Cancel", role: .cancel) { uninstallTarget = nil }
        } message: { Text(uninstallMessage) }
        .confirmationDialog("Clean Up Homebrew?", isPresented: $confirmCleanup, titleVisibility: .visible) {
            Button("Clean Up", role: .destructive) { model.cleanUp() }
        } message: { Text("Remove cached downloads and old versions. Estimated space: \(model.cleanupPreview?.formattedSize ?? "unknown").") }
        .onChange(of: model.selection, initial: true) { _, value in if value == "Installed" || value == "Search" { model.loadInstalled() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.refreshLoginItemStatus() }
    }

    private var settingsView: some View {
        Form {
            Section("General") {
                Picker("Check for updates", selection: Binding(get: { model.checkInterval }, set: { model.setCheckInterval($0) })) {
                    Text("30 minutes").tag(TimeInterval(1_800)); Text("1 hour").tag(TimeInterval(3_600))
                    Text("3 hours").tag(TimeInterval(10_800)); Text("6 hours").tag(TimeInterval(21_600))
                    Text("12 hours").tag(TimeInterval(43_200)); Text("24 hours").tag(TimeInterval(86_400))
                }
                LabeledContent("Last checked", value: model.lastChecked?.formatted(date: .abbreviated, time: .shortened) ?? "Never")
                Button("Check Now") { model.refresh() }
            }
            Section("History") {
                Picker("Keep history", selection: Binding(get: { model.historyRetentionDays }, set: { model.setHistoryRetentionDays($0) })) {
                    ForEach([7, 30, 90, 180, 365], id: \.self) { Text("\($0) days").tag($0) }
                }
            }
            Section("Login") {
                Toggle("Launch at login", isOn: Binding(get: { model.loginItemStatus == .enabled }, set: { model.setLaunchAtLogin($0) }))
                if model.loginItemStatus == .requiresApproval {
                    Text("Please allow Brewer in System Settings.").foregroundStyle(.secondary)
                    Button("Open Login Items Settings") { model.openLoginItemSettings() }
                }
                if let loginItemError = model.loginItemError { Text(loginItemError).foregroundStyle(.red) }
            }
            Section("Maintenance") {
                HStack {
                    Button(model.cleanupChecking ? "Checking…" : "Check") { model.checkCleanup() }.disabled(model.cleanupChecking)
                    Button("Clean Up…") { confirmCleanup = true }
                        .disabled(model.cleanupPreview?.itemCount == 0 || model.busyPackageIDs.contains("formula:Homebrew"))
                }
                if let preview = model.cleanupPreview {
                    if preview.itemCount == 0 { Text("Nothing to clean up").foregroundStyle(.secondary) }
                    else { Text("\(preview.itemCount) items · \(preview.formattedSize ?? "size unavailable")") }
                }
                if let failure = model.failures["formula:Homebrew"] { PackageOperationFailureView(failure: failure.failure).id(failure.historyEntryID) }
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: 620, alignment: .leading)
        .onAppear { model.refreshLoginItemStatus() }
    }

    private var uninstallTitle: String { "Uninstall \(uninstallTarget?.reference.name ?? "package")?" }
    private var uninstallMessage: String {
        guard let target = uninstallTarget else { return "This removes the package from Homebrew." }
        return target.dependents.isEmpty ? "This removes the package from Homebrew." : "Other installed formulae depend on this package: \(target.dependents.joined(separator: ", ")). Homebrew may refuse the operation."
    }

    private var installedView: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Kind", selection: $installedKind) { Text("Formulae").tag(PackageReference.Kind.formula); Text("Casks").tag(PackageReference.Kind.cask) }.pickerStyle(.segmented)
                TextField("Filter name or description", text: $installedSearch).textFieldStyle(.roundedBorder)
                Toggle("Directly installed only", isOn: $directOnly)
                List(selection: $selectedInstalledID) {
                    ForEach(filteredInstalled) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack { Text(item.reference.name).fontWeight(.medium); if item.pinned { Text("Pinned").foregroundStyle(.orange) }; if item.outdated { Text("Outdated").foregroundStyle(.red) }; if !item.installedOnRequest { Text("Dependency").foregroundStyle(.secondary) } }
                            Text("\(item.version) · \(item.description)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }.tag(item.id)
                    }
                }
            }.frame(width: 300).frame(maxHeight: .infinity, alignment: .top).padding(.trailing, 12)
            Divider()
            if let item = filteredInstalled.first(where: { $0.id == selectedInstalledID }) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                    Text(item.reference.name).font(.title3.bold())
                    Text(item.description).foregroundStyle(.secondary)
                    if let url = URL(string: item.homepage), !item.homepage.isEmpty { Link(item.homepage, destination: url) }
                    Text("Version: \(item.version)"); Text("Tap: \(item.tap.isEmpty ? "—" : item.tap)")
                    Text("Dependencies: \(item.dependencies.isEmpty ? "—" : item.dependencies.joined(separator: ", "))")
                    Text("Required by: \(item.dependents.isEmpty ? "—" : item.dependents.joined(separator: ", "))")
                    if let failure = model.failures[item.id] { PackageOperationFailureView(failure: failure.failure).id(failure.historyEntryID) }
                    HStack { Button("Uninstall", role: .destructive) { uninstallTarget = item }; if item.reference.kind == .formula { Button(item.pinned ? "Unpin" : "Pin") { model.setPinned(item, pinned: !item.pinned) } } }
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else { ContentUnavailableView("Select a package", systemImage: "shippingbox").frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var filteredInstalled: [InstalledPackage] {
        model.installedPackages.filter { item in
            item.reference.kind == installedKind && (!directOnly || item.installedOnRequest) &&
            (installedSearch.isEmpty || item.reference.name.localizedCaseInsensitiveContains(installedSearch) || item.description.localizedCaseInsensitiveContains(installedSearch))
        }
    }

    private var searchView: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                TextField("Search Homebrew packages", text: $searchText).textFieldStyle(.roundedBorder)
                    .onSubmit {
                        searchDebounceTask?.cancel()
                        searchDebounceTask = nil
                        selectedSearchID = nil
                        model.searchPackages(searchText)
                    }
                    .onChange(of: searchText) { _, value in
                        searchDebounceTask?.cancel()
                        selectedSearchID = nil
                        searchDebounceTask = Task { @MainActor in
                            do { try await Task.sleep(for: .milliseconds(550)) } catch { return }
                            guard searchText == value else { return }
                            model.searchPackages(value)
                            searchDebounceTask = nil
                        }
                    }
                List(model.searchResults, selection: $selectedSearchID) { result in
                    HStack { Text(result.reference.name); Text(result.reference.kind.rawValue.capitalized).font(.caption).foregroundStyle(.secondary); if model.installedPackages.contains(where: { $0.id == result.id }) { Text("Installed").font(.caption).foregroundStyle(.green) } }.tag(result.id)
                }
                .onChange(of: selectedSearchID) { _, value in
                    if let result = model.searchResults.first(where: { $0.id == value }) { model.selectSearchResult(result.reference) }
                }
            }.frame(width: 280).frame(maxHeight: .infinity, alignment: .top).padding(.trailing, 12)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                Text(selectedSearch?.name ?? "Select a result").font(.title3.bold())
                Text(selectedSearch?.kind.rawValue.capitalized ?? "")
                if let detail = model.searchDetail, detail.reference == selectedSearch {
                    Text(detail.description).foregroundStyle(.secondary)
                    Text("Version: \(detail.version)")
                    if let url = URL(string: detail.homepage), !detail.homepage.isEmpty { Link(detail.homepage, destination: url) }
                    Text("Dependencies: \(detail.dependencies.joined(separator: ", "))")
                }
                if let selectedSearch, let failure = model.failures[selectedSearch.id] { PackageOperationFailureView(failure: failure.failure).id(failure.historyEntryID) }
                if let selectedSearch, model.installedPackages.contains(where: { $0.id == selectedSearch.id }) {
                    Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else if let selectedSearch { Button("Install") { model.install(selectedSearch) } }
                Spacer()
            }.padding().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var selectedSearch: PackageReference? { model.searchResults.first(where: { $0.id == selectedSearchID })?.reference }

    private var historyView: some View {
        HStack(spacing: 0) {
            VStack(spacing: 8) {
                HStack {
                    TextField("Filter packages", text: $historySearch).textFieldStyle(.roundedBorder)
                    Picker("Operation", selection: $historyOperation) {
                        Text("All operations").tag(Optional<UpgradeHistoryEntry.Operation>.none)
                        ForEach([UpgradeHistoryEntry.Operation.upgrade, .install, .uninstall, .pin, .unpin, .cleanup], id: \.rawValue) { operation in Text(operation.rawValue.capitalized).tag(Optional(operation)) }
                    }.frame(width: 150)
                    Button("Delete All", role: .destructive) { confirmDeleteAll = true }
                        .disabled(model.history.isEmpty)
                }
                List(selection: Binding(get: { model.selectedHistoryID }, set: { model.selectedHistoryID = $0 })) {
                    ForEach(filteredHistory) { entry in
                        HStack(alignment: .top, spacing: 9) {
                            Image(systemName: resultSymbol(entry.result)).foregroundStyle(resultColor(entry.result))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.packageName).fontWeight(.medium)
                                Text(entry.operation.rawValue.capitalized).font(.caption).foregroundStyle(.secondary)
                                Text("\(entry.oldVersion ?? "—") → \(entry.newVersion ?? "—")").font(.caption).foregroundStyle(.secondary)
                                Text(entry.startedAt, format: .dateTime.month().day().hour().minute()).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        .tag(entry.id)
                        .contextMenu { Button("Delete", role: .destructive) { model.deleteHistory(entry) } }
                    }
                }
            }
            .frame(width: 260).frame(maxHeight: .infinity, alignment: .top).padding(.trailing, 12)
            Divider()
            if let entry = model.history.first(where: { $0.id == model.selectedHistoryID }) {
                HistoryDetailView(entry: entry) { model.deleteHistory(entry) }
                    .id(entry.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ContentUnavailableView("Select a history entry", systemImage: "clock.arrow.circlepath")
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var filteredHistory: [UpgradeHistoryEntry] {
        model.history.filter { (historySearch.isEmpty || $0.packageName.localizedCaseInsensitiveContains(historySearch)) && (historyOperation == nil || $0.operation == historyOperation) }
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

private struct PackageOperationFailureView: View {
    let failure: BrewFailure
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(failure.errorDescription ?? "Operation failed").fontWeight(.semibold).foregroundStyle(.red)
            if failure.suggestsTerminal { Text("Run this command in Terminal.").fontWeight(.medium) }
            if !failure.stderr.isEmpty { Text(failure.stderr).font(.system(.caption, design: .monospaced)).textSelection(.enabled).lineLimit(6) }
            Button(copied ? "Copied" : "Copy command") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(failure.command, forType: .string)
                copied = true
            }
        }
        .padding(8)
        .background(.red.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 6))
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
                metadataRow("Operation", entry.operation.rawValue.capitalized)
                metadataRow("Version", "\(entry.oldVersion ?? "—") → \(entry.newVersion ?? "—")")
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
