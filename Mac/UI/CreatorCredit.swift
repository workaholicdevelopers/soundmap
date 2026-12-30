import AppKit
import SwiftUI

/// Local artwork in SoundmapUI.framework. No request is made until the link is clicked.
private final class BrandResources {}

struct CreatorCredit: View {
    @Environment(\.palette) private var palette
    var showVersion = false

    static let website = URL(string: "https://workaholicdevelopers.com/")!
    static let resources = Bundle(for: BrandResources.self)
    static func mark(dark: Bool) -> String { dark ? "logo-mark-dark" : "logo-mark" }

    // These PNGs are framework resources, outside the app's asset catalog.
    private static func loadMark(dark: Bool) -> NSImage? {
        guard let url = resources.url(forResource: mark(dark: dark), withExtension: "png") else { return nil }
        return NSImage(contentsOf: url)
    }

    private static let darkMark = loadMark(dark: true)
    private static let lightMark = loadMark(dark: false)

    var body: some View {
        Link(destination: Self.website) {
            HStack(spacing: 8) {
                if let mark = palette.isDark ? Self.darkMark : Self.lightMark {
                    Image(nsImage: mark)
                        .resizable().scaledToFit().frame(width: 28, height: 27)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(showVersion ? "Soundmap \(SoundmapUIInfo.version) by" : "Created by")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.ink2)
                    Text("Workaholic Developers")
                        .font(.system(size: showVersion ? 11.5 : 12.5, weight: .semibold))
                        .foregroundStyle(palette.ink)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.9)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Created by Workaholic Developers")
        .help("Visit Workaholic Developers in your browser")
    }
}
