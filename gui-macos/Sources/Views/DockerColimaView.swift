// File: /Users/liborballaty/LocalProjects/GitHubProjectsDocuments/llamaCPPManager/gui-macos/Sources/DockerColimaView.swift
// Description: SwiftUI view for Docker and Colima management
// Author: Libor Ballaty <libor@arionetworks.com>
// Created: 2026-03-25

import SwiftUI
import UserNotifications

@MainActor
class DockerColimaViewModel: ObservableObject {
    @Published var colimaProfiles: [ColimaProfile] = []
    @Published var profileDiskUsage: [String: Double] = [:]
    @Published var dockerContainers: [DockerContainer] = []
    @Published var containerStats: [String: (cpu: Double, memory: String)] = [:]
    @Published var isLoading = false
    // Non-nil when the last `colima list` query failed (vs. genuinely zero
    // profiles). Carries colima's own stderr so the Infra tab can show an
    // actionable reason instead of a misleading "No Colima profiles found".
    @Published var colimaError: String?

    private let dockerService = DockerService()
    private var notifiedProfiles: Set<String> = []
    private var refreshTask: Task<Void, Never>?



    func startPolling() {
        refreshTask?.cancel()
        refreshTask = Task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    func stopPolling() {
        refreshTask?.cancel()
    }

    func refresh() async {
        isLoading = true
        async let profilesResult = fetchProfilesCapturingError()
        async let containers = dockerService.getDockerContainers()
        async let stats = dockerService.getContainerStats()

        
        let (profiles, error) = await profilesResult
        
        var newDiskUsage: [String: Double] = [:]
        for profile in profiles where profile.isRunning {
            if let usage = await dockerService.getProfileDiskUsage(profile.name) {
                newDiskUsage[profile.name] = usage
                let threshold = PreferencesManager.shared.colimaDiskWarningThreshold
                if usage >= threshold && !notifiedProfiles.contains(profile.name) {
                    notifiedProfiles.insert(profile.name)
                    let content = UNMutableNotificationContent()
                    content.title = "Colima Storage Alert"
                    content.body = "The profile '\(profile.name)' disk is \(Int(usage))% full."
                    let request = UNNotificationRequest(identifier: "colima_disk_\(profile.name)", content: content, trigger: nil)
                    try? await UNUserNotificationCenter.current().add(request)
                } else if usage < threshold - 5.0 {
                    notifiedProfiles.remove(profile.name)
                }
            }
        }
        profileDiskUsage = newDiskUsage
        
        colimaProfiles = profiles

        colimaError = error
        dockerContainers = await containers
        containerStats = await stats
        AppLogger.log("ViewModel refresh: got \(dockerContainers.count) containers from running profiles", level: .debug)
        isLoading = false
    }

    // Runs the throwing profile query and maps a failure to a trimmed message.
    // Returns ([], message) on failure and (profiles, nil) on success so refresh()
    // can update the profile list and the error banner atomically.
    private func fetchProfilesCapturingError() async -> ([ColimaProfile], String?) {
        do {
            return (try await dockerService.getColimaProfiles(), nil)
        } catch {
            let msg = (error as NSError).localizedDescription
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return ([], msg.isEmpty ? "colima list failed (exit code \((error as NSError).code))" : msg)
        }
    }

    func startColima(profile: String) async {
        _ = await dockerService.startColimaProfile(profile)
        await refresh()
    }

    func stopColima(profile: String) async {
        _ = await dockerService.stopColimaProfile(profile)
        await refresh()
    }

    func restartColima() async {
        _ = await dockerService.restartColima()
        await refresh()
    }

    func startContainer(name: String, profile: String) async {
        _ = await dockerService.startDockerContainer(name, profile: profile)
        await refresh()
    }

    func stopContainer(name: String, profile: String) async {
        _ = await dockerService.stopDockerContainer(name, profile: profile)
        await refresh()
    }

    func restartContainer(name: String, profile: String) async {
        _ = await dockerService.restartDockerContainer(name, profile: profile)
        await refresh()
    }

    // Returns nil on success, or a human-readable error message on failure.
    // `onLine` is forwarded to the underlying streaming subprocess so the
    // form can show live progress while the new VM boots (30-60s).
    func createProfile(
        name: String,
        cpus: Int? = nil,
        memory: String? = nil,
        disk: String? = nil,
        runtime: String? = nil,
        arch: String? = nil,
        onLine: ((String) -> Void)? = nil
    ) async -> String? {
        let err = await dockerService.createColimaProfile(
            name: name,
            cpus: cpus,
            memory: memory,
            disk: disk,
            runtime: runtime,
            arch: arch,
            onLine: onLine
        )
        await refresh()
        return err
    }

    
    func updateProfile(
        name: String,
        cpus: Int? = nil,
        memory: String? = nil,
        disk: String? = nil,
        runtime: String? = nil,
        arch: String? = nil,
        onLine: ((String) -> Void)? = nil
    ) async -> String? {
        let err = await dockerService.updateColimaProfile(
            name: name,
            cpus: cpus,
            memory: memory,
            disk: disk,
            runtime: runtime,
            arch: arch,
            onLine: onLine
        )
        await refresh()
        return err
    }

    func deleteProfile(name: String) async {
        _ = await dockerService.deleteColimaProfile(name)
        await refresh()
    }
}

struct DockerColimaView: View {
    @StateObject private var viewModel = DockerColimaViewModel()
    // NOTE: SwiftUI modal presentations (.sheet / .confirmationDialog / .alert)
    // inside MenuBarExtra silently freeze the menu because the modal can't
    // cleanly steal focus from the menu's transient host window. Both the
    // create-profile flow and delete-profile flow are presented via native
    // AppKit primitives instead:
    //   - Create:  NSWindow + NSHostingController (see ProfileWindowController)
    //   - Delete:  NSAlert.runModal() (see confirmAndDeleteProfile)
    // Previously this struct held @State for showCreateSheet, showDeleteConfirm,
    // profileToDelete, newProfileName/Cpus/Memory/Disk — all removed.

