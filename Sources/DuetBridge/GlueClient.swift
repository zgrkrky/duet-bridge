import Foundation

enum OutputTarget: String, CaseIterable {
    case main
    case hp

    var treeName: String {
        switch self {
        case .main: "hwout0"
        case .hp: "hwout1"
        }
    }

    var label: String {
        switch self {
        case .main: "Main Out"
        case .hp: L("Headphones", "Kulaklık")
        }
    }

    var other: OutputTarget { self == .main ? .hp : .main }
}

struct OutputState: Equatable {
    var gain: Double
    var muted: Bool
    var dimmed: Bool
}

struct DuetState: Equatable {
    var uid: String
    var name: String
    var outputs: [OutputTarget: OutputState]
}

enum StateChangeSource {
    case resync // fresh tree from ApogeeGlue
    case local // this process
    case external(OutputTarget) // knob, Apogee Control 2, ...
}

/// Talks to ApogeeGlue directly, the same way Apogee Control 2 does. All public
/// API and callbacks run on the main thread.
final class GlueClient: @unchecked Sendable {
    static let gainRange = -64.0...0.0

    private(set) var state: DuetState?
    var onChange: ((DuetState?, StateChangeSource) -> Void)?

    /// Keep a copy of the restorable settings on disk (menu bar app only; the
    /// command line leaves it off).
    var remembersSettings = false
    /// Asked when the Duet appears (app launch or re-plug) whether to send the
    /// remembered settings back.
    var shouldRestore: () -> Bool = { false }
    /// Called after remembered settings were sent, with how many.
    var onRestore: ((Int) -> Void)?

    private let lock = NSLock()
    private var socketFD: Int32 = -1
    private var generation = 0
    private var keyMap: [UInt32: (OutputTarget, String)] = [:]
    private var lastTreeLoad = Date.distantPast
    private var pendingResync: DispatchWorkItem?
    private var resyncRequested = false // guarded by lock
    /// Values recently sent from here, per property key. ApogeeGlue answers
    /// the sender about 25 ms later when it changed or converted the value
    /// (mute comes back as a bool, gain is rounded to whole dB). An answer to
    /// an older send can arrive after a newer local change and must not undo
    /// it, while an answer carrying a corrected value must be applied.
    private var recentSends: [UInt32: [(time: Date, value: Double)]] = [:]
    private static let answerWindow: TimeInterval = 0.5

    private let store = SettingsStore()
    /// Current restorable settings, by path below the device node.
    private var remembered: [String: StoredValue] = [:]
    private var restorableKeys: [UInt32: String] = [:]
    /// The Duet seen in the last tree, nil while none is present. A tree with a
    /// Duet when this is nil means the Duet just appeared (or the app just
    /// started), which is when it needs its settings back. A dropped
    /// connection keeps it, since the Duet itself kept its settings then.
    private var lastSeenUID: String?

    func start() {
        connect()
    }

    // MARK: Commands

    /// Each setter returns whether the change was written to ApogeeGlue.
    @discardableResult
    func setGain(_ target: OutputTarget, dB: Double) -> Bool {
        guard var output = state?.outputs[target] else { return false }
        // ApogeeGlue stores whole dB only; round here so the local copy matches.
        let value = dB.clamped(to: Self.gainRange).rounded()
        output.gain = value
        update(target, output)
        return send(path: path(target, "gain"), value: .double(value))
    }

    @discardableResult
    func setMuted(_ target: OutputTarget, _ muted: Bool) -> Bool {
        guard var output = state?.outputs[target] else { return false }
        output.muted = muted
        update(target, output)
        return send(path: path(target, "mute"), value: .int(muted ? 1 : 0))
    }

    @discardableResult
    func setDimmed(_ target: OutputTarget, _ dimmed: Bool) -> Bool {
        guard var output = state?.outputs[target] else { return false }
        output.dimmed = dimmed
        update(target, output)
        return send(path: path(target, "dim"), value: .int(dimmed ? 1 : 0))
    }

    private func update(_ target: OutputTarget, _ output: OutputState) {
        state?.outputs[target] = output
        onChange?(state, .local)
    }

    private func path(_ target: OutputTarget, _ property: String) -> String {
        "/dev/\(state?.uid ?? "")/hwout/\(target.treeName)/\(property)"
    }

