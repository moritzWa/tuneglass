import AppKit
import CryptoKit
import SwiftUI

final class ImageStore: @unchecked Sendable {
    static let shared = ImageStore()
    private let memory = NSCache<NSString, NSImage>()
    private let dir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.moritz.tuneglass/images")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    func image(for url: URL?) async -> NSImage? {
        guard let url else { return nil }
        let key = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        if let m = memory.object(forKey: key as NSString) { return m }
        let file = dir.appendingPathComponent(key)
        if let d = try? Data(contentsOf: file), let img = NSImage(data: d) {
            memory.setObject(img, forKey: key as NSString)
            return img
        }
        guard let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200, let img = NSImage(data: data) else { return nil }
        try? data.write(to: file)
        memory.setObject(img, forKey: key as NSString)
        return img
    }
}

struct CoverView: View {
    let url: URL?
    let seed: String
    let symbol: String
    let size: CGFloat
    let radius: CGFloat
    @State private var image: NSImage?

    private var hue: Double {
        var h: UInt32 = 5381
        for b in seed.utf8 { h = h &* 33 &+ UInt32(b) }
        return Double(h % 360) / 360
    }

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                LinearGradient(colors: [Color(hue: hue, saturation: 0.55, brightness: 0.82),
                                        Color(hue: (hue + 0.1).truncatingRemainder(dividingBy: 1), saturation: 0.7, brightness: 0.55)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: symbol).font(.system(size: size * 0.38)).foregroundStyle(.white.opacity(0.9))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .task(id: url) { image = await ImageStore.shared.image(for: url) }
    }
}

struct KeyCap: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 11)).foregroundStyle(.secondary)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.primary.opacity(0.07)))
    }
}

struct IconButton: View {
    let symbol: String
    var size: CGFloat = 40
    var iconSize: CGFloat = 17
    var tint: Color = .primary
    var filled = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(filled ? Color(nsColor: .windowBackgroundColor) : tint)
                .frame(width: size, height: size)
                .background(Circle().fill(filled ? Color.primary.opacity(hover ? 0.85 : 1) : Color.primary.opacity(hover ? 0.08 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hover = $0 }
    }
}

struct ProgressBar: View {
    let np: NowPlaying
    var canSeek = true
    let seek: (Double) -> Void
    @State private var hover = false
    @State private var scrub: Double?

    private static func fraction(_ x: CGFloat, width: CGFloat) -> Double {
        Double(min(max(x / max(width, 1), 0), 1))
    }

    private func fmt(_ ms: Int) -> String { String(format: "%d:%02d", ms / 60000, (ms / 1000) % 60) }

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.25, paused: !np.isPlaying)) { ctx in
            let p: Int = scrub.map { Int($0 * Double(np.durationMs)) } ?? np.progressMs(at: ctx.date)
            HStack(spacing: 10) {
                Text(fmt(p)).frame(width: 34, alignment: .leading)
                GeometryReader { geo in
                    let h: CGFloat = (hover || scrub != nil) && canSeek ? 6 : 4
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.1))
                        Capsule().fill(Color.primary).frame(width: geo.size.width * CGFloat(p) / CGFloat(np.durationMs))
                    }
                    .frame(height: h).frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if canSeek { scrub = Self.fraction(value.location.x, width: geo.size.width) }
                        }
                        .onEnded { value in
                            scrub = nil
                            if canSeek { seek(Self.fraction(value.location.x, width: geo.size.width)) }
                        })
                }
                .frame(height: 18)
                Text(fmt(np.durationMs)).frame(width: 34, alignment: .trailing)
            }
            .font(.system(size: 11).monospacedDigit()).foregroundStyle(.tertiary)
        }
        .onHover { hover = $0 }
    }
}

extension Source {
    var accent: Color { self == .soundcloud ? Color(red: 1, green: 0.33, blue: 0) : .green }
}

/// Small service logo: the Spotify circle with its three arcs, or an orange disc with a cloud for SoundCloud.
struct SourceBadge: View {
    let source: Source
    var size: CGFloat = 13

