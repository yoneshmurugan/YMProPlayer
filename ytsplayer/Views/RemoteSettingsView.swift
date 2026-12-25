// RemoteSettingsView.swift
// ytsplayer
//
// Settings -> Remote tab for local Wi-Fi remote control, QR/PIN pairing,
// trusted-network notices, and headless hardware/sleep preferences.

import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins
import AppKit

struct RemoteSettingsView: View {
    @ObservedObject var remoteServer: RemoteControlServer
    private let explicitAccent: Color?
    @AppStorage("appAccentColor") private var storedAccentColor: AppAccentColor = .purple

    @State private var copiedTarget: CopyTarget?
    @State private var copyFeedbackTask: Task<Void, Never>?

    private enum CopyTarget: Equatable {
        case lanURL
        case localHostURL
    }

    init(remoteServer: RemoteControlServer, accent: Color? = nil) {
        self.remoteServer = remoteServer
        self.explicitAccent = accent
    }

    private var accent: Color {
        explicitAccent ?? storedAccentColor.color
    }

    private static let statusGreen = Color(
        red: 0x4A / 255.0,
        green: 0xDE / 255.0,
        blue: 0x80 / 255.0
    )

    private var lanURLString: String? {
        guard let ip = remoteServer.primaryIPAddress?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !ip.isEmpty else {
            return nil
        }
        return "http://\(ip):\(remoteServer.activePort)"
    }

    private var localHostURLString: String? {
        var normalized = ProcessInfo.processInfo.hostName
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.hasSuffix(".") {
            normalized.removeLast()
        }
        guard !normalized.isEmpty else { return nil }

        let baseName: String
        if normalized.lowercased().hasSuffix(".local") {
            baseName = String(normalized.dropLast(".local".count))
        } else if let dotIndex = normalized.firstIndex(of: ".") {
            baseName = String(normalized[..<dotIndex])
        } else {
            baseName = normalized
        }
        guard !baseName.isEmpty else { return nil }
        return "http://\(baseName).local:\(remoteServer.activePort)"
    }

    private var primaryAddressDisplay: String? {
        lanURLString ?? localHostURLString
    }

    private var connectedDevicesSummary: String {
        let count = remoteServer.connectedClientsCount
        return "\(count) / \(RemoteControlServer.maxConnectedRemotes) \(count == 1 ? "device" : "devices") connected"
    }