    private var groupedContainers: [String: [DockerContainer]] {
        Dictionary(grouping: viewModel.dockerContainers) { $0.colimaProfile }
    }

    // Use NSAlert (the codebase's established imperative-dialog pattern) instead of
    // SwiftUI .confirmationDialog. .confirmationDialog inside a MenuBarExtra menu
    // was freezing the entire menu when the modal tried to present, because the
    // modal can't steal focus cleanly from the menu's transient host window.
    private func confirmAndDeleteProfile(name: String) {
        let alert = NSAlert()
        alert.messageText = "Delete Colima profile '\(name)'?"
        alert.informativeText = "This will destroy the VM and all containers inside it. This cannot be undone."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        // Activate the app so the alert window appears in front of everything.
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return }
        Task { await viewModel.deleteProfile(name: name) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                // MARK: - Colima Profiles Section
                Text("COLIMA PROFILES")
                    .font(.caption)
                    .fontWeight(.bold)
                    .foregroundColor(.primary)

                if let colimaError = viewModel.colimaError {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Could not query Colima", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .fontWeight(.semibold)
                            .foregroundColor(.red)
                        Text(colimaError)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                } else if viewModel.colimaProfiles.isEmpty {
                    Text("No Colima profiles found")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.leading, 8)
                } else {
                    ForEach(viewModel.colimaProfiles) { profile in
                        let usage = viewModel.profileDiskUsage[profile.name] ?? 0.0
                        let threshold = PreferencesManager.shared.colimaDiskWarningThreshold
                        let isWarning = usage >= threshold - 10.0
                        let isCritical = usage >= threshold

                        HStack(spacing: 8) {
                            Circle()
                                .fill(profile.isRunning ? Color.blue : Color.gray)
                                .frame(width: 8, height: 8)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(profile.name)
                                    .font(.system(.body, design: .monospaced))
                                    .fontWeight(.medium)

                                if let usage = viewModel.profileDiskUsage[profile.name] {
                                    let threshold = PreferencesManager.shared.colimaDiskWarningThreshold
                                    Text("\(profile.cpus) CPU, \(profile.memory) • Disk: \(Int(usage))% full (\(profile.disk))")
                                        .font(.caption)
                                        .foregroundColor(usage >= threshold ? .red : (usage >= threshold - 10.0 ? .orange : .secondary))
                                } else {
                                    Text("\(profile.cpus) CPU, \(profile.memory) • Disk: \(profile.disk)")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }

                            Spacer()

                            Text(profile.status)
                                .font(.caption)
                                .foregroundColor(profile.isRunning ? .blue : .secondary)
                                .frame(minWidth: 60, alignment: .trailing)

                            HStack(spacing: 4) {
                                if profile.isRunning {
                                    Button("SSH") {
                                        openSSHInTerminal(profile: profile.name)
                                    }
                                    .buttonStyle(.borderless)
                                    .font(.caption)

                                    Button("Stop") {
                                        Task { await viewModel.stopColima(profile: profile.name) }
                                    }
                                    .buttonStyle(.borderless)
                                    .font(.caption)
                                    
                                    Button("Edit") {
                                        showUpdateProfileWindow(for: profile)
                                    }
                                    .buttonStyle(.borderless)
                                    .font(.caption)
                                } else {
                                    Button("Start") {
                                        Task { await viewModel.startColima(profile: profile.name) }
                                    }
                                    .buttonStyle(.borderless)
                                    .font(.caption)
                                    
                                    Button("Edit") {
                                        showUpdateProfileWindow(for: profile)
                                    }
                                    .buttonStyle(.borderless)
                                    .font(.caption)
                                }

                                Button("Delete") {
                                    // Use NSAlert directly — SwiftUI .confirmationDialog
                                    // in a MenuBarExtra was freezing the menu's interaction.
                                    confirmAndDeleteProfile(name: profile.name)
                                }
                                .buttonStyle(.borderless)
                                .font(.caption)
                                .foregroundColor(.red)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(isCritical ? Color.red.opacity(0.15) : (isWarning ? Color.orange.opacity(0.15) : Color.clear))
                        .cornerRadius(6)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(isCritical ? Color.red.opacity(0.6) : (isWarning ? Color.orange.opacity(0.6) : Color.clear), lineWidth: 1)
                        )
                        .padding(.horizontal, 4) // Add outer padding so border doesn't touch edges
                    }
                }

                HStack(spacing: 8) {
                    Button("Restart Active") {
                        Task { await viewModel.restartColima() }
                    }
                    .buttonStyle(.bordered)
                    .font(.caption)

                    Button("New Profile") {
                        // SwiftUI .sheet inside MenuBarExtra steals focus only
                        // partially, leaving the form's text fields inert.
                        // Present in a real NSWindow instead (same pattern as
                        // the Model Downloader window).
                        showCreateProfileWindow()
                    }
                    .buttonStyle(.bordered)
                    .font(.caption)

                    Button("Refresh") {
                        Task { await viewModel.refresh() }
                    }
                    .buttonStyle(.bordered)
                    .font(.caption)
                }
                .padding(.horizontal, 8)

                Divider()

                // MARK: - Docker Containers Section
                Text("DOCKER CONTAINERS")
                    .font(.caption)
                    .fontWeight(.bold)
                    .foregroundColor(.primary)

                if viewModel.colimaError != nil {
                    Text("Colima unavailable — see error above")
                        .font(.caption)
                        .foregroundColor(.orange)
                        .padding(.leading, 8)
                } else if viewModel.colimaProfiles.isEmpty {
                    Text("No Colima profiles found")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.leading, 8)
                } else {
                    // Show all profiles
                    ForEach(viewModel.colimaProfiles.sorted { $0.name < $1.name }) { profile in
                        HStack {
                            Text(profile.name.uppercased())
                                .font(.caption)
                                .fontWeight(.semibold)
                                .foregroundColor(.primary)

                            Spacer()

                            Text("\(groupedContainers[profile.name]?.count ?? 0) containers")
                                .font(.caption2)
                                .foregroundColor(profile.isRunning ? .secondary : .orange)
                        }
                        .padding(.leading, 8)
                        .padding(.top, 8)
                        .padding(.trailing, 8)

                        let profileContainers = groupedContainers[profile.name] ?? []
                        if !profile.isRunning {
                            Text("Profile is not running")
                                .font(.caption)
                                .foregroundColor(.orange)
                                .padding(.leading, 16)
                                .padding(.vertical, 4)
                        } else if profileContainers.isEmpty {
                            Text("No containers configured in this profile")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .padding(.leading, 16)
                                .padding(.vertical, 4)
                        } else {
                            ForEach(profileContainers) { container in
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(container.isRunning ? Color.blue : Color.gray)
                                        .frame(width: 8, height: 8)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(container.name)
                                            .font(.system(.body, design: .monospaced))
                                            .fontWeight(.medium)

                                        Text("\(container.image) [ID: \(container.id.prefix(12))]")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                            .lineLimit(1)

                                        // Port info: show actual ports, or "no port" in gray if empty
                                        let portText = container.ports.trimmingCharacters(in: .whitespacesAndNewlines)
                                        HStack(spacing: 4) {
                                            Image(systemName: portText.isEmpty ? "minus.circle" : "network")
                                                .font(.caption2)
                                                .foregroundColor(portText.isEmpty ? .secondary : .blue)
                                                .accessibilityHidden(true)
                                            Text(portText.isEmpty ? "no port" : portText)
                                                .font(.caption2)
                                                .foregroundColor(portText.isEmpty ? .secondary : .secondary)
                                                .lineLimit(1)
                                        }

                                        if let stats = viewModel.containerStats[container.name] {
                                            Text("CPU: \(stats.cpu, specifier: "%.1f")% | MEM: \(stats.memory)")
                                                .font(.caption2)
                                                .foregroundColor(.secondary)
                                        }
                                    }

                                    Spacer()

                                    Text(container.isRunning ? "Running" : "Stopped")
                                        .font(.caption)
                                        .foregroundColor(container.isRunning ? .blue : .secondary)
                                        .frame(minWidth: 60, alignment: .trailing)

                                    HStack(spacing: 4) {
                                        if container.isRunning {
                                            Button("Stop") {
                                                Task { await viewModel.stopContainer(name: container.name, profile: container.colimaProfile) }
                                            }
                                            .buttonStyle(.borderless)
                                            .font(.caption)

                                            Button("Restart") {
                                                Task { await viewModel.restartContainer(name: container.name, profile: container.colimaProfile) }
                                            }
                                            .buttonStyle(.borderless)
                                            .font(.caption)
                                        } else {
                                            Button("Start") {
                                                Task { await viewModel.startContainer(name: container.name, profile: container.colimaProfile) }
                                            }
                                            .buttonStyle(.borderless)
                                            .font(.caption)
                                        }
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                            }
                        }
                    }
                }

