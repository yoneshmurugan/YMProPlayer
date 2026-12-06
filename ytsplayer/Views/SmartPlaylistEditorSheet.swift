// SmartPlaylistEditorSheet.swift
// ytsplayer

import SwiftUI
import AppKit

struct SmartPlaylistEditorSheet: View {
    @EnvironmentObject var playlistManager: PlaylistManager
    @Environment(\.dismiss) private var dismiss

    let existingPlaylist: PlaylistViewModel?
    var onSaved: ((Int64) -> Void)? = nil

    @State private var name: String
    @State private var definition: SmartPlaylistDefinition
    @State private var limitEnabled: Bool
    @State private var limitText: String
    @State private var previewCount: Int = 0

    init(existingPlaylist: PlaylistViewModel? = nil, onSaved: ((Int64) -> Void)? = nil) {
        self.existingPlaylist = existingPlaylist
        self.onSaved = onSaved

        let initialDef = existingPlaylist?.smartDefinition ?? SmartPlaylistDefinition(
            matchMode: .all,
            rules: [SmartPlaylistRule(field: .sampleRate, op: .atLeast, value: "96000")],
            sortBy: .title,
            sortAscending: true,
            limit: nil
        )
        _name = State(initialValue: existingPlaylist?.name ?? "New Smart Playlist")
        _definition = State(initialValue: initialDef)
        _limitEnabled = State(initialValue: (initialDef.limit ?? 0) > 0)
        _limitText = State(initialValue: initialDef.limit.map(String.init) ?? "50")
    }

    private var effectiveDefinition: SmartPlaylistDefinition {
        var copy = definition
        if limitEnabled,
           let parsed = Int(limitText.trimmingCharacters(in: .whitespacesAndNewlines)),
           parsed > 0 {
            copy.limit = parsed
        } else {
            copy.limit = nil
        }
        return copy
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 12) {
                Image(systemName: "sparkles.rectangle.stack.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(.purple)

                VStack(alignment: .leading, spacing: 2) {
                    Text(existingPlaylist == nil ? "New Smart Playlist" : "Edit Smart Playlist")
                        .font(.system(size: 16, weight: .bold))
                    Text("Rules update automatically as your library changes.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // Name & Match Mode
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Playlist Name")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                        TextField("Smart Playlist Name", text: $name)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 14, weight: .medium))

                        HStack(spacing: 10) {
                            Text("Match")
                                .font(.system(size: 13, weight: .medium))
                            Picker("", selection: $definition.matchMode) {
                                Text("All").tag(SmartMatchMode.all)
                                Text("Any").tag(SmartMatchMode.any)
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 140)
                            Text("of the following rules:")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.top, 4)
                    }

                    // Rules List
                    VStack(alignment: .leading, spacing: 8) {
                        if definition.rules.isEmpty {
                            HStack {
                                Text("No rules defined — matches all library tracks.")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                            .padding(12)
                            .background(Color.primary.opacity(0.04))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        } else {
                            ForEach($definition.rules) { $rule in
                                SmartPlaylistRuleRow(
                                    rule: $rule,
                                    onDelete: {
                                        definition.rules.removeAll { $0.id == rule.id }
                                    }
                                )
                            }
                        }

                        Button(action: addRule) {
                            Label("Add Rule", systemImage: "plus.circle.fill")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .padding(.top, 2)
                    }

                    Divider()

                    // Sorting & Limit
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 12) {
                            Text("Sort By")
                                .font(.system(size: 13, weight: .medium))
                                .frame(width: 60, alignment: .leading)

                            Picker("", selection: $definition.sortBy) {
                                ForEach(SmartSortField.allCases, id: \.self) { field in
                                    Text(field.displayName).tag(field)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 160)

                            Picker("", selection: $definition.sortAscending) {
                                Text("Ascending").tag(true)
                                Text("Descending").tag(false)
                            }
                            .labelsHidden()
                            .frame(width: 130)

                            Spacer()
                        }

                        HStack(spacing: 10) {
                            Toggle("Limit to", isOn: $limitEnabled)
                                .toggleStyle(.checkbox)

                            TextField("50", text: $limitText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 72)
                                .disabled(!limitEnabled)

                            Text("tracks")
                                .font(.system(size: 13))
                                .foregroundStyle(limitEnabled ? .primary : .secondary)

                            Spacer()
                        }
                    }
                }
                .padding(20)
            }

            Divider()

            // Footer
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 12))
                        .foregroundStyle(.purple)
                    Text("\(previewCount) matching \(previewCount == 1 ? "track" : "tracks")")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.purple.opacity(0.1))
                .clipShape(Capsule())

                Spacer()

                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(existingPlaylist == nil ? "Create Smart Playlist" : "Save Rules") {
                    save()
                }
                .buttonStyle(.borderedProminent)
                .tint(.purple)
                .disabled(trimmedName.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 660, height: 480)
        .onAppear {
            refreshPreview()
        }
        .onChange(of: definition) {
            refreshPreview()
        }
        .onChange(of: limitEnabled) {
            refreshPreview()
        }
        .onChange(of: limitText) {
            refreshPreview()
        }
    }

    private func addRule() {
        let usedFields = Set(definition.rules.map(\.field))
        let nextField: SmartRuleField = [.genre, .bitDepth, .isFavorite, .format, .playCount, .year]
            .first(where: { !usedFields.contains($0) }) ?? .genre
        let op = nextField.defaultOperator
        let defaultVal = defaultValue(for: nextField)
        definition.rules.append(SmartPlaylistRule(field: nextField, op: op, value: defaultVal))
    }

    private func defaultValue(for field: SmartRuleField) -> String {
        switch field {
        case .sampleRate: return "96000"
        case .bitDepth: return "24"
        case .format: return "flac"
        case .playCount: return "1"
        case .dateAddedDays: return "30"
        case .year: return "2020"
        default: return ""
        }
    }

    private func refreshPreview() {
        previewCount = playlistManager.previewSmartPlaylistCount(definition: effectiveDefinition)
    }

    private func save() {
        guard !trimmedName.isEmpty else { return }
        let def = effectiveDefinition
        if let existing = existingPlaylist {
            playlistManager.updateSmartPlaylist(id: existing.id, name: trimmedName, definition: def)
            onSaved?(existing.id)
        } else if let newId = playlistManager.createSmartPlaylist(name: trimmedName, definition: def) {
            onSaved?(newId)
        }
        dismiss()
    }
}

