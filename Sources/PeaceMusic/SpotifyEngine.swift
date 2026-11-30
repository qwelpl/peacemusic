import AppKit
import OSLog

// Drives the Spotify desktop app over Apple Events, the way Peace's own player is driven
// over MusicKit: a snapshot of what's playing, refreshed every second and whenever Spotify
// says playback changed. Spotify is never launched by Peace; while it's closed there's
// simply nothing playing there.
@MainActor
final class SpotifyEngine {
    private(set) var snapshot = PlayerSnapshot()
    private(set) var artworkURL: URL?
    var onChange: () -> Void = {}

    nonisolated static let bundleID = "com.spotify.client"
    private nonisolated static let logger = Logger(subsystem: "com.qwelpl.peacemusic", category: "spotify")
    // NSAppleScript isn't safe to share between threads, so every script runs on this queue.
    private let queue = DispatchQueue(label: "peace.spotify", qos: .userInitiated)
    private var started = false
    private var reading = false
    private var observer: NSObjectProtocol?

    var isRunning: Bool {
        NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == Self.bundleID }
    }

    func start() {
        guard !started else { return }
        started = true
        observer = DistributedNotificationCenter.default().addObserver(
            forName: .init("com.spotify.client.PlaybackStateChanged"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        Task {
            while true {
                refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func refresh() {
        guard isRunning else {
            if snapshot.track != nil || snapshot.state != .stopped {
                snapshot = PlayerSnapshot()
                artworkURL = nil
                onChange()
            }
            return
        }
        guard !reading else { return }
        reading = true
        queue.async {
            let result = Self.run(Self.readScript)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.reading = false
                    if let result { self.receive(result) }
                }
            }
        }
    }

    private func receive(_ text: String) {
        let fields = text.components(separatedBy: "\t")
        var next = PlayerSnapshot()
        next.state = switch fields.first {
        case "playing": .playing
        case "paused": .paused
        default: .stopped
        }
        if fields.count >= 5 {
            next.position = Self.number(fields[1])
            next.volume = Self.number(fields[2]) / 100
            next.shuffle = fields[3] == "true"
            next.repeatMode = fields[4] == "true" ? .all : .off
        }
        if fields.count >= 11, !fields[5].isEmpty {
            next.track = Track(
                id: fields[5],
                title: fields[6],
                artist: fields[7],
                album: fields[8],
                duration: Self.number(fields[9]) / 1000
            )
            artworkURL = URL(string: fields[10])
        } else {
            next.track = nil
            artworkURL = nil
            if next.state != .stopped { next.state = .paused }
        }
        next.capturedAt = Date()
        snapshot = next
        onChange()
    }

    func fetchSnapshot() -> PlayerSnapshot {
        var current = snapshot
        if current.state == .playing {
            current.position += Date().timeIntervalSince(current.capturedAt)
        }
        current.capturedAt = Date()
        return current
    }

    func fetchCurrentArtwork() async -> Data? {
        guard let artworkURL else { return nil }
        return try? await URLSession.shared.data(from: artworkURL).0
    }

    // MARK: Commands

    func playPause() { send("playpause") }
    func pause() { send("pause") }
    func next() { send("next track") }
    func previous() { send(snapshot.position > 3 ? "set player position to 0" : "previous track") }
    func seek(to seconds: Double) { send("set player position to \(Self.literal(seconds))") }
    func setVolume(_ volume: Double) { send("set sound volume to \(Int((volume * 100).rounded()))") }
    func setShuffle(_ on: Bool) { send("set shuffling to \(on)") }
    // Spotify's script only knows repeat on or off, so repeat one plays as repeat all.
    func setRepeat(_ mode: RepeatMode) { send("set repeating to \(mode != .off)") }

    private func send(_ command: String) {
        guard isRunning else { return }
        queue.async {
            _ = Self.run("tell application id \"\(Self.bundleID)\" to \(command)")
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.refresh() }
            }
        }
    }

    // MARK: Scripts

    private nonisolated static let readScript = """
    tell application id "com.spotify.client"
        set out to (player state as string)
        set out to out & tab & (player position as string) & tab & (sound volume as string)
        set out to out & tab & (shuffling as string) & tab & (repeating as string)
        try
            set t to current track
            set out to out & tab & (id of t) & tab & (name of t) & tab & (artist of t) & tab & (album of t)
            set out to out & tab & ((duration of t) as string) & tab & (artwork url of t)
        end try
        return out
    end tell
    """

    private nonisolated static func run(_ source: String) -> String? {
        var error: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error {
            logger.error("script failed: \(error[NSAppleScript.errorMessage] as? String ?? "\(error)")")
            return nil
        }
        return result?.stringValue
    }

    // AppleScript writes reals with the system's decimal separator.
    private nonisolated static func number(_ text: String) -> Double {
        Double(text.replacingOccurrences(of: ",", with: ".")) ?? 0
    }

    private nonisolated static func literal(_ seconds: Double) -> String {
        String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), max(seconds, 0))
    }
}
