import AuthenticationServices
import SwiftUI
import TVCore
#if os(iOS)
import PhotosUI
#endif

/// Settings › Account: sign in with Apple or Telegram. Signed in, a member card leads, then the ways they sign in,
/// Sign Out and Delete Account. On Apple TV the card takes the left column.
struct AccountView: View {
    @State private var accounts = AccountStore.shared
    @State private var error: String?
    @State private var confirmsDeletion = false
    #if os(tvOS)
    /// Moving off Delete Account takes the second press's question back, as Offline Cache's Delete All does.
    @FocusState private var deletionFocused: Bool
    #endif
    @State private var appleRequest = AppleSignInRequest()
    #if DEBUG
    @MainActor private static var qaAppleWebStarted = false
    #endif
    #if !os(tvOS)
    @State private var appleWebSheet = AppleWebSignInSheet()
    #endif
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.codaSettings) private var coda
    @Environment(\.openRoute) private var openRoute
    #endif
    #if !os(tvOS)
    /// The viewer's own picture (#4038): asked for as the reader asks for its background.
    @State private var choosingPhoto = false
    @State private var avatar: CGImage?
    #if os(iOS)
    @State private var pickedPhoto: PhotosPickerItem?
    #endif
    #endif

    var body: some View {
        page {
            if let account = accounts.account {
                cardSection(account)
                messages
                if accounts.telegramLogin != nil { telegramSection } else if accounts.appleWebLogin != nil { appleWebSection } else { methodsSection(account) }
                endSection
            } else {
                if accounts.telegramLogin != nil { telegramSection } else if accounts.appleWebLogin != nil { appleWebSection } else { signedOutSection }
                messages
            }
            licensesSection
        }
        .task(id: scenePhase == .active) {
            guard scenePhase == .active else { return }
            await accounts.refresh(force: true)
        }
        .task { await accounts.checkAppTransaction() }
        .task {
            await accounts.checkAppleWeb()
            #if DEBUG
            // `-qaAccountTelegram 1`: starts a Telegram sign-in without a tap (and without leaving for Telegram).
            if UserDefaults.standard.bool(forKey: "qaAccountTelegram"), !accounts.signedIn, accounts.telegramLogin == nil {
                do { try await accounts.startTelegram() } catch { show(error) }
            }
            // `-qaAccountAppleWeb 1` (with `-qaAppleWeb 1` where the system's sheet works): taps Sign in with Apple, which
            // here opens Apple's web page (QR code on Apple TV).
            if UserDefaults.standard.bool(forKey: "qaAccountAppleWeb"), !Self.qaAppleWebStarted, !accounts.signedIn, accounts.appleSignIn == .web {
                Self.qaAppleWebStarted = true // once per launch: the page's task can run twice as it opens
                #if os(macOS)
                // The web sheet only opens in the active app; an isolated QA launch may start in the background.
                for _ in 0..<60 where !NSApplication.shared.isActive { try? await Task.sleep(for: .milliseconds(500)) }
                #endif
                signInWithApple()
            }
            #endif
        }
        // Sign in with Apple on the web: wait for the person to finish on Apple's page, then close the web sheet.
        .task(id: accounts.appleWebLogin?.code) {
            guard accounts.appleWebLogin != nil else { return }
            do { try await accounts.waitForAppleWeb() } catch is CancellationError {} catch { show(error) }
            #if !os(tvOS)
            if accounts.appleWebLogin == nil { appleWebSheet.close() }
            #endif
        }
        // Again when the app comes back (from Telegram, after tapping Start): check at once.
        .task(id: "\(accounts.telegramLogin?.code ?? "")|\(scenePhase == .active)") {
            guard accounts.telegramLogin != nil else { return }
            do { try await accounts.waitForTelegram() } catch is CancellationError {} catch { show(error) }
        }
        #if !os(tvOS)
        .confirmationDialog(L10n.text("Delete your Yingxia account?"), isPresented: $confirmsDeletion, titleVisibility: .visible) {
            Button(L10n.text("Delete Account"), role: .destructive) { deleteAccount() }
        } message: {
            Text(L10n.text("This deletes your Yingxia account, and it can't be brought back."))
        }
        .task {
            let id = Profiles.shared.current.id
            avatar = await Task.detached(priority: .userInitiated) { ProfileAvatar.load(profileID: id) }.value
        }
        #if os(iOS)
        .photosPicker(isPresented: $choosingPhoto, selection: $pickedPhoto, matching: .images)
        .onChange(of: pickedPhoto) { _, item in
            guard let item else { return }
            Task {
                setAvatar(try? await item.loadTransferable(type: Data.self))
                pickedPhoto = nil
            }
        }
        #elseif os(macOS)
        .fileImporter(isPresented: $choosingPhoto, allowedContentTypes: [.image]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            let data = try? Data(contentsOf: url)
            if scoped { url.stopAccessingSecurityScopedResource() }
            setAvatar(data)
        }
        #endif
        #endif
    }

    /// Settings' page; on Apple TV, once signed in, with the member card on the left.
    @ViewBuilder private func page<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        #if os(tvOS)
        if let account = accounts.account {
            TVSettingsSubpage(title: L10n.text("Account"), hero: { memberCard(account) }, content: content)
        } else {
            SettingsPage(title: L10n.text("Account"), symbol: "person.crop.circle", subtitle: L10n.text("Sign in with Apple or Telegram."), content: content)
        }
        #else
        SettingsPage(title: L10n.text("Account"), symbol: "person.crop.circle",
                     subtitle: accounts.account?.displayName ?? L10n.text("Sign in with Apple or Telegram."),
                     glassCards: true, content: content)
        #endif
    }

    private func show(_ failure: Error) {
        error = failure.localizedDescription
    }

    #if !os(tvOS)
    private func setAvatar(_ data: Data?) {
        guard let data, let jpeg = ProfileAvatar.prepare(data) else { return }
        let id = Profiles.shared.current.id
        guard (try? ProfileAvatar.save(jpeg, profileID: id)) != nil else { return }
        Task { avatar = await Task.detached(priority: .userInitiated) { ProfileAvatar.load(profileID: id) }.value }
    }
    #endif

    // MARK: Signed out

    @ViewBuilder private var signedOutSection: some View {
        SettingsGroup(footer: L10n.text("Sign in with Apple or Telegram.")) {
            #if os(tvOS)
            if accounts.offersApple {
                TVSettingsAction(title: L10n.text("Sign in with Apple"), busy: accounts.busy) { signInWithApple() }
            }
            TVSettingsAction(title: L10n.text("Sign in with Telegram"), busy: accounts.busy) { startTelegram() }
            #else
            signInButtons(apple: accounts.offersApple, telegram: true)
            #endif
        }
    }

    #if !os(tvOS)
    /// Apple and Telegram in one look, in one row (no line between them).
    private func signInButtons(apple: Bool, telegram: Bool) -> some View {
        VStack(spacing: 12) {
            if apple { SignInButton(kind: .apple, title: L10n.text("Sign in with Apple")) { signInWithApple() } }
            if telegram { SignInButton(kind: .telegram, title: L10n.text("Sign in with Telegram")) { startTelegram() } }
        }
        .padding(.vertical, 4)
        .disabled(accounts.busy)
    }
    #endif

    /// The system's sheet where the build has the entitlement; else Apple's web page: in a web sheet on iPhone, iPad and
    /// Mac, as a QR code on Apple TV (and on the others too, for signing in on another device).
    private func signInWithApple() {
        guard accounts.appleSignIn == .web else {
            Task {
                do { await signIn(try await appleRequest.run()) } catch { if !AppleCredential.cancelled(error) { show(error) } }
            }
            return
        }
        error = nil
        Task {
            do {
                try await accounts.startAppleWeb()
                #if !os(tvOS)
                if let url = accounts.appleWebLogin?.url { appleWebSheet.open(url) }
                #endif
            } catch {
                show(error)
            }
        }
    }

    private func signIn(_ credential: AppleCredential) async {
        error = nil
        do {
            try await accounts.signInWithApple(credential)
        } catch {
            show(error)
        }
    }

    private func startTelegram() {
        error = nil
        Task {
            do {
                try await accounts.startTelegram()
                #if !os(tvOS)
                if let url = accounts.telegramLogin?.url { openURL(url) }
                #endif
            } catch {
                show(error)
            }
        }
    }

    #if !os(tvOS)
    @Environment(\.openURL) private var openURL
    #endif

    // MARK: Telegram, waiting

    @ViewBuilder private var telegramSection: some View {
        if let login = accounts.telegramLogin {
            #if os(tvOS)
            let hint = L10n.text("Scan with your iPhone, then tap Start in Telegram.")
            #else
            let hint = L10n.text("Tap Start in Telegram to finish. On another device, scan the code instead.")
            #endif
            waitingSection(login, title: L10n.text("Sign in with Telegram"), hint: hint, waiting: L10n.text("Waiting for Telegram…"),
                           open: (symbol: "paperplane.fill", title: L10n.text("Open Telegram"))) { accounts.cancelTelegram() }
        }
    }

    // MARK: Sign in with Apple on the web, waiting

    @ViewBuilder private var appleWebSection: some View {
        if let login = accounts.appleWebLogin {
            #if os(tvOS)
            let hint = L10n.text("Scan with your iPhone, then sign in with Apple on the page that opens.")
            #else
            let hint = L10n.text("Sign in on Apple's page to finish. On another device, scan the code instead.")
            #endif
            waitingSection(login, title: L10n.text("Sign in with Apple"), hint: hint, waiting: L10n.text("Waiting for Apple…"),
                           open: (symbol: "apple.logo", title: L10n.text("Open Sign-In Page"))) { accounts.cancelAppleWeb() }
        }
    }

    /// A sign-in finished elsewhere: its QR code, what to do, and (not on Apple TV) a button that opens it here.
    private func waitingSection(_ login: AccountService.PendingLogin, title: String, hint: String, waiting: String,
                                open: (symbol: String, title: String), cancel: @escaping () -> Void) -> some View {
        SettingsGroup(title: title) {
            HStack(alignment: .center, spacing: 24) {
                if let image = QRCode.image(login.url.absoluteString) {
                    Image(image, scale: 1, label: Text(L10n.text("Sign-in code"))).interpolation(.none).resizable().scaledToFit()
                        .padding(codeSize / 12)
                        .frame(width: codeSize, height: codeSize)
                        .background(.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 12) {
                    #if os(tvOS)
                    Text(hint).font(.system(size: 26))
                    #else
                    Text(hint).font(.callout)
                    #endif
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(waiting).foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            #if os(tvOS)
            .padding(.horizontal, 28).padding(.vertical, 12)
            #else
            .padding(.vertical, 8)
            #endif
            #if !os(tvOS)
            Button { openWaiting(login) } label: { FormActionLabel(symbol: open.symbol, title: open.title) }.formRowButton()
            #endif
            SettingsActionRow(symbol: "xmark.circle", tint: .gray, title: L10n.text("Cancel")) { cancel() }
        }
    }

    #if !os(tvOS)
    /// Telegram's link opens Telegram; Apple's web page opens in the web sign-in sheet again.
    private func openWaiting(_ login: AccountService.PendingLogin) {
        if login == accounts.appleWebLogin { appleWebSheet.open(login.url) } else { openURL(login.url) }
    }
    #endif

    private var codeSize: CGFloat {
        #if os(tvOS)
        260
        #else
        132
        #endif
    }

    // MARK: Signed in

    private func memberCard(_ account: Account) -> MemberCard {
        MemberCard(name: account.displayName, providers: account.identities.map(\.provider),
                   memberSince: account.identities.map(\.created).min().map { Date(timeIntervalSince1970: $0) },
                   avatarURL: account.telegramAvatar, customAvatar: customAvatar, avatarActions: avatarActions)
    }

    /// Long-pressing the card's picture sets the viewer's own (#4038); not on Apple TV, which has no photos to pick.
    private var avatarActions: MemberCard.AvatarActions? {
        #if os(tvOS)
        nil
        #else
        MemberCard.AvatarActions(choose: { choosingPhoto = true },
                                 remove: avatar == nil ? nil : {
                                     ProfileAvatar.remove(profileID: Profiles.shared.current.id)
                                     avatar = nil
                                 })
        #endif
    }

    private var customAvatar: CGImage? {
        #if os(tvOS)
        nil
        #else
        avatar
        #endif
    }

    @ViewBuilder private func cardSection(_ account: Account) -> some View {
        #if !os(tvOS)
        Section {
            memberCard(account)
                .frame(maxWidth: .infinity)
                #if os(macOS)
                // The Mac's grouped form draws its plate behind every row and takes neither `listRowBackground` nor
                // `listRowInsets`, so the card sat 10 pt inside a plate that showed all around it (#5512). It lies over
                // the plate instead, edge to edge with the rows below.
                .padding(-10)
                #else
                .padding(.vertical, 8)
                #endif
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
        }
        #endif
    }

    private func identityText(_ identity: Account.Identity) -> String {
        identity.provider == "apple" ? L10n.text("Apple") : L10n.text("Telegram")
    }

    private func identityDetail(_ identity: Account.Identity) -> String? {
        identity.label.isEmpty || identity.label == "Apple" ? nil : identity.label
    }

    @ViewBuilder private func methodsSection(_ account: Account) -> some View {
        let addsApple = !account.has("apple") && accounts.offersApple
        let addsTelegram = !account.has("telegram")
        SettingsGroup(title: L10n.text("Sign-in Methods"),
                      footer: addsApple || addsTelegram ? L10n.text("Add another way to sign in, so the same account works on every device.") : nil) {
            ForEach(account.identities) { identity in
                SettingsRow(symbol: identity.provider == "apple" ? "apple.logo" : "paperplane.fill",
                            tint: identity.provider == "apple" ? .gray : AccountColors.telegram,
                            title: identityText(identity), subtitle: identityDetail(identity)) {
                    Image(systemName: "checkmark").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                }
            }
            if addsApple || addsTelegram {
                #if os(tvOS)
                if addsApple { TVSettingsAction(title: L10n.text("Add Sign in with Apple"), busy: accounts.busy) { signInWithApple() } }
                if addsTelegram { TVSettingsAction(title: L10n.text("Add Telegram"), busy: accounts.busy) { startTelegram() } }
                #else
                signInButtons(apple: addsApple, telegram: addsTelegram)
                #endif
            }
        }
    }

    @ViewBuilder private var messages: some View {
        if let error {
            SettingsGroup {
                SettingsRow(symbol: "exclamationmark.triangle.fill", tint: .orange, title: error)
            }
        }
    }

    @ViewBuilder private var endSection: some View {
        SettingsGroup(footer: deletionWarning) {
            SettingsActionRow(symbol: "rectangle.portrait.and.arrow.right", title: L10n.text("Sign Out")) {
                Task { await accounts.signOut() }
            }
            #if os(tvOS)
            // A second press confirms: dialogs on pushed tvOS pages can hang (#272). While it waits for that press, the
            // note under the row says what goes with the account, as the dialog on iPhone, iPad and Mac does.
            // TVSettingsAction's row, with the focus watched on the button itself.
            Button {
                if confirmsDeletion { deleteAccount() } else { confirmsDeletion = true }
            } label: {
                TVSettingsRowLabel(title: L10n.text(confirmsDeletion ? "Press Again to Delete Account" : "Delete Account"), busy: accounts.busy)
                    .foregroundStyle(Brand.rose)
            }
            .glassRow()
            .focused($deletionFocused)
            .onChange(of: deletionFocused) { _, focused in if !focused { confirmsDeletion = false } }
            .accessibilityIdentifier("account.delete")
            #else
            SettingsActionRow(symbol: "person.crop.circle.badge.xmark", title: L10n.text("Delete Account"), destructive: true) { confirmsDeletion = true }
            #endif
        }
    }

    /// The open-source licences, tucked at the foot of this page in small print: off Settings' main page,
    /// but still reachable, as the GPL asks. Not on Apple TV, whose Settings keeps its own entry.
    @ViewBuilder private var licensesSection: some View {
        #if !os(tvOS)
        SettingsGroup {
            #if os(iOS)
            if coda, let openRoute {
                Button { openRoute(Route { AnyView(LicensesView()) }) } label: { licensesLabel }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings.licenses")
                    .settingsAnchor(.licenses)
            } else {
                licensesLink
            }
            #else
            licensesLink
            #endif
        }
        #else
        EmptyView()
        #endif
    }

    #if !os(tvOS)
    private var licensesLink: some View {
        RouteLink { LicensesView() } label: { licensesLabel }
            .accessibilityIdentifier("settings.licenses")
            .settingsAnchor(.licenses)
    }

    private var licensesLabel: some View {
        HStack(spacing: 8) {
            Text(L10n.text("Open Source Licenses")).font(.footnote).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Image(systemName: "chevron.forward").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }
    #endif

    /// Apple TV's note under Delete Account while it waits for the second press; the other platforms say it in the dialog.
    private var deletionWarning: String? {
        #if os(tvOS)
        confirmsDeletion ? L10n.text("This deletes your Yingxia account, and it can't be brought back.") : nil
        #else
        nil
        #endif
    }

    private func deleteAccount() {
        confirmsDeletion = false
        Task {
            do { try await accounts.delete() } catch { show(error) }
        }
    }
}

#if !os(tvOS)
/// A sign-in button: Apple and Telegram share the shape, height, type and icon layout. Apple's keeps what its
/// guidelines ask of a custom button (the Apple logo, "Sign in with Apple", black on a light page and white on a dark
/// one); Telegram's is Telegram blue.
private struct SignInButton: View {
    enum Kind { case apple, telegram }
    let kind: Kind
    let title: String
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: kind == .apple ? "apple.logo" : "paperplane.fill")
                    .font(.system(size: kind == .apple ? 19 : 16, weight: .semibold))
                    .frame(width: 22)
                Text(title).lineLimit(1).minimumScaleFactor(0.8)
            }
            .font(.system(size: Self.fontSize, weight: .semibold))
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity, minHeight: Self.height)
            .background(background, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(Pressed())
        .opacity(isEnabled ? 1 : 0.5)
    }

    #if os(macOS)
    private static let height: CGFloat = 40, fontSize: CGFloat = 15
    #else
    private static let height: CGFloat = 50, fontSize: CGFloat = 17
    #endif

    private var background: Color {
        switch kind {
        case .apple: colorScheme == .dark ? .white : .black
        case .telegram: AccountColors.telegram
        }
    }

    private var foreground: Color {
        kind == .apple && colorScheme == .dark ? .black : .white
    }

    private struct Pressed: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
        }
    }
}
#endif

