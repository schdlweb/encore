import SwiftUI

struct RootView: View {
    @Environment(AppState.self) private var app
    @Environment(\.openWindow) private var openWindow

    /// Went past the connecting screen: Settings and the library work without the addon;
    /// Home and Search still need it.
    private var browsingWithoutAddon: Bool {
        app.skippedConnecting && (app.tab == .settings || app.tab == .library)
    }

    var body: some View {
        @Bindable var app = app
        ZStack {
            AmbientBackground(image: app.ambientImage)

            if app.manifest == nil && app.connection != .loaded && !browsingWithoutAddon {
                if app.settings.manifestURL.isEmpty || app.connection != .loading {
                    OnboardingView()
                } else {
                    ConnectingView(manifestURL: app.settings.manifestURL)
                        .transition(.opacity)
                }
            } else {
                // The tab stays alive under any pushed page, so its scroll position survives.
                tabContent
                    .opacity(app.routes.isEmpty ? 1 : 0)
                    .allowsHitTesting(app.routes.isEmpty)

                if let route = app.routes.last {
                    Group {
                        switch route {
                        case .detail(let meta): DetailView(preview: meta)
                        case .catalog(let def): CatalogGridView(def: def)
                        case .person(let member, let context): PersonView(member: member, context: context)
                        case .calendar: CalendarView()
                        }
                    }
                    .id(route)
                    .transition(.opacity.combined(with: .scale(scale: 0.985)))
                }

                if app.routes.isEmpty {
                    VStack {
                        NavBar()
                        Spacer()
                    }
                    .padding(.top, 14)
                    .transition(.opacity)
                }
            }

            if let request = app.playback, !app.settings.playerInWindow {
                PlayerView(request: request)
                    .id(request.id)
                    .transition(.opacity)
                    .zIndex(10)
            }

            if let failed = app.updater.failedInstall, app.updater.dismissedVersion != failed.release.version {
                UpdateBanner(release: failed.release, failure: failed.reason)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .zIndex(13)
            } else if let release = app.updater.availableRelease, app.updater.dismissedVersion != release.version {
                UpdateBanner(release: release)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .zIndex(13)
            }
            if case .downloading(let f) = app.updater.state {
                UpdateProgress(text: "Downloading update… \(Int(f * 100))%", fraction: f)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading).padding(20).zIndex(13)
            } else if app.updater.state == .installing {
                UpdateProgress(text: "Installing update…", fraction: nil)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading).padding(20).zIndex(13)
            }

            if !app.downloads.items.isEmpty {
                DownloadsPanel()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(20)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                    .zIndex(12)
            }

            if let t = app.trailer {
                TrailerOverlay(youTubeId: t.youTubeId, title: t.title)
                    .transition(.opacity)
                    .zIndex(15)
            }

            // In window mode, a status for something already playing shows in the player window instead.
            if let status = app.playStatus, !(app.settings.playerInWindow && app.playback != nil) {
                ComingUpScreen(status: status)
                    .transition(.loading(status))
                    .zIndex(20)
            }
        }
        .sheet(item: $app.picker) { StreamPicker(target: $0) }
        .onChange(of: app.playback?.id) { _, id in
            if id != nil, app.settings.playerInWindow {
                PlayerWindowPlacement.prepare()
                openWindow(id: "player")
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: app.playStatus)
        .animation(.easeInOut(duration: 0.25), value: app.trailer)
        .animation(.easeInOut(duration: 0.25), value: app.routes)
        .animation(.easeInOut(duration: 0.3), value: app.playback?.id)
        .foregroundStyle(Theme.textPrimary)
        .preferredColorScheme(.dark)
        .ignoresSafeArea()
    }

    @ViewBuilder
    private var tabContent: some View {
        switch app.tab {
        case .home: HomeView()
        case .library: LibraryView()
        case .search: SearchView()
        case .settings: SettingsView()
        }
    }
}

struct NavBar: View {
    @Environment(AppState.self) private var app
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Tab.allCases) { tab in
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { app.tab = tab }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: tab.icon).font(.system(size: 14, weight: .semibold))
                        Text(tab.rawValue).font(.system(size: 14, weight: .semibold))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background {
                        if app.tab == tab {
                            Capsule().fill(Color.white.opacity(0.18)).matchedGeometryEffect(id: "sel", in: ns)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            // Something is playing in the player window: one click back to it.
            if let playing = app.playback, app.settings.playerInWindow {
                Button { showPlayerWindow() } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "play.rectangle.fill").font(.system(size: 13, weight: .semibold))
                        Text(playing.meta.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    }
                    .frame(maxWidth: 220)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Capsule().fill(Theme.accent.opacity(0.28)))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Show the player (⌘0)")
                .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
        }
        .animation(.easeOut(duration: 0.2), value: app.playback?.id)
        .padding(5)
        .glass(tint: .black.opacity(0.2))
        .shadow(color: .black.opacity(0.3), radius: 16, y: 6)
    }
}

