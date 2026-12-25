// ThemeManager.swift
// ytsplayer

import SwiftUI
import Combine
import AppKit

enum AppThemeMode: String, CaseIterable, Identifiable {
    case system = "System"
    case light = "Light"
    case dark = "Dark"
    
    var id: String { self.rawValue }
    
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

enum AppAccentColor: String, CaseIterable, Identifiable {
    case purple = "Deep Purple"
    case blue = "Ocean Blue"
    case pink = "Neon Pink"
    case green = "Emerald Green"
    case orange = "Sunset Orange"
    
    var id: String { self.rawValue }
    
    var color: Color {
        switch self {
        case .purple: return .purple
        case .blue: return .blue
        case .pink: return .pink
        case .green: return .green
        case .orange: return .orange
        }
    }
}

enum GlassIntensity: String, CaseIterable, Identifiable {
    case ultraThin = "Ultra Thin"
    case thin = "Thin"
    case regular = "Regular"
    case thick = "Thick"
    
    var id: String { self.rawValue }
    
    var material: Material {
        switch self {
        case .ultraThin: return .ultraThinMaterial
        case .thin: return .thinMaterial
        case .regular: return .regularMaterial
        case .thick: return .thickMaterial
        }
    }
}

enum ThemePalette {
    static func canvasGradientColors(for colorScheme: ColorScheme) -> [Color] {
        switch colorScheme {
        case .light:
            return [
                Color(red: 0.96, green: 0.95, blue: 0.99),
                Color(red: 0.95, green: 0.97, blue: 0.995),
                Color(red: 0.92, green: 0.94, blue: 0.975)
            ]
        case .dark:
            return [
                Color(red: 0.1, green: 0.05, blue: 0.2),
                Color(red: 0.05, green: 0.08, blue: 0.2),
                Color(red: 0.02, green: 0.02, blue: 0.05)
            ]
        @unknown default:
            return [
                Color(red: 0.1, green: 0.05, blue: 0.2),
                Color(red: 0.05, green: 0.08, blue: 0.2),
                Color(red: 0.02, green: 0.02, blue: 0.05)
            ]
        }
    }

    static func primaryGlowColor(for colorScheme: ColorScheme) -> Color {
        switch colorScheme {
        case .light: return Color.purple.opacity(0.10)
        case .dark: return Color.purple.opacity(0.3)
        @unknown default: return Color.purple.opacity(0.3)
        }
    }

    static func secondaryGlowColor(for colorScheme: ColorScheme) -> Color {
        switch colorScheme {
        case .light: return Color.cyan.opacity(0.08)
        case .dark: return Color.cyan.opacity(0.15)
        @unknown default: return Color.cyan.opacity(0.15)
        }
    }

    static func headerGradientColors(for colorScheme: ColorScheme) -> [Color] {
        switch colorScheme {
        case .light:
            return [
                Color(red: 0.12, green: 0.11, blue: 0.18),
                Color(red: 0.36, green: 0.35, blue: 0.44)
            ]
        case .dark:
            return [.white, .gray]
        @unknown default:
            return [.white, .gray]
        }
    }

    static func surfaceBorder(for colorScheme: ColorScheme) -> Color {
        switch colorScheme {
        case .light: return Color.black.opacity(0.09)
        case .dark: return Color.primary.opacity(0.08)
        @unknown default: return Color.primary.opacity(0.08)
        }
    }

    static func glassBorder(for colorScheme: ColorScheme) -> Color {
        switch colorScheme {
        case .light: return Color.black.opacity(0.09)
        case .dark: return Color.white.opacity(0.15)
        @unknown default: return Color.white.opacity(0.15)
        }
    }

    static func supportButtonFill(for colorScheme: ColorScheme) -> Color {
        switch colorScheme {
        case .light: return Color(red: 0.96, green: 0.94, blue: 1.0)
        case .dark: return Color(red: 0.09, green: 0.06, blue: 0.14)
        @unknown default: return Color(red: 0.09, green: 0.06, blue: 0.14)
        }
    }

    static func accentHighlightPurple(for colorScheme: ColorScheme) -> Color {
        switch colorScheme {
        case .light: return Color(red: 0.49, green: 0.23, blue: 0.85)
        case .dark: return Color(red: 0.78, green: 0.52, blue: 1.0)
        @unknown default: return Color(red: 0.78, green: 0.52, blue: 1.0)
        }
    }
}

class ThemeManager: ObservableObject {
    @AppStorage("appThemeMode") private var storedThemeMode: AppThemeMode = .dark
    @AppStorage("appAccentColor") private var storedAccentColor: AppAccentColor = .purple
    @AppStorage("glassIntensity") private var storedGlassIntensity: GlassIntensity = .thin
    
    @Published var themeMode: AppThemeMode {
        didSet {
            storedThemeMode = themeMode
            applyAppAppearance()
        }
    }
    
    @Published var accentColor: AppAccentColor {
        didSet { storedAccentColor = accentColor }
    }
    
    @Published var glassIntensity: GlassIntensity {
        didSet { storedGlassIntensity = glassIntensity }
    }
    
    init() {
        // Initialize published properties from AppStorage
        let defaultTheme: AppThemeMode = UserDefaults.standard.string(forKey: "appThemeMode").flatMap { AppThemeMode(rawValue: $0) } ?? .dark
        let defaultAccent: AppAccentColor = UserDefaults.standard.string(forKey: "appAccentColor").flatMap { AppAccentColor(rawValue: $0) } ?? .purple
        let defaultGlass: GlassIntensity = UserDefaults.standard.string(forKey: "glassIntensity").flatMap { GlassIntensity(rawValue: $0) } ?? .thin
        
        self.themeMode = defaultTheme
        self.accentColor = defaultAccent
        self.glassIntensity = defaultGlass
        applyAppAppearance()
    }

    private func applyAppAppearance() {
        let appearance = themeMode.nsAppearance
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                NSApp?.appearance = appearance
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    NSApp?.appearance = appearance
                }
            }
        }
    }
}

private struct LiquidGlassBackgroundModifier: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content
                .background(shape.fill(Material.ultraThin))
                .overlay(shape.strokeBorder(ThemePalette.glassBorder(for: colorScheme), lineWidth: 1))
        }
    }
}

extension View {
    /// Applies Apple's native liquid glass effect on macOS 26+ and falls back to ultraThin material.
    func liquidGlassBackground(cornerRadius: CGFloat = 16) -> some View {
        self.modifier(LiquidGlassBackgroundModifier(cornerRadius: cornerRadius))
    }
}
