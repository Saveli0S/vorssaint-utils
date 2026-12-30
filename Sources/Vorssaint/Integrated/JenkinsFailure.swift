// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation

struct JenkinsFailure: Codable, Equatable {
    let reason: String
    let stage: String?
    let lines: [String]
    let branch: String?
    let commit: String?
    let consoleURL: URL
    let truncated: Bool

    static func analyze(_ log: String, run: URL, branch: String?, commit: String?, truncated: Bool) -> Self {
        let raw = log.replacingOccurrences(of: #"\x1B\[8m[^\n]*?\x1B\[0m|\x1B\[[0-?]*[ -/]*[@-~]"#,
                                           with: "", options: .regularExpression)
        let entries = raw.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let rules = [
            (#"ssh:.*(?:timed out|operation timeout)"#, "Git SSH timeout"),
            (#"permission denied \(publickey"#, "Git SSH authentication"),
            (#"could not resolve (?:host|hostname)"#, "DNS lookup failed"),
            (#"(?:error:.*(?:no space left on device|disk quota exceeded)|no space left on device)"#, "Disk space exhausted"),
            (#"(?:javascript heap out of memory|outofmemoryerror|oomkilled)"#, "Out of memory"),
            (#"(?:failed to (?:compile|build)|compilation failed|\berror TS\d+\b)"#, "Compilation failed"),
            (#"(?:tests? failed|failures?: [1-9]\d*)"#, "Tests failed"),
            (#"^(?:ERROR:|FATAL:|fatal:|Caused by:)|script returned exit code"#, "Build error")
        ].compactMap { pattern, title in
            (try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)).map { ($0, title) }
        }
        var scopes: [String?] = []
        var lastNamedStage: String?
        var failure: (index: Int, rank: Int, reason: String, stage: String?)?
        for (index, entry) in entries.enumerated() {
            if entry.hasPrefix("[Pipeline] {") {
                let stage = entry.dropFirst("[Pipeline] {".count).trimmingCharacters(in: .whitespaces)
                let name = stage.hasPrefix("(") && stage.hasSuffix(")") ? String(stage.dropFirst().dropLast()) : nil
                scopes.append(name)
                if let name { lastNamedStage = safe(name) }
            } else if entry.hasPrefix("[Pipeline] }"), !scopes.isEmpty {
                scopes.removeLast()
            }
            let range = NSRange(entry.startIndex..., in: entry)
            if let rank = rules.firstIndex(where: { $0.0.firstMatch(in: entry, range: range) != nil }),
               rank < (failure?.rank ?? rules.count) {
                let stage = scopes.reversed().compactMap { $0 }.first.map(safe) ?? lastNamedStage
                failure = (index, rank, rules[rank].1, stage)
            }
        }
        let lines: [String]
        if let index = failure?.index {
            lines = entries[max(0, index - 2)..<min(entries.count, index + 4)]
                .filter { !$0.isEmpty && !$0.hasPrefix("[Pipeline]") }.map(safe)
        } else {
            lines = entries.filter { !$0.isEmpty && !$0.hasPrefix("[Pipeline]") }.suffix(5).map(safe)
        }
        let standardConsole = run.appending(path: "console")
        var deepLink = URLComponents(url: run.appending(path: "consoleFull"), resolvingAgainstBaseURL: false)
        if let index = failure?.index, entries[index] == safe(entries[index]), !entries[index].isEmpty {
            let punctuation = CharacterSet.urlFragmentAllowed.subtracting(CharacterSet(charactersIn: "%,-&#"))
            let text = String(entries[index].prefix(180)).addingPercentEncoding(withAllowedCharacters: punctuation)
            deepLink?.percentEncodedFragment = text.map { ":~:text=" + $0 }
        }
        return Self(reason: failure?.reason ?? "See Jenkins log", stage: failure?.stage, lines: lines,
                    branch: branch.map(safe),
                    commit: commit?.range(of: #"^[a-fA-F0-9]{7,64}$"#, options: .regularExpression) == nil ? nil : commit,
                    consoleURL: deepLink?.fragment == nil ? standardConsole : deepLink?.url ?? standardConsole,
                    truncated: truncated)
    }

    func context(label: String, run: URL) -> String {
        (["Jenkins · " + label, "Run: " + run.absoluteString, "Reason: " + reason,
          branch.map { "Branch: " + $0 } ?? "Branch: unavailable",
          commit.map { "Commit: " + $0 } ?? "Commit: unavailable"]
         + (stage.map { ["Stage: " + $0] } ?? [])
         + (truncated ? ["Log excerpt may be incomplete."] : [])
         + ["", "Console excerpt:"] + lines).joined(separator: "\n")
    }

    private static func safe(_ line: String) -> String {
        let redacted = line
            .replacingOccurrences(of: #"(?i)https?://[^\s/@]+:[^\s/@]+@"#, with: "[redacted]@", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)\b(authorization\s*:\s*)(?:basic|bearer)\s+\S+"#,
                                  with: "$1[redacted]", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)\b([\w-]*(?:token|secret|password|passwd|api[-_]?key|credential)[\w-]*[\t ]*[:=][\t ]*)("[^"]*"|'[^']*'|[^\s&]+)"#,
                                  with: "$1[redacted]", options: .regularExpression)
        return String(redacted.prefix(360))
    }
}
