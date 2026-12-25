import LocalAuthentication
import SwiftUI

/// Shows the short-lived pairing code for `pocket login`, and the raw API token for scripts.
struct PairingView: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var tokenRevealed = false
    @State private var tokenCopied = false

    /// Matches `PairingManager`'s code lifetime.
    private let lifetime: TimeInterval = 300

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack {
                    Text("Pair a computer")
                        .font(.title.bold())
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .background(Theme.surface, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close")
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("On a computer on the same Wi-Fi, run")
                    CommandStrip(command: "pocket login")
                }

                VStack(alignment: .leading, spacing: 12) {
                    Text("Then type this code")
                    codePanel
                }

                scriptSection
            }
            .font(.callout.weight(.medium))
            .foregroundStyle(Theme.ink)
            .padding(16)
            .frame(maxWidth: Theme.maxContentWidth)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.ground.ignoresSafeArea())
        .onAppear { if state.pairingCode == nil { state.newPairingCode() } }
    }

    // MARK: Code

    private var codePanel: some View {
        VStack(spacing: 40) {
            if let pairing = state.pairingCode {
                Text("\(String(pairing.code.prefix(3))) \(String(pairing.code.suffix(3)))")
                    .font(.system(size: 68, weight: .semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .padding(.top, 36)
                    .accessibilityLabel(pairing.code.map(String.init).joined(separator: " "))
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let left = max(0, pairing.expires.timeIntervalSince(context.date))
                    VStack(spacing: 4) {
                        GeometryReader { proxy in
                            Capsule().fill(Theme.stateWell)
                            Capsule().fill(Theme.onState).frame(width: proxy.size.width * left / lifetime)
                        }
                        .frame(height: 6)
                        .accessibilityHidden(true)
                        HStack {
                            Text("Expires in \(Int(left) / 60):\(String(format: "%02d", Int(left) % 60))").monospacedDigit()
                            Spacer()
                            newCodeButton
                        }
                        .font(.subheadline.weight(.medium))
                    }
                }
            } else {
                VStack(spacing: 8) {
                    Text("This code was used or has expired.")
                    newCodeButton
                }
                .frame(maxWidth: .infinity, minHeight: 180)
            }
        }
        .foregroundStyle(Theme.onState)
        .padding(16)
        .frame(maxWidth: .infinity)
        .background(state.pairingCode == nil ? Theme.stopped : Theme.running,
                    in: RoundedRectangle(cornerRadius: Theme.panelRadius, style: .continuous))
    }

    private var newCodeButton: some View {
        Button { state.newPairingCode() } label: {
            Label("New code", systemImage: "arrow.clockwise")
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Token

    private var scriptSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Using a script or CI?").fontWeight(.semibold)
            Text("Send the API token as a Bearer header. It gives full control of this server.")
                .font(.subheadline)
                .foregroundStyle(Theme.secondaryInk)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 14) {
                Text(tokenRevealed ? state.token : String(repeating: "•", count: 12))
                    .font(.system(.subheadline, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityLabel(tokenRevealed ? state.token : "Token hidden")
                Spacer(minLength: 0)
                Button {
                    if tokenRevealed { tokenRevealed = false } else { authenticate { tokenRevealed = true } }
                } label: {
                    Image(systemName: tokenRevealed ? "eye.slash" : "eye").frame(minWidth: 32, minHeight: 44)
                }
                .accessibilityLabel(tokenRevealed ? "Hide token" : "Show token")
                Button { authenticate(copyToken) } label: {
                    Label(tokenCopied ? "Copied" : "Copy token", systemImage: tokenCopied ? "checkmark" : "faceid")
                        .font(.subheadline.weight(.semibold))
                        .frame(minHeight: 44)
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .card()
            CopyButton(text: curlExample) { copied in
                Label(copied ? "Copied" : "Copy curl example", systemImage: copied ? "checkmark" : "terminal")
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
        }
    }

    private var curlExample: String {
        """
        curl -H "Authorization: Bearer $TOKEN" \\
          --data-binary @site.zip \\
          "http://\(state.addresses.first ?? "<iphone-ip>"):\(state.settings.managementPort)/deploy?name=site"
        """
    }

    private func copyToken() {
        UIPasteboard.general.string = state.token
        tokenCopied = true
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            tokenCopied = false
        }
    }

    /// Face ID / passcode before exposing the token.
    private func authenticate(_ action: @escaping @MainActor () -> Void) {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            action() // No passcode set: nothing stronger to check against.
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Reveal the Pocket Server API token") { success, _ in
            if success { Task { @MainActor in action() } }
        }
    }
}
