import PhotoCache
import SwiftUI
import SynologyAPI

private enum SettingsTab: String, CaseIterable, Identifiable {
    case general, viewing, storage, account, about

    var id: Self { self }
    var title: String {
        switch self {
        case .general: "General"
        case .viewing: "Viewing"
        case .storage: "Storage"
        case .account: "Account"
        case .about: "About"
        }
    }
    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .viewing: "eye"
        case .storage: "internaldrive"
        case .account: "person.crop.circle"
        case .about: "info.circle"
        }
    }
}

/// Settings with its own tab header. The system tab toolbar draws a strong selection
/// outline and shows the scroll-edge band only for some tabs and pointer positions;
/// this header has a quiet selection and one fixed divider on every tab.
struct SettingsView: View {
    let accounts: AccountController
    @AppStorage("settings.selectedTab") private var tab: SettingsTab = .general
    @State private var contentHeight: CGFloat = 400

    /// The tallest the page may be: the screen's usable height minus the title bar, the tab header and a margin.
    private static var maxContentHeight: CGFloat {
        max(300, (NSScreen.main?.visibleFrame.height ?? 800) - 180)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                ForEach(SettingsTab.allCases) { item in
                    tabButton(item)
                }
            }
            .padding(.vertical, 8)
            Divider()
            ScrollView {
                content
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.height
                    } action: {
                        contentHeight = $0
                    }
            }
            .scrollEdgeEffectHidden(true, for: .top)
            .frame(height: min(contentHeight, Self.maxContentHeight))
        }
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
        .navigationTitle(tab.title)
        .focusRingsOnlyForKeyboardNavigation()
    }

    @ViewBuilder private var content: some View {
        switch tab {
        case .general:
            GeneralSettingsView(model: accounts.context?.model)
        case .viewing:
            ViewingSettingsView()
        case .storage:
            AccountScoped(accounts: accounts) { context in
                StorageSettingsView(accounts: accounts).environment(context.model)
            }
        case .account:
            AccountSettingsView(accounts: accounts)
        case .about:
            AboutSettingsView()
        }
    }

    private func tabButton(_ item: SettingsTab) -> some View {
        let selected = item == tab
        return Button {
            tab = item
        } label: {
            VStack(spacing: 3) {
                Image(systemName: item.symbol)
                    .font(.system(size: 18))
                    .frame(height: 22)
                Text(item.title).font(.caption)
            }
            .frame(width: 72, height: 46)
            .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            .background(
                selected ? AnyShapeStyle(.quaternary.opacity(0.5)) : AnyShapeStyle(.clear),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct GeneralSettingsView: View {
    /// The open account's library; nil while signed out.
    let model: LibraryModel?
    @AppStorage(AppPreferences.Key.photoDownloadDirectory) private var downloadDirectory = ""

    private var path: String {
        let path =
            downloadDirectory.isEmpty ? PhotoDownloadManager.directory.path : downloadDirectory
        return (path as NSString).abbreviatingWithTildeInPath
    }

    var body: some View {
        Form {
            Section("Downloads") {
                LabeledContent("Download folder") {
                    HStack {
                        Text(path)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                            .help(path)
                        Button("Choose…") {
                            if let url = PhotoDownloadManager.chooseDirectory() {
                                downloadDirectory = url.path
                            }
                        }
                    }
                }
            }
            if let model {
                Section {
                    UploadFolderRow(model: model, space: .personal)
                    if !model.sharedSpaceUnavailable { UploadFolderRow(model: model, space: .shared) }
                } header: {
                    Text("Uploads")
                } footer: {
                    Text("The NAS folders for photos and videos you upload to a library. Albums and open folders are not affected.")
                }
            }
            Section("Network") {
                LocalNetworkAccessRow()
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
    }
}

/// The folder on the NAS that uploads to one library go to.
private struct UploadFolderRow: View {
    let model: LibraryModel
    let space: PhotoSpace
    @State private var choosing = false

    var body: some View {
        let folder = model.uploadFolder(for: space)
        LabeledContent(space == .personal ? "Personal Library" : "Shared Library") {
            HStack {
                Text(folder?.path ?? "PhotoLibrary (default)")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                    .help(folder?.path ?? "")
                if folder != nil {
                    Button("Use Default") { model.setUploadFolder(nil, for: space) }
                }
                Button("Choose…") { choosing = true }
                    .disabled(model.repository == nil)
            }
        }
        .sheet(isPresented: $choosing) {
            if let repository = model.repository {
                UploadFolderPicker(space: space, repository: repository, current: folder) { model.setUploadFolder($0, for: space) }
            }
        }
    }
}

/// Shows the Local Network permission after **Check**; checking may show the system prompt.
private struct LocalNetworkAccessRow: View {
    @Environment(\.openURL) private var openURL
    @State private var access: LocalNetworkAccess?
    @State private var checking = false
    @State private var checkRequest = 0

    var body: some View {
        LabeledContent {
            HStack(spacing: 8) {
                if checking {
                    ProgressView().controlSize(.small)
                } else if let access {
                    HStack(spacing: 5) {
                        Circle().fill(color(access)).frame(width: 8, height: 8)
                        Text(title(access)).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
                if access == .denied, !checking {
                    Button("Open System Settings…") { openURL(LocalNetworkProbe.systemSettingsURL) }
                }
                Button("Check") { checkRequest += 1 }
                    .disabled(checking)
            }
        } label: {
            SettingLabel(
                "Local network access",
                help: """
                    Needed to reach a NAS on your local network. Connections through a VPN such as Tailscale don't need it.
                    """)
        }
        .task(id: checkRequest) {
            guard checkRequest > 0 else { return }
            checking = true
            let result = await LocalNetworkProbe.check()
            guard !Task.isCancelled else { return }
            access = result
            checking = false
        }
    }

    private func title(_ access: LocalNetworkAccess) -> String {
        switch access {
        case .allowed: "Allowed"
        case .denied: "Denied"
        case .noLocalNetwork: "No local network"
        case .undetermined: "Not determined"
        }
    }

    private func color(_ access: LocalNetworkAccess) -> Color {
        switch access {
        case .allowed: .green
        case .denied: .red
        case .noLocalNetwork, .undetermined: .secondary
        }
    }
}

private struct ViewingSettingsView: View {
    @EnvironmentObject private var preferences: AppPreferences
    @AppStorage(AppPreferences.Key.viewerHighlightThreshold) private var highlightThreshold = 100.0
    @AppStorage(AppPreferences.Key.viewerFocusEdgeTolerance) private var focusEdgeTolerance = 1.5

    var body: some View {
        Form {
            Section {
                ThumbnailQualityPicker(size: $preferences.thumbnailSize)
                Picker(selection: $preferences.viewerImageQuality) {
                    ForEach(ViewerImageQuality.allCases, id: \.self) {
                        Text($0.displayName).tag($0)
                    }
                } label: {
                    SettingLabel(
                        "Photo quality",
                        help: """
                            Controls what the full-screen viewer shows for regular image files. Large is about Full HD and smaller than the original. "Large, then Original" shows the large preview until the original is available.
                            """)
                }
                Picker(selection: $preferences.viewerRAWImageQuality) {
                    ForEach(ViewerImageQuality.allCases, id: \.self) {
                        Text($0.displayName).tag($0)
                    }
                } label: {
                    SettingLabel(
                        "RAW quality",
                        help: """
                            Controls what the full-screen viewer shows for RAW image files. Large is a smaller, developed preview of about Full HD, and often preferable to slowly rendering the RAW file itself. "Large, then Original" shows the large preview until the original is decoded.
                            """)
                }
                Picker(selection: $preferences.videoQuality) {
                    ForEach(VideoQualityPreference.allCases, id: \.self) {
                        Text($0.displayName).tag($0)
                    }
                } label: {
                    SettingLabel(
                        "Default video quality",
                        help: """
                            Controls requested video quality. The NAS may not have all qualities available, this is done best-effort.
                            """)
                }
            } header: {
                Text("Quality")
            } footer: {
                Text("Higher qualities are sharper but load slower and use more data and space.")
            }
            Section("Timeline") {
                Toggle("Always show timeline scrubber", isOn: $preferences.alwaysShowsTimeline)
                Picker(selection: $preferences.stackingCandidates) {
                    ForEach(StackingCandidates.allCases, id: \.self) {
                        Text($0.displayName).tag($0)
                    }
                } label: {
                    SettingLabel(
                        "Stack",
                        help: """
                            Shows photos with the same name in the same folder as one item, such as a RAW file and its JPEG or HEIC. Actions on a stack apply to all its files.
                            RAW Files with Other Images stacks only groups that contain a RAW file.
                            """)
                }
                Picker(selection: $preferences.stackingMatch) {
                    ForEach(StackingMatch.allCases, id: \.self) {
                        Text($0.displayName).tag($0)
                    }
                } label: {
                    SettingLabel(
                        "Match by",
                        help: """
                            Name and Folder suits RAW files and their JPEG or HEIC. With All Photos, it can stack unrelated photos that share a name, such as IMG_0082 from different years.
                            Adding the capture time avoids that, but separates files whose camera clock was set to another time zone.
                            """)
                }
                .disabled(preferences.stackingCandidates == .off)
                Picker(selection: $preferences.stackingDisplay) {
                    ForEach(StackingDisplay.allCases, id: \.self) {
                        Text($0.displayName).tag($0)
                    }
                } label: {
                    SettingLabel(
                        "Show",
                        help: """
                            Which file of a stack is shown. Processed Image prefers TIFF, then JPEG, then HEIC, then PNG.
                            """)
                }
                .disabled(preferences.stackingCandidates == .off)
            }
            Section("Viewer") {
                Picker(selection: $preferences.pixelInterpolation) {
                    ForEach(PixelInterpolationPreference.allCases, id: \.self) {
                        Text($0.displayName).tag($0)
                    }
                } label: {
                    SettingLabel(
                        "Pixel interpolation",
                        help: """
                            Whether the viewer smooths pixels when zoomed in.
                            """)
                }
                Toggle(
                    "Show filmstrip and overlay buttons in toolbar",
                    isOn: $preferences.showsViewerToolbarTools)
            }
            Section("Inspection overlays") {
                LabeledContent {
                    HStack {
                        Slider(value: $highlightThreshold, in: 80...100, step: 1)
                        Text("\(Int(highlightThreshold))%").monospacedDigit().frame(
                            width: 44, alignment: .trailing)
                    }
                } label: {
                    SettingLabel(
                        "Highlight peaking",
                        help: """
                            Marks near-white areas in red once their brightest color channel reaches this level. Lower values mark more.
                            It reads the displayed image, so it does not show clipping in the camera's raw data.
                            """)
                }
                LabeledContent {
                    HStack {
                        Slider(value: $focusEdgeTolerance, in: 1...2.5, step: 0.1)
                        Text(String(format: "%.1f×", focusEdgeTolerance)).monospacedDigit().frame(
                            width: 44, alignment: .trailing)
                    }
                } label: {
                    SettingLabel(
                        "Focus edge tolerance",
                        help: """
                            Focus edges marks the photo's sharpest edges in green. Higher values also mark edges up to this many times softer.
                            It shows where focus is best in this photo, not whether the photo is sharp. Noise, compression and sharpening can mislead it.
                            """)
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
    }
}

/// A setting's title with a help button that explains its options in a popover.
private struct SettingLabel: View {
    let title: String
    let help: String
    @State private var showsHelp = false

    init(_ title: String, help: String) {
        self.title = title
        self.help = help
    }

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
            Button {
                showsHelp.toggle()
            } label: {
                Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Help for \(title)")
            .popover(isPresented: $showsHelp, arrowEdge: .trailing) {
                Text(help)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 300, alignment: .leading)
                    .padding(12)
            }
        }
    }
}

private struct StorageSettingsView: View {
    let accounts: AccountController
    @Environment(LibraryModel.self) private var library
    @EnvironmentObject private var preferences: AppPreferences
    @Environment(\.openWindow) private var openWindow
    @State private var confirmsClear = false
    @State private var totalUsage: Int64 = 0

    var body: some View {
        Form {
            Section {
                CacheSizeSlider()
                if preferences.budgetBytes < totalUsage {
                    Text(
                        "Removes about \((totalUsage - preferences.budgetBytes).fileSizeText) of cached data."
                    )
                    .font(.caption).foregroundStyle(.orange)
                }
                LabeledContent("In use", value: library.cacheUsage.fileSizeText)
                    .monospacedDigit()
            } header: {
                Text("Cache")
            } footer: {
                Text(
                    "Counts cached photos, videos and metadata. The folder in Finder can be a few percent larger."
                )
            }
            CacheUsageView(
                accounts: accounts,
                refreshKey: "\(library.cacheUsage)/\(library.cacheInventoryRevision)",
                totalUsage: $totalUsage)
            Section("Offline use") {
                LabeledContent {
                    Button("Download…") { openWindow(id: "thumbnail-download") }
                } label: {
                    caption(
                        "Download thumbnails",
                        "Photos from chosen dates show instantly and stay visible offline.")
                }
            }
            Section {
                LabeledContent {
                    Button("Revalidate") { Task { await library.revalidateAllMetadata() } }
                } label: {
                    caption(
                        "Revalidate metadata",
                        "Brings an out-of-date library view in line with the NAS.")
                }
                LabeledContent {
                    Button("Clear") { Task { await library.clearMetadataCache() } }
                } label: {
                    caption(
                        "Clear metadata",
                        "Frees space used by library details. Thumbnails and photos stay.")
                }
                LabeledContent {
                    Button("Clear…", role: .destructive) { confirmsClear = true }
                } label: {
                    caption(
                        "Clear thumbnails and images",
                        "Frees space used by thumbnails, previews, photos and videos. Library details stay."
                    )
                }
            } header: {
                HStack {
                    Text("Maintenance")
                    if library.cacheResetInProgress { ProgressView().controlSize(.small) }
                }
            } footer: {
                if let error = library.cacheResetError { Text(error).foregroundStyle(.red) }
            }
            .disabled(library.cacheResetInProgress)
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .task { await library.refreshUsage() }
        .confirmationDialog("Clear thumbnails and images?", isPresented: $confirmsClear) {
            Button("Clear", role: .destructive) { Task { await library.clearImageCache() } }
        } message: {
            Text("Thumbnails and photos are downloaded again as you browse.")
        }
    }

    private func caption(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct AccountSettingsView: View {
    let accounts: AccountController
    @Environment(\.openWindow) private var openWindow
    @State private var signingOut: StoredAccount?

    var body: some View {
        Form {
            Section("Signed in") {
                if let context = accounts.context {
                    if let account = context.account {
                        LabeledContent("Server", value: account.serverURL.absoluteString)
                        LabeledContent("User", value: account.username)
                    } else {
                        LabeledContent("Source", value: ".env file")
                    }
                } else {
                    Text("Not signed in").foregroundStyle(.secondary)
                }
            }
            if accounts.usesEnvironmentFile {
                Section {
                    Text(
                        "A .env file beside the app supplies the account. Remove it to sign in from the app."
                    )
                    .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    ForEach(accounts.accounts) { account in
                        LabeledContent(account.displayName) {
                            HStack {
                                if accounts.context?.account?.id == account.id {
                                    Text("Open").foregroundStyle(.secondary)
                                } else {
                                    Button("Switch") { Task { await accounts.switchTo(account) } }
                                }
                                Button("Sign Out…", role: .destructive) { signingOut = account }
                            }
                        }
                    }
                    Button("Add Account…") { openWindow(id: AddAccountWindow.id) }
                        .disabled(accounts.context == nil)
                } header: {
                    Text("Accounts on this Mac")
                } footer: {
                    Text("Signing out also deletes the account’s cached photos on this Mac.")
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .confirmationDialog(
            "Sign out of \(signingOut?.displayName ?? "this account")?",
            isPresented: Binding(get: { signingOut != nil }, set: { if !$0 { signingOut = nil } }),
            presenting: signingOut
        ) { account in
            Button("Sign Out and Delete Cache", role: .destructive) {
                Task { await accounts.signOut(account) }
            }
        } message: { _ in
            Text("Its saved password and cached photos are removed from this Mac.")
        }
    }
}
