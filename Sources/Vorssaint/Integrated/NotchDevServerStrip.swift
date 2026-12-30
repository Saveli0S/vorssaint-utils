import SwiftUI

struct NotchDevServerStrip: View {
    var size: CGSize? = nil
    var geometry: NotchGeometry? = nil
    @ObservedObject private var model = ServerModel.shared

    private var tint: Color {
        switch model.compactStatus {
        case "Ready": return .mint
        case "Starting", "Watching files", "Checking HTTP", "HTTP unavailable", "Port busy", "No HTTP port", "Invalid health path": return .orange
        case "Failed": return .red
        default: return .secondary
        }
    }

    var body: some View {
        Button(action: model.activateCompactServer) {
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
        .accessibilityValue([model.compactTarget?.name, model.compactTarget?.branch, model.compactStatus].compactMap { $0 }.joined(separator: ", "))
        .help([model.compactTarget?.name, model.compactTarget?.branch, model.compactStatus].compactMap { $0 }.joined(separator: " · "))
    }

    private var symbol: some View {
        Image(systemName: "terminal.fill").font(.system(size: 12, weight: .medium))
    }

    private var status: some View {
        Text(model.compactStatus).font(.system(size: 11, weight: .semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.65)
    }
}
