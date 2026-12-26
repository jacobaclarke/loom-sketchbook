import Foundation

/// Format 21 only. Mirror user_preset_t (app.h) and TP_ENGINE..<TP_PLAYER
/// (dsp/synth.h). These are stored knob values, not Hz, ms or percentages.
public struct SoundChange: Equatable {
    public let parameter: String
    public let before, after: UInt8

    static func engineName(_ engine: UInt8) -> String {
        let index = Int(engine)
        return engines.indices.contains(index) ? engines[index].name : "Engine \(index)"
    }

    // EG_NAME and EG_KNOB in dsp/synth.c, in wire order rather than menu order.
    static let engines: [(name: String, knobs: [String])] = [
        ("Knit", ["Wave", "Detune", "Voices", "Width"]),
        ("Rayon", ["Brightness", "Ratio", "Edge", "Tine"]),
        ("Jacquard", ["Table", "Scan", "Bend", "Ripple"]),
        ("Bellows", ["Stops", "Pedal", "Rotor", "Rate"]),
        ("Cane", ["Model", "Timbre", "Color", "Damping"]),
        ("Voile", ["Model", "Timbre", "Color", "Breath"]),
        ("Sample", ["Sample", "Start", "Length", "Mode"]),
        ("Slice", ["Sample", "Slices", "Pitch", "Length"]),
        ("Kit", []), ("MIDI", ["Knob 1", "Knob 2", "Knob 3", "Knob 4"]),
        ("Acid", ["Wave", "Accent", "Slide", "Tune"]),
        ("Tulle", ["Sample", "Position", "Spray", "Scan"]),
        ("Lace", ["Material", "Brightness", "Damping", "Position"]),
        ("Tartan", ["Chord", "Spread", "Rotate", "Detune"]),
        ("Multi", ["Instrument", "Velocity", "Tune", "Modulation"])
    ]

    // Some engines reuse the same X and Mod bytes for different controls.
    private static let extraKnobs = [
        0: ["Interval", "Osc 2 level", "Sub level", "Noise"],
        1: ["FM decay", "FM hold", "Key scale"],
        6: ["Loop start", "Loop length"],
        9: ["Knob 5", "Knob 6", "Knob 7", "Knob 8"],
        10: ["Drive", "Drive type", "Shaper"],
        11: ["Grain size", "Density", "Pitch", "Width"],
        12: ["Exciter", "Stretch", "Spread", "Hardness"],
        13: ["Waves", "Shape", "Width", "FM"]
    ]
    private static let parameters = [
        "Engine", "Knob 1", "Knob 2", "Knob 3", "Knob 4",
        "Voice mode", "Glide", "Bend range", "Volume",
        "Amp attack", "Amp decay", "Amp sustain", "Amp release",
        "Filter attack", "Filter decay", "Filter sustain", "Filter release",
        "Cutoff", "Resonance", "Filter envelope", "Key tracking", "Filter type",
        "Send 1", "Send 2", "LFO type", "LFO speed", "LFO amount", "LFO destination", "LFO X", "LFO X2",
        "FX 1 type", "FX 1 knob 1", "FX 1 knob 2", "FX 1 mix",
        "Engine X1", "Engine X2", "Engine X3", "Engine X4", "Octave",
        "Osc 2 fine", "Osc 2 wave", "Osc 2 shape", "Sync", "Sweep", "Cross mod", "Sub wave",
        "Operators", "Operator ratio", "Operator depth", "Feedback", "Analog",
        "FX 2 type", "FX 2 knob 1", "FX 2 knob 2", "FX 2 knob 3", "Low cut",
        "FX 1 knob 3", "FX 1 extra 1", "FX 1 extra 2", "FX 1 extra 3", "FX 1 extra 4",
        "FX 2 mix", "FX 2 extra 1", "FX 2 extra 2", "FX 2 extra 3", "FX 2 extra 4"
    ] + [1, 2].flatMap { number in
        ["target", "attack", "decay", "sustain", "release", "amount", "loop"].map { "Mod \(number) \($0)" }
    }

    fileprivate static func label(_ index: Int, engine: Int) -> String {
        if (1...4).contains(index), engines.indices.contains(engine), engines[engine].knobs.count == 4 {
            return engines[engine].knobs[index - 1]
        }
        if (34...37).contains(index), let extra = extraKnobs[engine], index - 34 < extra.count {
            return extra[index - 34]
        }
        if (42...45).contains(index) {
            if engine == 11, index < 44 { return ["Grain shape", "Reverse"][index - 42] }
            if engine == 13 { return ["Morph", "Morph amount", "Pan", "Sway"][index - 42] }
        }
        if engine == 9, (9...16).contains(index) { return "Knob \(index - 8) CC number" }
        if engine == 10 { // Acid reuses the amp and filter controls.
            if (9...12).contains(index) { return ["Attack", "Decay", "Accent decay", "Length"][index - 9] }
            if index == 19 { return "Envelope mod" }
            if index == 20 { return "Feedback low cut" }
        }
        return parameters.indices.contains(index) ? parameters[index] : "Parameter \(index)"
    }
}

public extension BackupGroup.ID {
    var title: String {
        switch self {
        case .project(let slot): "Project \(slot)"
        case .session(let id): "Session \(id.uuidString.prefix(8))"
        }
    }
}

public extension BackupGroup.Sound {
    var engineName: String { SoundChange.engineName(id.engine) }

    /// Newest first. Never imply that two visits to a project were a single knob turn.
    func changes(at index: Int) -> [SoundChange]? {
        guard versions.indices.contains(index), index + 1 < versions.count else { return nil }
        let newer = versions[index], older = versions[index + 1]
        guard newer.backup?.session == older.backup?.session else { return nil }
        // Skip the format, name and duplicate engine byte. Library validated both records.
        let start = 4 + 12 + 1
        return (start..<newer.project.count).compactMap { offset in
            let before = older.project[offset], after = newer.project[offset]
            guard before != after else { return nil }
            return SoundChange(parameter: SoundChange.label(offset - start, engine: Int(id.engine)),
                               before: before, after: after)
        }
    }
}

public extension BackupGroup {
    func matching(_ query: String) -> [Sound] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return sounds }
        // In “Track 2”, 2 must match the track, not Project 2 or a sound name.
        var terms = [String](), track: Int?, project: Int?
        var i = 0
        while i < words.count {
            if i + 1 < words.count, let n = Int(words[i + 1]), words[i] == "track" || words[i] == "project" {
                if words[i] == "track" { track = n } else { project = n }
                i += 2
            } else {
                terms.append(String(words[i]))
                i += 1
            }
        }
        if let project, id != .project(project) { return [] }
        return sounds.filter { sound in
            if let track, sound.id.track != track { return false }
            let text = "\(id.title) Track \(sound.id.track) \(sound.id.name) \(sound.engineName)"
            return terms.allSatisfy { text.localizedStandardContains($0) }
        }
    }
}
