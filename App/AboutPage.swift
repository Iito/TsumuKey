import SwiftUI

/// About: version, the project on GitHub, and what's new in this version,
/// told for the person typing.
struct AboutPage: View {
    static let github = URL(string: "https://github.com/Iito/TsumuKey")!

    var body: some View {
        Form {
            Section {
                VStack(spacing: 4) {
                    Text("TsumuKey").font(.title2.bold())
                    Text("Version \(Self.version) (build \(Self.build))")
                        .font(.callout).foregroundStyle(.secondary)
                    Text("An open-source keyboard for people who type in several languages at once.")
                        .font(.callout).multilineTextAlignment(.center).padding(.top, 4)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            Section {
                Link(destination: Self.github) {
                    Label("TsumuKey on GitHub", systemImage: "chevron.left.forwardslash.chevron.right")
                }
                Link(destination: Self.github.appendingPathComponent("releases")) {
                    Label("Releases", systemImage: "shippingbox")
                }
                Link(destination: Self.github.appendingPathComponent("issues")) {
                    Label("Report a problem", systemImage: "exclamationmark.bubble")
                }
            }
            Section {
                ForEach(WhatsNew.changes, id: \.self) { change in
                    Text(LocalizedStringKey(change)).font(.callout)
                }
            } header: {
                Text("What's new in \(WhatsNew.version)")
            }
        }
    }

    static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?" }
    static var build: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?" }
}

/// User-facing changes in this version; replace them when a new version
/// reaches main (CHANGELOG.md is the build-by-build log).
enum WhatsNew {
    static let version = "0.14.4"
    static let changes = [
        "Suggestions use less memory (the ranker and Gemma run on spindll), so the keyboard is less likely to be closed by iOS.",
        "Japanese mode uses less memory in a long session: the dictionary cache is capped, so the keyboard is less likely to be closed by iOS.",
        "**Currency rates**: a Download rates / Update rates button in the Suggestion Bar settings. On mobile data the app asks first.",
        "**Back up settings**: export and import them from Set Up.",
        "Symbols: long-press O offers \" then `; long-press ( and ) adds [ and ]; long-press X is /.",
    ]
}
