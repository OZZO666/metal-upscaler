import SwiftUI

struct ContentView: View {
    let model: AppModel

    var body: some View {
        ZStack(alignment: .topLeading) {
            MetalVideoView(mailbox: model.mailbox, stats: model.stats,
                           hideCursorWhenIdle: model.hideCursor,
                           onRefreshRateChange: { model.displayRefreshRateChanged($0) })

            if let message = model.statusMessage {
                Text(message)
                    .font(.title3)
                    .foregroundStyle(.white.opacity(0.6))
                    .multilineTextAlignment(.center)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }

            if model.showStats {
                StatsOverlay(snapshot: model.statsSnapshot, refreshRate: model.displayRefreshRate,
                             audioDelayMs: model.audioEnabled ? model.audioDelayMs : nil,
                             obsOffsetMs: model.obsOffsetMs)
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .background(Color.black)
        .frame(minWidth: 480, minHeight: 270)
    }
}

struct StatsOverlay: View {
    let snapshot: StatsSnapshot
    let refreshRate: Int
    let audioDelayMs: Double?
    let obsOffsetMs: Int

    /// Output FPS that doesn't divide the refresh rate shows frames for
    /// unequal times (e.g. 60 FPS on 100 Hz: 20-20-10 ms).
    private var unevenCadence: Bool {
        guard refreshRate > 0, snapshot.outputFPS > 5 else { return false }
        let ratio = Double(refreshRate) / snapshot.outputFPS
        return abs(ratio - ratio.rounded()) > 0.08
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            row("Input", String(format: "%.1f FPS", snapshot.inputFPS))
            row("Output", String(format: "%.1f FPS", snapshot.outputFPS))
            row("Interp.", String(format: "%.1f ms", snapshot.interpolationMs))
            row("Latency", String(format: "~%.0f ms", snapshot.latencyMs))
            row("Source", snapshot.width > 0 ? "\(snapshot.width)x\(snapshot.height)" : "—")
            row("Display", refreshRate > 0 ? "\(refreshRate) Hz" : "—")
            if let audioDelayMs {
                row("Audio", String(format: "+%.0f ms", audioDelayMs))
            }
            row("OBS offset", "\(obsOffsetMs) ms")
            if unevenCadence {
                Text("⚠︎ \(Int(snapshot.outputFPS.rounded())) FPS doesn't divide evenly into \(refreshRate) Hz")
                    .foregroundStyle(.yellow)
            }
        }
        .font(.system(size: 11, design: .monospaced))
        .foregroundStyle(.white)
        .padding(8)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(label).foregroundStyle(.white.opacity(0.7)).frame(width: 56, alignment: .leading)
            Text(value)
        }
    }
}
