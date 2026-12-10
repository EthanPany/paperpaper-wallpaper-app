import SwiftUI
import SwiftData
#if os(macOS)
import AppKit
#endif

struct MenuBarContent: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    @State private var engine = RotationEngine.shared
    @State private var applier = WallpaperApplier.shared
    @State private var ollamaReachable: Bool? = nil
    /// Tick when the widget payload file changes — the popover redraws so
    /// the preview thumbnail and title reflect the most recent rotation.
    @State private var paintTick: Int = 0

    private var currentPayload: WidgetPayload? { WidgetPayload.read() }

    /// "Rotation running · next at 4:00 PM" — state and next fire in one line.
    private var statusLine: String {
        let state = engine.isRunning ? "Rotation running" : "Rotation paused"
        guard let next = engine.nextFireAt else { return state }
        let time = next.formatted(date: .omitted, time: .shortened)
        return engine.isRunning ? "\(state) · next at \(time)" : "\(state) · would fire at \(time)"
    }

    /// Reachability line text, named for the selected model provider so it
    /// reads "Cloud API reachable" when an OpenAI-compatible API is configured
    /// instead of always saying "Ollama".
    private var providerStatusText: String {
        let name = AIProvider.current.shortName
        if ollamaReachable == true { return "\(name) reachable" }
        if ollamaReachable == false {
            return AIProvider.current == .ollama
                ? "Ollama unreachable — set host in Connections"
                : "Cloud API unreachable — check key in Connections"
        }
        return "Checking \(name)…"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(engine.isRunning ? Color.green : (engine.lastError == nil ? Color.gray : Color.red))
                    .frame(width: 8, height: 8)
                Text("paperpaper")
                    .font(.headline)
                Spacer()
            }

            // Wallpaper preview thumbnail with title + location overlaid at
            // the bottom — mirrors the in-app NowView card so the popover
            // reads at a glance.
            WallpaperPreview(payload: currentPayload)
                .id(paintTick)

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                // One status line, not three. A rotation blocked by the
                // offline / battery guard is owed rather than lost, and this
                // popover is where people look first when the wallpaper hasn't
                // changed — so that takes the line when it applies.
                if let owed = engine.owedSince {
                    Label("Owed since \(owed.formatted(date: .omitted, time: .shortened)) — runs automatically",
                          systemImage: "clock.badge.exclamationmark")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                } else {
                    Text(statusLine)
                        .font(.subheadline)
                }
                if let provenance = engine.lastPickProvenance {
                    Text(provenance)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let err = engine.lastError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
                // Model-provider reachability — the architecture agent silently
                // no-ops when the model backend isn't reachable, which is the
                // most common reason for "the LLM info isn't updating." Surface
                // it explicitly, named for whichever provider is selected.
                HStack(spacing: 6) {
                    Circle()
                        .fill(ollamaReachable == true ? Color.green : (ollamaReachable == false ? Color.orange : Color.gray))
                        .frame(width: 6, height: 6)
                    Text(providerStatusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .task {
                    ollamaReachable = await OllamaService.shared.ping()
                }
            }
            .onAppear {
                paintTick &+= 1
                // Re-sync engine with the persisted rule every time the
                // popover opens, so `isRunning` / `nextFireAt` can never
                // drift from truth (iCloud-sync rule changes, settings save
                // bypassed by another window, etc.). Cheap + idempotent.
                engine.reconcile()
            }

            Divider()

            Button {
                Task { await engine.rotateNow() }
            } label: {
                HStack(spacing: 6) {
                    if engine.isRotating {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.7)
                            .tint(.secondary)
                    } else {
                        Image(systemName: "forward.end")
                    }
                    Text(engine.isRotating ? "Finding a photo…" : "Rotate now")
                        .foregroundStyle(engine.isRotating ? .secondary : .primary)
                }
            }
            .buttonStyle(.borderless)
            .disabled(engine.isRotating)

            Button("Reapply wallpaper", systemImage: "arrow.uturn.down") {
                Task { await WallpaperApplier.shared.reapplyMostRecent() }
            }
            .buttonStyle(.borderless)
            .help("Re-set the macOS wallpaper from the most recent applied photo without rotating to a new one.")

            Button {
                Task { await WallpaperApplier.shared.regenerateMostRecent() }
            } label: {
                HStack(spacing: 6) {
                    if applier.isEnriching {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.7)
                            .tint(.secondary)
                    } else {
                        Image(systemName: "sparkles")
                    }
                    Text(applier.isEnriching ? "Generating AI info…" : "Regenerate AI info")
                        .foregroundStyle(applier.isEnriching ? .secondary : .primary)
                }
            }
            .buttonStyle(.borderless)
            .disabled(applier.isEnriching)
            .help("Re-run the architecture agent on the current photo. Forces a fresh Ollama call even if the photo was already enriched.")

            Button("Refresh widget", systemImage: "arrow.clockwise") {
                WallpaperApplier.shared.syncWidgetFromCurrent(forceReload: true)
                WallpaperApplier.shared.logWidgetPayloadForDiagnostics()
            }
            .buttonStyle(.borderless)
            .help("Rewrite the widget payload and force a reload. Check Console.app for `subsystem:me.ethanpan.paperpaper` to inspect.")

            if engine.isRunning {
                Button("Pause", systemImage: "pause") {
                    let rule = Store.shared.rule()
                    rule.enabled = false
                    try? Store.shared.context.save()
                    engine.stop()
                }
                .buttonStyle(.borderless)
            } else {
                Button("Resume", systemImage: "play") {
                    let rule = Store.shared.rule()
                    rule.enabled = true
                    try? Store.shared.context.save()
                    engine.start()
                }
                .buttonStyle(.borderless)
            }

            Divider()

            Button("Open paperpaper…", systemImage: "macwindow") {
                // Always land on Photo. Without this, the router's mode
                // sticks across close/reopen — closing while on Settings
                // meant the next click reopened on Settings with no obvious
                // way back.
                MainWindowState.shared.mode = .photo
                #if os(macOS)
                NSApp.activate(ignoringOtherApps: true)
                #endif
                openWindow(id: WindowID.main)
                dismiss()
            }
            .buttonStyle(.borderless)

            #if os(macOS)
            Button("Quit", systemImage: "power") {
                NSApp.terminate(nil)
            }
            .buttonStyle(.borderless)
            #endif
        }
        .padding(14)
        .frame(width: 300)
    }
}

