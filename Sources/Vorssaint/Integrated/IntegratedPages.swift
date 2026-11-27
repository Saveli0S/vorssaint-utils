import AppKit
import SwiftUI

/// Long-lived playback state so closing the island does not interrupt radio.
@MainActor final class IntegratedRadio {
    static let shared = IntegratedRadio()

    let model = RadioModel(defaults: UserDefaults(suiteName: "local.radioafter.companion") ?? .standard)
    private var poll: Task<Void, Never>?
    private lazy var keys = MediaKeys(ownsPlayback: { [weak self] in
        self?.model.widgetTrackURI != nil
    }, perform: { [weak self] action in
        guard let model = self?.model, let uri = model.widgetTrackURI, !model.busy else { return }
        Task {
            await model.sync()
            guard model.widgetTrackURI == uri, !model.busy else { return }
            switch action {
            case .next: await model.next()
            case .dislike: await model.dislike()
            }
        }
    })

    func start() {
        guard poll == nil else { return }
        poll = Task {
            while !Task.isCancelled {
                let enabled = keys.install()
                if model.mediaKeysAvailable != enabled { model.mediaKeysAvailable = enabled }
                if model.widgetTrackURI != nil { await model.sync() }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

struct IntegratedRadioPage: View {
    var body: some View {
        let radio = IntegratedRadio.shared
        RadioView(model: radio.model)
            .task {
                radio.start()
                while !Task.isCancelled {
                    await radio.model.sync()
                    try? await Task.sleep(for: .seconds(2))
                }
            }
    }
}

struct IntegratedServersPage: View {
    @ObservedObject private var model = ServerModel.shared

    var body: some View {
        ServersView(model: model)
            .task {
                while !Task.isCancelled {
                    await model.refresh()
                    try? await Task.sleep(for: .seconds(3))
                }
            }
    }
}
