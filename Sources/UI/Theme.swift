import SwiftUI

enum DDTheme {
    static let background = Color(red: 0.043, green: 0.071, blue: 0.118)
    static let surface = Color(red: 0.082, green: 0.125, blue: 0.196)
    static let surfaceElevated = Color(red: 0.118, green: 0.173, blue: 0.267)
    static let accent = Color(red: 0.102, green: 0.624, blue: 1.000)
    static let openGLTint = Color(red: 0.361, green: 0.902, blue: 0.627)
    static let vulkanTint = Color(red: 1.000, green: 0.478, blue: 0.349)
    static let warningTint = Color(red: 1.000, green: 0.784, blue: 0.341)
    static let textPrimary = Color.white
    static let textSecondary = Color.white.opacity(0.68)
}

struct DDBackendBadge: View {
    let choice: GraphicsBackendChoice

    private var color: Color {
        switch choice {
        case .openGLAngle: return DDTheme.openGLTint
        case .vulkanMoltenVK: return DDTheme.vulkanTint
        case .metalNative: return DDTheme.accent
        case .auto: return DDTheme.textSecondary
        }
    }

    var body: some View {
        Text(choice.shortTag)
            .font(.caption2.bold())
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(color.opacity(0.2))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }
}
