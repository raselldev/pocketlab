import SwiftUI

/// What the server is doing, reduced to what someone across the room needs to know.
enum ServerCondition: Equatable {
    case stopped
    case starting
    case running
    case hot
    case critical
    case failed(String)

    init(wantsRunning: Bool, traffic: AppState.ServerStatus, thermal: ProcessInfo.ThermalState) {
        guard wantsRunning else { self = .stopped; return }
        switch traffic {
        case .failed(let message): self = .failed(message)
        case .stopped, .starting: self = .starting
        case .running:
            switch thermal {
            case .serious: self = .hot
            case .critical: self = .critical
            default: self = .running
            }
        }
    }

    var title: String {
        switch self {
        case .stopped: return "Stopped"
        case .starting: return "Starting…"
        case .running: return "Running"
        case .hot: return "Running hot"
        case .critical: return "Too hot"
        case .failed: return "Can’t start"
        }
    }

    var color: Color {
        switch self {
        case .stopped: return Theme.stopped
        case .starting, .running: return Theme.running
        case .hot, .critical: return Theme.runningHot
        case .failed: return Theme.failed
        }
    }
}

struct DashboardView: View {
    @EnvironmentObject private var state: AppState
    @State private var showPairing = false

    private var condition: ServerCondition {
        ServerCondition(wantsRunning: state.wantsRunning, traffic: state.trafficStatus, thermal: state.thermalState)
    }

    var body: some View {
        let condition = self.condition
        // The bar gives its title view only the width it asks for, so the header needs the real one.
        GeometryReader { proxy in
            navigation(condition, headerWidth: min(proxy.size.width, Theme.maxContentWidth) - 32)
        }
    }

    private func navigation(_ condition: ServerCondition, headerWidth: CGFloat) -> some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    StateField(condition: condition)
                    VStack(spacing: 18) {
                        HeatScale(thermal: state.thermalState)
                        heatNotice(condition)
                        ServiceList()
                        if state.managementStatus == .running {
                            Button { showPairing = true } label: {
                                Label("Pair a computer", systemImage: "laptopcomputer")
                            }
                            .buttonStyle(FilledButtonStyle())
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: Theme.maxContentWidth)
                }
            }
            .background(Theme.ground.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { header(condition).frame(width: max(0, headerWidth)) }
            }
            .toolbarBackground(condition.color, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .sheet(isPresented: $showPairing) { PairingView() }
        }
    }

    private func header(_ condition: ServerCondition) -> some View {
        HStack {
            Text(condition.title)
                .font(.system(size: 32, weight: .bold))
                .foregroundStyle(Theme.onState)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if state.wantsRunning {
                Button { state.stop() } label: {
                    Label("Stop", systemImage: "power")
                        .labelStyle(.titleAndIcon)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Theme.stateButtonInk)
                        .padding(.horizontal, 14)
                        .frame(height: 40)
                        .background(.white, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private func heatNotice(_ condition: ServerCondition) -> some View {
        switch condition {
        case .hot:
            HeatNotice(text: "Connections cut from \(state.connectionMaximum) to \(state.connectionLimit) so the phone can cool down.")
        case .critical:
            HeatNotice(text: "New connections are refused until the phone cools down.")
        default:
            EmptyView()
        }
    }
}

// MARK: - State field

private struct StateField: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    let condition: ServerCondition

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch condition {
            case .stopped:
                message(offlineHeadline,
                        "Start the server to answer requests again. Deployments and settings are kept.",
                        button: "Start server") { state.start() }
            case .failed(let reason):
                message("The server\ncouldn’t start.", reason, button: "Try again") {
                    state.stop()
                    state.start()
                }
            case .starting, .running, .hot, .critical:
                live
            }
        }
        // Pad, then cap — same order as the content below and the header, so all three line up.
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .frame(maxWidth: Theme.maxContentWidth)
        .padding(.top, 8)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity)
        .background {
            // Scrolls with the content, and runs far above it so pulling the list down
            // never reveals the ground color. A fixed-height band would leave a seam
            // across the content whenever the field is taller or shorter than the band.
            UnevenRoundedRectangle(
                bottomLeadingRadius: Theme.panelRadius, bottomTrailingRadius: Theme.panelRadius, style: .continuous)
                .fill(condition.color)
                .padding(.top, -1000)
                .ignoresSafeArea(edges: .horizontal)
        }
    }

    /// Landscape iPhone: less height for the hero so the rest of the screen stays visible.
    private var isCompactHeight: Bool { verticalSizeClass == .compact }

    @ViewBuilder
    private var live: some View {
        HStack(alignment: .lastTextBaseline, spacing: 8) {
            Text(String(format: state.metrics.requestsPerSecond < 100 ? "%.1f" : "%.0f", state.metrics.requestsPerSecond))
                .font(.system(size: isCompactHeight ? 56 : 92, weight: .semibold))
                .monospacedDigit()
                .kerning(-3)
                .foregroundStyle(Theme.onState)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            Text("requests / s")
                .font(.callout.weight(.medium))
                .foregroundStyle(Theme.onStateSecondary)
        }
        .padding(.vertical, isCompactHeight ? -6 : -10)
        .accessibilityElement(children: .combine)

        RequestChart(values: state.requestHistory)
            .frame(height: isCompactHeight ? 36 : 64)

        HStack(alignment: .top) {
            Stat(value: String(format: "%.0f ms", state.metrics.p95LatencyMs), caption: "p95 latency")
            Stat(value: "\(state.metrics.activeConnections) of \(state.connectionLimit)", caption: "connections")
            Stat(value: String(format: "%.0f MB", state.metrics.memoryFootprintMB), caption: "memory")
        }

        if state.addresses.isEmpty {
            Text("Not connected to Wi-Fi")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Theme.onState)
                .addressBox()
        }
        ForEach(state.addresses, id: \.self) { address in
            let url = "http://\(address):\(state.settings.trafficPort)"
            CopyButton(text: url) { copied in
                HStack {
                    Text(url)
                        .font(.system(.subheadline, design: .monospaced).weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Spacer()
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }
                .foregroundStyle(Theme.onState)
                .addressBox()
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Copy address \(url)")
        }
    }

    private var offlineHeadline: String {
        let count = state.projects.count
        switch count {
        case 0: return "The server\nis offline."
        case 1: return "Your project\nis offline."
        default: return "Your \(count) projects\nare offline."
        }
    }

    private func message(_ headline: String, _ detail: String, button: String, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(headline)
                .font(.system(size: 40, weight: .semibold))
                .kerning(-0.8)
                .fixedSize(horizontal: false, vertical: true)
            Text(detail)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: action) {
                Label(button, systemImage: "power").font(.title3.weight(.semibold))
            }
            .buttonStyle(FilledButtonStyle(background: .white, foreground: Theme.stateButtonInk, minHeight: 64))
            .padding(.top, 52)
        }
        .foregroundStyle(Theme.onState)
        .padding(.top, 48)
    }
}

