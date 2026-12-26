// WhatsNewSheetView.swift
// ytsplayer
//
// Restrained macOS release notes sheet summarizing highlights for the current version.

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
            icon: "icloud",
            title: "Progressive pCloud Streaming",
            detail: "Stream directly from pCloud OAuth accounts or share links over HTTPS with chunked Range buffering, instant seeking, and a rolling local cache — no pCloud Drive mount needed."
        ),
        WhatsNewFeatureItem(
            icon: "headphones",
            title: "Multichannel & Spatial Audio",
            detail: "Native 5.1 / 7.1 playback with binaural rendering, Atmos JOC support, and an ATMOS JOC indicator in the sidebar output status card."
        ),
        WhatsNewFeatureItem(
            icon: "waveform.path.ecg",
            title: "Redesigned Audio Signal Path",
            detail: "Monochrome studio-grade pipeline inspector and PNG share card displaying live sample rate, bit depth, stream source, and output switching."
        ),
        WhatsNewFeatureItem(
            icon: "slider.horizontal.3",
            title: "Parametric EQ & Settings Access",
            detail: "Open Equalizer Studio directly from Settings → Audio, with per-output AutoEq profile memory and crossfeed controls."
        ),
        WhatsNewFeatureItem(
            icon: "dial.low",
            title: "Playback & Library Refinements",
            detail: "Unified monochrome Cloud Storage and Library UI, inline streaming buffer indicator, and improved Next / Play transition handling."
        )
    ]

    var body: some View {
        VStack(spacing: 0) {
            headerSection
                .padding(.horizontal, 26)
                .padding(.top, 24)
                .padding(.bottom, 18)

            Divider()

            VStack(alignment: .leading, spacing: 14) {
                ForEach(Self.features) { feature in
                    featureRow(feature)
                }
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 20)

            Divider()

            footerSection
                .padding(.horizontal, 26)
                .padding(.vertical, 14)
        }
        .frame(width: 560)
        .background(Color(NSColor.windowBackgroundColor))
    }

    private var headerSection: some View {
        HStack(spacing: 14) {
            Image("Logo")
                .resizable()
                .scaledToFit()
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.primary.opacity(0.10), lineWidth: 0.75)
                )

            VStack(alignment: .leading, spacing: 2) {
                Text("What's New in YM Pro \(version)")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.primary)

                Text("Cloud streaming, spatial audio, and interface refinements.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)
        }
    }

    private func featureRow(_ feature: WhatsNewFeatureItem) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: feature.icon)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2) {
                Text(feature.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)

                Text(feature.detail)
                    .font(.system(size: 11.5))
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
                Text("Support YM Pro")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)

            Spacer()

            Button(action: onContinue) {
                Text("Continue")
                    .font(.system(size: 12.5, weight: .medium))
                    .frame(minWidth: 80)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        }
    }
}
