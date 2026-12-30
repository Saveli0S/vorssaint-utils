// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation

struct BuildWatchScope: Codable, Equatable {
    let url: URL
    let provider: BuildTarget.Provider

    init(_ target: BuildTarget, inferFolder: Bool) {
        provider = target.provider
        var parts = URLComponents(url: target.url, resolvingAgainstBaseURL: false)!
        parts.host = parts.host?.lowercased()
        if parts.port == 443 { parts.port = nil }
        if target.provider == .gitLab {
            parts.path = "/" + target.gitLabProject
        } else {
            var path = parts.percentEncodedPath.split(separator: "/").map(String.init)
            if let firstJob = path.firstIndex(of: "job"), firstJob >= 2, path[firstJob - 2] == "view" {
                path.removeSubrange((firstJob - 2)..<firstJob)
            }
            if !target.tracksMine { path.removeLast() }
            if inferFolder, let firstJob = path.firstIndex(of: "job"), path.count - firstJob > 2 { path.removeLast(2) }
            parts.percentEncodedPath = "/" + path.joined(separator: "/")
        }
        url = parts.url!
    }

    var name: String { url.lastPathComponent }

    func contains(_ target: BuildTarget) -> Bool {
        guard target.provider == provider, BuildWatchAPI.sameOrigin(target.url, as: url) != nil else { return false }
        let path = Self(target, inferFolder: false).url
        if url == path { return true }
        guard provider == .jenkins,
              let prefix = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              let candidate = URLComponents(url: path, resolvingAgainstBaseURL: false)?.percentEncodedPath
        else { return false }
        return candidate.hasPrefix(prefix + "/job/")
    }
}

struct BuildWatchProject: Codable, Identifiable {
    let id: UUID
    var name: String
    var scope: BuildWatchScope
    var pinnedURL: String?
    var runs: [AgentBuildInbox.Entry] = []
    var activeRunURL: String?
    var commandFolder: String?
    var commands: [BuildWatchCommand]?
    var personalWatch: JenkinsPersonalWatch?

    var activeRun: AgentBuildInbox.Entry? { runs.first { $0.url == activeRunURL } }
    var target: BuildTarget? { (activeRunURL ?? pinnedURL).flatMap(BuildTarget.init(input:)) }
}

struct BuildWatchProjects: Codable {
    var projects: [BuildWatchProject] = []
    var selected: UUID?
    private var removedRuns: Set<String>?
    private var dismissedJenkinsRuns: Set<String>?

    var current: BuildWatchProject? { projects.first { $0.id == selected } }

    func isJenkinsRunDismissed(_ run: URL) -> Bool {
        dismissedJenkinsRuns?.contains(Self.runKey(run)) == true
    }

    mutating func dismissJenkinsRun(_ run: URL) {
        var dismissed = dismissedJenkinsRuns ?? []
        dismissed.insert(Self.runKey(run))
        dismissedJenkinsRuns = dismissed
    }

    private static func runKey(_ run: URL) -> String {
        guard var components = URLComponents(url: run, resolvingAgainstBaseURL: false) else { return run.absoluteString }
        components.host = components.host?.lowercased()
        if components.port == 443 { components.port = nil }
        if components.percentEncodedPath.hasSuffix("/") { components.percentEncodedPath.removeLast() }
        return components.string ?? run.absoluteString
    }

    mutating func add(name: String, scope: BuildWatchScope) -> UUID {
        if let index = projects.firstIndex(where: { $0.scope == scope }) {
            projects[index].name = name
            return projects[index].id
        }
        let project = BuildWatchProject(id: UUID(), name: name, scope: scope)
        projects.append(project)
        return project.id
    }

    mutating func remove(_ id: UUID) {
        if let project = projects.first(where: { $0.id == id }), !project.runs.isEmpty {
            var ignored = removedRuns ?? []
            ignored.formUnion(project.runs.map(\.url))
            removedRuns = ignored
        }
        projects.removeAll { $0.id == id }
        if selected == id { selected = projects.first?.id }
    }

    mutating func pin(_ target: BuildTarget) {
        let index = index(for: target)
        projects[index].pinnedURL = target.url.absoluteString
        projects[index].activeRunURL = nil
        selected = projects[index].id
    }