private extension View {
    func addressBox() -> some View {
        padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .background(Theme.stateWell, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
    }
}

/// One bar per second; the newest is solid white.
private struct RequestChart: View {
    let values: [Int]

    var body: some View {
        let peak = max(values.max() ?? 0, 1)
        GeometryReader { proxy in
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(Array(values.enumerated()), id: \.offset) { index, value in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Theme.onState.opacity(index == values.count - 1 ? 1 : 0.4))
                        .frame(height: max(2, proxy.size.height * CGFloat(value) / CGFloat(peak)))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .accessibilityElement()
        .accessibilityLabel("Requests over the last \(values.count) seconds")
        .accessibilityValue("Peak \(values.max() ?? 0) per second")
    }
}

// MARK: - Heat

private struct HeatScale: View {
    let thermal: ProcessInfo.ThermalState

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Phone temperature").foregroundStyle(Theme.ink)
                Spacer()
                Text(label).foregroundStyle(color)
            }
            .font(.subheadline.weight(.semibold))
            HStack(spacing: 4) {
                ForEach(0..<4, id: \.self) { step in
                    Rectangle().fill(step < level ? color : Theme.well)
                }
            }
            .frame(height: 14)
            .clipShape(Capsule())
        }
        .accessibilityElement(children: .combine)
    }

    private var level: Int {
        switch thermal {
        case .nominal: return 1
        case .fair: return 2
        case .serious: return 3
        case .critical: return 4
        @unknown default: return 0
        }
    }

    private var label: String {
        switch thermal {
        case .nominal: return "Normal"
        case .fair: return "Warm"
        case .serious: return "Serious"
        case .critical: return "Critical"
        @unknown default: return "Unknown"
        }
    }

    private var color: Color {
        switch thermal {
        case .nominal: return Theme.ok
        case .fair: return Theme.warn
        case .serious: return Theme.hot
        case .critical: return Theme.error
        @unknown default: return Theme.secondaryInk
        }
    }
}

private struct HeatNotice: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "thermometer.high").foregroundStyle(Theme.hot)
            Text(text).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(.subheadline.weight(.medium))
        .padding(14)
        .card()
    }
}

// MARK: - Services

private struct ServiceList: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            row("Traffic", ":\(state.settings.trafficPort)", state.trafficStatus)
            row("Deploys", ":\(state.settings.managementPort)", state.managementStatus)
            if state.tlsSummary != nil {
                row("HTTPS", ":\(AppState.tlsPort)", state.tlsStatus)
            } else {
                row("HTTPS", "Off", .stopped)
            }
            row("Tunnel", tunnel.detail, tunnel.status, last: true)
        }
        .padding(.horizontal, 14)
        .card()
    }

    private var tunnel: (detail: String, status: AppState.ServerStatus) {
        switch state.tunnelState {
        case .disabled: return ("Off", .stopped)
        case .connecting: return ("Connecting…", .starting)
        case .connected: return ("Connected", .running)
        case .failed(let message): return ("Failed", .failed(message))
        }
    }

    private func row(_ name: String, _ detail: String, _ status: AppState.ServerStatus, last: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(name).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.ink)
                Text(detail).font(.system(.footnote, design: .monospaced)).foregroundStyle(Theme.secondaryInk)
                Spacer()
                icon(status).font(.body.weight(.medium)).accessibilityLabel(status.label)
            }
            if case .failed(let message) = status {
                Text(message).font(.footnote).foregroundStyle(Theme.error)
            }
        }
        .padding(.vertical, 8)
        .frame(minHeight: 40)
        .rowDivider(!last)
        .accessibilityElement(children: .combine)
    }

    private func icon(_ status: AppState.ServerStatus) -> some View {
        switch status {
        case .running: return Image(systemName: "checkmark.circle").foregroundColor(Theme.ok)
        case .starting: return Image(systemName: "clock").foregroundColor(Theme.warn)
        case .stopped: return Image(systemName: "minus.circle").foregroundColor(Theme.secondaryInk)
        case .failed: return Image(systemName: "exclamationmark.triangle").foregroundColor(Theme.error)
        }
    }
}