    var body: some View {
        ZStack {
            switch source {
            case .spotify:
                Circle().fill(Color(red: 0.12, green: 0.84, blue: 0.38))
                Path { p in
                    for (i, half) in [0.27, 0.22, 0.17].enumerated() {
                        let y = size * (0.34 + 0.15 * CGFloat(i))
                        p.move(to: CGPoint(x: size * (0.5 - half), y: y))
                        p.addQuadCurve(to: CGPoint(x: size * (0.5 + half), y: y), control: CGPoint(x: size * 0.5, y: y - size * 0.1))
                    }
                }
                .stroke(Color.black.opacity(0.85), style: StrokeStyle(lineWidth: size * 0.085, lineCap: .round))
            case .soundcloud:
                Circle().fill(Color(red: 1, green: 0.33, blue: 0))
                Image(systemName: "cloud.fill").font(.system(size: size * 0.6)).foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(source == .spotify ? "Spotify" : "SoundCloud")
    }
}

struct EqualizerBars: View {
    let animating: Bool
    var color: Color = .green
    var body: some View {
        TimelineView(.animation(minimumInterval: 0.12, paused: !animating)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(0..<3, id: \.self) { i in
                    let h = animating ? 3 + 9 * abs(sin(t * 5 + Double(i) * 1.3)) : 5
                    RoundedRectangle(cornerRadius: 1).fill(color).frame(width: 2.5, height: h)
                }
            }
            .frame(height: 12, alignment: .bottom)
        }
    }
}

struct PlayerView: View {
    @ObservedObject var model: PlayerModel
    @FocusState private var focused: Bool

    private var np: NowPlaying? { model.nowPlaying }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                CoverView(url: np?.artURL, seed: np?.title ?? "none", symbol: "music.note", size: 96, radius: 8)
                    .shadow(color: .black.opacity(0.2), radius: 8, y: 4)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        SourceBadge(source: np?.source ?? .spotify, size: 13)
                        Text(model.fromLine).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .padding(.bottom, 4)
                    Text(np?.title ?? "Pick a playlist").font(.system(size: 22, weight: .semibold)).lineLimit(1)
                    Text(np?.artist ?? "to start playing").font(.system(size: 14)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 2)

            Group {
                if let np { ProgressBar(np: np, seek: model.seek(fraction:)) } else { Color.clear.frame(height: 14) }
            }
            .padding(.top, 14)

            ZStack {
                HStack(spacing: 10) {
                    IconButton(symbol: "backward.fill", action: model.previous)
                    IconButton(symbol: (np?.isPlaying ?? false) ? "pause.fill" : "play.fill", size: 48, iconSize: 19, filled: true, action: model.togglePlay)
                    IconButton(symbol: "forward.fill", action: model.next)
                }
                HStack {
                    IconButton(symbol: "shuffle", size: 32, iconSize: 14, tint: (np?.shuffle ?? false) ? (np?.source ?? .spotify).accent : .secondary, action: model.toggleShuffle)
                        .opacity(np?.browserTab == true ? 0 : 1)
                        .allowsHitTesting(np?.browserTab != true)
                    Spacer()
                    IconButton(symbol: model.liked ? "heart.fill" : "heart", size: 32, iconSize: 14, tint: model.liked ? .green : .secondary, action: model.toggleLike)
                        .opacity(np?.source == .soundcloud ? 0 : 1)
                        .allowsHitTesting(np?.source != .soundcloud)
                }
                .padding(.horizontal, 32)
            }
            .padding(.top, 8)

            Divider().padding(.horizontal, -18).padding(.top, 14)

