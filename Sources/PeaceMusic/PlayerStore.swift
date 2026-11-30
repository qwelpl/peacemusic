import AppKit
import Observation
import SwiftUI

@MainActor
@Observable
final class PlayerStore {
    private(set) var state: PlayState = .stopped
    private(set) var track: Track?
    private(set) var volume: Double = 1
    private(set) var shuffle = false
    private(set) var repeatMode: RepeatMode = .off
    private(set) var favorited = false
    private(set) var status: BridgeStatus = .loading
    private(set) var spotifyStatus: BridgeStatus = .signedOut
    // Whichever player started most recently: Peace's Apple Music player or its Spotify one.
    private(set) var source: PlaybackSource = .appleMusic

    private(set) var artwork: NSImage?
    private(set) var meshColors: [Color] = Palette.fallback {
        // Worked out once per song; views read it every frame.
        didSet { accentColors = Self.accents(from: meshColors) }
    }
    private(set) var accentColors: [Color] = PlayerStore.accents(from: Palette.fallback)
    private(set) var lyrics: Lyrics = .none
    private(set) var lyricIndex: Int?
    private(set) var lyricsSource: LyricsSource?
    private(set) var lyricOffset: Double = 0
    private(set) var syncMessage: String?

    private(set) var playlists: [Playlist] = []
    private(set) var libraryPlaylists: [MediaItem] = []
    // Songs taken out this session: a song's id when it left the library, or
    // "playlist/song" when it left one playlist. Lists hide them straight away.
    var removedItems: Set<String> = []

    var isPlaying: Bool { state == .playing }
    // Love, the "…" menu, Up Next and song details all go through Apple Music.
    var isAppleMusic: Bool { source == .appleMusic }

    // The playing song as a catalog or library item, so Peace's menu can add it to the
    // library or a playlist. Library songs have ids starting "i.".
    var currentItem: MediaItem? {
        guard let track, isAppleMusic else { return nil }
        return MediaItem([
            "id": track.id,
            "type": track.id.hasPrefix("i.") ? "library-songs" : "songs",
            "attributes": [
                "name": track.title,
                "artistName": track.artist,
                "albumName": track.album,
                "durationInMillis": track.duration * 1000,
                "artwork": ["url": bridge.artworkURL?.absoluteString as Any],
                "playParams": ["id": track.id],
            ] as [String: Any],
        ])
    }

    let bridge = AppleMusicEngine()
    let spotify = SpotifyEngine()
    let isDemo = CommandLine.arguments.contains { $0.hasPrefix("--demo") }

    private let lyricsClient = LyricsClient()
    private var anchorPosition: Double = 0
    private var anchorDate = Date()
    // Polls started before a command can return stale values.
    private var commandGuardUntil = Date.distantPast
    private var started = false
    private var syncMessageTask: Task<Void, Never>?
    private var lastAppleState: PlayState = .stopped
    private var lastSpotifyState: PlayState = .stopped
    private static let lyricLeadTime = 0.1
    // How far ahead of the audio the lyrics run, including the per-song nudge.
    var lyricLead: Double { Self.lyricLeadTime + lyricOffset }

