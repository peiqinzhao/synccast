import LocalOutputKit
import SwiftUI
import SyncCastCore

/// On-demand diagnostics: the receiver's and the output's statistics, copyable.
struct DiagnosticsView: View {
    let model: SatelliteModel
    let copy: () -> Void
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                section("Receiver", symbol: "antenna.radiowaves.left.and.right", rows: receiverRows, stats: model.receiverStatistics)
                section("Output", symbol: "hifispeaker", rows: outputRows, stats: model.sinkStatistics)
            }
            .padding(16)
            Rectangle().fill(Theme.separator).frame(height: 1)
            HStack(spacing: 10) {
                Button("Show Log") { NSWorkspace.shared.activateFileViewerSelecting([Log.logFileURL]) }
                Spacer(minLength: 8)
                if copied {
                    Label("Copied", systemImage: "checkmark").font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
                Button("Copy Diagnostics") {
                    copy()
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .help("Copy a full diagnostic report to the clipboard")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .background(Theme.windowBackground)
    }

    private func section(_ title: String, symbol: String, rows: [(String, String)], stats: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                SymbolTile(symbol: symbol, size: 26)
                Text(title).font(.system(size: 13, weight: .semibold))
            }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(rows, id: \.0) { row in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(row.0).font(.system(size: 11.5)).foregroundStyle(.secondary)
                            .frame(width: 92, alignment: .trailing)
                        Text(row.1).font(.system(size: 11.5)).textSelection(.enabled).lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding(.leading, 34)
            Text(stats)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.controlFill))
        }
        .padding(12)
        .card()
    }

    private var receiverRows: [(String, String)] {
        var rows: [(String, String)] = []
        let state: String
        switch model.receiverPhase {
        case .stopped: state = "Stopped"
        case .starting: state = "Starting"
        case .failed(let why): state = "Failed — \(why)"
        case .running: state = model.isAdvertised ? "Advertised" : (model.advertisementOverdue ? "Not confirmed by Bonjour" : "Announcing…")
        }
        rows.append(("Status", state))
        rows.append(("Service", model.deviceID.isEmpty ? "—" : "\(model.deviceID)@\(model.advertisedName) · port \(model.port)"))
        let access: String
        switch model.localNetwork {
        case .unknown: access = "Unknown"
        case .granted: access = "Allowed"
        case .denied: access = "Denied"
        }
        rows.append(("Local network", access))
        if let s = model.session {
            var who = "\(s.senderName) · \(s.address)"
            if s.rawName != s.senderName && s.rawName != s.address { who += " · \(s.rawName)" }
            rows.append(("Session", who))
            rows.append(("Playback", model.clockMissing ? "No timing replies from the sender" : "\(model.playback)".capitalized))
        } else {
            rows.append(("Session", "None"))
        }
        return rows
    }

    private var outputRows: [(String, String)] {
        var rows: [(String, String)] = []
        let st = model.outputStatus
        rows.append(("Device", st.device.map { "\($0.name) · \($0.transport.displayName) · \(Int($0.nominalSampleRate)) Hz" } ?? "None"))
        if let f = st.fallback { rows.append(("Fallback", "\(f.wantedName) \(f.reason)")) }
        if let lock = model.lock {
            rows.append(("Sync", lock.isLocked ? String(format: "Locked · mean error %.0f µs · %+.1f ppm", lock.meanAbsErrorSeconds * 1e6, lock.ratePPM) : "Locking…"))
        }
        rows.append(("Trim · volume", "\(SyncTrimRow.format(model.trimMs)) · \(Int((model.volume * 100).rounded()))% (set \(model.lastVolumeOrigin == .sender ? "by the sender" : "here"))"))
        return rows
    }
}
