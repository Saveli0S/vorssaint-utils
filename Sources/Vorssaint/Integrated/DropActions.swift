// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import ImageIO
import PDFKit
import Quartz
import SwiftUI
import UniformTypeIdentifiers
import Vision

enum DropRecipe: String, CaseIterable, Identifiable {
    case compressPDF = "Compress PDF", resizeImage = "Resize Image", copyText = "Copy Text"
    var id: Self { self }

    func supportsFileType(_ url: URL) -> Bool {
        guard url.isFileURL,
              let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: self == .compressPDF ? .pdf : .image)
    }

    enum Result {
        case file(Data, String)
        case text(String)
    }

    func run(_ url: URL) throws -> Result {
        guard supportsFileType(url), (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else { throw RadioError("Choose a supported file on the shelf.") }
        let name = url.deletingPathExtension().lastPathComponent
        switch self {
        case .compressPDF:
            let filterURL = URL(fileURLWithPath: "/System/Library/Filters/Reduce File Size.qfilter")
            guard let pdf = PDFDocument(url: url), !pdf.isLocked,
                  let filter = QuartzFilter(url: filterURL),
                  let data = pdf.dataRepresentation(options: ["QuartzFilter": filter]),
                  !data.isEmpty
            else { throw RadioError("Could not compress this PDF.") }
            let original = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
            guard data.count < original else { throw RadioError("The PDF is already smaller than the compressed result.") }
            return .file(data, name + " - compressed.pdf")
        case .resizeImage:
            let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                           kCGImageSourceCreateThumbnailWithTransform: true,
                           kCGImageSourceThumbnailMaxPixelSize: 1600] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options),
                  let storage = CFDataCreateMutable(nil, 0),
                  let destination = CGImageDestinationCreateWithData(storage, UTType.png.identifier as CFString, 1, nil)
            else { throw RadioError("Could not read this image.") }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw RadioError("Could not write the resized image.") }
            return .file(storage as Data, name + " - resized.png")
        case .copyText:
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            try VNImageRequestHandler(url: url).perform([request])
            let text = request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n") ?? ""
            guard !text.isEmpty else { throw RadioError("No text found in this image.") }
            return .text(text)
        }
    }
}

enum DropShortcut {
    static func names() async throws -> [String] {
        let output = try await cli(["list"], output: true)
        return output.split(whereSeparator: \.isNewline).map(String.init)
    }

    static func run(_ name: String, input: URL) async throws -> DropRecipe.Result {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let output = dir.appending(path: "Result")
        _ = try await cli(["run", "--input-path", input.path, "--output-path", output.path, "--", name])
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard files.count == 1, let file = files.first else {
            throw RadioError("This Shortcut needs to return one file. Its other actions may already have run.")
        }
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? 0) <= 100_000_000 else {
            throw RadioError("This Shortcut must return a file under 100 MB.")
        }
        let data = try Data(contentsOf: file)
        var filename = file.lastPathComponent
        if file.pathExtension.isEmpty {
            filename = input.deletingPathExtension().lastPathComponent + " - Shortcut"
            if let suffix = outputExtension(data) { filename += "." + suffix }
        }
        return .file(data, filename)
    }

    private static func outputExtension(_ data: Data) -> String? {
        if data.starts(with: "%PDF-".utf8) { return "pdf" }
        if let image = CGImageSourceCreateWithData(data as CFData, nil),
           let identifier = CGImageSourceGetType(image),
           let suffix = UTType(identifier as String)?.preferredFilenameExtension { return suffix }
        if !data.contains(0), String(data: data, encoding: .utf8) != nil { return "txt" }
        return nil
    }

    private static func cli(_ arguments: [String], output: Bool = false) async throws -> String {
        try await Task.detached {
            let process = Process()
            let pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
            process.arguments = arguments
            process.standardOutput = output ? pipe : FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            try process.run()
            let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 120, execute: deadline)
            defer { deadline.cancel() }
            let data = output ? pipe.fileHandleForReading.readDataToEndOfFile() : Data()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw RadioError("Shortcuts could not complete the action. Check its permissions and output in Shortcuts.")
            }
            return String(decoding: data, as: UTF8.self)
        }.value
    }
}

@MainActor final class DropActions: ObservableObject {
    static let shared = DropActions()
    @Published private(set) var working = false
    @Published private(set) var listing = false
    @Published private(set) var shortcuts: [String] = []
    @Published private(set) var status = ""
    @Published private(set) var failed = false
    @AppStorage("notchDropShortcut") var preferredShortcut = ""

    func loadShortcuts() async {
        guard !listing else { return }
        listing = true
        defer { listing = false }
        do { shortcuts = try await DropShortcut.names() }
        catch { status = error.localizedDescription; failed = true }
    }

    func run(_ action: DropRecipe, on url: URL) async {
        await perform {
            try await Task.detached { try action.run(url) }.value
        }
    }

    func runShortcut(on url: URL) async {
        let name = preferredShortcut
        guard !name.isEmpty, url.isFileURL else { return }
        await perform { try await DropShortcut.run(name, input: url) }
    }

    private func perform(_ action: () async throws -> DropRecipe.Result) async {
        guard !working else { return }
        working = true
        failed = false
        status = ""
        defer { working = false }
        do {
            switch try await action() {
            case .file(let data, let name):
                guard ShelfService.shared.shelveGeneratedFile(data, named: name) != nil else {
                    throw RadioError("Could not add the result to the shelf. Check its space and settings.")
                }
                status = "Result added to the shelf."
            case .text(let text):
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                guard pasteboard.setString(text, forType: .string) else {
                    throw RadioError("Could not copy the recognized text.")
                }
                status = "Text copied."
            }
        } catch { status = error.localizedDescription; failed = true }
    }
}

struct DropActionsMenu: View {
    @ObservedObject var actions = DropActions.shared
    let input: URL?
    let resolveInput: (@escaping (URL) -> Void) -> Void

    var body: some View {
        Menu {
            if let input {
                ForEach(DropRecipe.allCases.filter { $0.supportsFileType(input) }) { recipe in
                    Button(recipe.rawValue) {
                        resolveInput { url in Task { await actions.run(recipe, on: url) } }
                    }
                }
                if !actions.preferredShortcut.isEmpty {
                    Button("Run " + actions.preferredShortcut) {
                        resolveInput { url in Task { await actions.runShortcut(on: url) } }
                    }
                }
            } else {
                Text("Select one file.")
            }
            Divider()
            Menu("Choose Apple Shortcut") {
                Button("Load Shortcuts") { Task { await actions.loadShortcuts() } }.disabled(actions.listing)
                if !actions.shortcuts.isEmpty {
                    Picker("Apple Shortcut", selection: $actions.preferredShortcut) {
                        Text("None").tag("")
                        ForEach(actions.shortcuts, id: \.self) { name in Text(name).tag(name) }
                    }.labelsHidden()
                }
            }
        } label: {
            Image(systemName: "bolt.badge.clock").frame(width: 24, height: 24)
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
         .disabled(actions.working).help("Drop Actions").accessibilityLabel("Drop Actions")
    }
}
