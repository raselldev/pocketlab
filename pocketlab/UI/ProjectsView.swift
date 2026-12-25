import SwiftUI
import UIKit

struct ProjectsView: View {
    @EnvironmentObject private var state: AppState
    @State private var githubTarget: GitHubTarget?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScreenHeader(title: "Projects") {
                    if !state.projects.isEmpty {
                        if state.trafficStatus == .running {
                            Text("\(liveCount) live").fontWeight(.semibold).foregroundStyle(Theme.ok)
                        } else {
                            Text("Offline").fontWeight(.semibold)
                        }
                    }
                }
                ScrollView {
                    VStack(spacing: 10) {
                        if state.projects.isEmpty && pending.isEmpty { emptyState }
                        ForEach(state.projects) { project in
                            NavigationLink(value: project.name) {
                                ProjectCard(project: project, isDefault: state.settings.defaultProject == project.name)
                            }
                            .buttonStyle(.plain)
                        }
                        ForEach(pending, id: \.self) { name in
                            Button { githubTarget = GitHubTarget(project: name) } label: { pendingCard(name) }
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                    .frame(maxWidth: Theme.maxContentWidth)
                    .frame(maxWidth: .infinity)
                }
                .refreshable { state.refresh() }
                VStack(alignment: .leading, spacing: 10) {
                    Button("Deploy from GitHub") { githubTarget = GitHubTarget(project: nil) }
                        .buttonStyle(FilledButtonStyle(background: Theme.surface, foreground: Theme.ink))
                    Text("Or add a project from your computer")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                    CommandStrip(command: "pocket deploy ./my-app")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .frame(maxWidth: Theme.maxContentWidth)
            }
            .frame(maxWidth: .infinity)
            .background(Theme.ground.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .navigationTitle("Projects")
            .navigationDestination(for: String.self) { ProjectDetailView(name: $0) }
            .sheet(item: $githubTarget) { GitHubConnectView(project: $0.project) }
        }
    }

    private var liveCount: Int { state.projects.filter { $0.active != nil }.count }

    /// Connected to GitHub, but nothing has been deployed yet.
    private var pending: [String] {
        let deployed = Set(state.projects.map(\.name))
        return state.githubConfigs.keys.filter { !deployed.contains($0) }.sorted()
    }

    private func pendingCard(_ name: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(name).font(.title3.weight(.semibold)).foregroundStyle(Theme.ink)
            Text("Waiting for a release from \(state.githubConfigs[name]?.repo ?? "GitHub")").font(.subheadline)
            if let error = state.githubConfigs[name]?.lastError {
                Text(error).font(.footnote).foregroundStyle(Theme.error)
            }
        }
        .foregroundStyle(Theme.secondaryInk)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .card()
        .contentShape(Rectangle())
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("No projects yet")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Theme.ink)
            Text("Connect a GitHub repository, or pair a computer from the Server tab and run the command below in your project folder.")
                .font(.subheadline)
                .foregroundStyle(Theme.secondaryInk)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .card()
    }
}

/// Human-readable form of `Manifest.kind`.
private func kindLabel(_ kind: String) -> (name: String, symbol: String) {
    switch kind {
    case "static": return ("Static site", "globe")
    case "proxy": return ("Proxy", "arrow.left.arrow.right")
    case "function-js": return ("JS function", "bolt")
    case "function-wasm": return ("WASM function", "cpu")
    case "hybrid-js": return ("Static + JS function", "bolt")
    case "hybrid-wasm": return ("Static + WASM function", "cpu")
    default: return (kind, "shippingbox")
    }
}

private func relative(_ date: Date) -> String {
    date.formatted(.relative(presentation: .named))
}

