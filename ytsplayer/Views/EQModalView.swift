// EQModalView.swift
// ytsplayer
//
// Dedicated Equalizer Studio modal: Master EQ & Crossfeed toggles, preamp headroom
// control with Auto Preamp, 10-band precision sliders + live frequency response
// curve, searchable AutoEq headphone/IEM/genre preset browser, custom presets, and
// EqualizerAPO .txt import.

import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct EQModalView: View {
    @ObservedObject var playbackVM: PlaybackViewModel
    @ObservedObject private var presetStore = EQPresetStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var searchQuery: String = ""
    @State private var selectedCategory: EQPresetCategory? = nil
    @State private var showCustomOnly: Bool = false

    @State private var isShowingSavePopover: Bool = false
    @State private var customPresetName: String = ""
    @State private var customPresetCategory: EQPresetCategory = .headphone
    @State private var importErrorMessage: String? = nil

    private var isDisabledForSpatial: Bool {
        playbackVM.isEQDisabledForSpatial
    }

    private var filteredPresets: [EQPreset] {
        let matches = presetStore.searchPresets(query: searchQuery, category: selectedCategory)
        if showCustomOnly {
            return matches.filter { presetStore.isCustomPreset($0) }
        }
        return matches
    }

    var body: some View {
        VStack(spacing: 0) {
            topHeaderBar

            Divider()
                .opacity(0.4)

            if isDisabledForSpatial {
                spatialBypassBanner
                Divider()
                    .opacity(0.4)
            }

            HStack(spacing: 0) {
                presetBrowserSidebar
                    .frame(width: 280)
                    .disabled(isDisabledForSpatial)
                    .opacity(isDisabledForSpatial ? 0.45 : 1.0)
                    .grayscale(isDisabledForSpatial ? 1.0 : 0.0)

                Divider()
                    .opacity(0.4)

                eqStudioMainPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 860, height: 590)
        .background(.ultraThinMaterial)
    }

    private var spatialBypassBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform.slash")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("EQ is bypassed during Spatial / Multichannel playback.")
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.06))
    }

    // MARK: - Top Header

    private var topHeaderBar: some View {
        HStack(spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "slider.vertical.3")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(isDisabledForSpatial ? Color.secondary : Color.accentColor)
                    .frame(width: 32, height: 32)
                    .background(
                        (isDisabledForSpatial ? Color.secondary : Color.accentColor).opacity(0.15),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 1) {
                    Text("Equalizer Studio")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                    Text(
                        isDisabledForSpatial
                            ? "Active: \(playbackVM.activeEQPresetName) · Bypassed"
                            : "Active: \(playbackVM.activeEQPresetName)"
                    )
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            HStack(spacing: 14) {
                // Master EQ Toggle
                HStack(spacing: 6) {
                    Text("EQ")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(playbackVM.eqEnabled ? .primary : .secondary)
                    Toggle("", isOn: $playbackVM.eqEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.05), in: Capsule())

                // Bauer Crossfeed Toggle
                HStack(spacing: 6) {
                    Text("Crossfeed")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(playbackVM.crossfeedEnabled ? .primary : .secondary)
                    Toggle("", isOn: $playbackVM.crossfeedEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.05), in: Capsule())

                Button("Reset Flat") {
                    playbackVM.resetEQToFlat()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .disabled(isDisabledForSpatial)
            .opacity(isDisabledForSpatial ? 0.45 : 1.0)
            .grayscale(isDisabledForSpatial ? 1.0 : 0.0)

            Button(action: { dismiss() }) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Close Equalizer Studio")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    // MARK: - Left Sidebar: AutoEq & Custom Preset Browser

    private var presetBrowserSidebar: some View {
        VStack(spacing: 10) {
            // Search box
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                TextField("Search AutoEq headphones, IEMs…", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                if !searchQuery.isEmpty {
                    Button(action: { searchQuery = "" }) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.top, 12)

            // Category filter pills
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    categoryChip(title: "All", isSelected: selectedCategory == nil && !showCustomOnly) {
                        selectedCategory = nil
                        showCustomOnly = false
                    }
                    if !presetStore.customPresets.isEmpty {
                        categoryChip(title: "Custom (\(presetStore.customPresets.count))", isSelected: showCustomOnly) {
                            selectedCategory = nil
                            showCustomOnly = true
                        }
                    }
                    ForEach(EQPresetCategory.allCases, id: \.self) { category in
                        categoryChip(title: category.displayName, isSelected: selectedCategory == category && !showCustomOnly) {
                            showCustomOnly = false
                            selectedCategory = category
                        }
                    }
                }
                .padding(.horizontal, 12)
            }

            if let importErrorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Text(importErrorMessage)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button(action: { self.importErrorMessage = nil }) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9))
                    }
                    .buttonStyle(.plain)
                }
                .padding(8)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(.horizontal, 12)
            }

            // Preset List
            List(filteredPresets) { preset in
                presetRow(preset)
                    .listRowInsets(EdgeInsets(top: 3, leading: 8, bottom: 3, trailing: 8))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)

            Divider()
                .opacity(0.4)

            // Bottom Actions: Save Custom + Import APO
            HStack(spacing: 8) {
                Button(action: {
                    customPresetName = playbackVM.activeEQPresetName == "Flat" || playbackVM.activeEQPresetName == "Custom"
                        ? ""
                        : "\(playbackVM.activeEQPresetName) Copy"
                    isShowingSavePopover = true
                }) {
                    Label("Save Custom", systemImage: "plus.square")
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .popover(isPresented: $isShowingSavePopover, arrowEdge: .top) {
                    saveCustomPresetPopover
                }

                Button(action: importAPOFile) {
                    Label("Import APO", systemImage: "square.and.arrow.down")
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Import EqualizerAPO .txt preset file")
            }
            .padding(12)
        }
    }

    private func categoryChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(isSelected ? Color.white : Color.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(isSelected ? Color.accentColor : Color.primary.opacity(0.07))
                )
        }
        .buttonStyle(.plain)
    }

    private func presetRow(_ preset: EQPreset) -> some View {
        let isActive = playbackVM.activeEQPresetName == preset.displayTitle || playbackVM.activeEQPresetName == preset.name
        let isCustom = presetStore.isCustomPreset(preset)

        return HStack(spacing: 8) {
            Button(action: {
                playbackVM.applyEQPreset(preset)
                if !playbackVM.eqEnabled {
                    playbackVM.eqEnabled = true
                }
            }) {
                HStack(spacing: 8) {
                    Image(systemName: isActive ? "checkmark.circle.fill" : "waveform")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isActive ? Color.accentColor : Color.secondary.opacity(0.7))
                        .frame(width: 16)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(preset.displayTitle)
                            .font(.system(size: 12, weight: isActive ? .bold : .medium, design: .rounded))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        HStack(spacing: 5) {
                            Text(isCustom ? "Custom" : preset.category.displayName)
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(isCustom ? Color.purple : Color.secondary)

                            Text("·")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.tertiary)

                            Text(String(format: "Preamp %+.1f dB", preset.preampDB))
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isCustom {
                Button(action: {
                    presetStore.deleteCustomPreset(id: preset.id)
                }) {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                        .foregroundStyle(.red.opacity(0.8))
                }
                .buttonStyle(.plain)
                .help("Delete Custom Preset")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isActive ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(isActive ? Color.accentColor.opacity(0.45) : Color.clear, lineWidth: 1)
        )
    }

    private var saveCustomPresetPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Save Custom EQ Preset")
                .font(.system(size: 13, weight: .bold, design: .rounded))

            TextField("Preset Name (e.g. HD 650 Late Night)", text: $customPresetName)
                .textFieldStyle(.roundedBorder)
                .frame(width: 240)

            Picker("Category", selection: $customPresetCategory) {
                ForEach(EQPresetCategory.allCases, id: \.self) { cat in
                    Text(cat.displayName).tag(cat)
                }
            }
            .pickerStyle(.segmented)

            HStack {
                Spacer()
                Button("Cancel") {
                    isShowingSavePopover = false
                }
                .controlSize(.small)

                Button("Save") {
                    let saved = presetStore.saveCustomPreset(
                        name: customPresetName,
                        brand: "Custom",
                        category: customPresetCategory,
                        preampDB: playbackVM.eqPreampDB,
                        gains: playbackVM.eqGains
                    )
                    playbackVM.activeEQPresetName = saved.displayTitle
                    isShowingSavePopover = false
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(customPresetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
    }

    // MARK: - Right Main Pane: Response Curve + Preamp + 10 Band Sliders

    private var eqStudioMainPane: some View {
        let eqControlsActive = playbackVM.eqEnabled && !isDisabledForSpatial

        return VStack(spacing: 12) {
            outputEQLockBar

            // Live Response Curve Graph
            EQResponseCurveView(
                gains: normalizedGains,
                preampDB: playbackVM.eqPreampDB,
                isEnabled: eqControlsActive
            )
            .frame(height: 140)
            .padding(12)
            .background(Color.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
            )
            .disabled(isDisabledForSpatial)
            .opacity(isDisabledForSpatial ? 0.45 : 1.0)
            .grayscale(isDisabledForSpatial ? 1.0 : 0.0)

            // Preamp Strip + 10-Band Vertical Sliders
            HStack(spacing: 14) {
                preampStrip
                    .frame(width: 84)

                Divider()
                    .opacity(0.35)

                bandSlidersRow
            }
            .frame(maxHeight: .infinity)
            .padding(14)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .disabled(isDisabledForSpatial)
            .opacity(isDisabledForSpatial ? 0.45 : 1.0)
            .grayscale(isDisabledForSpatial ? 1.0 : 0.0)

            // Footer notice
            HStack(spacing: 8) {
                if isDisabledForSpatial {
                    Image(systemName: "waveform.slash")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Text("EQ & Crossfeed are bypassed during Spatial / Multichannel playback.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else if playbackVM.eqEnabled || playbackVM.crossfeedEnabled {
                    Image(systemName: "waveform.badge.magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(.blue)
                    Text("32-bit floating-point DSP active. Double-click any slider to reset to 0.0 dB.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else {
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 11))
                        .foregroundStyle(.green)
                    Text("EQ & Crossfeed bypassed — signal path remains bit-transparent.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if eqControlsActive {
                    let peakGain = (normalizedGains.max() ?? 0.0) + playbackVM.eqPreampDB
                    Text(String(format: "Peak Headroom: %+.1f dB", peakGain))
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(peakGain > 0.1 ? .orange : .secondary)
                }
            }
            .padding(.horizontal, 4)
        }
        .padding(18)
    }

    private var outputEQLockBar: some View {
        HStack(spacing: 10) {
            Image(systemName: playbackVM.perOutputEQLockEnabled ? "lock.fill" : "lock.open")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(playbackVM.perOutputEQLockEnabled ? Color.accentColor : .secondary)

            Toggle("Lock per output", isOn: $playbackVM.perOutputEQLockEnabled)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11.5, weight: .semibold, design: .rounded))

            Spacer(minLength: 8)

            Text(
                playbackVM.perOutputEQLockEnabled
                    ? "Locked to: \(playbackVM.currentDeviceName)"
                    : "Output: \(playbackVM.currentDeviceName)"
            )
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .foregroundStyle(playbackVM.perOutputEQLockEnabled ? .primary : .secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            playbackVM.perOutputEQLockEnabled
                ? Color.accentColor.opacity(0.10)
                : Color.primary.opacity(0.04),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(
                    playbackVM.perOutputEQLockEnabled
                        ? Color.accentColor.opacity(0.30)
                        : Color.primary.opacity(0.08),
                    lineWidth: 1
                )
        )
    }

    private var normalizedGains: [Float] {
        var result = Array(repeating: Float(0.0), count: 10)
        for i in 0..<min(10, playbackVM.eqGains.count) {
            result[i] = playbackVM.eqGains[i]
        }
        return result
    }

    private enum SliderColumnMetrics {
        // Shared across preampStrip and all 10 band columns so every VerticalEQSlider
        // receives the exact same GeometryReader height and aligns on 0.0 dB.
        static let verticalSpacing: CGFloat = 8
        static let bandGap: CGFloat = 6
        static let headerHeight: CGFloat = 14
        static let readoutHeight: CGFloat = 16
        static let footerHeight: CGFloat = 20
    }

    private var preampStrip: some View {
        VStack(spacing: SliderColumnMetrics.verticalSpacing) {
            Text("PREAMP")
                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .allowsTightening(true)
                .minimumScaleFactor(0.75)
                .frame(height: SliderColumnMetrics.headerHeight)

            Text(String(format: "%+.1f dB", playbackVM.eqPreampDB))
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(abs(playbackVM.eqPreampDB) >= 0.05 ? Color.accentColor : .secondary)
                .lineLimit(1)
                .allowsTightening(true)
                .minimumScaleFactor(0.75)
                .frame(height: SliderColumnMetrics.readoutHeight)

            VerticalEQSlider(
                value: Binding(
                    get: { playbackVM.eqPreampDB },
                    set: { playbackVM.eqPreampDB = max(-15.0, min(6.0, ($0 * 10).rounded() / 10)) }
                ),
                range: -15.0...6.0,
                isEnabled: playbackVM.eqEnabled && !isDisabledForSpatial,
                accentColor: .purple,
                onDoubleClickReset: { playbackVM.eqPreampDB = 0.0 }
            )
            .frame(maxHeight: .infinity)

            Button("Auto Preamp") {
                playbackVM.applyAutoPreamp()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .lineLimit(1)
            .frame(height: SliderColumnMetrics.footerHeight)
            .disabled(!playbackVM.eqEnabled || isDisabledForSpatial)
            .help("Set preamp to prevent clipping on boosted bands")
        }
        .opacity(playbackVM.eqEnabled ? 1.0 : 0.55)
    }

    private var bandSlidersRow: some View {
        HStack(spacing: SliderColumnMetrics.bandGap) {
            ForEach(0..<10, id: \.self) { index in
                let gain = index < playbackVM.eqGains.count ? playbackVM.eqGains[index] : 0.0
                VStack(spacing: SliderColumnMetrics.verticalSpacing) {
                    Text(index < 10 ? "\(EQPresetStore.bandLabels[index])Hz" : "")
                        .font(.system(size: 9, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .allowsTightening(true)
                        .minimumScaleFactor(0.75)
                        .frame(height: SliderColumnMetrics.headerHeight)

                    Text(String(format: "%+.1f", gain))
                        .font(.system(size: 10.5, weight: abs(gain) >= 0.05 ? .bold : .regular, design: .monospaced))
                        .foregroundStyle(abs(gain) >= 0.05 && playbackVM.eqEnabled ? Color.accentColor : .secondary)
                        .lineLimit(1)
                        .allowsTightening(true)
                        .minimumScaleFactor(0.75)
                        .frame(height: SliderColumnMetrics.readoutHeight)

                    VerticalEQSlider(
                        value: Binding(
                            get: { index < playbackVM.eqGains.count ? playbackVM.eqGains[index] : 0.0 },
                            set: { newVal in
                                var copy = normalizedGains
                                let snapped = abs(newVal) < 0.25 ? Float(0.0) : (newVal * 10).rounded() / 10
                                copy[index] = max(-12.0, min(12.0, snapped))
                                playbackVM.eqGains = copy
                                if playbackVM.activeEQPresetName != "Custom" {
                                    playbackVM.activeEQPresetName = "Custom"
                                }
                            }
                        ),
                        range: -12.0...12.0,
                        isEnabled: playbackVM.eqEnabled && !isDisabledForSpatial,
                        accentColor: .accentColor,
                        onDoubleClickReset: {
                            var copy = normalizedGains
                            copy[index] = 0.0
                            playbackVM.eqGains = copy
                            if playbackVM.activeEQPresetName != "Custom" {
                                playbackVM.activeEQPresetName = "Custom"
                            }
                        }
                    )
                    .frame(maxHeight: .infinity)

                    Text(EQPresetStore.bandLabels[index])
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .allowsTightening(true)
                        .minimumScaleFactor(0.75)
                        .frame(height: SliderColumnMetrics.footerHeight)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .opacity(playbackVM.eqEnabled ? 1.0 : 0.55)
    }

    // MARK: - APO Import

    private func importAPOFile() {
        let panel = NSOpenPanel()
        panel.title = "Import EqualizerAPO Preset"
        panel.allowedContentTypes = [.plainText]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false

        if panel.runModal() == .OK, let url = panel.url {
            do {
                let imported = try presetStore.importEqualizerAPO(from: url, saveToCustom: true)
                importErrorMessage = nil
                playbackVM.applyEQPreset(imported)
                if !playbackVM.eqEnabled {
                    playbackVM.eqEnabled = true
                }
            } catch {
                importErrorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Precision Vertical Slider

private struct VerticalEQSlider: View {
    @Binding var value: Float
    let range: ClosedRange<Float>
    let isEnabled: Bool
    let accentColor: Color
    let onDoubleClickReset: () -> Void

    var body: some View {
        GeometryReader { proxy in
            let height = max(1, proxy.size.height)
            let span = range.upperBound - range.lowerBound
            let clampedValue = min(max(value, range.lowerBound), range.upperBound)
            let normalized = span > 0 ? CGFloat((clampedValue - range.lowerBound) / span) : 0.5
            let zeroNorm = span > 0 ? CGFloat((0.0 - range.lowerBound) / span) : 0.5
            let zeroY = height * (1.0 - zeroNorm)
            let thumbY = height * (1.0 - normalized)

            ZStack(alignment: .top) {
                // Track groove
                RoundedRectangle(cornerRadius: 2.5)
                    .fill(Color.primary.opacity(0.14))
                    .frame(width: 5, height: height)
                    .position(x: proxy.size.width / 2, y: height / 2)

                // Zero reference tick
                Rectangle()
                    .fill(Color.primary.opacity(0.35))
                    .frame(width: 14, height: 1)
                    .position(x: proxy.size.width / 2, y: zeroY)

                // Active fill from 0 dB to current thumb
                let fillTop = min(zeroY, thumbY)
                let fillHeight = max(2, abs(thumbY - zeroY))
                RoundedRectangle(cornerRadius: 2.5)
                    .fill(isEnabled ? accentColor : Color.gray)
                    .frame(width: 5, height: fillHeight)
                    .position(x: proxy.size.width / 2, y: fillTop + fillHeight / 2)

                // Thumb cap
                Circle()
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
                    .overlay(
                        Circle()
                            .stroke(isEnabled ? accentColor : Color.gray, lineWidth: 1.5)
                    )
                    .frame(width: 14, height: 14)
                    .position(x: proxy.size.width / 2, y: max(7, min(height - 7, thumbY)))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        guard isEnabled else { return }
                        let pct = 1.0 - (drag.location.y / height)
                        let clamped = max(0.0, min(1.0, pct))
                        value = range.lowerBound + Float(clamped) * span
                    }
            )
            .onTapGesture(count: 2) {
                guard isEnabled else { return }
                onDoubleClickReset()
            }
        }
    }
}

// MARK: - Live Frequency Response Curve

private struct EQResponseCurveView: View {
    let gains: [Float]
    let preampDB: Float
    let isEnabled: Bool

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let height = geo.size.height

            ZStack {
                // Horizontal dB gridlines (+12, +6, 0, -6, -12)
                ForEach([-12, -6, 0, 6, 12], id: \.self) { db in
                    let y = yPosition(forDB: Float(db), height: height)
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: y))
                        p.addLine(to: CGPoint(x: width, y: y))
                    }
                    .stroke(
                        db == 0 ? Color.primary.opacity(0.28) : Color.primary.opacity(0.08),
                        style: StrokeStyle(lineWidth: db == 0 ? 1 : 0.75, dash: db == 0 ? [] : [4, 4])
                    )

                    Text(db == 0 ? "0 dB" : String(format: "%+d", db))
                        .font(.system(size: 8.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .position(x: 18, y: max(8, min(height - 8, y - 7)))
                }

                // Vertical frequency lines
                ForEach(0..<10, id: \.self) { idx in
                    let x = xPosition(forBandIndex: idx, width: width)
                    Path { p in
                        p.move(to: CGPoint(x: x, y: 0))
                        p.addLine(to: CGPoint(x: x, y: height))
                    }
                    .stroke(Color.primary.opacity(0.06), lineWidth: 0.75)
                }

                // Preamp offset line (dashed)
                if abs(preampDB) >= 0.05 {
                    let preampY = yPosition(forDB: max(-12, min(12, preampDB)), height: height)
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: preampY))
                        p.addLine(to: CGPoint(x: width, y: preampY))
                    }
                    .stroke(Color.purple.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                }

                // Smooth response curve fill & stroke
                let points = (0..<10).map { idx in
                    let effectiveDB = max(-12.0, min(12.0, gains[idx] + preampDB))
                    return CGPoint(
                        x: xPosition(forBandIndex: idx, width: width),
                        y: yPosition(forDB: effectiveDB, height: height)
                    )
                }

                let curvePath = smoothCurvePath(through: points)
                let zeroY = yPosition(forDB: 0, height: height)

                // Area fill toward 0 dB line
                Path { p in
                    guard let first = points.first, let last = points.last else { return }
                    p.move(to: CGPoint(x: first.x, y: zeroY))
                    p.addLine(to: first)
                    p.addPath(curvePath)
                    p.addLine(to: CGPoint(x: last.x, y: zeroY))
                    p.closeSubpath()
                }
                .fill(
                    LinearGradient(
                        colors: [
                            (isEnabled ? Color.accentColor : Color.gray).opacity(0.28),
                            (isEnabled ? Color.accentColor : Color.gray).opacity(0.03)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

                curvePath
                    .stroke(
                        isEnabled ? Color.accentColor : Color.gray.opacity(0.6),
                        style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round)
                    )
                    .shadow(color: (isEnabled ? Color.accentColor : Color.clear).opacity(0.45), radius: 5)

                // Band nodes
                ForEach(0..<points.count, id: \.self) { idx in
                    Circle()
                        .fill(isEnabled ? Color.white : Color.gray)
                        .frame(width: 6, height: 6)
                        .overlay(
                            Circle()
                                .stroke(isEnabled ? Color.accentColor : Color.gray, lineWidth: 1.5)
                        )
                        .position(points[idx])
                }
            }
        }
    }

    private func xPosition(forBandIndex idx: Int, width: CGFloat) -> CGFloat {
        let horizontalInset: CGFloat = 34
        let usableWidth = max(1, width - horizontalInset * 2)
        return horizontalInset + (CGFloat(idx) / 9.0) * usableWidth
    }

    private func yPosition(forDB db: Float, height: CGFloat) -> CGFloat {
        let clamped = max(-12.0, min(12.0, db))
        let norm = CGFloat((clamped + 12.0) / 24.0)
        let verticalInset: CGFloat = 10
        let usableHeight = max(1, height - verticalInset * 2)
        return verticalInset + (1.0 - norm) * usableHeight
    }

    private func smoothCurvePath(through points: [CGPoint]) -> Path {
        var path = Path()
        guard points.count > 1 else {
            if let first = points.first { path.move(to: first) }
            return path
        }
        path.move(to: points[0])
        for i in 0..<(points.count - 1) {
            let p0 = points[max(0, i - 1)]
            let p1 = points[i]
            let p2 = points[i + 1]
            let p3 = points[min(points.count - 1, i + 2)]

            let cp1 = CGPoint(
                x: p1.x + (p2.x - p0.x) / 6.0,
                y: p1.y + (p2.y - p0.y) / 6.0
            )
            let cp2 = CGPoint(
                x: p2.x - (p3.x - p1.x) / 6.0,
                y: p2.y - (p3.y - p1.y) / 6.0
            )
            path.addCurve(to: p2, control1: cp1, control2: cp2)
        }
        return path
    }
}
