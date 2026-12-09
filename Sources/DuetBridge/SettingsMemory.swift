import Foundation

/// The Duet 2 does not keep its settings when it loses power or is unplugged:
/// ApogeeGlue starts it from defaults again. Duet Bridge remembers the settings
/// below and sends them back when the Duet appears.
///
/// Phantom power (`micSettings/phantom`) is deliberately not restored: turning
/// 48V on by itself could damage a ribbon microphone that was plugged in since.
enum RestorableSettings {
    /// Whether `property` of the node at `path` (components below the device
    /// node, e.g. ["hwin", "hwin0", "micSettings", "PreModelDuet"]) is restored.
    static func includes(path: [String], property: String) -> Bool {
        switch (path.first, path.count) {
        case ("hwin", 2):
            // analogRefLevel is the input format (Mic, Line, Inst …).
            return ["analogRefLevel", "softLimit", "polarityInvert", "group"].contains(property)
        case ("hwin", 4):
            return ["micSettings", "instSettings"].contains(path[2]) && path[3] == "PreModelDuet" && property == "gain"
        case ("hwout", 2):
            return ["gain", "mute", "dim", "sum", "routeSource", "analogRefLevel"].contains(property)
        case ("mixers", 4):
            return path[2] == "channels" && ["volume", "pan", "mute", "solo"].contains(property)
        default:
            return false
        }
    }

    /// The type each property is sent as. Fixed per property, because
    /// ApogeeGlue reports the same property with different types over time:
    /// after reloading its own saved state every value arrives as a string.
    static func kind(of path: String) -> StoredValue.Kind {
        switch path.split(separator: "/").last ?? "" {
        case "analogRefLevel", "routeSource": .int
        case "gain", "volume", "pan": .double
        default: .bool
        }
    }

    /// All restorable values in the device subtree, keyed by their path below
    /// the device node, e.g. "hwout/hwout0/gain".
    static func collect(from device: GlueTree) -> [String: StoredValue] {
        var values: [String: StoredValue] = [:]
        func walk(_ node: GlueTree, _ path: [String]) {
            for (property, value) in node.properties where includes(path: path, property: property) {
                if let stored = StoredValue(value, kind: kind(of: property)) {
                    values[(path + [property]).joined(separator: "/")] = stored
                }
            }
            for child in node.children {
                walk(child, path + [child.name])
            }
        }
        walk(device, [])
        return values
    }

    /// Restore order: the input format before its gains, and mutes before
    /// levels so a muted output never sounds at its restored level first.
    static func order(_ path: String) -> Int {
        if path.hasSuffix("/analogRefLevel") { return 0 }
        if path.hasSuffix("/mute") { return 1 }
        return 2
    }
}

/// A remembered value: its number, and the type it is sent back as.
struct StoredValue: Codable {
    enum Kind: String, Codable {
        case int, double, bool
    }

    var kind: Kind
    var value: Double

    init(kind: Kind, value: Double) {
        self.kind = kind
        self.value = value
    }

    /// Reads numbers, booleans and numeric or "true"/"false" strings.
    init?(_ glue: GlueValue, kind: Kind) {
        let number = kind == .bool ? glue.boolValue.map { $0 ? 1.0 : 0.0 } : glue.doubleValue
        guard let number else { return nil }
        self.kind = kind
        value = number
    }

    var glueValue: GlueValue {
        switch kind {
        case .int: .int(Int32(value.rounded()))
        case .bool: .bool(value != 0)
        case .double: .double(value)
        }
    }

    func sameValue(as other: StoredValue) -> Bool {
        abs(value - other.value) < 0.0001
    }
}

/// One JSON file per device in ~/Library/Application Support/DuetBridge.
final class SettingsStore {
    private struct File: Codable {
        var uid: String
        var saved: Date
        var values: [String: StoredValue]
    }

    private let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/DuetBridge")
    private var pendingSave: DispatchWorkItem?

    private func url(_ uid: String) -> URL {
        directory.appendingPathComponent("\(uid).json")
    }

    func load(uid: String) -> [String: StoredValue]? {
        guard let data = try? Data(contentsOf: url(uid)),
              let file = try? JSONDecoder.iso.decode(File.self, from: data) else { return nil }
        return file.values
    }

    /// Writes after a short pause, so dragging a fader does not hit the disk
    /// for every step.
    func save(uid: String, values: [String: StoredValue]) {
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.write(uid: uid, values: values)
        }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func write(uid: String, values: [String: StoredValue]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try encoder.encode(File(uid: uid, saved: Date(), values: values)).write(to: url(uid), options: .atomic)
        } catch {
            debugLog("could not save settings for \(uid): \(error)")
        }
    }
}

private extension JSONDecoder {
    static let iso: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
