// UpdateAvailableSheetView.swift
// ytsplayer
//
// Restrained macOS sheet prompting users when a newer YM Pro version is live on the Mac App Store.

import SwiftUI

struct UpdateAvailableSheetView: View {
    let update: AppStoreUpdateInfo
    let currentVersion: String
    let currentBuild: String
    let onUpdate: () -> Void
    let onLater: () -> Void
    let onSkip: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            headerSection
                .padding(.horizontal, 26)
                .padding(.top, 24)
                .padding(.bottom, 18)

            Divider()
                .opacity(0.6)

            releaseNotesSection
                .padding(.horizontal, 26)
                .padding(.vertical, 18)

            Divider()
                .opacity(0.6)

            footerSection
                .padding(.horizontal, 26)
                .padding(.vertical, 16)
        }
        .frame(width: 480)
        .background(Color(NSColor.windowBackgroundColor))
    }

    private var headerSection: some View {
        HStack(spacing: 16) {
            Image("Logo")
                .resizable()
                .scaledToFit()
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                )

            VStack(alignment: .leading, spacing: 5) {
                Text("YM Pro \(update.version) Available")
                    .font(.system(size: 19, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)

                HStack(spacing: 8) {
                    Text("Installed v\(currentVersion) (\(currentBuild))")
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)

                    Image(systemName: "arrow.right")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.secondary)

                    Text("v\(update.version)")
                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                }
            }

            Spacer(minLength: 0)
        }
    }

    private var releaseNotesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("What's New on the Mac App Store")
                .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)

            ScrollView {
                Text(
                    update.releaseNotes
                        ?? "This update includes audio engine improvements, stability fixes, and new refinements for YM Pro."
                )
                .font(.system(size: 12.5))
                .foregroundStyle(.primary.opacity(0.92))
                .lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
            .frame(maxHeight: 160)
            .padding(12)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
    }

    private var footerSection: some View {
        HStack(spacing: 10) {
            Button("Skip This Version") {
                onSkip()
            }
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium, design: .rounded))
            .foregroundStyle(.secondary)

            Spacer()

            Button("Later") {
                onLater()
            }
            .buttonStyle(.bordered)
            .controlSize(.large)

            Button("Update on App Store") {
                onUpdate()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
    }
}
