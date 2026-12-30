// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation
import SwiftUI

struct BuildWatchTiming: Codable, Equatable {
    let startedAt: Date
    var duration: TimeInterval?
    let estimated: Bool

    init(startedAt: Date, duration: TimeInterval? = nil, estimated: Bool = false) {
        self.startedAt = startedAt
        self.duration = duration
        self.estimated = estimated
    }

    init?(timestamp: Int64?, duration: Int64? = nil, estimated: Bool = false) {
        guard let timestamp, timestamp > 0 else { return nil }
        self.init(startedAt: Date(timeIntervalSince1970: Double(timestamp) / 1000),
                  duration: duration.flatMap { $0 >= 0 ? Double($0) / 1000 : nil }, estimated: estimated)
    }

    func label(at now: Date, running: Bool) -> String? {
        guard let interval = running ? now.timeIntervalSince(startedAt) : duration,
              interval.isFinite, abs(interval) < Double(Int.max / 2) else { return nil }
        let seconds = Int(max(0, running ? interval.rounded(.down) : interval.rounded()))
        let clock = seconds >= 3600
            ? String(seconds / 3600) + String(format: ":%02d:%02d", seconds / 60 % 60, seconds % 60)
            : String(seconds / 60) + String(format: ":%02d", seconds % 60)
        return estimated ? "~" + clock : clock
    }
}

struct BuildWatchReadout: View {
    let title: String
    let timing: BuildWatchTiming?
    let compact: Bool
    var clockDate: Date? = nil

    var body: some View {
        if let clockDate {
            text(at: clockDate)
        } else if title == "Running", let timing {
            TimelineView(.periodic(from: timing.startedAt, by: 1)) { context in
                text(at: context.date)
            }
        } else {
            text(at: .now)
        }
    }

    private func text(at date: Date) -> some View {
        let elapsed = timing?.label(at: date, running: title == "Running")
        return Text([title, elapsed].compactMap { $0 }.joined(separator: " · "))
            .font(.system(size: compact ? 11 : 10, weight: .semibold))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.72)
    }
}
