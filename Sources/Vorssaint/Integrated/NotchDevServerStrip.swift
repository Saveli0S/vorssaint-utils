import SwiftUI

struct NotchDevServerStrip: View {
    var size: CGSize? = nil
    var geometry: NotchGeometry? = nil
    @ObservedObject private var model = ServerModel.shared

    private var tint: Color {
        switch model.pinStatus {
        case "Ready": return .mint
        case "Starting", "Port busy": return .orange
        default: return .secondary
        }
    }

    var body: some View {
        Button(action: model.activatePin) {
            if let geometry {
                let wing = geometry.compactActivityWingWidth
                let height = geometry.compactActivityContentHeight
                HStack(spacing: 0) {
                    symbol.padding(.leading, 9).frame(width: wing, height: height, alignment: .leading)
                    Color.clear.frame(width: geometry.compactActivityCameraGap)
                    status.padding(.trailing, 9).frame(width: wing, height: height, alignment: .trailing)
                }
            } else {
                HStack(spacing: 6) { symbol; status }
                    .frame(width: size?.width, height: size?.height)
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(tint)
        .accessibilityLabel("Dev Server")
        .accessibilityValue([model.pin?.name, model.pin?.branch, model.pinStatus].compactMap { $0 }.joined(separator: ", "))
        .help([model.pin?.name, model.pin?.branch, model.pinStatus].compactMap { $0 }.joined(separator: " · "))
    }

    private var symbol: some View {
        Image(systemName: "terminal.fill").font(.system(size: 12, weight: .medium))
    }

    private var status: some View {
        Text(model.pinStatus).font(.system(size: 11, weight: .semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.65)
    }
}