/// Compact image preview at the top of the menu bar popover. Falls back to a
/// neutral placeholder when no wallpaper has been applied yet so the layout
/// doesn't pop on first launch.
private struct WallpaperPreview: View {
    let payload: WidgetPayload?

    var body: some View {
        // Image (or placeholder) is the single ZStack child so the container's
        // 150pt frame is the truth. Text + gradient ride as overlays — they
        // inherit the same constrained bounds and can't push the container
        // taller, which was the cause of the second-line clipping bug.
        ZStack {
            if let payload, let image = loadImage(payload) {
                image
                    .resizable()
                    .scaledToFill()
            } else {
                LinearGradient(
                    colors: [
                        Color(red: 0.18, green: 0.20, blue: 0.28),
                        Color(red: 0.30, green: 0.24, blue: 0.20),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .overlay {
                    Image(systemName: "photo")
                        .font(.system(size: 28, weight: .ultraLight))
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
        }
        .frame(height: 150)
        .frame(maxWidth: .infinity)
        .clipped()
        .overlay(alignment: .bottom) {
            if payload != nil {
                LinearGradient(
                    colors: [.black.opacity(0), .black.opacity(0.55)],
                    startPoint: .center,
                    endPoint: .bottom
                )
                .frame(height: 80)
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if let payload {
                VStack(alignment: .leading, spacing: 1) {
                    Text(payload.bestTitle)
                        .font(.system(.callout, design: .serif).weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let footer = payload.bestFooter, !footer.isEmpty {
                        Text(footer)
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func loadImage(_ payload: WidgetPayload) -> Image? {
        #if os(macOS)
        guard let url = payload.resolvedImageURL(),
              FileManager.default.fileExists(atPath: url.path),
              let nsImage = NSImage(contentsOf: url) else { return nil }
        return Image(nsImage: nsImage)
        #else
        return nil
        #endif
    }
}

#Preview {
    MenuBarContent()
}
