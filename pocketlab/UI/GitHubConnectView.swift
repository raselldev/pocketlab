import SwiftUI

/// What the GitHub sheet edits; a nil project means a new one.
struct GitHubTarget: Identifiable {
    let id = UUID()
    var project: String?
}

/// Connects a project to the releases of a GitHub repository and deploys the latest one.
struct GitHubConnectView: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.dismiss) private var dismiss
    let project: String?

    @State private var repo = ""
    @State private var name = ""
    @State private var asset = "pocket.zip"
    @State private var interval = 5
    @State private var token = ""
    @State private var removeToken = false
    @State private var hasToken = false
    @State private var busy = false
    @State private var errorMessage: String?

    private var existing: GitHubSync.Config? { project.flatMap { state.github.config(for: $0) } }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section {
                        TextField("owner/repository", text: $repo)
                            .keyboardType(.URL)
                        if project == nil {
                            TextField(suggestedName.isEmpty ? "Project name" : suggestedName, text: $name)
                        }
                    } header: {
                        Text("Repository")
                    } footer: {
                        if project == nil {
                            Text("The project name becomes part of its address. Use a-z, 0-9 and “-”.")
                        }
                    }

                    Section {
                        CopyButton(text: GitHubWorkflow.yaml) { copied in
                            Label(copied ? "Copied" : "Copy workflow file", systemImage: copied ? "checkmark" : "doc.on.doc")
                                .foregroundStyle(Theme.ink)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                    } header: {
                        Text("Set up the repository once")
                    } footer: {
                        Text("Commit it as \(GitHubWorkflow.path). Each push to main then builds a release that this device downloads. Connect after the first run has finished.")
                    }

                    Section {
                        SecureField(hasToken ? "Saved. Enter a new one to replace it" : "Access token", text: $token)
                        if hasToken { Toggle("Remove saved token", isOn: $removeToken) }
                    } header: {
                        Text("Private repository")
                    } footer: {
                        Text("Leave empty for public repositories. Use a fine-grained token with read-only Contents access. It is stored in the Keychain.")
                    }

                    Section {
                        Picker("Check for releases", selection: $interval) {
                            ForEach(intervals, id: \.self) { minutes in
                                Text(minutes == 0 ? "Manually" : "Every \(minutes) min").tag(minutes)
                            }
                        }
                        LabeledContent("Release file") {
                            TextField("pocket.zip", text: $asset).multilineTextAlignment(.trailing)
                        }
                    } header: {
                        Text("Updates")
                    } footer: {
                        Text("Automatic checks run only while the app is open and the server is running.")
                    }

                    if let errorMessage {
                        Section { Text(errorMessage).foregroundStyle(Theme.error) }
                    }
                    if let project, existing != nil {
                        Section {
                            Button("Disconnect from GitHub", role: .destructive) {
                                state.github.remove(project: project)
                                state.refresh()
                                dismiss()
                            }
                            .foregroundStyle(Theme.error)
                        } footer: {
                            Text("Existing deployments stay.")
                        }
                    }
                }
                .listRowBackground(Theme.surface)
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .disabled(busy)
            .scrollContentBackground(.hidden)
            .background(Theme.ground.ignoresSafeArea())
            .navigationTitle(project ?? "Deploy from GitHub")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if busy {
                        ProgressView()
                    } else {
                        Button(existing == nil ? "Deploy" : "Save") { connect() }
                            .disabled(repo.isEmpty)
                    }
                }
            }
        }
        .tint(Theme.ok)
        .interactiveDismissDisabled(busy)
        .onAppear(perform: load)
    }

    /// Includes a custom interval set through the CLI.
    private var intervals: [Int] { Array(Set([0, 5, 15, 60, interval])).sorted() }

    /// Project name derived from the repository, e.g. `me/My_Site` → `my-site`.
    private var suggestedName: String {
        guard let repo = GitHubSync.normalizedRepo(repo), let last = repo.split(separator: "/").last else { return "" }
        let mapped = last.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
        return String(String(mapped).prefix(40)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    private func load() {
        guard let project, let existing else { return }
        repo = existing.repo
        asset = existing.asset
        interval = existing.intervalMinutes
        hasToken = state.github.hasToken(for: project)
    }

    private func connect() {
        errorMessage = nil
        guard let repo = GitHubSync.normalizedRepo(repo) else {
            errorMessage = "Enter the repository as owner/name or paste its GitHub address."
            return
        }
        let target = project ?? (name.isEmpty ? suggestedName : name)
        if project == nil, state.projects.contains(where: { $0.name == target }) || state.githubConfigs[target] != nil {
            errorMessage = "A project named \(target) already exists. Choose another name, or connect GitHub from that project."
            return
        }
        // Keep the sync history only for the same repository, so a new one always deploys.
        var config = existing.flatMap { $0.repo == repo ? $0 : nil } ?? GitHubSync.Config(repo: repo)
        config.asset = asset.isEmpty ? "pocket.zip" : asset
        config.intervalMinutes = interval
        let entered = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let newToken: String? = entered.isEmpty ? (removeToken ? "" : nil) : entered

        busy = true
        Task {
            defer { busy = false }
            do {
                try await state.github.connect(project: target, config: config, token: newToken)
                state.refresh()
                dismiss()
            } catch {
                errorMessage = GitHubSync.message(for: error)
            }
        }
    }
}