/// The row on Settings that opens the Account page: the name when signed in, otherwise what signing in is for.
#if os(iOS)
/// The top of Settings on iPhone and iPad: who is signed in, large, like the account card in the Settings app. Signed out,
/// it says what an account is for.
struct AccountHeaderRow: View {
    /// Opens the account page in a bottom capsule instead of pushing it, when set.
    var action: (() -> Void)? = nil
    @State private var accounts = AccountStore.shared
    @AppStorage(IconStyle.key) private var iconStyle = IconStyle.kubai
    /// The viewer's own picture, when they set one (#4038).
    @State private var customAvatar: CGImage?
    var body: some View {
        Group {
            if let action {
                Button(action: action) { row }
                    .buttonStyle(.plain)
            } else {
                RouteLink { AccountView() } label: { row }
            }
        }
        .accessibilityIdentifier("settings.account")
        .task {
            await loadCustomAvatar()
            await accounts.refresh()
        }
        // Set or taken away on the Account page (a long press on the card's picture).
        .onReceive(NotificationCenter.default.publisher(for: ProfileAvatar.changed)) { _ in
            Task { await loadCustomAvatar() }
        }
        .task { await accounts.checkAppTransaction() }
    }

    private var row: some View {
        HStack(spacing: 14) {
            avatar
            VStack(alignment: .leading, spacing: 3) {
                Text(accounts.account?.displayName ?? L10n.text("Sign In"))
                    .font(.title3.weight(.semibold)).foregroundStyle(.primary)
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            if action != nil {
                Image(systemName: "chevron.forward").font(.footnote.weight(.semibold))
                    .foregroundStyle(CodaSettingsStyle.accent)
            }
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    private func loadCustomAvatar() async {
        let id = Profiles.shared.current.id
        customAvatar = await Task.detached(priority: .userInitiated) { ProfileAvatar.load(profileID: id) }.value
    }

    /// The viewer's own picture when they set one (#4038); else the signed-in person's Telegram picture or
    /// initial; signed out, the account artwork.
    @ViewBuilder private var avatar: some View {
        if let customAvatar {
            Image(decorative: customAvatar, scale: 1).resizable().scaledToFill()
                .frame(width: 58, height: 58).clipShape(Circle())
                .accessibilityHidden(true)
        } else if let account = accounts.account, !account.displayName.trimmingCharacters(in: .whitespaces).isEmpty {
            AccountAvatar(name: account.displayName, url: account.telegramAvatar, size: 58,
                          initialFont: .system(size: 24, weight: .semibold, design: .rounded), foreground: .white,
                          background: LinearGradient(colors: [Color(red: 0.45, green: 0.47, blue: 1),
                                                              Color(red: 0.32, green: 0.3, blue: 0.86)],
                                                     startPoint: .top, endPoint: .bottom))
        } else if iconStyle == .symbols {
            Image(systemName: "person.crop.circle.fill").resizable().scaledToFit()
                .symbolRenderingMode(.hierarchical).foregroundStyle(Brand.indigo)
                .frame(width: 58, height: 58)
                .accessibilityHidden(true)
        } else {
            Image("k-user-round-indigo").resizable().interpolation(.high).scaledToFit()
                .frame(width: 64, height: 64).frame(width: 58, height: 58)
                .accessibilityHidden(true)
        }
    }

    private var subtitle: String {
        guard let account = accounts.account else { return L10n.text("Sign in with Apple or Telegram.") }
        return account.identities.map { $0.provider == "apple" ? L10n.text("Apple") : L10n.text("Telegram") }.joined(separator: " · ")
    }
}
#endif

struct AccountSettingsRow: View {
    @State private var accounts = AccountStore.shared
    var body: some View {
        Group {
            #if os(tvOS)
            TVSettingsLink(title: L10n.text("Account"), value: accounts.account?.displayName ?? L10n.text("Not signed in")) { AccountView() }
            #else
            SettingsLinkRow(symbol: "person.crop.circle.fill", tint: Brand.indigo, title: accounts.account?.displayName ?? L10n.text("Sign In"),
                            subtitle: subtitle) { AccountView() }
            #endif
        }
        .task { await accounts.refresh() }
        .task { await accounts.checkAppTransaction() }
    }

    private var subtitle: String {
        guard let account = accounts.account else { return L10n.text("Sign in with Apple or Telegram.") }
        return account.identities.map { $0.provider == "apple" ? L10n.text("Apple") : L10n.text("Telegram") }.joined(separator: " · ")
    }
}