            HStack {
                TextField("Switch playlist, or paste a Spotify link…", text: $model.filter)
                    .textFieldStyle(.plain).font(.system(size: 17)).focused($focused)
                    .disabled(!model.searchActive)
                    .overlay { if !model.searchActive { Color.clear.contentShape(Rectangle()).onTapGesture { model.searchActive = true } } }
                Text(model.message ?? (model.filter.isEmpty ? "Recent" : "Search")).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(.top, 12)

            ScrollViewReader { proxy in
                let rows = model.visible
                ScrollView(.vertical) {
                    LazyVStack(spacing: 2) {
                        if rows.isEmpty {
                            Text(model.collections.isEmpty ? "Loading playlists…" : "No playlist matches “\(model.filter)”")
                                .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 6).padding(.top, 14)
                        }
                        ForEach(Array(rows.enumerated()), id: \.element.id) { i, c in
                            CollectionRow(c: c, selected: model.searchActive && i == model.selection, current: c.id == model.currentContextURI, playing: np?.isPlaying ?? false)
                                .id(c.id)
                                .onHover { if $0 { model.selection = i } }
                                .onTapGesture { model.play(c) }
                        }
                    }
                }
                .onChange(of: model.selection) { _, i in
                    if rows.indices.contains(i) { proxy.scrollTo(rows[i].id) }
                }
                .onChange(of: model.filter) { _, _ in
                    if let first = model.visible.first { proxy.scrollTo(first.id, anchor: .top) }
                }
                .onChange(of: model.searchActive) { _, active in
                    if active, model.selection == 0, let first = rows.first {
                        proxy.scrollTo(first.id, anchor: .top)
                    }
                }
            }
            .padding(.horizontal, -10).padding(.top, 6)
            .frame(height: CGFloat(PlayerModel.rowLimit) * 48 + CGFloat(PlayerModel.rowLimit - 1) * 2, alignment: .top)

        }
        .onChange(of: model.searchActive) { _, on in DispatchQueue.main.async { focused = on } }
        .onChange(of: focused) { _, on in
            model.searchActive = on
            if on {
                NSApp.sendAction(#selector(NSText.moveToEndOfDocument(_:)), to: nil, from: nil)
                DispatchQueue.main.async { NSApp.sendAction(#selector(NSText.moveToEndOfDocument(_:)), to: nil, from: nil) }
            }
        }
    }

}

struct CollectionRow: View {
    let c: MusicCollection
    let selected: Bool
    let current: Bool
    let playing: Bool

    var body: some View {
        HStack(spacing: 12) {
            CoverView(url: c.imageURL.flatMap(URL.init(string:)), seed: c.name,
                      symbol: c.kind == .liked ? "heart.fill" : "music.note", size: 36, radius: 6)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(c.name).font(.system(size: 14, weight: .medium)).lineLimit(1)
                    SourceBadge(source: c.source, size: 12).layoutPriority(1)
                }
                if c.source == .soundcloud {
                    if let n = c.count { Text("\(n.formatted()) \(n == 1 ? "track" : "tracks")").font(.system(size: 12)).foregroundStyle(.secondary) }
                } else if let n = c.count {
                    Text("\(n.formatted()) \(n == 1 ? "song" : "songs")").font(.system(size: 12)).foregroundStyle(.secondary)
                } else if let owner = c.owner {
                    Text(owner).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if current { EqualizerBars(animating: playing, color: c.source.accent).padding(.trailing, 6) }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(selected ? 0.08 : 0)))
        .contentShape(Rectangle())
    }
}

struct SignInView: View {
    @ObservedObject var model: PlayerModel
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "music.note.list").font(.system(size: 40)).foregroundStyle(.secondary)
            Text("Connect Spotify").font(.system(size: 22, weight: .semibold))
            Text("Tuneglass controls the Spotify app on this Mac and lists your playlists. Requires Spotify Premium.")
                .font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 360)
            Button(model.phase == .signingIn ? "Waiting for browser…" : "Connect") { model.signIn() }
                .buttonStyle(.borderedProminent).controlSize(.large).disabled(model.phase == .signingIn)
            if let m = model.message { Text(m).font(.system(size: 12)).foregroundStyle(.red) }
            HStack(spacing: 4) { KeyCap(text: "↵"); Text("connect").font(.system(size: 12)).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct RootView: View {
    @ObservedObject var model: PlayerModel
    static let size = CGSize(width: 520, height: 564)

    var body: some View {
        Group {
            if model.phase == .ready { PlayerView(model: model) } else { SignInView(model: model) }
        }
        .padding(18)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .top)
    }
}
