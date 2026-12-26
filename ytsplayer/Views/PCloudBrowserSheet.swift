// PCloudBrowserSheet.swift
// ytsplayer

import SwiftUI
import AppKit

private struct PCloudFolderBreadcrumb: Identifiable, Equatable {
    let folderId: String
    let name: String

    var id: String { folderId }
}

private func pCloudRegionLabel(_ region: PCloudRegion) -> String {
    switch region {
    case .us: return "US / Global (api.pcloud.com)"
    case .eu: return "Europe (eapi.pcloud.com)"
    }
}

private func isSupportedCloudAudioFile(_ filename: String) -> Bool {
    let ext = (filename as NSString).pathExtension.lowercased()
    return !ext.isEmpty && supportedAudioExtensions.contains(ext)
}

/// Compact vector pCloud brand mark (single-tone monochrome cloud with centered "P").
struct PCloudLogoMark: View {
    var size: CGFloat = 18

    var body: some View {
        ZStack {
            Image(systemName: "cloud.fill")
                .resizable()
                .scaledToFit()
                .foregroundStyle(.primary.opacity(0.85))
            Text("P")
                .font(.system(size: size * 0.48, weight: .heavy, design: .rounded))
                .foregroundStyle(Color(NSColor.windowBackgroundColor))
                .offset(y: size * 0.07)
        }
        .frame(width: size * 1.25, height: size)
        .accessibilityHidden(true)
    }
}

// MARK: - OAuth Connect & Folder Browser Sheet

struct PCloudOAuthConnectSheet: View {
    @ObservedObject var libraryVM: LibraryViewModel
    var onCredentialsChanged: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss

    @State private var selectedRegion: PCloudRegion = .us
    @State private var customClientIDInput: String = PCloudTokenStore.shared.customClientID ?? ""
    @State private var isClientIDExpanded: Bool = PCloudTokenStore.shared.resolvedClientID() == nil
    @State private var credentials: PCloudAccountCredentials? = try? PCloudTokenStore.shared.loadActiveCredentials()
    @State private var isAuthenticating: Bool = false

    @State private var breadcrumbs: [PCloudFolderBreadcrumb] = [
        PCloudFolderBreadcrumb(folderId: "0", name: "Root")
    ]
    @State private var entries: [PCloudRemoteEntry] = []
    @State private var isLoadingFolder: Bool = false
    @State private var folderLoadError: String? = nil
    @State private var folderLoadWasInvalidToken: Bool = false
    @State private var folderLoadGeneration: Int = 0
    @State private var folderLoadTask: Task<Void, Never>? = nil

    @State private var addingFolderId: String? = nil
    @State private var errorAlertTitle: String = "pCloud Error"
    @State private var errorAlertMessage: String = ""
    @State private var isShowingErrorAlert: Bool = false

    private var currentBreadcrumb: PCloudFolderBreadcrumb {
        breadcrumbs.last ?? PCloudFolderBreadcrumb(folderId: "0", name: "Root")
    }

