import BentoZipCore
import SwiftUI

enum SettingsFormatters {
    static let cacheLimitOptions: [Int] = [0, 512, 1024, 2048, 4096]

    static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    static func cacheLimitLabel(for megabytes: Int) -> String {
        switch megabytes {
        case 0: return String(localized: "Off")
        case 512: return "512 MB"
        case 1024: return "1 GB"
        case 2048: return "2 GB"
        case 4096: return "4 GB"
        default: return "\(megabytes) MB"
        }
    }
}

struct SettingsFooterBar<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack {
                Spacer()
                content
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(.bar)
        }
    }
}
