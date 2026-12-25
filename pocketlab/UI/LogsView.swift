import SwiftUI
import UIKit

struct LogsView: View {
    @EnvironmentObject private var state: AppState
    @State private var mode = Mode.access

    enum Mode: String, CaseIterable, Identifiable {
        case access = "Access"
        case functions = "Functions"
        var id: Self { self }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader(title: "Logs") {
                Text("\(state.metrics.totalRequests.formatted()) requests, \(fileSize(state.metrics.bytesSent)) sent")
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            VStack(spacing: 14) {
                Picker("Log", selection: $mode) {
                    ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                if mode == .access { statusCounts }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 14)
            .frame(maxWidth: Theme.maxContentWidth)

            ScrollView {
                LazyVStack(spacing: 0) {
                    switch mode {
                    case .access:
                        if state.accessLog.isEmpty { empty("No requests yet") }
                        ForEach(state.accessLog.reversed()) { entry in
                            AccessRow(entry: entry).rowDivider(entry.id != state.accessLog.first?.id)
                        }
                    case .functions:
                        if state.functionLog.isEmpty { empty("No function output yet") }
                        ForEach(state.functionLog.reversed()) { line in
                            FunctionRow(line: line).rowDivider(line.id != state.functionLog.first?.id)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .card()
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
                .frame(maxWidth: Theme.maxContentWidth)
                .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity)
        .background(Theme.ground.ignoresSafeArea())
    }

    private var statusCounts: some View {
        HStack {
            count(state.metrics.status2xx, "2xx", Theme.ok)
            count(state.metrics.status3xx, "3xx", Theme.redirect)
            count(state.metrics.status4xx, "4xx", Theme.warn)
            count(state.metrics.status5xx, "5xx", Theme.error)
        }
    }

    private func count(_ value: Int, _ label: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value.formatted()).font(.title3.weight(.semibold)).monospacedDigit().foregroundStyle(Theme.ink)
            Text(label).font(.footnote.weight(.semibold)).foregroundStyle(color)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func empty(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(Theme.secondaryInk)
            .frame(maxWidth: .infinity, minHeight: 120)
    }
}

private struct AccessRow: View {
    let entry: AccessLogEntry

    var body: some View {
        HStack(spacing: 14) {
            Text(verbatim: "\(entry.status)")
                .font(.system(.body, design: .monospaced).weight(.semibold))
                .foregroundStyle(statusColor)
            VStack(alignment: .leading, spacing: 3) {
                Text("\(entry.method) \(entry.path)")
                    .font(.system(.footnote, design: .monospaced).weight(.medium))
                    .foregroundStyle(Theme.ink)
                    .truncationMode(.middle)
                HStack(spacing: 8) {
                    Text("\(String(format: "%.0f ms", entry.durationMs)), \(fileSize(entry.bytes)), \(entry.remote)")
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                    Text(entry.date.formatted(date: .omitted, time: .standard)).layoutPriority(1)
                }
                .font(.footnote)
                .monospacedDigit()
                .foregroundStyle(Theme.secondaryInk)
            }
            .lineLimit(1)
        }
        .frame(minHeight: 57)
        .contentShape(Rectangle())
        .contextMenu {
            Button { UIPasteboard.general.string = entry.path } label: { Label("Copy path", systemImage: "doc.on.doc") }
            if !entry.host.isEmpty { Text("Host: \(entry.host)") }
            Text("From: \(entry.remote)")
        }
        .accessibilityElement(children: .combine)
    }

    private var statusColor: Color {
        switch entry.status {
        case 200..<300: return Theme.ok
        case 300..<400: return Theme.redirect
        case 400..<500: return Theme.warn
        default: return Theme.error
        }
    }
}

private struct FunctionRow: View {
    let line: FunctionLogLine

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(line.project).fontWeight(.semibold).foregroundStyle(Theme.ink)
                Text(line.level.capitalized).fontWeight(.semibold).foregroundStyle(levelColor)
                Spacer()
                Text(line.date.formatted(date: .omitted, time: .standard)).monospacedDigit().foregroundStyle(Theme.secondaryInk)
            }
            .font(.footnote)
            Text(line.message)
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(Theme.ink)
                .textSelection(.enabled)
                .lineLimit(12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 10)
    }

    private var levelColor: Color {
        switch line.level {
        case "error": return Theme.error
        case "warn": return Theme.warn
        default: return Theme.secondaryInk
        }
    }
}