    private func send(path: String, value: GlueValue) -> Bool {
        let key = GlueProtocol.key(path)
        if let relative = restorableKeys[key] { remember(relative, value) }
        if let number = value.doubleValue {
            let now = Date()
            recentSends[key] = (recentSends[key] ?? []).filter { now.timeIntervalSince($0.time) < Self.answerWindow }
                + [(now, number)]
        }
        return write(GlueProtocol.setProperty(path: path, value: value))
    }

    // MARK: Connection

    private func connect() {
        generation += 1
        let myGeneration = generation
        Thread.detachNewThread { [weak self] in
            self?.run(generation: myGeneration)
        }
    }

    private func run(generation myGeneration: Int) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == myGeneration else { return }
                self.dropState()
            }
            return scheduleReconnect(myGeneration)
        }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var noDelay: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = GlueProtocol.port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            close(fd)
            // State kept across a resync must not outlive a failed reconnect.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == myGeneration else { return }
                self.dropState()
            }
            return scheduleReconnect(myGeneration)
        }

        lock.withLock { socketFD = fd }
        _ = write(GlueProtocol.frame(type: .hello, body: []))

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = recv(fd, &chunk, chunk.count, 0)
            if count <= 0 { break }
            buffer.append(chunk, count: count)
            let messages: [(type: UInt8, body: Data)]
            do {
                messages = try GlueProtocol.takeMessages(from: &buffer)
                    .filter { $0.type != GlueMessageType.meters.rawValue }
            } catch {
                // Out of sync with the stream; a fresh connection starts clean.
                debugLog("glue stream error (\(error)); reconnecting")
                break
            }
            if !messages.isEmpty {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == myGeneration else { return }
                    messages.forEach { self.handle(type: $0.type, body: $0.body) }
                }
            }
        }

        let wasResync = lock.withLock {
            if socketFD == fd { socketFD = -1 }
            defer { resyncRequested = false }
            return resyncRequested
        }
        close(fd)
        debugLog(wasResync ? "glue connection closed for resync" : "glue connection closed")
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == myGeneration else { return }
            if wasResync {
                // Keep the last known state until the fresh tree arrives;
                // bumping the generation cancels the delayed reconnect below.
                self.connect()
            } else {
                self.dropState()
            }
        }
        scheduleReconnect(myGeneration)
    }

    private func dropState() {
        guard state != nil else { return }
        state = nil
        keyMap = [:]
        onChange?(nil, .resync)
    }

    private func scheduleReconnect(_ myGeneration: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.generation == myGeneration else { return }
            self.connect()
        }
    }

    /// Runs one resync after `delay`, coalescing requests that arrive meanwhile.
    /// Skipped if a tree newer than the request has been loaded by then.
    private func scheduleResync(after delay: TimeInterval) {
        guard pendingResync == nil else { return }
        let requestedAt = Date()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingResync = nil
            guard self.lastTreeLoad < requestedAt else { return }
            self.resync()
        }
        pendingResync = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Drops the connection; the read loop then reconnects at once and re-reads
    /// the tree. The current state is kept meanwhile so the volume keys stay
    /// intercepted.
    private func resync() {
        lock.withLock {
            guard socketFD >= 0 else { return }
            resyncRequested = true
            shutdown(socketFD, SHUT_RDWR)
        }
    }

    private func write(_ data: Data) -> Bool {
        lock.withLock {
            guard socketFD >= 0 else { return false }
            return data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let sent = Darwin.send(socketFD, raw.baseAddress! + offset, raw.count - offset, 0)
                    if sent <= 0 { return false }
                    offset += sent
                }
                return true
            }
        }
    }

    // MARK: Incoming

    private func handle(type: UInt8, body: Data) {
        switch GlueMessageType(rawValue: type) {
        case .entireTree:
            guard let inflated = GlueProtocol.inflate(body), let root = GlueTree.parse(inflated) else {
                debugLog("could not decode glue tree")
                return
            }
            lastTreeLoad = Date()
            loadDevice(from: root)
        case .setProperty:
            guard let (key, value) = GlueValue.decodeSetProperty(body) else { return }
            if isStaleAnswer(key: key, value: value) { return }
            if let relative = restorableKeys[key] { remember(relative, value) }
            guard let (target, property) = keyMap[key],
                  var output = state?.outputs[target] else { return }
            switch property {
            case "gain": output.gain = value.doubleValue ?? output.gain
            case "mute": output.muted = value.boolValue ?? output.muted
            case "dim": output.dimmed = value.boolValue ?? output.dimmed
            default: return
            }
            guard output != state?.outputs[target] else { return }
            state?.outputs[target] = output
            onChange?(state, .external(target))
        case .setSubtree, .addTree:
            // A device was plugged in or re-enumerated; the simplest correct
            // response is to fetch the whole tree again.
            let path = String(decoding: body.prefix { $0 != 0 }, as: UTF8.self)
            guard path.hasPrefix("/dev") else { break }
            // Changes arriving right after a tree load are usually part of the
            // same burst, but one may be a real change (e.g. a Duet plugged in
            // just after connecting), so postpone rather than drop it.
            let delay = max(0, 2 - Date().timeIntervalSince(lastTreeLoad))
            debugLog("glue tree changed at \(path); resyncing in \(String(format: "%.1f", delay))s")
            scheduleResync(after: delay)
        default:
            break
        }
    }

    /// True for an answer that repeats a value sent before the latest local
    /// change of the same property, i.e. one that would roll that change back.
    private func isStaleAnswer(key: UInt32, value: GlueValue) -> Bool {
        let now = Date()
        guard let number = value.doubleValue,
              let sends = recentSends[key]?.filter({ now.timeIntervalSince($0.time) < Self.answerWindow }),
              let latest = sends.last else { return false }
        return number != latest.value && sends.dropLast().contains { $0.value == number }
    }

    private func loadDevice(from root: GlueTree) {
        // Only the Duet 2 is supported: other Apogee devices may lay out
        // hwout0/hwout1 differently, so never fall back to them.
        guard let device = root.child("dev")?.children.first(where: { $0.name.hasPrefix("DuetII") }),
              let hwout = device.child("hwout") else {
            debugLog("no Duet 2 in glue tree (devices: \(root.child("dev")?.children.map(\.name) ?? []))")
            state = nil
            keyMap = [:]
            restorableKeys = [:]
            lastSeenUID = nil
            onChange?(nil, .resync)
            return
        }

        let uid = device.name
        let appeared = lastSeenUID != uid
        lastSeenUID = uid
        recentSends = [:]

        // Settings as ApogeeGlue has them, then the remembered ones on top
        // when the Duet just appeared with its defaults.
        var values = RestorableSettings.collect(from: device)
        restorableKeys = Dictionary(uniqueKeysWithValues: values.keys.map { (GlueProtocol.key("/dev/\(uid)/\($0)"), $0) })
        var restore: [(String, StoredValue)] = []
        if remembersSettings, appeared, shouldRestore(), let saved = store.load(uid: uid) {
            restore = saved
                .filter { path, value in values[path].map { !$0.sameValue(as: value) } ?? false }
                .sorted { (RestorableSettings.order($0.key), $0.key) < (RestorableSettings.order($1.key), $1.key) }
                .map { path, value in (path, StoredValue(kind: RestorableSettings.kind(of: path), value: value.value)) }
            for (path, value) in restore {
                values[path] = value
            }
        }
        if remembersSettings {
            remembered = values
            store.save(uid: uid, values: values)
        }

        var outputs: [OutputTarget: OutputState] = [:]
        var keys: [UInt32: (OutputTarget, String)] = [:]
        for target in OutputTarget.allCases {
            guard hwout.child(target.treeName) != nil else { continue }
            let base = "hwout/\(target.treeName)/"
            outputs[target] = OutputState(
                gain: values[base + "gain"]?.value ?? 0,
                muted: (values[base + "mute"]?.value ?? 0) != 0,
                dimmed: (values[base + "dim"]?.value ?? 0) != 0
            )
            for property in ["gain", "mute", "dim"] {
                keys[GlueProtocol.key("/dev/\(uid)/\(base)\(property)")] = (target, property)
            }
        }

        keyMap = keys
        state = DuetState(
            uid: device.name,
            name: { if case .string(let name) = device.properties["name"] { return name }; return "Duet" }(),
            outputs: outputs
        )
        debugLog("glue state loaded for \(device.name)")

        if !restore.isEmpty {
            for (path, value) in restore {
                _ = send(path: "/dev/\(uid)/\(path)", value: value.glueValue)
            }
            debugLog("restored \(restore.count) settings for \(uid): \(restore.map(\.0).joined(separator: ", "))")
            onRestore?(restore.count)
        }
        onChange?(state, .resync)
    }

    private func remember(_ path: String, _ value: GlueValue) {
        guard remembersSettings, let uid = state?.uid ?? lastSeenUID,
              let stored = StoredValue(value, kind: RestorableSettings.kind(of: path)) else { return }
        if let current = remembered[path], current.sameValue(as: stored) { return }
        remembered[path] = stored
        store.save(uid: uid, values: remembered)
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
