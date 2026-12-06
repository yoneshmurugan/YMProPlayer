// WhatsNewSheetView.swift
// ytsplayer
//
// Restrained macOS changelog sheet summarizing current release highlights.

import SwiftUI

private struct WhatsNewFeatureItem: Identifiable {
    let id: String
    let icon: String
    let title: String
    let detail: String

    init(icon: String, title: String, detail: String) {
        self.id = title
        self.icon = icon
        self.title = title
        self.detail = detail
    }
}

struct WhatsNewSheetView: View {
    let version: String
    let onContinue: () -> Void
    let onSupport: () -> Void

    private static let features: [WhatsNewFeatureItem] = [
        WhatsNewFeatureItem(
            icon: "person.crop.circle",
            title: "Artist Portraits & Bios",
            detail: "Automatic artist photos, origins, active years, and collapsible biographies with custom photo override and album-art fallback."
        ),
        WhatsNewFeatureItem(
            icon: "waveform.path.ecg",
            title: "Live Signal Path & Output Switcher",
            detail: "Inspect decoded bit depth, sample rate, DSP state, and CoreAudio HAL rate live, and switch DAC outputs directly from the bar."
        ),
        WhatsNewFeatureItem(
            icon: "slider.horizontal.3",
            title: "AutoEq Equalizer Studio",
            detail: "10-band parametric EQ with a live frequency curve, crossfeed, searchable headphone presets, and EqualizerAPO .txt import."
        ),
        WhatsNewFeatureItem(
            icon: "doc.badge.plus",
            title: "Custom Smart Playlists & .m3u8 Portability",
            detail: "Build live rule-based playlists by format, sample rate, or play count, and import or export standard .m3u, .m3u8, and .pls files."
        ),
        WhatsNewFeatureItem(
            icon: "bolt.horizontal.fill",
            title: "30Hz & Scroll Engine Polish",
            detail: "Smoother 30Hz playback polling paired with isolated SwiftUI row diffing for responsive scrolling across large lossless libraries."
        )
    ]

    var body: some View {
        VStack(spacing: 0) {
            headerSection
                .padding(.horizontal, 28)
                .padding(.top, 26)
                .padding(.bottom, 20)

            Divider()
                .opacity(0.6)

            VStack(alignment: .leading, spacing: 16) {
                ForEach(Self.features) { feature in
                    featureRow(feature)
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 22)

            Divider()
                .opacity(0.6)

            footerSection
                .padding(.horizontal, 28)
                .padding(.vertical, 16)
        }
        .frame(width: 560)
        .background(Color(NSColor.windowBackgroundColor))
    }

    private var headerSection: some View {
        HStack(spacing: 16) {
            Image("Logo")
                .resizable()
                .scaledToFit()
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(Color.primary.opacity(0.1), lineWidth: 1)
                )

            VStack(alignment: .leading, spacing: 3) {
                Text("What's New in YM Pro \(version)")
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)

                Text("Lossless playback, library curation, and audio engine refinements.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)
        }
    }

    private func featureRow(_ feature: WhatsNewFeatureItem) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: feature.icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 32, height: 32)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(feature.title)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)

                Text(feature.detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
    }

    private var footerSection: some View {
        HStack {
            Button(action: onSupport) {
                Text("Support Independent Development")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)

            Spacer()

            Button(action: onContinue) {
                Text("Continue")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .frame(minWidth: 88)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        }
    }
}
