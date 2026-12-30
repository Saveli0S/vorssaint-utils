// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit

enum AgentBuildInbox {
    static let updated = Notification.Name("local.notchdesk.app.agentBuildUpdated")
    private static var directory: URL {
        URL.applicationSupportDirectory
            .appending(path: "Notch Desk", directoryHint: .isDirectory)
            .appending(path: "Build Watch", directoryHint: .isDirectory)
    }

    struct Report: Codable, Equatable {
        let title: String
        let date: Date
        var timing: BuildWatchTiming? = nil
        var failure: JenkinsFailure? = nil

        mutating func inheritTiming(from previous: Report?) {
            if timing == nil { timing = previous?.timing }
            if timing == nil, title == "Running" {
                timing = BuildWatchTiming(startedAt: date, estimated: true)
            }
            if isFinal, let prior = timing, prior.duration == nil {
                timing = BuildWatchTiming(startedAt: prior.startedAt,
                                          duration: max(0, date.timeIntervalSince(prior.startedAt)),
                                          estimated: true)
            }
        }

        var isFinal: Bool { title != "Queued" && title != "Running" }
    }

    struct Entry: Codable {
        let url: String
        var report: Report?
        var receivedAt: Date? = nil
        var personalJenkinsRun: Bool? = nil
    }

    private static var inbox: URL { directory.appending(path: "Inbox", directoryHint: .isDirectory) }

    struct Pending {
        let file: URL
        let entry: Entry
        let target: BuildTarget
    }

    static func pending() -> [Pending] {
        let legacy = directory.appending(path: "agent-run", directoryHint: .notDirectory)
        let files = (try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)) ?? []
        return ([legacy] + files.filter { $0.pathExtension == "json" }).compactMap { file in
            guard let data = try? Data(contentsOf: file) else { return nil }
            var entry = (try? JSONDecoder().decode(Entry.self, from: data))
                ?? Entry(url: String(decoding: data, as: UTF8.self), report: nil)
            guard let run = exactRun(entry.url) else { return nil }
            if entry.receivedAt == nil { entry.receivedAt = entry.report?.date ?? .distantPast }
            return Pending(file: file, entry: entry, target: run)
        }.sorted { ($0.entry.receivedAt ?? .distantPast) < ($1.entry.receivedAt ?? .distantPast) }
    }

    static func acknowledge(_ pending: [Pending]) {
        for event in pending { try? FileManager.default.removeItem(at: event.file) }
    }

    static func displayStatus(_ status: String) -> String? {
        switch status {
        case "QUEUED", "STILL_QUEUED": return "Queued"
        case "RUNNING", "STILL_RUNNING": return "Running"
        case "SUCCESS": return "Passed"
        case "FAILED", "FAILURE": return "Failed"
        case "ABORTED": return "Aborted"
        case "CANCELED", "CANCELLED": return "Cancelled"
        case "UNSTABLE": return "Unstable"
        case "NOT_BUILT": return "Not built"
        default: return nil
        }
    }

    static func exactRun(_ url: String) -> BuildTarget? {
        guard let run = BuildTarget(input: url), !run.tracksMine,
              run.provider == .jenkins || run.isGitLabJob else { return nil }
        return run
    }

    private struct FailureInput: Decodable {
        let console: String
        let branch: String?
        let commit: String?
    }

    static func runAndExit(_ input: [String], reporting: Bool) -> Never {
        let readsFailure = reporting && input.last == "--failure-from-stdin"
        let arguments = readsFailure ? Array(input.dropLast()) : input
        let status = arguments.dropFirst().first.flatMap(displayStatus)
        let start = arguments.count >= 3 ? Int64(arguments[2]) : nil
        let duration = arguments.count == 4 ? Int64(arguments[3]) : nil
        let timing = BuildWatchTiming(timestamp: start, duration: duration)
        let validTiming = (arguments.count < 3 || timing != nil) && (arguments.count < 4 || (duration ?? -1) >= 0)
        guard (reporting ? (2...4).contains(arguments.count) : arguments.count == 1),
              let run = exactRun(arguments[0]), (!reporting || status != nil), validTiming,
              !readsFailure || (run.provider == .jenkins && status.map { ["Failed", "Unstable"].contains($0) } == true) else {
            let usage = reporting
                ? "--report-build <HTTPS run URL> <CI status> [startUnixMs [durationMs]] [--failure-from-stdin]"
                : "--watch-build <HTTPS run URL>"
            fputs("Usage: " + usage + "\n", stderr)
            exit(2)
        }
        do {
            var failure: JenkinsFailure?
            if readsFailure {
                let limit = 4 * 1024 * 1024
                let data = FileHandle.standardInput.readData(ofLength: limit + 1)
                guard data.count <= limit, let payload = try? JSONDecoder().decode(FailureInput.self, from: data) else {
                    throw RadioError("Expected up to 4 MiB of JSON on stdin with console, branch and commit fields.")
                }
                failure = JenkinsFailure.analyze(payload.console, run: run.url, branch: payload.branch,
                                                 commit: payload.commit, truncated: false)
            }
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let report = status.map { Report(title: $0, date: .now, timing: timing, failure: failure) }
            let entry = Entry(url: run.url.absoluteString, report: report, receivedAt: .now)
            let file = inbox.appending(path: UUID().uuidString + ".json")
            try JSONEncoder().encode(entry).write(to: file, options: .atomic)
            DistributedNotificationCenter.default().postNotificationName(updated, object: nil, userInfo: nil,
                                                                          deliverImmediately: true)
            if let identifier = Bundle.main.bundleIdentifier,
               NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty {
                let launcher = Process()
                launcher.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                launcher.arguments = ["-g", Bundle.main.bundleURL.path]
                try launcher.run()
                launcher.waitUntilExit()
                guard launcher.terminationStatus == 0 else { throw RadioError("The run was saved, but Notch Desk could not open.") }
            }
            print(reporting ? "Reported status to Notch Desk." : "Tracking this run in Notch Desk.")
            exit(0)
        } catch {
            fputs(error.localizedDescription + "\n", stderr)
            exit(1)
        }
    }
}