    @discardableResult
    mutating func trackCommandRun(_ target: BuildTarget, projectID: UUID) -> Bool {
        guard let index = projects.firstIndex(where: { $0.id == projectID && $0.scope.contains(target) }) else { return false }
        let url = target.url.absoluteString
        if !projects[index].runs.contains(where: { $0.url == url }) {
            projects[index].runs.insert(.init(url: url, report: nil, receivedAt: .now), at: 0)
            projects[index].runs = Array(projects[index].runs.prefix(12))
        }
        projects[index].pinnedURL = url
        projects[index].activeRunURL = nil
        return true
    }

    mutating func recordPersonalRuns(_ runs: [JenkinsPersonalRuns.Run], projectID: UUID) -> URL? {
        guard let index = projects.firstIndex(where: { $0.id == projectID }),
              var watch = projects[index].personalWatch, watch.enabled else { return nil }
        var project = projects[index]
        var known = Set(project.runs.compactMap { URL(string: $0.url).map(Self.runKey) })
        if let pinned = project.pinnedURL.flatMap(URL.init(string:)) { known.insert(Self.runKey(pinned)) }
        let lastSeen = watch.lastSeen
        let discovered = runs.sorted { $0.time > $1.time }.filter { run in
            let source = run.source.absoluteString
            guard run.number > (lastSeen[source] ?? 0), watch.watches(run.target),
                  project.scope.contains(run.target) else { return false }
            watch.lastSeen[source] = max(watch.lastSeen[source] ?? 0, run.number)
            return known.insert(Self.runKey(run.target.url)).inserted && !isJenkinsRunDismissed(run.target.url)
        }
        if project.personalWatch != watch { project.personalWatch = watch }
        let next = discovered.first(where: \.running) ?? discovered.first
        if let next {
            let found = discovered.map { run in
                AgentBuildInbox.Entry(url: run.target.url.absoluteString, report: nil,
                                     receivedAt: run.time, personalJenkinsRun: true)
            }
            let nextURL = next.target.url.absoluteString
            project.runs = Array((found + project.runs).prefix(12))
            if !project.runs.contains(where: { $0.url == nextURL }), let entry = found.first(where: { $0.url == nextURL }) {
                project.runs.removeLast()
                project.runs.append(entry)
            }
            project.activeRunURL = nextURL
            selected = project.id
        }
        projects[index] = project
        return next?.target.url
    }

    mutating func receive(_ incoming: AgentBuildInbox.Entry, target: BuildTarget) {
        if removedRuns?.contains(incoming.url) == true {
            guard incoming.report == nil else { return }
            removedRuns?.remove(incoming.url)
        }
        let index = index(for: target)
        var project = projects[index]
        var incoming = incoming
        if let existing = project.runs.firstIndex(where: { $0.url == incoming.url }) {
            let previous = project.runs[existing]
            if let incomingDate = incoming.receivedAt, let previousDate = previous.receivedAt, incomingDate < previousDate {
                return
            }
            // Delayed polling output never takes an already finished run back to Running.
            if previous.report?.isFinal == true, incoming.report?.isFinal == false { return }
            // A repeated watch command keeps an already observed workflow result.
            incoming.report?.inheritTiming(from: previous.report)
            if incoming.report?.title == previous.report?.title, incoming.report?.failure == nil {
                incoming.report?.failure = previous.report?.failure
            }
            if incoming.report != nil || previous.report == nil { project.runs[existing] = incoming }
            if incoming.report == nil {
                project.activeRunURL = incoming.url
                selected = project.id
            }
        } else {
            incoming.report?.inheritTiming(from: nil)
            project.runs.insert(incoming, at: 0)
            project.activeRunURL = incoming.url
            selected = project.id
            if project.runs.count > 12 { project.runs.removeLast() }
        }
        projects[index] = project
    }

    mutating func selectRun(_ url: String) {
        guard let index = projects.firstIndex(where: { $0.id == selected }),
              projects[index].runs.contains(where: { $0.url == url }) else { return }
        projects[index].activeRunURL = url
    }

    mutating func unpinCurrent() {
        guard let index = projects.firstIndex(where: { $0.id == selected }) else { return }
        if projects[index].activeRunURL != nil { projects[index].activeRunURL = nil }
        else { projects[index].pinnedURL = nil }
    }

    private mutating func index(for target: BuildTarget) -> Int {
        if let index = projects.indices.filter({ projects[$0].scope.contains(target) }).max(by: {
            projects[$0].scope.url.path.count < projects[$1].scope.url.path.count
        }) {
            return index
        }
        let scope = BuildWatchScope(target, inferFolder: true)
        let created = BuildWatchProject(id: UUID(), name: scope.name, scope: scope)
        projects.append(created)
        return projects.count - 1
    }
}
