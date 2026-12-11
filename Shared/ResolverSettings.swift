import SwiftUI
import WatchConnectivity

@MainActor
final class ResolverSettings: ObservableObject {
    static let shared = ResolverSettings()
    nonisolated static let messageKey = "resolverSettingsURL"
    nonisolated static let timestampKey = "resolverSettingsDate"

    @Published private(set) var baseURL: URL
    @Published var formatID: String {
        didSet { UserDefaults.standard.set(formatID, forKey: "resolverFormatID") }
    }
    private var timestamp: Double

    var resolver: MusicResolver { MusicResolver(baseURL: baseURL) }

    private init() {
        let defaults = UserDefaults.standard
        baseURL = MusicResolver.validatedBaseURL(defaults.string(forKey: Self.messageKey) ?? "") ?? MusicResolver.defaultURL
        timestamp = defaults.double(forKey: Self.timestampKey)
        formatID = defaults.string(forKey: "resolverFormatID") ?? ""
    }

    func setURL(_ url: URL) {
        guard baseURL != url else { return }
        save(url, date: max(Date().timeIntervalSince1970, timestamp.nextUp))
        sync()
    }

    func receive(url: String?, date: Double?) {
        guard let url, let parsed = MusicResolver.validatedBaseURL(url), let date, date.isFinite,
              date > timestamp || (date == timestamp && url > baseURL.absoluteString) else { return }
        save(parsed, date: date)
    }

    func sync() {
        guard timestamp > 0, WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        #if os(iOS)
        guard WCSession.default.isPaired, WCSession.default.isWatchAppInstalled else { return }
        #endif
        WCSession.default.transferUserInfo([Self.messageKey: baseURL.absoluteString, Self.timestampKey: timestamp])
    }

    private func save(_ url: URL, date: Double) {
        baseURL = url
        timestamp = date
        UserDefaults.standard.set(url.absoluteString, forKey: Self.messageKey)
        UserDefaults.standard.set(date, forKey: Self.timestampKey)
    }
}

struct ResolverURLEditor: View {
    @ObservedObject private var settings = ResolverSettings.shared
    @State private var urlText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("https://…", text: $urlText)
                #if os(iOS)
                .textContentType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                #endif
                .accessibilityLabel("Music resolver URL")
            Button("Save server") {
                if let url = MusicResolver.validatedBaseURL(urlText) { settings.setURL(url) }
            }
            .disabled(MusicResolver.validatedBaseURL(urlText) == nil || urlText == settings.baseURL.absoluteString)
            Button("Use default") {
                settings.setURL(MusicResolver.defaultURL)
                urlText = MusicResolver.defaultURL.absoluteString
            }
        }
        .onAppear { urlText = settings.baseURL.absoluteString }
        .onChange(of: settings.baseURL) { _, value in urlText = value.absoluteString }
    }
}