private struct ProjectCard: View {
    let project: ProjectSummary
    let isDefault: Bool

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: project.active.map { kindLabel($0.kind).symbol } ?? "moon.zzz")
                .font(.title3.weight(.medium))
                .foregroundStyle(isDefault ? Theme.onState : Theme.ink)
                .frame(width: 48, height: 48)
                .background(isDefault ? Theme.running : Theme.ground,
                            in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(project.name)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    if isDefault {
                        Text("Default")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.ink)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Theme.ground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
                if let active = project.active {
                    Text(kindLabel(active.kind).name).font(.subheadline)
                    Text("Deployed \(relative(active.createdAt))").font(.footnote)
                } else {
                    Text("No active deployment").font(.subheadline)
                }
            }
            .foregroundStyle(Theme.secondaryInk)
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.secondaryInk)
                .accessibilityHidden(true)
        }
        .padding(14)
        .card()
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct ProjectDetailView: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    let name: String
    @State private var errorMessage: String?
    @State private var confirmDelete = false
    @State private var githubTarget: GitHubTarget?
    @State private var syncing = false

    private var project: ProjectSummary? {
        state.projects.first { $0.name == name }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let project {
                    let urls = urls(for: project, port: state.settings.trafficPort)
                    activeCard(project, url: urls.first)
                    if urls.count > 1 { otherAddresses(Array(urls.dropFirst())) }
                    history(project)
                    githubSection
                    actions
                } else {
                    Text("This project no longer exists.").foregroundStyle(Theme.secondaryInk)
                }
            }
            .padding(16)
            .frame(maxWidth: Theme.maxContentWidth)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.ground.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Theme.ground, for: .navigationBar)
        .tint(Theme.ink)
        .sheet(item: $githubTarget) { GitHubConnectView(project: $0.project) }
        .alert("Something went wrong", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .confirmationDialog("Delete \(name)?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete project and all deployments", role: .destructive) {
                perform {
                    try state.deleteProject(name)
                    dismiss()
                }
            }
        } message: {
            Text("This removes every deployment, environment variable and secret of this project.")
        }
    }

    // MARK: Active deployment

    private func activeCard(_ project: ProjectSummary, url: String?) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(name)
                    // Smaller in landscape iPhone so the card doesn't fill the whole screen.
                    .font(.system(size: verticalSizeClass == .compact ? 32 : 44, weight: .bold))
                    .kerning(-1)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .accessibilityAddTraits(.isHeader)
                if let active = project.active {
                    Text("\(kindLabel(active.kind).name), deployed \(relative(active.createdAt))")
                } else {
                    Text("No active deployment")
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Theme.onState)
            if let active = project.active {
                HStack {
                    if let label = active.label { Stat(value: label, caption: "label") }
                    Stat(value: "\(active.fileCount)", caption: "files")
                    Stat(value: fileSize(active.bytes), caption: "size")
                }
                if let url, let link = URL(string: url) {
                    Link(destination: link) {
                        HStack {
                            Text(url.replacingOccurrences(of: "http://", with: ""))
                                .font(.system(.subheadline, design: .monospaced).weight(.medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                            Spacer()
                            Image(systemName: "arrow.up.right.square")
                        }
                        .foregroundStyle(Theme.stateButtonInk)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 50)
                        .background(.white, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                    }
                    .accessibilityLabel("Open \(url)")
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(project.active == nil ? Theme.stopped : Theme.running,
                    in: RoundedRectangle(cornerRadius: Theme.panelRadius, style: .continuous))
    }

    private func otherAddresses(_ urls: [String]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Other addresses")
            VStack(spacing: 0) {
                ForEach(urls, id: \.self) { url in
                    if let link = URL(string: url) {
                        Link(destination: link) {
                            Text(url)
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(Theme.ink)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .rowDivider(url != urls.last)
                    }
                }
            }
            .padding(.horizontal, 14)
            .card()
        }
    }

    // MARK: History

    private func history(_ project: ProjectSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                sectionTitle("Deployments")
                Spacer()
                Text("Last \(state.store.keepReleases) are kept")
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryInk)
            }
            VStack(spacing: 0) {
                ForEach(project.deployments) { deployment in
                    row(deployment, activeID: project.active?.id)
                        .rowDivider(deployment.id != project.deployments.last?.id)
                }
            }
            .padding(.horizontal, 14)
            .card()
        }
    }

    private func row(_ deployment: DeploymentInfo, activeID: String?) -> some View {
        let date = deployment.createdAt.formatted(date: .abbreviated, time: .shortened)
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(deployment.label ?? date)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                Text(deployment.label == nil ? deployment.id : date)
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryInk)
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .contextMenu {
                Button { UIPasteboard.general.string = deployment.id } label: { Label("Copy deployment ID", systemImage: "doc.on.doc") }
            }
            Spacer()
            if deployment.id == activeID {
                Label("Live", systemImage: "checkmark.circle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.ok)
            } else {
                Button {
                    perform { try state.rollback(project: name, to: deployment.id) }
                } label: {
                    // Ids sort by time, so an older id is a rollback and a newer one is not.
                    Text(deployment.id < (activeID ?? "") ? "Roll back" : "Activate")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .background(Theme.ground, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .frame(minHeight: 56)
    }

    // MARK: GitHub

    private var githubSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("GitHub")
            if let config = state.githubConfigs[name] {
                VStack(alignment: .leading, spacing: 4) {
                    Text(config.repo).font(.callout.weight(.semibold)).foregroundStyle(Theme.ink)
                    Text(config.intervalMinutes > 0
                         ? "Checks every \(config.intervalMinutes) min while the server is running"
                         : "Automatic checks are off")
                    if let last = config.lastCheck { Text("Last checked \(relative(last))") }
                    if let error = config.lastError { Text(error).foregroundStyle(Theme.error) }
                }
                .font(.footnote)
                .foregroundStyle(Theme.secondaryInk)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .card()
                HStack(spacing: 10) {
                    Button(syncing ? "Syncing…" : "Sync now") { syncNow() }
                        .buttonStyle(FilledButtonStyle())
                        .disabled(syncing)
                    Button("Edit") { githubTarget = GitHubTarget(project: name) }
                        .buttonStyle(FilledButtonStyle(background: Theme.surface, foreground: Theme.ink))
                }
            } else {
                Button("Connect a repository") { githubTarget = GitHubTarget(project: name) }
                    .buttonStyle(FilledButtonStyle(background: Theme.surface, foreground: Theme.ink))
            }
        }
    }

    private func syncNow() {
        syncing = true
        Task {
            defer { syncing = false }
            do { try await state.github.sync(project: name) } catch { errorMessage = GitHubSync.message(for: error) }
            state.refresh()
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                let isDefault = state.settings.defaultProject == name
                Button(isDefault ? "Unset default" : "Make default") {
                    state.updateSettings { $0.defaultProject = isDefault ? nil : name }
                }
                .buttonStyle(FilledButtonStyle(background: Theme.surface, foreground: Theme.ink))
                Button("Delete project", role: .destructive) { confirmDelete = true }
                    .buttonStyle(FilledButtonStyle(background: Theme.surface, foreground: Theme.error))
            }
            Text("The default project answers requests that don’t match any hostname or path prefix.")
                .font(.footnote)
                .foregroundStyle(Theme.secondaryInk)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.title3.weight(.semibold))
            .foregroundStyle(Theme.ink)
            .accessibilityAddTraits(.isHeader)
    }

    private func urls(for project: ProjectSummary, port: UInt16) -> [String] {
        var result = state.addresses.map { "http://\($0):\(port)/\(project.name)/" }
        result.append("http://\(project.name).lan:\(port)/")
        result += project.domains.filter { !$0.hasPrefix("*") }.map { "http://\($0):\(port)/" }
        return result
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() } catch { errorMessage = String(describing: error) }
    }
}