    func start() {
        guard !started else { return }
        started = true
        if isDemo {
            loadDemo()
        } else {
            bridge.onChange = { [weak self] in
                Task { @MainActor in await self?.poll() }
            }
            bridge.start()
            spotify.onChange = { [weak self] in
                Task { @MainActor in await self?.poll() }
            }
            if spotify.isEnabled { spotify.start() }
            Task {
                while true {
                    await poll()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
        Task {
            while true {
                updateLyricIndex()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    func position(at date: Date = Date()) -> Double {
        guard isPlaying else { return anchorPosition }
        let position = anchorPosition + date.timeIntervalSince(anchorDate)
        if let duration = track?.duration, duration > 0 { return min(position, duration) }
        return position
    }

    func lyricPosition(at date: Date = Date()) -> Double {
        position(at: date) + lyricLead
    }

    // MARK: Polling

    private func poll() async {
        let (snapshot, newStatus) = await withCheckedContinuation { continuation in
            bridge.fetchSnapshot { continuation.resume(returning: ($0, $1)) }
        }
        status = newStatus
        spotifyStatus = spotify.status
        let spotifySnapshot = spotify.fetchSnapshot()
        pickSource(apple: snapshot?.state ?? .stopped, spotify: spotifySnapshot)
        switch source {
        case .appleMusic: if let snapshot { apply(snapshot) }
        case .spotify: apply(spotifySnapshot)
        }
    }

    // The player that just started takes over, and the other one pauses so they don't
    // play over each other. Otherwise Peace stays with the last one, unless it has
    // nothing loaded and the other does.
    private func pickSource(apple: PlayState, spotify spotifySnapshot: PlayerSnapshot) {
        let spotifyState = spotifySnapshot.state
        let appleStarted = apple == .playing && lastAppleState != .playing
        let spotifyStarted = spotifyState == .playing && lastSpotifyState != .playing
        lastAppleState = apple
        lastSpotifyState = spotifyState
        if spotifyStarted, !appleStarted {
            source = .spotify
            if apple == .playing { bridge.pause() }
        } else if appleStarted {
            source = .appleMusic
            if spotifyState == .playing { spotify.pause() }
        } else if source == .spotify, spotifySnapshot.track == nil {
            source = .appleMusic
        } else if source == .appleMusic, track == nil, spotifySnapshot.track != nil {
            source = .spotify
        }
    }

    private func apply(_ snapshot: PlayerSnapshot) {
        let trackChanged = snapshot.track?.id != track?.id
        let guarded = Date() < commandGuardUntil && !trackChanged

        if !guarded {
            volume = snapshot.volume
            shuffle = snapshot.shuffle
            repeatMode = snapshot.repeatMode
            favorited = snapshot.favorited
            let drift = abs(position(at: snapshot.capturedAt) - snapshot.position)
            if trackChanged || snapshot.state != state || drift > 0.25 {
                setAnchor(snapshot.position, at: snapshot.capturedAt)
            }
            state = snapshot.state
        }

        if trackChanged {
            track = snapshot.track
            setAnchor(snapshot.position, at: snapshot.capturedAt)
            state = snapshot.state
            lyricIndex = nil
            lyricOffset = snapshot.track.map { savedOffset(for: $0) } ?? 0
            if let current = snapshot.track {
                loadArtwork(for: current)
                loadLyrics(for: current)
            } else {
                artwork = nil
                meshColors = Palette.fallback
                lyrics = .none
                lyricsSource = nil
            }
        }
    }

    private func setAnchor(_ position: Double, at date: Date = Date()) {
        anchorPosition = position
        anchorDate = date
    }

    private func updateLyricIndex() {
        guard case .synced(let lines) = lyrics else {
            if lyricIndex != nil { lyricIndex = nil }
            return
        }
        let now = lyricPosition()
        let index = lines.lastIndex { $0.time <= now }
        if index != lyricIndex { lyricIndex = index }
    }

    // MARK: Loading

    private func loadArtwork(for current: Track) {
        Task {
            let local: Data? = switch source {
            case .appleMusic: await withCheckedContinuation { continuation in
                bridge.fetchCurrentArtwork { continuation.resume(returning: $0) }
            }
            case .spotify: await spotify.fetchCurrentArtwork()
            }
            var image = local.flatMap(NSImage.init(data:))
            if image == nil {
                image = await ArtworkFallback.image(for: current)
            }
            guard track?.id == current.id else { return }
            artwork = image
            meshColors = image.map(Palette.meshColors(from:)) ?? Palette.fallback
        }
    }

    private func loadLyrics(for current: Track) {
        lyrics = .loading
        lyricsSource = nil
        Task {
            let bridge = bridge
            // Apple's syllable lyrics need an Apple Music id; Spotify songs use the other sources.
            let apple = isAppleMusic
            let (result, source) = await lyricsClient.lyrics(for: current) { apple ? await bridge.syllableLyrics(for: $0.id) : nil }
            guard track?.id == current.id else { return }
            lyrics = result
            lyricsSource = source
            guard apple else { return }
            // Fetch the next songs' lyrics now, so they're ready the moment each one starts.
            for upcoming in await bridge.upcoming(3) where track?.id == current.id {
                _ = await lyricsClient.lyrics(for: upcoming) { await bridge.syllableLyrics(for: $0.id) }
            }
        }
    }

    // MARK: Lyric sync

    private func offsetKey(for track: Track) -> String { "lyricOffset.\(track.id)" }

    private func savedOffset(for track: Track) -> Double {
        UserDefaults.standard.double(forKey: offsetKey(for: track))
    }

    /// Positive shows lyrics earlier.
    func nudgeLyrics(by amount: Double) {
        setLyricOffset(((lyricOffset + amount) * 10).rounded() / 10)
    }

    func resetLyricOffset() {
        setLyricOffset(0)
    }

    private func setLyricOffset(_ offset: Double) {
        guard let track else { return }
        lyricOffset = offset
        UserDefaults.standard.set(offset, forKey: offsetKey(for: track))

        let amount = String(format: "%.1fs", abs(offset))
        let timing = offset == 0 ? "Lyrics on original timing" : "Lyrics \(amount) \(offset > 0 ? "earlier" : "later")"
        syncMessage = [timing, lyricsSource?.rawValue].compactMap { $0 }.joined(separator: " · ")
        syncMessageTask?.cancel()
        syncMessageTask = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { syncMessage = nil }
        }
    }

    // MARK: Commands

    private func guardLocalState() {
        commandGuardUntil = Date().addingTimeInterval(0.8)
    }

    func togglePlayPause() {
        guardLocalState()
        let position = position()
        state = isPlaying ? .paused : .playing
        setAnchor(position)
        guard !isDemo else { return }
        switch source {
        case .appleMusic: bridge.playPause()
        case .spotify: spotify.playPause()
        }
    }

    func next() {
        guard !isDemo else { return }
        switch source {
        case .appleMusic: bridge.next()
        case .spotify: spotify.next()
        }
    }

    func previous() {
        if isDemo { return setAnchor(0) }
        switch source {
        case .appleMusic: bridge.previous()
        case .spotify: spotify.previous()
        }
    }

    func seek(to seconds: Double) {
        guardLocalState()
        setAnchor(seconds)
        guard !isDemo else { return }
        switch source {
        case .appleMusic: bridge.seek(to: seconds)
        case .spotify: spotify.seek(to: seconds)
        }
    }

    func setVolume(_ value: Double) {
        guardLocalState()
        volume = value
        guard !isDemo else { return }
        switch source {
        case .appleMusic: bridge.setVolume(value)
        case .spotify: spotify.setVolume(value)
        }
    }

    func toggleShuffle() {
        guardLocalState()
        shuffle.toggle()
        guard !isDemo else { return }
        switch source {
        case .appleMusic: bridge.setShuffle(shuffle)
        case .spotify: spotify.setShuffle(shuffle)
        }
    }

    func cycleRepeat() {
        guardLocalState()
        repeatMode = repeatMode.next
        guard !isDemo else { return }
        switch source {
        case .appleMusic: bridge.setRepeat(repeatMode)
        case .spotify: spotify.setRepeat(repeatMode)
        }
    }

    func toggleFavorite() {
        guard isAppleMusic else { return }
        guardLocalState()
        favorited.toggle()
        if !isDemo { bridge.setFavorited(favorited) }
    }

    func signIn() { bridge.showSignIn() }
    // Opens Spotify's web player in a window, to log in or pick something to play.
    func openSpotify() { spotify.showWindow() }
    func signOutSpotify() { spotify.signOut() }
    func signOut() { bridge.signOut() }

    // MARK: Library

    func refreshPlaylists() async {
        guard !isDemo else { return }
        playlists = await withCheckedContinuation { continuation in
            bridge.fetchPlaylists { continuation.resume(returning: $0) }
        }
    }

    func refreshLibraryPlaylists() async {
        guard !isDemo else { return }
        libraryPlaylists = await catalog.libraryPlaylists()
    }

    func tracks(in playlist: Playlist) async -> [Track] {
        await withCheckedContinuation { continuation in
            bridge.fetchTracks(playlistID: playlist.id) { continuation.resume(returning: $0) }
        }
    }

    func search(_ query: String) async -> [Track] {
        await withCheckedContinuation { continuation in
            bridge.search(query) { continuation.resume(returning: $0) }
        }
    }

    // MARK: Demo

    private func loadDemo() {
        let current = Track(id: "demo", title: "Soft Static", artist: "Peace", album: "Demo Reel", duration: 214)
        track = current
        state = .playing
        volume = 0.7
        favorited = true
        setAnchor(18)
        let image = Palette.demoArtwork()
        artwork = image
        meshColors = Palette.meshColors(from: image)
        if CommandLine.arguments.contains("--demo-instrumental") {
            lyrics = .instrumental
            return
        }
        lyricsSource = .netEaseWords
        let demoLines = [
            (2.0, "Porch light humming in the rain"),
            (9.0, "I keep your number in a frame"),
            (15.0, "Every signal fades to grey"),
            (20.0, "But I can hear you anyway"),
            (26.0, "Soft static on the radio"),
            (32.0, "Saying things I used to know"),
            (38.0, "Turn it up and let it glow"),
            (54.0, "Morning finds the window wide"),
            (60.0, "Nothing left to hold inside"),
        ]
        let yrc = demoLines.enumerated().map { index, line in
            let start = Int(line.0 * 1000)
            let words = line.1.split(separator: " ")
            let tokens = words.enumerated().map { "(\(start + $0.offset * 420),400,0)\($0.element) " }.joined()
            return "[\(start),\(words.count * 420)]\(tokens)"
        }.joined(separator: "\n")
        lyrics = .synced(YRCParser.parse(yrc))
    }
}