                if viewModel.isLoading {
                    HStack {
                        ProgressView()
                            .scaleEffect(0.7)
                        Text("Loading...")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(8)
                }
            }
            .padding(6)
        }
        .frame(minWidth: 400, minHeight: 300)
        .task {
            await viewModel.refresh()
            viewModel.startPolling()
        }
        .onDisappear {
            viewModel.stopPolling()
        }
        // No SwiftUI .sheet — the create form is presented in a real NSWindow
        // (see showCreateProfileWindow / ProfileForm below).
    }

    // MARK: - Create Profile Window (NSWindow-hosted to avoid MenuBarExtra .sheet freeze)

    // Open Terminal.app in a new window and run `colima ssh -p <profile>`.
    // Profile names are validated by Colima itself, but we additionally escape
    // any double quotes to keep the AppleScript string well-formed.
    private func openSSHInTerminal(profile: String) {
        let safe = profile.replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
        tell application "Terminal"
            activate
            do script "colima ssh -p \(safe)"
        end tell
        """
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", script]
        do {
            try task.run()
            AppLogger.log("Opened Terminal for SSH to colima profile: \(profile)", level: .info)
        } catch {
            AppLogger.log("Failed to open Terminal for SSH: \(error)", level: .error)
        }
    }

    private func showUpdateProfileWindow(for profile: ColimaProfile) {
        if let win = ProfileWindowController.shared.window {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        ProfileWindowController.shared.show(viewModel: viewModel, profileToEdit: profile)
    }

    private func showCreateProfileWindow() {
        // Reuse window if it's already open
        if let win = ProfileWindowController.shared.window {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        ProfileWindowController.shared.show(viewModel: viewModel)
    }
}

// MARK: - ProfileForm + window controller

// Marked `internal` (default access) instead of `private` so that
// `normalizeGiB` is testable from the test target via @testable import.
// ProfileForm is still only constructed within this file by
// ProfileWindowController, so the effective encapsulation is unchanged.
struct ProfileForm: View {
    @ObservedObject var viewModel: DockerColimaViewModel
    var onClose: () -> Void
    var profileToEdit: ColimaProfile?

    private var isEditing: Bool { profileToEdit != nil }

    private static let sourceDefault = "— Colima defaults —"
    private static let runtimeOptions = ["docker", "containerd"]
    private static let archOptions = ["aarch64", "x86_64"]

    @State private var profileName = ""
    @State private var sourceProfile: String = sourceDefault
    @State private var cpus = ""
    @State private var memory = ""
    @State private var disk = ""
    @State private var runtime = "docker"
    @State private var arch = "aarch64"
    @State private var isSubmitting = false
    @State private var errorMessage: String?
    @State private var progressLines: [String] = []
    @State private var submitTask: Task<Void, Never>?

    init(viewModel: DockerColimaViewModel, profileToEdit: ColimaProfile? = nil, onClose: @escaping () -> Void) {
        self.viewModel = viewModel
        self.profileToEdit = profileToEdit
        self.onClose = onClose
        
        _profileName = State(initialValue: profileToEdit?.name ?? "")
        _cpus = State(initialValue: (profileToEdit?.cpus ?? 0) > 0 ? String(profileToEdit!.cpus) : "")
        _memory = State(initialValue: profileToEdit != nil ? Self.normalizeGiB(profileToEdit!.memory) : "")
        _disk = State(initialValue: profileToEdit != nil ? Self.normalizeGiB(profileToEdit!.disk) : "")
        _runtime = State(initialValue: profileToEdit?.runtime.isEmpty == false ? profileToEdit!.runtime : "docker")
        _arch = State(initialValue: profileToEdit?.arch.isEmpty == false ? profileToEdit!.arch : "aarch64")
        
        _sourceProfile = State(initialValue: "— Colima defaults —")
        _isSubmitting = State(initialValue: false)
        _errorMessage = State(initialValue: nil)
        _progressLines = State(initialValue: [])
        _submitTask = State(initialValue: nil)
    }

    // Colima accepts memory as float GiB and disk as int GiB. Accept lenient
    // user input like "4G" / "4GiB" / "4 GB" and normalize to the bare number
    // that the colima CLI expects.
    // Marked `internal` (default) instead of `private` so the unit test target
    // can exercise it via @testable import.
    static func normalizeGiB(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let stripped = trimmed
            .replacingOccurrences(of: "GiB", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "GB", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "G", with: "", options: .caseInsensitive)
        return stripped.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Apply the picked source profile's spec to the form fields. The new VM
    // gets independent data; only resource flags are copied.
    private func applySourceProfile(_ name: String) {
        guard name != Self.sourceDefault,
              let p = viewModel.colimaProfiles.first(where: { $0.name == name }) else {
            return
        }
        cpus = p.cpus > 0 ? String(p.cpus) : ""
        memory = Self.normalizeGiB(p.memory)
        disk = Self.normalizeGiB(p.disk)
        if Self.runtimeOptions.contains(p.runtime) { runtime = p.runtime }
        if Self.archOptions.contains(p.arch) { arch = p.arch }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {

            Text(isEditing ? "Edit Colima Profile" : "Create Colima Profile")
                .font(.headline)

            VStack(alignment: .leading, spacing: 8) {
                Text("Profile Name").font(.caption).fontWeight(.semibold)
                TextField("e.g., my-profile", text: $profileName)
                    .textFieldStyle(.roundedBorder)
                    .disabled(isSubmitting || isEditing)

                Text("Copy spec from (optional)").font(.caption).fontWeight(.semibold)
                Picker("", selection: $sourceProfile) {
                    Text(Self.sourceDefault).tag(Self.sourceDefault)
                    ForEach(viewModel.colimaProfiles.map { $0.name }, id: \.self) { name in
                        Text(name).tag(name)
                    }
                }
                .labelsHidden()
                .disabled(isSubmitting)
                .onChange(of: sourceProfile) { newValue in
                    applySourceProfile(newValue)
                }

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("CPUs").font(.caption).fontWeight(.semibold)
                        TextField("2", text: $cpus)
                            .textFieldStyle(.roundedBorder)
                            .disabled(isSubmitting)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Memory (GiB)").font(.caption).fontWeight(.semibold)
                        TextField("2", text: $memory)
                            .textFieldStyle(.roundedBorder)
                            .disabled(isSubmitting)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Disk (GiB)").font(.caption).fontWeight(.semibold)
                        TextField("100", text: $disk)
                            .textFieldStyle(.roundedBorder)
                            .disabled(isSubmitting)
                    }
                }

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Runtime").font(.caption).fontWeight(.semibold)
                        Picker("", selection: $runtime) {
                            ForEach(Self.runtimeOptions, id: \.self) { Text($0).tag($0) }
                        }
                        .labelsHidden()
                        .disabled(isSubmitting)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Architecture").font(.caption).fontWeight(.semibold)
                        Picker("", selection: $arch) {
                            ForEach(Self.archOptions, id: \.self) { Text($0).tag($0) }
                        }
                        .labelsHidden()
                        .disabled(isSubmitting)
                    }
                }
            }

            if isSubmitting || !progressLines.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        if isSubmitting {
                            ProgressView().scaleEffect(0.6)
                        }
                        Text(isSubmitting ? "Creating VM (can take 30–60s)…" : "Output")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 1) {
                                ForEach(Array(progressLines.enumerated()), id: \.offset) { idx, line in
                                    Text(line)
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundColor(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .id(idx)
                                }
                            }
                            .padding(6)
                        }
                        .frame(height: 100)
                        .background(Color(NSColor.textBackgroundColor).opacity(0.5))
                        .cornerRadius(4)
                        .onChange(of: progressLines.count) { newCount in
                            if newCount > 0 {
                                proxy.scrollTo(newCount - 1, anchor: .bottom)
                            }
                        }
                    }
                }
            }

            if let errorMessage = errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 12) {
                // Cancel is always enabled. If a create is in progress, cancelling
                // also sends SIGTERM to the colima subprocess via the Task
                // cancellation chain (see DockerService.runCommandStreaming).
                Button("Cancel") {
                    submitTask?.cancel()
                    onClose()
                }
                .buttonStyle(.bordered)

                if isEditing, let oldDiskStr = profileToEdit?.disk, let oldDisk = Int(Self.normalizeGiB(oldDiskStr)), let newDiskInt = Int(Self.normalizeGiB(disk)), newDiskInt > 0, newDiskInt < oldDisk {
                    Text("⚠️ Cannot shrink disk below \(oldDisk) GB")
                        .font(.caption)
                        .foregroundColor(.red)
                }

                Button(isSubmitting ? (isEditing ? "Updating…" : "Creating…") : (isEditing ? "Update VM" : "Create")) {
                    let cpusInt = Int(cpus.trimmingCharacters(in: .whitespacesAndNewlines))
                    let memoryArg = Self.normalizeGiB(memory)
                    let diskArg = Self.normalizeGiB(disk)
                    isSubmitting = true
                    errorMessage = nil
                    progressLines = []
                    submitTask = Task {
                        let err: String?
                        if isEditing {
                            err = await viewModel.updateProfile(
                                name: profileName.trimmingCharacters(in: .whitespacesAndNewlines),
                                cpus: cpusInt,
                                memory: memoryArg.isEmpty ? nil : memoryArg,
                                disk: diskArg.isEmpty ? nil : diskArg,
                                runtime: runtime,
                                arch: arch,
                                onLine: { line in
                                    progressLines.append(line)
                                }
                            )
                        } else {
                            err = await viewModel.createProfile(
                                name: profileName.trimmingCharacters(in: .whitespacesAndNewlines),
                                cpus: cpusInt,
                                memory: memoryArg.isEmpty ? nil : memoryArg,
                                disk: diskArg.isEmpty ? nil : diskArg,
                                runtime: runtime,
                                arch: arch,
                                onLine: { line in
                                    progressLines.append(line)
                                }
                            )
                        }
                        // If the user clicked Cancel, the form is closing — skip
                        // the UI state update (it would target a dismissed view).
                        if Task.isCancelled { return }
                        await MainActor.run {
                            isSubmitting = false
                            if let err = err {
                                errorMessage = err
                            } else {
                                onClose()
                            }
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(profileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSubmitting || (isEditing && (Int(Self.normalizeGiB(disk)) ?? 0) > 0 && (Int(Self.normalizeGiB(disk)) ?? 0) < (Int(Self.normalizeGiB(profileToEdit?.disk ?? "")) ?? 0)))
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 8)

            Spacer()
        }
        .padding(16)
        .frame(width: 460, height: 560)
    }
}

private final class ProfileWindowController: NSObject, NSWindowDelegate {
    static let shared = ProfileWindowController()
    var window: NSWindow?

    func show(viewModel: DockerColimaViewModel, profileToEdit: ColimaProfile? = nil) {
        let form = ProfileForm(viewModel: viewModel, profileToEdit: profileToEdit) { [weak self] in
            self?.close()
        }
        let hostingController = NSHostingController(rootView: form)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 560),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = profileToEdit != nil ? "Edit Colima Profile" : "New Colima Profile"
        win.contentViewController = hostingController
        win.center()
        win.delegate = self
        win.isReleasedWhenClosed = false
        win.level = .floating
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = win
    }

    func close() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        self.window = nil
    }
}

// MARK: - Previews
//
// Per docs/SWIFT-AGENT-STANDARD.md §7.5 — reusable views should include
// previews for relevant states. ProfileForm covers two cleanly here:
// empty form and populated-view-model (which makes the "Copy spec from"
// dropdown have options). The submitting-with-progress and error states
// require mutation of ProfileForm's private `@State` (isSubmitting,
// errorMessage, progressLines); accessing those from outside the type
// would need a preview-only internal initializer. Tracked as a small
// follow-up rather than reshaping the form's API for previews.

#if DEBUG
@MainActor
private func previewViewModel(withProfiles profiles: [ColimaProfile] = []) -> DockerColimaViewModel {
    let vm = DockerColimaViewModel()
    vm.colimaProfiles = profiles
    return vm
}

#Preview("ProfileForm — empty") {
    ProfileForm(
        viewModel: previewViewModel(),
        profileToEdit: nil,
        onClose: {}
    )
}

#Preview("ProfileForm — with source profiles") {
    ProfileForm(
        viewModel: previewViewModel(withProfiles: [
            ColimaProfile(
                id: "app",
                name: "app",
                status: "Running",
                arch: "aarch64",
                cpus: 6,
                memory: "16GiB",
                disk: "100GiB",
                runtime: "docker"
            ),
            ColimaProfile(
                id: "backups",
                name: "backups",
                status: "Running",
                arch: "aarch64",
                cpus: 1,
                memory: "2GiB",
                disk: "100GiB",
                runtime: "docker"
            ),
        ]),
        profileToEdit: nil,
        onClose: {}
    )
}
#endif