private struct SmartPlaylistRuleRow: View {
    @Binding var rule: SmartPlaylistRule
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Picker("", selection: fieldBinding) {
                ForEach(SmartRuleField.allCases, id: \.self) { field in
                    Text(field.displayName).tag(field)
                }
            }
            .labelsHidden()
            .frame(width: 165)

            Picker("", selection: $rule.op) {
                ForEach(rule.field.availableOperators, id: \.self) { op in
                    Text(op.displayName).tag(op)
                }
            }
            .labelsHidden()
            .frame(width: 110)

            valueControl

            Button(action: onDelete) {
                Image(systemName: "minus.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Remove Rule")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var fieldBinding: Binding<SmartRuleField> {
        Binding(
            get: { rule.field },
            set: { newField in
                let oldField = rule.field
                rule.field = newField
                if !newField.availableOperators.contains(rule.op) {
                    rule.op = newField.defaultOperator
                }
                if newField.isBoolean {
                    rule.value = ""
                } else if newField.isNumeric && Double(rule.value.trimmingCharacters(in: .whitespaces)) == nil {
                    switch newField {
                    case .sampleRate: rule.value = "96000"
                    case .bitDepth: rule.value = "24"
                    case .playCount: rule.value = "1"
                    case .dateAddedDays: rule.value = "30"
                    case .year: rule.value = "2020"
                    default: rule.value = ""
                    }
                } else if newField == .format && (oldField.isBoolean || oldField.isNumeric || rule.value.isEmpty) {
                    rule.value = "flac"
                } else if oldField.isBoolean || (oldField.isNumeric && !newField.isNumeric) {
                    rule.value = ""
                }
            }
        )
    }

    @ViewBuilder
    private var valueControl: some View {
        switch rule.field {
        case .isFavorite:
            Text(rule.op == .isFalse ? "Not favorited" : "Favorited")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 6)

        case .sampleRate:
            HStack(spacing: 4) {
                TextField("96000", text: $rule.value)
                    .textFieldStyle(.roundedBorder)
                Menu {
                    ForEach([44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000], id: \.self) { rate in
                        Button("\(rate) Hz") { rule.value = "\(rate)" }
                    }
                } label: {
                    Image(systemName: "chevron.down.circle")
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

        case .bitDepth:
            HStack(spacing: 4) {
                TextField("24", text: $rule.value)
                    .textFieldStyle(.roundedBorder)
                Menu {
                    ForEach([16, 24, 32], id: \.self) { depth in
                        Button("\(depth)-bit") { rule.value = "\(depth)" }
                    }
                } label: {
                    Image(systemName: "chevron.down.circle")
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

        case .format:
            HStack(spacing: 4) {
                TextField("flac", text: $rule.value)
                    .textFieldStyle(.roundedBorder)
                Menu {
                    ForEach(["flac", "alac", "wav", "aiff", "dsf", "mp3", "aac", "m4a", "ogg", "opus"], id: \.self) { ext in
                        Button(ext.uppercased()) { rule.value = ext }
                    }
                } label: {
                    Image(systemName: "chevron.down.circle")
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

        case .filePath:
            HStack(spacing: 6) {
                TextField("/path/to/folder", text: $rule.value)
                    .textFieldStyle(.roundedBorder)
                Button("Browse…") {
                    chooseFolderForRule()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

        case .playCount:
            TextField("e.g. 5", text: $rule.value)
                .textFieldStyle(.roundedBorder)

        case .year:
            TextField("e.g. 2020", text: $rule.value)
                .textFieldStyle(.roundedBorder)

        case .dateAddedDays:
            TextField("Days ago (e.g. 30)", text: $rule.value)
                .textFieldStyle(.roundedBorder)

        case .genre:
            TextField("e.g. Jazz", text: $rule.value)
                .textFieldStyle(.roundedBorder)

        case .artist, .album, .title:
            TextField("Enter value…", text: $rule.value)
                .textFieldStyle(.roundedBorder)
        }
    }

    private func chooseFolderForRule() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Select Folder"
        if panel.runModal() == .OK, let url = panel.url {
            rule.value = url.path
        }
    }
}