    private var headerStatusText: String {
        guard remoteServer.isRunning else {
            return "Local Wi-Fi Remote is Off"
        }
        if let address = primaryAddressDisplay {
            return "Active on \(address) · \(connectedDevicesSummary)"
        }
        return "Active on port \(remoteServer.activePort) · \(connectedDevicesSummary)"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                statusHeaderCard
                pairingSection
                hardwareAndHeadlessSection
            }
            .padding(24)
        }
        .onAppear {
            remoteServer.refreshNetworkInfo()
            if remoteServer.isRunning && remoteServer.currentPINStatus.remainingSeconds() == 0 {
                remoteServer.rotateManualPIN()
            }
        }
        .onDisappear {
            copyFeedbackTask?.cancel()
            copyFeedbackTask = nil
        }
    }

    // MARK: - 1. Status Header Card

    private var statusHeaderCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                ZStack {
                    if remoteServer.isRunning {
                        Circle()
                            .fill(Self.statusGreen.opacity(0.22))
                            .frame(width: 18, height: 18)
                    }
                    Circle()
                        .fill(remoteServer.isRunning ? Self.statusGreen : Color.secondary.opacity(0.45))
                        .frame(width: 8, height: 8)
                }
                .frame(width: 18, height: 18)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Local Wi-Fi Remote")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)

                    Text(headerStatusText)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(remoteServer.isRunning ? Color.primary.opacity(0.85) : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }

                Spacer(minLength: 8)

                Button {
                    remoteServer.refreshNetworkInfo()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Refresh local network address")
            }

            if let errorMessage = remoteServer.lastErrorMessage, !errorMessage.isEmpty {
                errorBanner(message: errorMessage)
            }

            Divider()
                .opacity(0.5)

            Toggle(isOn: Binding(
                get: { remoteServer.isEnabled },
                set: { remoteServer.setEnabled($0) }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Enable Local Wi-Fi Remote Control")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)

                    Text("Serve the offline YM Pro Remote web app on your local network so phones and tablets can control playback and inspect CoreAudio HAL.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineSpacing(1.5)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch)
            .tint(accent)
        }
        .padding(18)
        .background(
            LinearGradient(
                colors: [
                    (remoteServer.isRunning ? accent : Color.primary).opacity(remoteServer.isRunning ? 0.11 : 0.04),
                    Color.primary.opacity(0.03)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(
                    remoteServer.isRunning ? accent.opacity(0.28) : Color.primary.opacity(0.1),
                    lineWidth: 1
                )
        )
    }

    private func errorBanner(message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))

            Text(message)
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            Button("Retry") {
                remoteServer.refreshNetworkInfo()
                if !remoteServer.isRunning {
                    remoteServer.setEnabled(true)
                }
            }
            .font(.system(size: 11.5, weight: .semibold))
            .buttonStyle(.link)
        }
        .padding(10)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.orange.opacity(0.28), lineWidth: 1)
        )
        .foregroundStyle(Color.orange)
    }

    // MARK: - 2. QR & PIN Pairing Card

    private var pairingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("PAIRING & SECURITY")
                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                .tracking(0.8)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 16) {
                if remoteServer.isRunning {
                    activePairingContent
                } else {
                    inactivePairingPreview
                }

                securityWarningNote

                if remoteServer.isRunning {
                    resetPairingRow
                }
            }
            .padding(18)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Color.primary.opacity(0.1), lineWidth: 1)
            )
        }
    }

    private var activePairingContent: some View {
        HStack(alignment: .top, spacing: 20) {
            qrCodeColumn

            VStack(alignment: .leading, spacing: 14) {
                lanAddressBlock
                Divider().opacity(0.45)
                manualPINBlock
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var qrCodeColumn: some View {
        VStack(spacing: 8) {
            if let pairingURL = remoteServer.pairingURLString,
               !pairingURL.isEmpty,
               let qrImage = RemoteQRCodeRenderer.qrImage(for: pairingURL) {
                Image(nsImage: qrImage)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 144, height: 144)
                    .padding(12)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Color.black.opacity(0.1), lineWidth: 1)
                    )
                    .shadow(color: Color.black.opacity(0.18), radius: 8, y: 3)

                Text("Scan with Phone Camera")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(.secondary)

                    Text("No LAN IP")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)

                    Button("Refresh") {
                        remoteServer.refreshNetworkInfo()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .frame(width: 168, height: 168)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.primary.opacity(0.1), lineWidth: 1)
                )

                Text("Connect Wi-Fi or Ethernet")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var lanAddressBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("LAN URL")
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .tracking(0.7)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Text(lanURLString ?? localHostURLString ?? "Unavailable (no active LAN interface)")
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(primaryAddressDisplay == nil ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)

                Spacer(minLength: 6)

                let isCopied = copiedTarget == .lanURL
                Button {
                    if let copyURL = primaryAddressDisplay {
                        copyToPasteboard(copyURL, target: .lanURL)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .semibold))
                        Text(isCopied ? "Copied!" : "Copy")
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    }
                    .foregroundStyle(isCopied ? Self.statusGreen : Color.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        (isCopied ? Self.statusGreen : Color.primary).opacity(isCopied ? 0.14 : 0.08),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .disabled(primaryAddressDisplay == nil)
                .help("Copy LAN URL to Clipboard")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
            )

            if let localHostURL = localHostURLString {
                HStack(spacing: 6) {
                    Text("Bonjour / mDNS:")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)

                    Text(localHostURL)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)

                    let localCopied = copiedTarget == .localHostURL
                    Button {
                        copyToPasteboard(localHostURL, target: .localHostURL)
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: localCopied ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 10, weight: .semibold))
                            if localCopied {
                                Text("Copied!")
                                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            }
                        }
                        .foregroundStyle(localCopied ? Self.statusGreen : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Copy .local address")
                }
            }
        }
    }

    private var manualPINBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text("MANUAL PAIRING PIN")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .tracking(0.7)
                    .foregroundStyle(.secondary)

                Spacer()

                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let remaining = remoteServer.currentPINStatus.remainingSeconds(at: context.date)
                    let isExpiringSoon = remaining <= 30

                    HStack(spacing: 5) {
                        Image(systemName: "clock")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Expires in \(Self.formattedCountdown(remaining))")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    }
                    .foregroundStyle(isExpiringSoon ? Color.orange : Color.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(
                        (isExpiringSoon ? Color.orange : Color.primary).opacity(isExpiringSoon ? 0.14 : 0.06),
                        in: Capsule()
                    )
                    .onChange(of: remaining == 0) { _, isExpired in
                        if isExpired && remoteServer.isRunning {
                            remoteServer.rotateManualPIN()
                        }
                    }
                }
            }

            HStack(alignment: .center, spacing: 12) {
                Text(Self.formattedPIN(remoteServer.currentPINStatus.pin))
                    .font(.system(size: 26, weight: .bold, design: .monospaced))
                    .tracking(1.5)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)

                Spacer()

                Button {
                    remoteServer.rotateManualPIN()
                } label: {
                    Label("New PIN", systemImage: "arrow.triangle.2.circlepath")
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Generate a fresh 6-digit pairing PIN")
            }

            Text("Open the LAN URL on your device and enter this 6-digit PIN if you prefer not to scan the QR code.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var inactivePairingPreview: some View {
        HStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.045))
                    .frame(width: 78, height: 78)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Color.primary.opacity(0.09), lineWidth: 1)
                    )

                Image(systemName: "qrcode")
                    .font(.system(size: 32, weight: .medium))
                    .foregroundStyle(.secondary.opacity(0.7))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Pair a phone or tablet over Wi-Fi")
                    .font(.system(size: 13.5, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)

                Text("Turn on Local Wi-Fi Remote Control to generate a scan-ready QR code, LAN address, and rotating 6-digit pairing PIN.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Button("Turn On") {
                remoteServer.setEnabled(true)
            }
            .buttonStyle(.borderedProminent)
            .tint(accent)
            .controlSize(.small)
        }
    }

    private var securityWarningNote: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "shield.lefthalf.filled")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.orange)
                .padding(.top, 1)

            Text("Local Wi-Fi Remote uses unencrypted HTTP and WebSocket on your LAN. Enable only on trusted home or studio Wi-Fi networks.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.orange.opacity(0.2), lineWidth: 1)
        )
    }

    private var resetPairingRow: some View {
        HStack(spacing: 12) {
            Text("Invalidates the current QR code and immediately disconnects all paired browsers.")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 10)

            Button(role: .destructive) {
                remoteServer.regeneratePairingAndDisconnectAll()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text("Reset Pairing & Disconnect All Devices")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                }
                .foregroundStyle(.red)
            }
            .buttonStyle(.bordered)
            .help("Regenerate the 256-bit pairing token and close all active remote sessions")
        }
    }

    // MARK: - 3. Hardware & Headless Mac Controls

    private var hardwareAndHeadlessSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("HARDWARE & HEADLESS MAC")
                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                .tracking(0.8)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 14) {
                Toggle(isOn: Binding(
                    get: { remoteServer.allowHardwareControl },
                    set: { remoteServer.setAllowHardwareControl($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Allow DAC, Bit-Perfect & Volume Control from Remote")
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundStyle(.primary)

                        Text("Lets paired devices switch CoreAudio output hardware, adjust volume, and toggle Bit-Perfect or Hog Mode. Playback and queue controls remain active when off.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineSpacing(1.5)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)
                .tint(accent)

                Divider()
                    .opacity(0.45)

                VStack(alignment: .leading, spacing: 6) {
                    Toggle(isOn: Binding(
                        get: { remoteServer.keepAwakeWhileRemoteActive },
                        set: { remoteServer.setKeepAwakeWhileRemoteActive($0) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Keep Mac mini awake while Remote is active")
                                .font(.system(size: 13, weight: .semibold, design: .rounded))
                                .foregroundStyle(.primary)

                            Text("Prevents idle system sleep while the remote server is running so headless Mac setups stay reachable over Wi-Fi.")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .lineSpacing(1.5)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .toggleStyle(.switch)
                    .tint(accent)

                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                            .padding(.top, 1.5)

                        Text("Prevents idle sleep while the remote is active. Manually sleeping your Mac or closing a MacBook lid pauses the remote until wake.")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .lineSpacing(1.5)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(18)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Color.primary.opacity(0.1), lineWidth: 1)
            )
        }
    }

    // MARK: - Helpers

    private func copyToPasteboard(_ value: String, target: CopyTarget) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)

        withAnimation(.easeInOut(duration: 0.15)) {
            copiedTarget = target
        }

        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            if copiedTarget == target {
                withAnimation(.easeInOut(duration: 0.15)) {
                    copiedTarget = nil
                }
            }
        }
    }

    private static func formattedPIN(_ rawPIN: String) -> String {
        let trimmed = rawPIN.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 6 else { return trimmed }
        return "\(trimmed.prefix(3)) \(trimmed.suffix(3))"
    }

    private static func formattedCountdown(_ totalSeconds: Int) -> String {
        let clamped = max(0, totalSeconds)
        let minutes = clamped / 60
        let seconds = clamped % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

// MARK: - Nearest-Neighbor QR Code Renderer

@MainActor
private enum RemoteQRCodeRenderer {
    private static let context = CIContext()
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 4
        return cache
    }()

    static func qrImage(for payload: String, pointSize: CGFloat = 144) -> NSImage? {
        let key = payload as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }

        guard let data = payload.data(using: .utf8), !data.isEmpty else {
            return nil
        }

        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"

        guard let outputImage = filter.outputImage else {
            return nil
        }

        let extent = outputImage.extent.integral
        guard extent.width > 0, extent.height > 0,
              let sourceCGImage = context.createCGImage(outputImage, from: extent) else {
            return nil
        }

        // Upscale by an integer multiple using nearest-neighbor interpolation for razor-sharp QR modules.
        let targetPixels = max(256.0, pointSize * 2.0)
        let scale = max(1, Int(ceil(targetPixels / max(extent.width, extent.height))))
        let scaledWidth = Int(extent.width) * scale
        let scaledHeight = Int(extent.height) * scale

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let cgContext = CGContext(
            data: nil,
            width: scaledWidth,
            height: scaledHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        cgContext.interpolationQuality = .none
        cgContext.draw(sourceCGImage, in: CGRect(x: 0, y: 0, width: scaledWidth, height: scaledHeight))

        guard let scaledCGImage = cgContext.makeImage() else {
            return nil
        }

        let image = NSImage(cgImage: scaledCGImage, size: NSSize(width: pointSize, height: pointSize))
        cache.setObject(image, forKey: key)
        return image
    }
}
