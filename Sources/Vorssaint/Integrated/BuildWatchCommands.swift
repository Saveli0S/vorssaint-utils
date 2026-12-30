// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import SwiftUI

struct BuildWatchCommand: Codable, Identifiable, Equatable {
    var id = UUID()
    var name = ""
    var script = ""

    var isValid: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

struct BuildWatchCommandRun {
    enum Status: Equatable {
        case running
        case finished(Int32)
        case unavailable(String)
    }

    let command: BuildWatchCommand
    var status: Status
    var output = ""

    var label: String {
        switch status {
        case .running: return "Running"
        case .finished(0): return "Finished"
        case .finished(let code): return "Exit code \(code)"
        case .unavailable(let reason): return reason
        }
    }
}

struct BuildWatchCommandOutput {
    private struct Progress: Decodable {
        let event: String
        let status: String
        let url: String
    }

    private var output = Data()
    private var pendingLine = Data()
    private var ignoringLine = false
    private let limit = 16 * 1024

    var text: String { String(decoding: output, as: UTF8.self) }

    mutating func append(_ chunk: Data) -> [BuildTarget] {
        output.append(chunk)
        if output.count > limit { output = Data(output.suffix(limit)) }

        var targets: [BuildTarget] = []
        var rest = chunk[...]
        while let newline = rest.firstIndex(of: 10) {
            if !ignoringLine, pendingLine.count + rest.distance(from: rest.startIndex, to: newline) <= limit {
                pendingLine.append(contentsOf: rest[..<newline])
                if let target = progressTarget() { targets.append(target) }
            }
            pendingLine.removeAll(keepingCapacity: true)
            ignoringLine = false
            rest = rest[rest.index(after: newline)...]
        }
        if pendingLine.count + rest.count > limit { ignoringLine = true }
        if !ignoringLine { pendingLine.append(contentsOf: rest) }
        return targets
    }

    func progressTarget() -> BuildTarget? {
        guard !ignoringLine,
              let event = try? JSONDecoder().decode(Progress.self, from: pendingLine),
              event.event == "progress", AgentBuildInbox.displayStatus(event.status) != nil
        else { return nil }
        return AgentBuildInbox.exactRun(event.url)
    }
}

struct BuildWatchCommandsView: View {
    @ObservedObject var model: BuildWatchModel
    let project: BuildWatchProject
    let revealEditor: () -> Void
    @State private var isEditing = false
    @State private var draft = BuildWatchCommand()
    @State private var showOutput = false

    private var workingFolder: Binding<String> {
        Binding(get: { project.commandFolder ?? "" }, set: { model.setCommandFolder($0, projectID: project.id) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                TextField("Working folder", text: workingFolder)
                    .textFieldStyle(.roundedBorder).accessibilityLabel("Working folder")
                Button("Choose Folder…") { chooseFolder() }.controlSize(.small)
            }
            ForEach(project.commands ?? []) { command in
                commandRow(command)
            }
            if isEditing {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("Command name", text: $draft.name).textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Command name")
                    TextField("Shell command", text: $draft.script, axis: .vertical)
                        .font(.system(.caption, design: .monospaced))
                        .textFieldStyle(.roundedBorder).lineLimit(2...6)
                        .accessibilityLabel("Shell command")
                    HStack {
                        Button("Save command") {
                            model.saveCommand(draft, projectID: project.id)
                            isEditing = false
                        }.buttonStyle(.borderedProminent).disabled(!draft.isValid)
                        Button("Cancel") { isEditing = false }
                    }.controlSize(.small)
                }.padding(8).background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                 .id("buildWatchCommandEditor")
            } else {
                Button("Add command", systemImage: "plus") { beginEditing(BuildWatchCommand()) }
                    .controlSize(.small)
            }
            if let run = model.commandRuns[project.id] {
                HStack {
                    if run.status == .running { ProgressView().controlSize(.small) }
                    Text(run.command.name + " · " + run.label).font(.caption)
                        .foregroundStyle(.secondary).textSelection(.enabled)
                }
                if !run.output.isEmpty {
                    DisclosureGroup("Output", isExpanded: $showOutput) {
                        Text(run.output).font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
            }
        }.padding(.vertical, 3)
    }

    private func commandRow(_ command: BuildWatchCommand) -> some View {
        HStack(spacing: 8) {
            Label(command.name, systemImage: "terminal").font(.caption.weight(.medium)).lineLimit(1)
                .help(command.name)
            Spacer()
            Button("Run") {
                showOutput = false
                model.runCommand(command, projectID: project.id)
            }.accessibilityLabel("Run " + command.name)
             .disabled(model.commandRuns[project.id]?.status == .running)
            Button("Edit", systemImage: "pencil") { beginEditing(command) }
                .labelStyle(.iconOnly).accessibilityLabel("Edit " + command.name)
            Button("Delete", systemImage: "trash") {
                model.deleteCommand(command.id, projectID: project.id)
                if draft.id == command.id { isEditing = false }
            }.labelStyle(.iconOnly).accessibilityLabel("Delete " + command.name)
        }.controlSize(.small).padding(7).background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
    }

    private func beginEditing(_ command: BuildWatchCommand) {
        draft = command
        isEditing = true
        revealEditor()
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            model.setCommandFolder(url.path, projectID: project.id)
        }
    }
}