    private var subfolders: [PCloudRemoteEntry] {
        entries
            .filter(\.isFolder)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var audioFiles: [PCloudRemoteEntry] {
        entries
            .filter { !$0.isFolder && isSupportedCloudAudioFile($0.name) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var nonAudioFileCount: Int {
        entries.filter { !$0.isFolder && !isSupportedCloudAudioFile($0.name) }.count
    }

    private var effectiveClientID: String? {
        let trimmed = customClientIDInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        return PCloudTokenStore.shared.resolvedClientID()
    }

    var body: some View {
        VStack(spacing: 0) {
            headerView
            Divider()

            if let creds = credentials {
                connectedBrowserBody(creds: creds)
            } else {
                disconnectedSignInBody
            }
        }
        .frame(width: 580, height: credentials == nil ? 430 : 560)
        .background(Color(NSColor.windowBackgroundColor))
        .onAppear {
            syncInitialState()
        }
        .onDisappear {
            folderLoadTask?.cancel()
            if isAuthenticating {
                PCloudOAuthManager.shared.cancelSignIn()
            }
        }
        .alert(errorAlertTitle, isPresented: $isShowingErrorAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorAlertMessage)
        }
    }

    // MARK: - Header

    private var headerView: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(credentials == nil ? "pCloud" : "pCloud Folders")
                    .font(.system(size: 15, weight: .semibold))
                Text(credentials == nil
                     ? "Sign in to stream folders directly from your account."
                     : "Select a folder to add to your library.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(Color.primary.opacity(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Close")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    // MARK: - Disconnected State

    private var disconnectedSignInBody: some View {
        VStack(spacing: 0) {
            Form {
                Section("pCloud Cluster Region") {
                    Picker("Region", selection: $selectedRegion) {
                        ForEach(PCloudRegion.allCases, id: \.self) { region in
                            Text(pCloudRegionLabel(region)).tag(region)
                        }
                    }
                    .disabled(isAuthenticating)

                    Text("Select US / Global for standard accounts or Europe if your pCloud account is hosted in the EU data center.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Section {
                    DisclosureGroup(isExpanded: $isClientIDExpanded) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                TextField("Custom OAuth Client ID", text: $customClientIDInput)
                                    .textFieldStyle(.roundedBorder)
                                    .disabled(isAuthenticating)
                                    .onChange(of: customClientIDInput) { _, newValue in
                                        PCloudTokenStore.shared.setCustomClientID(newValue)
                                    }

                                if PCloudTokenStore.shared.infoPlistClientID != nil,
                                   !customClientIDInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Button("Reset") {
                                        customClientIDInput = ""
                                        PCloudTokenStore.shared.setCustomClientID(nil)
                                    }
                                    .controlSize(.small)
                                    .disabled(isAuthenticating)
                                }
                            }

                            if let resolved = effectiveClientID {
                                Text("Active: \(resolved)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            } else {
                                Text("No OAuth Client ID configured.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                Text("Register a desktop OAuth app at docs.pcloud.com/my_apps with redirect URI ympro://oauth if you are supplying your own Client ID.")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)

                                HStack(spacing: 12) {
                                    if let docsURL = URL(string: "https://docs.pcloud.com/my_apps/") {
                                        Link("Open docs.pcloud.com/my_apps", destination: docsURL)
                                            .font(.system(size: 10.5, weight: .medium))
                                    }

                                    Button("Copy ympro://oauth") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(PCloudOAuthManager.redirectURI, forType: .string)
                                    }
                                    .font(.system(size: 10.5, weight: .medium))
                                    .buttonStyle(.link)
                                }
                            }
                        }
                        .padding(.top, 6)
                    } label: {
                        HStack(spacing: 8) {
                            Text("OAuth Client ID")
                                .font(.system(size: 12.5, weight: .medium))
                            Spacer()
                            Text(effectiveClientID == nil ? "Required" : (customClientIDInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Default" : "Custom"))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack(spacing: 10) {
                if isAuthenticating {
                    ProgressView()
                        .controlSize(.small)
                    Text("Waiting for pCloud browser authorization…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Button("Cancel Sign-In") {
                        PCloudOAuthManager.shared.cancelSignIn()
                    }
                    .controlSize(.small)
                }

                Spacer()

                Button("Close") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    connectAccount()
                } label: {
                    Text(isAuthenticating ? "Connecting…" : "Connect pCloud Account")
                        .fontWeight(.semibold)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isAuthenticating)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
    }

    // MARK: - Connected Browser State

    private func connectedBrowserBody(creds: PCloudAccountCredentials) -> some View {
        VStack(spacing: 0) {
            // Account status bar
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(creds.email ?? "pCloud Account")
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                    Text(creds.region == .us ? "US" : "EU")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button("Sign Out") {
                    signOut(userId: creds.userId)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(addingFolderId != nil)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(Color.primary.opacity(0.025))

            Divider()

            // Breadcrumb & navigation bar
            HStack(spacing: 8) {
                Button {
                    navigateBack()
                } label: {
                    Label("Back", systemImage: "chevron.left")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(breadcrumbs.count <= 1 || isLoadingFolder || addingFolderId != nil)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(Array(breadcrumbs.enumerated()), id: \.element.id) { index, crumb in
                            if index > 0 {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            Button {
                                navigateToBreadcrumb(at: index)
                            } label: {
                                Text(crumb.name)
                                    .font(.system(size: 11.5, weight: index == breadcrumbs.count - 1 ? .semibold : .regular))
                                    .foregroundStyle(index == breadcrumbs.count - 1 ? .primary : .secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(
                                        index == breadcrumbs.count - 1
                                            ? Color.primary.opacity(0.07)
                                            : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    )
                            }
                            .buttonStyle(.plain)
                            .disabled(index == breadcrumbs.count - 1 || isLoadingFolder || addingFolderId != nil)
                        }
                    }
                }

                Spacer(minLength: 6)

                Button {
                    startLoadingFolder(folderId: currentBreadcrumb.folderId, creds: creds)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isLoadingFolder || addingFolderId != nil)
                .help("Reload")
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)

            // Current folder summary strip
            HStack(spacing: 8) {
                Text("\(subfolders.count) subfolder\(subfolders.count == 1 ? "" : "s") · \(audioFiles.count) audio file\(audioFiles.count == 1 ? "" : "s")")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)

                if !audioFiles.isEmpty {
                    let totalAudioBytes = audioFiles.reduce(Int64(0)) { $0 + max(0, $1.size) }
                    if totalAudioBytes > 0 {
                        Text("(\(ByteCountFormatter.string(fromByteCount: totalAudioBytes, countStyle: .file)))")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                    }
                }

                Spacer()

                if nonAudioFileCount > 0 {
                    Text("\(nonAudioFileCount) non-audio skipped")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 6)

            Divider()

            // Directory Listing
            folderListContent(creds: creds)

            Divider()

            // Footer actions
            HStack(spacing: 10) {
                if addingFolderId != nil {
                    ProgressView()
                        .controlSize(.small)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Adding & syncing folder…")
                            .font(.system(size: 11.5, weight: .medium))
                        if libraryVM.isScanning && libraryVM.scanner.totalCount > 0 {
                            Text("\(libraryVM.scanner.scannedCount) / \(libraryVM.scanner.totalCount) tracks")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text(currentBreadcrumb.name)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer()

                Button("Cancel") {
                    dismiss()
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)

                Button {
                    let targetName = currentBreadcrumb.folderId == "0" ? "pCloud" : currentBreadcrumb.name
                    addFolderToLibrary(creds: creds, folderId: currentBreadcrumb.folderId, folderName: targetName)
                } label: {
                    Text(isSourceAlreadyAdded(userId: creds.userId, folderId: currentBreadcrumb.folderId)
                         ? "Re-sync Folder"
                         : "Add Folder")
                        .fontWeight(.medium)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isLoadingFolder || addingFolderId != nil)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
    }

    @ViewBuilder
    private func folderListContent(creds: PCloudAccountCredentials) -> some View {
        if isLoadingFolder {
            VStack(spacing: 10) {
                ProgressView()
                Text("Loading pCloud folder…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorText = folderLoadError {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 22))
                    .foregroundStyle(.secondary)
                Text(errorText)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)

                HStack(spacing: 10) {
                    Button("Retry") {
                        startLoadingFolder(folderId: currentBreadcrumb.folderId, creds: creds)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if folderLoadWasInvalidToken {
                        Button("Sign Out") {
                            signOut(userId: creds.userId)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if subfolders.isEmpty && audioFiles.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "folder")
                    .font(.system(size: 26))
                    .foregroundStyle(.tertiary)
                Text("This folder has no subfolders or supported audio files.")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                if !subfolders.isEmpty {
                    Section("Folders") {
                        ForEach(subfolders) { folder in
                            let folderId = folder.folderId ?? folder.fileId
                            let alreadyAdded = !folderId.isEmpty && isSourceAlreadyAdded(userId: creds.userId, folderId: folderId)
                            HStack(spacing: 10) {
                                Button {
                                    navigateInto(folder)
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "folder")
                                            .font(.system(size: 12.5))
                                            .foregroundStyle(.secondary)
                                        Text(folder.name)
                                            .font(.system(size: 12.5, weight: .medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer()
                                        if alreadyAdded {
                                            Text("Added")
                                                .font(.system(size: 11))
                                                .foregroundStyle(.secondary)
                                        }
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(folderId.isEmpty || isLoadingFolder || addingFolderId != nil)

                                Button {
                                    addFolderToLibrary(creds: creds, folderId: folderId, folderName: folder.name)
                                } label: {
                                    if addingFolderId == folderId {
                                        ProgressView()
                                            .controlSize(.small)
                                    } else {
                                        Text(alreadyAdded ? "Sync" : "Add")
                                            .font(.system(size: 11, weight: .medium))
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(folderId.isEmpty || isLoadingFolder || addingFolderId != nil)
                                .help(alreadyAdded ? "Re-sync \"\(folder.name)\"" : "Add \"\(folder.name)\" to Library")
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                if !audioFiles.isEmpty {
                    Section("Audio Files in This Folder (\(audioFiles.count))") {
                        ForEach(audioFiles) { file in
                            HStack(spacing: 8) {
                                Image(systemName: "music.note")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 16)
                                Text(file.name)
                                    .font(.system(size: 12))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                let ext = (file.name as NSString).pathExtension.uppercased()
                                if !ext.isEmpty {
                                    Text(ext)
                                        .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.primary.opacity(0.06), in: Capsule())
                                }
                                if file.size > 0 {
                                    Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.tertiary)
                                        .monospacedDigit()
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.inset)
        }
    }

    // MARK: - Actions

    private func syncInitialState() {
        customClientIDInput = PCloudTokenStore.shared.customClientID ?? ""
        let active = try? PCloudTokenStore.shared.loadActiveCredentials()
        credentials = active
        isClientIDExpanded = PCloudTokenStore.shared.resolvedClientID() == nil

        if let active {
            selectedRegion = active.region
            breadcrumbs = [PCloudFolderBreadcrumb(folderId: "0", name: "Root")]
            startLoadingFolder(folderId: "0", creds: active)
        }
    }

    private func connectAccount() {
        guard !isAuthenticating else { return }
        let trimmedOverride = customClientIDInput.trimmingCharacters(in: .whitespacesAndNewlines)
        PCloudTokenStore.shared.setCustomClientID(trimmedOverride.isEmpty ? nil : trimmedOverride)

        isAuthenticating = true
        Task {
            defer { isAuthenticating = false }
            do {
                let creds = try await PCloudOAuthManager.shared.signIn(
                    region: selectedRegion,
                    clientIDOverride: trimmedOverride.isEmpty ? nil : trimmedOverride
                )
                credentials = creds
                breadcrumbs = [PCloudFolderBreadcrumb(folderId: "0", name: "Root")]
                entries = []
                folderLoadError = nil
                folderLoadWasInvalidToken = false
                onCredentialsChanged?()
                startLoadingFolder(folderId: "0", creds: creds)
            } catch {
                if let apiError = error as? PCloudAPIError, apiError == .missingClientID {
                    isClientIDExpanded = true
                }
                presentError(title: "pCloud Sign-In", message: error.localizedDescription)
            }
        }
    }

    private func signOut(userId: String) {
        folderLoadTask?.cancel()
        libraryVM.disconnectPCloudAccount(userId: userId)
        credentials = nil
        entries = []
        folderLoadError = nil
        folderLoadWasInvalidToken = false
        breadcrumbs = [PCloudFolderBreadcrumb(folderId: "0", name: "Root")]
        onCredentialsChanged?()
    }

    private func navigateInto(_ entry: PCloudRemoteEntry) {
        guard entry.isFolder else { return }
        let targetId = entry.folderId ?? entry.fileId
        guard !targetId.isEmpty, let creds = credentials else { return }
        breadcrumbs.append(PCloudFolderBreadcrumb(folderId: targetId, name: entry.name))
        startLoadingFolder(folderId: targetId, creds: creds)
    }

    private func navigateBack() {
        guard breadcrumbs.count > 1, let creds = credentials else { return }
        breadcrumbs.removeLast()
        startLoadingFolder(folderId: currentBreadcrumb.folderId, creds: creds)
    }

    private func navigateToBreadcrumb(at index: Int) {
        guard index >= 0, index < breadcrumbs.count - 1, let creds = credentials else { return }
        breadcrumbs = Array(breadcrumbs.prefix(index + 1))
        startLoadingFolder(folderId: currentBreadcrumb.folderId, creds: creds)
    }

    private func startLoadingFolder(folderId: String, creds: PCloudAccountCredentials) {
        folderLoadTask?.cancel()
        folderLoadGeneration += 1
        let generation = folderLoadGeneration
        isLoadingFolder = true
        folderLoadError = nil
        folderLoadWasInvalidToken = false

        folderLoadTask = Task {
            do {
                let result = try await PCloudAPIClient.shared.listFolder(
                    apiHost: creds.apiHost,
                    accessToken: creds.accessToken,
                    folderId: folderId,
                    recursive: false
                )
                guard !Task.isCancelled, generation == folderLoadGeneration else { return }
                entries = result.entries
                isLoadingFolder = false
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, generation == folderLoadGeneration else { return }
                if let apiError = error as? PCloudAPIError, apiError == .invalidToken {
                    folderLoadWasInvalidToken = true
                }
                folderLoadError = error.localizedDescription
                isLoadingFolder = false
            }
        }
    }

    private func addFolderToLibrary(
        creds: PCloudAccountCredentials,
        folderId: String,
        folderName: String
    ) {
        guard addingFolderId == nil, !folderId.isEmpty else { return }
        addingFolderId = folderId
        Task {
            defer { addingFolderId = nil }
            do {
                _ = try await libraryVM.addCloudOAuthFolder(
                    credentials: creds,
                    folderId: folderId,
                    folderName: folderName
                )
                onCredentialsChanged?()
                dismiss()
            } catch {
                presentError(title: "Failed to Add pCloud Folder", message: error.localizedDescription)
            }
        }
    }

    private func isSourceAlreadyAdded(userId: String, folderId: String) -> Bool {
        libraryVM.cloudSources.contains {
            $0.providerKind == .pcloudOAuth &&
            $0.accountId == userId &&
            $0.rootIdentifier == folderId
        }
    }

    private func presentError(title: String, message: String) {
        errorAlertTitle = title
        errorAlertMessage = message
        isShowingErrorAlert = true
    }
}

// MARK: - Public Share Link Sheet

struct PCloudPublicLinkSheet: View {
    @ObservedObject var libraryVM: LibraryViewModel
    @Environment(\.dismiss) private var dismiss

    private struct PreviewResult: Equatable {
        let inputSnapshot: String
        let code: String
        let apiHost: String
        let rootName: String
        let audioFileCount: Int
        let folderCount: Int
        let totalAudioBytes: Int64
        let sampleAudioNames: [String]

        var region: PCloudRegion {
            PCloudRegion(host: apiHost) ?? .us
        }
    }

    @State private var rawURLInput: String = ""
    @State private var isPreviewing: Bool = false
    @State private var isAdding: Bool = false
    @State private var previewResult: PreviewResult? = nil
    @State private var errorMessage: String? = nil
    @State private var previewTask: Task<Void, Never>? = nil

    private var trimmedInput: String {
        rawURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Add Share Link")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Stream a public pCloud folder link without signing in.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Color.primary.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Close")
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Input Section
                    VStack(alignment: .leading, spacing: 6) {
                        Text("pCloud Share URL or Code")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)

                        HStack(spacing: 8) {
                            TextField("https://u.pcloud.link/publink/show?code=... or http://u.pc.cd/...", text: $rawURLInput)
                                .textFieldStyle(.roundedBorder)
                                .disabled(isAdding)
                                .onSubmit {
                                    previewShareLink()
                                }
                                .onChange(of: rawURLInput) { _, newValue in
                                    errorMessage = nil
                                    if previewResult?.inputSnapshot != newValue {
                                        previewResult = nil
                                    }
                                }

                            if !rawURLInput.isEmpty && !isAdding {
                                Button {
                                    rawURLInput = ""
                                    previewResult = nil
                                    errorMessage = nil
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("Clear URL")
                            }

                            Button {
                                previewShareLink()
                            } label: {
                                if isPreviewing {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Text("Preview")
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(trimmedInput.isEmpty || isPreviewing || isAdding)
                        }

                        Text("Supports u.pc.cd, u.pcloud.link, e.pcloud.link, my.pcloud.com, e.pcloud.com links, or raw share codes.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }

                    // Preview Result
                    if let preview = previewResult {
                        previewCard(preview)
                    }

                    // Error Message
                    if let errorMessage, !errorMessage.isEmpty {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .padding(.top, 1)
                            Text(errorMessage)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.primary.opacity(0.88))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .padding(10)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(Color.primary.opacity(0.14), lineWidth: 0.75)
                        )
                    }

                    // Traffic & Read-Only Notice
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .padding(.top, 1)

                        VStack(alignment: .leading, spacing: 3) {
                            Text("Read-Only & Bandwidth Limits")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.primary)

                            Text("pCloud limits shared link traffic (50 GB/mo Free, 1 TB/mo Premium). Metadata edits for share links stay local.")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineSpacing(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Color.primary.opacity(0.10), lineWidth: 0.75)
                    )
                }
                .padding(18)
            }

            Divider()

            // Footer
            HStack(spacing: 10) {
                if isAdding {
                    ProgressView()
                        .controlSize(.small)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Adding & syncing share link…")
                            .font(.system(size: 11.5, weight: .medium))
                        if libraryVM.isScanning && libraryVM.scanner.totalCount > 0 {
                            Text("\(libraryVM.scanner.scannedCount) / \(libraryVM.scanner.totalCount) tracks")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Spacer()

                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    addAndSyncFolder()
                } label: {
                    Text(isAdding ? "Syncing…" : "Add & Sync Folder")
                        .fontWeight(.semibold)
                }
                .buttonStyle(.borderedProminent)
                .disabled(trimmedInput.isEmpty || isAdding || isPreviewing)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(width: 540, height: 420)
        .background(Color(NSColor.windowBackgroundColor))
        .onDisappear {
            previewTask?.cancel()
        }
    }

    private func previewCard(_ preview: PreviewResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "folder")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                Text(preview.rootName)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text(preview.region == .us ? "US" : "EU")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                Label("\(preview.audioFileCount) audio file\(preview.audioFileCount == 1 ? "" : "s")", systemImage: "music.note")
                    .font(.system(size: 11.5, weight: .medium))

                if preview.folderCount > 0 {
                    Label("\(preview.folderCount) folder\(preview.folderCount == 1 ? "" : "s")", systemImage: "folder")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                if preview.totalAudioBytes > 0 {
                    Text(ByteCountFormatter.string(fromByteCount: preview.totalAudioBytes, countStyle: .file))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Text("Code: \(preview.code)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }

            if !preview.sampleAudioNames.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(preview.sampleAudioNames, id: \.self) { name in
                        Text("• \(name)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if preview.audioFileCount > preview.sampleAudioNames.count {
                        Text("…and \(preview.audioFileCount - preview.sampleAudioNames.count) more")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.top, 2)
            } else {
                Text("No supported audio files detected in this share link.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.primary.opacity(0.10), lineWidth: 1)
        )
    }

    // MARK: - Actions

    private func previewShareLink() {
        let input = trimmedInput
        guard !input.isEmpty, !isPreviewing, !isAdding else { return }

        errorMessage = nil
        previewResult = nil
        isPreviewing = true

        previewTask?.cancel()
        previewTask = Task {
            defer { isPreviewing = false }
            do {
                let target = try PCloudPubLinkTarget.parse(input)
                let response = try await PCloudAPIClient.shared.showPubLink(target: target)
                guard !Task.isCancelled else { return }

                let audioEntries = response.entries
                    .filter { !$0.isFolder && isSupportedCloudAudioFile($0.name) }
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                let folderCount = response.entries.filter(\.isFolder).count
                let totalBytes = audioEntries.reduce(Int64(0)) { $0 + max(0, $1.size) }

                previewResult = PreviewResult(
                    inputSnapshot: rawURLInput,
                    code: response.code,
                    apiHost: response.apiHost,
                    rootName: response.rootName,
                    audioFileCount: audioEntries.count,
                    folderCount: folderCount,
                    totalAudioBytes: totalBytes,
                    sampleAudioNames: Array(audioEntries.prefix(3).map(\.name))
                )
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func addAndSyncFolder() {
        let input = trimmedInput
        guard !input.isEmpty, !isAdding else { return }

        previewTask?.cancel()
        errorMessage = nil
        isAdding = true

        Task {
            defer { isAdding = false }
            do {
                _ = try await libraryVM.addCloudPublicLink(input)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Shared Cloud Location Helpers & Menus

enum CloudLocationHelper {
    @MainActor
    static func openFolderInPCloudWeb(forVirtualPath virtualPath: String) {
        let trimmed = virtualPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = CloudMediaURI.parse(trimmed),
              let source = try? AppDatabase.shared.fetchCloudSource(id: parsed.sourceId) else {
            return
        }

        let targetURL: URL?
        switch source.providerKind {
        case .pcloudPubLink:
            targetURL = PCloudAPIClient.webPubLinkURL(
                targetOrCode: source.rootIdentifier,
                apiHost: source.apiHost
            )
        case .pcloudOAuth:
            targetURL = PCloudAPIClient.webFolderURL(
                apiHost: source.apiHost,
                folderId: source.rootIdentifier
            )
        case nil:
            targetURL = nil
        }

        if let targetURL {
            NSWorkspace.shared.open(targetURL)
        }
    }

    @MainActor
    static func copyCloudURI(_ uri: String) {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(trimmed, forType: .string)
    }

    @MainActor
    static func appendLocationMenuItems(
        to menu: NSMenu,
        for track: TrackViewModel,
        playbackVM: PlaybackViewModel?,
        makeItem: (String, String, @escaping () -> Void) -> NSMenuItem
    ) {
        if track.isCloudTrack {
            menu.addItem(makeItem("Open Folder in pCloud Web", "safari") {
                if let playbackVM {
                    playbackVM.openInPCloudWeb(for: track)
                } else {
                    openFolderInPCloudWeb(forVirtualPath: track.filePath)
                }
            })

            if let cachedURL = playbackVM?.cachedCloudAudioURL(for: track) {
                menu.addItem(makeItem("Reveal Cached Audio in Finder", "folder") {
                    PlaybackViewModel.showInFinder(path: cachedURL.path)
                })
            }

            menu.addItem(makeItem("Copy Cloud URI", "doc.on.doc") {
                if let playbackVM {
                    playbackVM.copyCloudURI(for: track)
                } else {
                    copyCloudURI(track.filePath)
                }
            })
        } else {
            menu.addItem(makeItem("Show in Finder", "folder") {
                PlaybackViewModel.showInFinder(path: track.filePath)
            })
        }
    }
}

struct CloudTrackLocationMenuItems: View {
    let track: TrackViewModel
    var playbackVM: PlaybackViewModel? = nil

    var body: some View {
        if track.isCloudTrack {
            Button {
                if let playbackVM {
                    playbackVM.openInPCloudWeb(for: track)
                } else {
                    CloudLocationHelper.openFolderInPCloudWeb(forVirtualPath: track.filePath)
                }
            } label: {
                Label("Open Folder in pCloud Web", systemImage: "safari")
            }

            if let cachedURL = playbackVM?.cachedCloudAudioURL(for: track) {
                Button {
                    PlaybackViewModel.showInFinder(path: cachedURL.path)
                } label: {
                    Label("Reveal Cached Audio in Finder", systemImage: "folder")
                }
            }

            Button {
                if let playbackVM {
                    playbackVM.copyCloudURI(for: track)
                } else {
                    CloudLocationHelper.copyCloudURI(track.filePath)
                }
            } label: {
                Label("Copy Cloud URI", systemImage: "doc.on.doc")
            }
        } else {
            Button {
                PlaybackViewModel.showInFinder(path: track.filePath)
            } label: {
                Label("Show in Finder", systemImage: "folder")
            }
        }
    }
}

struct CloudTrackCollectionLocationMenuItems: View {
    let tracks: [TrackViewModel]
    var playbackVM: PlaybackViewModel? = nil
    var emptyFallback: (() -> Void)? = nil

    var body: some View {
        let localPaths = tracks
            .filter { !$0.isCloudTrack }
            .map(\.filePath)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        if !localPaths.isEmpty {
            Button {
                if localPaths.count == 1, let single = localPaths.first {
                    PlaybackViewModel.showInFinder(path: single)
                } else {
                    PlaybackViewModel.showInFinder(paths: localPaths)
                }
            } label: {
                Label("Show in Finder", systemImage: "folder")
            }
        } else if let firstCloud = tracks.first(where: \.isCloudTrack) {
            CloudTrackLocationMenuItems(track: firstCloud, playbackVM: playbackVM)
        } else if let emptyFallback {
            Button {
                emptyFallback()
            } label: {
                Label("Show in Finder", systemImage: "folder")
            }
        }
    }
}

struct AsyncCloudCollectionLocationMenuItems: View {
    enum LookupTarget: Equatable {
        case album(id: Int64)
        case artist(id: Int64)
        case playlist(id: Int64)
    }

    let target: LookupTarget
    var playbackVM: PlaybackViewModel? = nil

    @State private var resolvedTrack: TrackViewModel? = nil
    @State private var hasLoaded: Bool = false

    var body: some View {
        Group {
            if let track = resolvedTrack {
                CloudTrackLocationMenuItems(track: track, playbackVM: playbackVM)
            } else if !hasLoaded {
                Button("Loading Location…") {}
                    .disabled(true)
            }
        }
        .task(id: target) {
            let loaded = await Task.detached(priority: .userInitiated) { () -> TrackViewModel? in
                switch target {
                case .album(let albumId):
                    if let path = LibraryFinderHelper.firstLocalOrAnyTrackPath(forAlbumId: albumId) {
                        return try? AppDatabase.shared.fetchTrack(byPath: path)
                    }
                    return nil
                case .artist(let artistId):
                    if let path = LibraryFinderHelper.firstLocalOrAnyTrackPath(forArtistId: artistId) {
                        return try? AppDatabase.shared.fetchTrack(byPath: path)
                    }
                    return nil
                case .playlist(let playlistId):
                    let tracks = (try? AppDatabase.shared.fetchTracks(forPlaylistId: playlistId)) ?? []
                    return tracks.first(where: { !$0.isCloudTrack }) ?? tracks.first
                }
            }.value
            resolvedTrack = loaded
            hasLoaded = true
        }
    }
}

private extension LibraryFinderHelper {
    static func firstLocalOrAnyTrackPath(forAlbumId albumId: Int64) -> String? {
        try? AppDatabase.shared.read { db in
            try String.fetchOne(db, sql: """
                SELECT tracks.filePath
                FROM tracks
                WHERE tracks.albumId IN (
                    SELECT a.id FROM albums a
                    WHERE a.title COLLATE NOCASE = (SELECT title FROM albums WHERE id = ?)
                )
                ORDER BY CASE WHEN COALESCE(tracks.cloudSourceId, '') = '' AND tracks.filePath NOT LIKE 'ymcloud://%' THEN 0 ELSE 1 END,
                         CASE WHEN tracks.albumId = ? THEN 0 ELSE 1 END,
                         tracks.discNumber, tracks.trackNumber, tracks.title COLLATE NOCASE
                LIMIT 1
            """, arguments: [albumId, albumId])
        }
    }

    static func firstLocalOrAnyTrackPath(forArtistId artistId: Int64) -> String? {
        try? AppDatabase.shared.read { db in
            try String.fetchOne(db, sql: """
                SELECT tracks.filePath
                FROM tracks
                LEFT JOIN albums ON albums.id = tracks.albumId
                WHERE tracks.artistId = ?
                ORDER BY CASE WHEN COALESCE(tracks.cloudSourceId, '') = '' AND tracks.filePath NOT LIKE 'ymcloud://%' THEN 0 ELSE 1 END,
                         albums.year DESC, albums.title COLLATE NOCASE, tracks.discNumber, tracks.trackNumber
                LIMIT 1
            """, arguments: [artistId])
        }
    }
}

