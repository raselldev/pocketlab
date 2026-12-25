import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @EnvironmentObject private var state: AppState
    @State private var trafficPort = ""
    @State private var managementPort = ""
    @State private var showImporter = false
    @State private var pendingP12: Data?
    @State private var p12Password = ""
    @State private var tunnelURL = ""
    @State private var tunnelSecret = ""
    @State private var tunnelEnabled = false
    @State private var message: String?
    @State private var confirmRegenerate = false

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader(title: "Settings") { EmptyView() }
            Form {
                Group {
                Section {
                    Toggle("Keep screen awake", isOn: binding(\.keepAwake))
                    Toggle("Visible on Wi-Fi (Bonjour)", isOn: binding(\.advertiseBonjour))
                    Picker("Default project", selection: binding(\.defaultProject)) {
                        Text("None").tag(String?.none)
                        ForEach(state.projects) { Text($0.name).tag(Optional($0.name)) }
                    }
                } header: {
                    SectionTitle("Server")
                } footer: {
                    Text("Keep Pocket Server open. iOS pauses the server when the app goes to the background.")
                }

                Section {
                    LabeledContent("Traffic") {
                        PortField(placeholder: "8080", text: $trafficPort)
                    }
                    LabeledContent("Deploys") {
                        PortField(placeholder: "9000", text: $managementPort)
                    }
                    Button("Apply ports") { applyPorts() }.actionRow()
                } header: {
                    SectionTitle("Ports")
                } footer: {
                    Text("Use ports from 1024 to 65535, except \(String(AppState.tlsPort)).")
                }

                Section {
                    Toggle("Block private network calls", isOn: binding(\.blockPrivateNetworkFetch))
                    Button("Regenerate API token", role: .destructive) { confirmRegenerate = true }.foregroundStyle(Theme.error)
                } header: {
                    SectionTitle("Security")
                } footer: {
                    Text("Turn blocking on to stop functions from reaching other devices on your network. Leave it off to call homelab services.")
                }

                Section {
                    if let summary = state.tlsSummary {
                        LabeledContent("Certificate", value: summary.subject)
                        LabeledContent("Port", value: "\(AppState.tlsPort)")
                        Button("Remove certificate", role: .destructive) { state.removeTLS() }.foregroundStyle(Theme.error)
                    } else {
                        Button("Import .p12 certificate…") { showImporter = true }.actionRow()
                    }
                    if pendingP12 != nil {
                        SecureField("Password for .p12", text: $p12Password)
                        Button("Install certificate") { installCertificate() }.actionRow()
                    }
                } header: {
                    SectionTitle("HTTPS")
                } footer: {
                    Text("Serves HTTPS on port \(String(AppState.tlsPort)) with your own certificate (TLS 1.2+). The certificate and key are stored in the Keychain.")
                }

                Section {
                    TextField("wss://relay.example.com/_pocket/connect", text: $tunnelURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    SecureField("Relay secret", text: $tunnelSecret)
                    Toggle("Enabled", isOn: $tunnelEnabled)
                    Button("Save tunnel") {
                        state.configureTunnel(url: tunnelURL, secret: tunnelSecret.isEmpty ? nil : tunnelSecret, enabled: tunnelEnabled)
                        tunnelSecret = ""
                        message = "Tunnel saved"
                    }
                    .actionRow()
                    .disabled(tunnelURL.isEmpty)
                } header: {
                    SectionTitle("Public tunnel")
                } footer: {
                    Text("Reaches your server from the internet through a relay you run (see relay/ in the repository), without port forwarding.")
                }

                Section {
                    LabeledContent("Data folder", value: state.root.lastPathComponent)
                    LabeledContent("JS runtime", value: "JavaScriptCore")
                    LabeledContent("WASM runtime", value: "wasm3 (interpreter)")
                    Button("Clear logs and metrics", role: .destructive) { state.clearLogs() }.foregroundStyle(Theme.error)
                } header: {
                    SectionTitle("About")
                }
                }
                .listRowBackground(Theme.surface)
            }
            .scrollContentBackground(.hidden)
            .tint(Theme.ok)
            .onAppear(perform: load)
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [UTType(filenameExtension: "p12") ?? .data, .data]) { result in
                switch result {
                case .success(let url):
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    pendingP12 = try? Data(contentsOf: url)
                    if pendingP12 == nil { message = "Could not read the file" }
                case .failure(let error):
                    message = error.localizedDescription
                }
            }
            .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK", role: .cancel) {}
            }
            .confirmationDialog("Regenerate the API token?", isPresented: $confirmRegenerate, titleVisibility: .visible) {
                Button("Regenerate", role: .destructive) { state.regenerateToken() }
            } message: {
                Text("Existing CLI logins and scripts stop working until they use the new token.")
            }
        }
        .frame(maxWidth: .infinity)
        .background(Theme.ground.ignoresSafeArea())
    }

    private func binding<T>(_ keyPath: WritableKeyPath<ServerSettings, T>) -> Binding<T> {
        Binding(
            get: { state.settings[keyPath: keyPath] },
            set: { value in state.updateSettings { $0[keyPath: keyPath] = value } }
        )
    }

    private func load() {
        trafficPort = String(state.settings.trafficPort)
        managementPort = String(state.settings.managementPort)
        if let config = state.tunnel.currentConfig {
            tunnelURL = config.url
            tunnelEnabled = config.enabled
        }
    }

    private func applyPorts() {
        guard let traffic = UInt16(trafficPort), let management = UInt16(managementPort),
              traffic >= 1024, management >= 1024, traffic != management, traffic != AppState.tlsPort, management != AppState.tlsPort else {
            message = "Use two different ports between 1024 and 65535 (not \(AppState.tlsPort))."
            return
        }
        state.updateSettings {
            $0.trafficPort = traffic
            $0.managementPort = management
        }
        message = "Ports updated"
    }

    private func installCertificate() {
        guard let data = pendingP12 else { return }
        do {
            try state.importTLS(data, password: p12Password)
            pendingP12 = nil
            p12Password = ""
            message = "Certificate installed"
        } catch {
            message = String(describing: error)
        }
    }
}

private struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.body.weight(.semibold))
            .foregroundStyle(Theme.ink)
            .textCase(nil)
    }
}

private struct PortField: View {
    let placeholder: String
    @Binding var text: String

    var body: some View {
        TextField(placeholder, text: $text)
            .keyboardType(.numberPad)
            .multilineTextAlignment(.center)
            .font(.system(.subheadline, design: .monospaced).weight(.medium))
            .foregroundStyle(Theme.ink)
            .frame(width: 76, height: 36)
            .background(Theme.ground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private extension View {
    /// Buttons in the form read as ink-colored actions; green is reserved for status and selection.
    func actionRow() -> some View {
        fontWeight(.semibold).tint(Theme.ink)
    }
}
