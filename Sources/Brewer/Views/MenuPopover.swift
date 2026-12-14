import AppKit
import SwiftUI

struct MenuPopover: View {
    @Environment(BrewerModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var selectedFailure: PackageFailure?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Text(model.lastChecked.map { "Checked \($0, style: .relative) ago" } ?? "Not checked yet")
                .font(.caption)
                .foregroundStyle(.secondary)
            Divider()
            packageList
            operationList
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 410, height: 500)
        .popover(item: $selectedFailure) { failure in
            FailureDetailsView(failure: failure.failure) {
                model.openHistory(entryID: failure.historyEntryID)
                selectedFailure = nil
                openWindow(id: "main")
                NSApp.activate()
            }
                .id(failure.id)
        }
    }

    private var header: some View {
        HStack {
            Text("Brewer").font(.headline)
            Spacer()
            Button("Refresh", systemImage: "arrow.clockwise") { model.refresh() }
                .labelStyle(.iconOnly)
        }
    }

    @ViewBuilder private var packageList: some View {
        if model.packages.isEmpty {
            ContentUnavailableView("You're up to date", systemImage: "checkmark.circle")
                .frame(maxHeight: .infinity)
        } else {
            ScrollView {
                ForEach(model.packages) { package in packageRow(package) }
            }
            .frame(maxHeight: .infinity)
        }
    }

    @ViewBuilder private func packageRow(_ package: OutdatedPackage) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(package.name).fontWeight(.medium)
                    if package.kind == .cask { badge("Cask", color: .secondary) }
                    if package.pinned { badge("Pinned", color: .orange) }
                }
                Text("\(package.installedVersions.joined(separator: ", ")) → \(package.currentVersion)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let failure = model.failures[package.id] {
                Button { selectedFailure = failure } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                }
                .buttonStyle(.plain)
                .help("Show failure details")
            }
            if !package.pinned {
                if let queued = model.waiting.first(where: { $0.package?.id == package.id }) {
                    HStack(spacing: 4) {
                        Text("Waiting").font(.caption).foregroundStyle(.secondary)
                        Button("Cancel") { model.cancel(queued.id) }.buttonStyle(.borderless)
                    }
                } else if let running = model.running, running.package?.id == package.id {
                    Button("Cancel") { model.cancel(running.id) }
                } else {
                    Button("Upgrade") { model.upgrade(package) }
                }
            }
        }
        .padding(.vertical, 5)
        Divider()
    }

    private func badge(_ title: String, color: Color) -> some View {
        Text(title).font(.caption2).foregroundStyle(color)
    }

    @ViewBuilder private var operationList: some View {
        if let running = model.running {
            HStack {
                ProgressView().controlSize(.small)
                Text(running.title).lineLimit(1)
                Spacer()
                Button("Cancel") { model.cancel(running.id) }
            }
            .font(.caption)
            .contentShape(Rectangle())
            .onTapGesture {
                model.selection = "Activity"
                openWindow(id: "main")
                NSApp.activate()
            }
        }
        // One summary line instead of a row per queued item, so a long queue can't push the
        // package list and footer out of the fixed-height popover. Queued packages still show
        // "Waiting / Cancel" in their own rows above.
        if !model.waiting.isEmpty {
            HStack {
                Text("Queued: \(model.waiting.count)").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel All", role: .destructive) { model.cancelAll() }.font(.caption)
            }
        }
    }

    private var footer: some View {
        HStack {
            Button("Upgrade All") { model.upgradeAll() }
                .disabled(!model.packages.contains { !$0.pinned && !model.busyPackageIDs.contains($0.id) })
            Spacer()
            Button("Open Window") {
                openWindow(id: "main")
                NSApp.activate()
            }
            Menu("More") {
                Button("Settings…") {
                    model.selection = "Settings"
                    openWindow(id: "main")
                    NSApp.activate()
                }
                Button("Clean Up…") {
                    model.selection = "Settings"
                    openWindow(id: "main")
                    NSApp.activate()
                }
                Button("Quit Brewer") { NSApplication.shared.terminate(nil) }
            }
        }
    }
}

private struct FailureDetailsView: View {
    let failure: BrewFailure
    let openHistory: () -> Void
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(failure.errorDescription ?? "Upgrade failed").font(.headline)
            if failure.suggestsTerminal {
                Text("Terminalで実行してください。")
                    .fontWeight(.semibold)
            }
            if !failure.stderr.isEmpty {
                ScrollView { Text(failure.stderr).frame(maxWidth: .infinity, alignment: .leading) }
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxHeight: 180)
            }
            HStack {
                Text(failure.command).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                Spacer()
                Button(copied ? "Copied" : "Copy command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(failure.command, forType: .string)
                    copied = true
                }
            }
            Button("Open History") { openHistory() }
        }
        .padding()
        .frame(width: 390)
    }
}