/// Downloads in progress or just finished, in the bottom-right corner.
struct DownloadsPanel: View {
    @Environment(AppState.self) private var app

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(app.downloads.items.prefix(4)) { item in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(item.name).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        if case .failed = item.state {
                            Button { app.downloads.retry(item.id) } label: { Image(systemName: "arrow.clockwise") }
                                .buttonStyle(.plain).help("Try again")
                        }
                        if case .finished(let url) = item.state {
                            Button { app.downloads.reveal(url) } label: { Image(systemName: "magnifyingglass") }
                                .buttonStyle(.plain).help("Show in Finder")
                        }
                        Button { app.downloads.dismiss(item.id) } label: { Image(systemName: "xmark") }
                            .buttonStyle(.plain)
                            .help(item.isActive ? "Cancel download" : "Dismiss")
                    }
                    switch item.state {
                    case .checking:
                        ProgressView().progressViewStyle(.linear).controlSize(.small)
                        caption("Checking the stream…")
                    case .downloading:
                        ProgressView(value: item.fraction).progressViewStyle(.linear).controlSize(.small)
                        caption(item.total > 0
                                ? "\(bytes(item.received)) of \(bytes(item.total)) · \(Int(item.fraction * 100))%"
                                : bytes(item.received))
                        caption(speedLine(item))
                    case .reconnecting:
                        ProgressView(value: item.fraction).progressViewStyle(.linear).controlSize(.small)
                        caption("Connection lost, trying again…")
                    case .finished:
                        caption("Saved to Downloads")
                    case .failed(let reason):
                        caption("Failed: \(reason)")
                    case .cancelled:
                        caption("Cancelled")
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 330)
        .glass(cornerRadius: 14, tint: .black.opacity(0.45))
        .animation(.easeInOut(duration: 0.2), value: app.downloads.items.map(\.id))
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
    }

    private func speedLine(_ item: DownloadManager.Item) -> String {
        guard item.speed > 0 else { return item.received > 0 ? "Waiting for data…" : "Starting…" }
        return [formatSpeed(item.speed), item.secondsLeft.map(formatTimeLeft)].compactMap { $0 }.joined(separator: " · ")
    }

    private func bytes(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }
}

/// Brings the player window to the front (and un-minimizes it), if one is open.
@MainActor
func showPlayerWindow() {
    guard let w = NSApp.windows.first(where: { $0.title == "Player" && ($0.isVisible || $0.isMiniaturized) }) else { return }
    if w.isMiniaturized { w.deminiaturize(nil) }
    w.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
}

/// "Encore 1.1.0 is available", with what's new and one-click install. If the install
/// failed, it stays up with why and a way to try again.
struct UpdateBanner: View {
    let release: Updater.Release
    var failure: String? = nil
    @Environment(AppState.self) private var app

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: failure == nil ? "arrow.down.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(failure == nil ? Theme.accent : .orange)
                Text(failure == nil ? "Encore \(release.version) is available" : "Couldn't install Encore \(release.version)")
                    .font(.system(size: 13, weight: .semibold))
            }
            if let failure {
                Text(failure)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("You're \(release.behindText).")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
            }
            if failure == nil, !release.notes.isEmpty {
                Text(release.notes)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(4)
            }
            HStack(spacing: 8) {
                Button(failure == nil ? "Install & Relaunch" : "Try Again") { Task { await app.updater.install(release) } }
                    .buttonStyle(PillButtonStyle(kind: .primary)).controlSize(.small)
                Button("Later") { app.updater.dismissedVersion = release.version }
                    .buttonStyle(PillButtonStyle()).controlSize(.small)
            }
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
        .glass(cornerRadius: 14, tint: .black.opacity(0.45))
    }
}

private struct UpdateProgress: View {
    let text: String
    let fraction: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(text).font(.system(size: 12, weight: .semibold))
            if let fraction { ProgressView(value: fraction).progressViewStyle(.linear) } else { ProgressView().progressViewStyle(.linear) }
        }
        .padding(14)
        .frame(width: 300, alignment: .leading)
        .glass(cornerRadius: 14, tint: .black.opacity(0.45))
    }
}

/// While the addon's manifest loads: a hairline with a sliver of light swinging along it,
/// and which server it's talking to. Quiet on purpose.
struct ConnectingView: View {
    let manifestURL: String
    @Environment(AppState.self) private var app
    @State private var appeared = false
    /// It's taking long: something may be wrong with the link, so Settings is offered.
    @State private var slow = false
    static let patience: Double = 15

    private var host: String? { URL(string: manifestURL)?.host() }
    private let trackWidth: CGFloat = 132
    private let light: CGFloat = 48

    /// How long the light takes to swing there and back.
    nonisolated static let swingPeriod = 2.4

    /// Where the light's middle is at time `t`, from 0 (the line's left end) to 1 (its
    /// right): side to side and back every 2.4 s on a sine curve, so it slows into each
    /// turn and leaves it again without stopping.
    nonisolated static func swing(at t: Double) -> Double {
        let p = t.truncatingRemainder(dividingBy: swingPeriod) / swingPeriod
        return (1 - cos(2 * .pi * p)) / 2
    }

    var body: some View {
        VStack(spacing: 18) {
            SwingLine(width: trackWidth, light: light)

            VStack(spacing: 4) {
                Text("Connecting to your addon")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                if let host {
                    Text(host)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.35))
                        .lineLimit(1)
                }
            }
        }
        // Below, without moving the rest.
        .overlay(alignment: .top) {
            if slow {
                VStack(spacing: 12) {
                    Text("This is taking longer than usual.")
                        .font(.system(size: 12)).foregroundStyle(Theme.textTertiary)
                    Button("Open Settings") { app.skipConnecting() }
                        .buttonStyle(PillButtonStyle())
                }
                .fixedSize()
                .offset(y: 96)
                .transition(.opacity)
            }
        }
        .task {
            if app.skippedConnecting { slow = true; return } // offered once already
            try? await Task.sleep(for: .seconds(Self.patience))
            if !Task.isCancelled { withAnimation(.easeOut(duration: 0.4)) { slow = true } }
        }
        .opacity(appeared ? 1 : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Eased in after a beat, so a quick connection doesn't flash it.
        .onAppear { withAnimation(.easeOut(duration: 0.6).delay(0.2)) { appeared = true } }
    }
}
