import Foundation

/// What can be heard on a project's timeline, reduced to what a scrub grain
/// needs: every enabled clip on an unmuted audio track, with its gain
/// envelope (volume, fades, crossfades), as the composition plays it.
///
/// Pure and `Sendable`: built on the main thread after each edit and read
/// on the scrub-audio thread.
struct ScrubMix: Sendable {
    struct Voice: Sendable {
        let mediaID: String
        /// Timeline frames the clip sounds over, including dissolve overlap.
        let frames: Range<Int>
        /// The media's source second at timeline second 0 (so the source
        /// time at timeline time `t` is `sourceOffset + t`).
        let sourceOffset: Double
        let envelope: Envelope
    }

    let fps: FrameRate
    let sampleRate: Int
    let voices: [Voice]

    static let empty = ScrubMix(fps: .fps30, sampleRate: 48_000, voices: [])

    init(fps: FrameRate, sampleRate: Int, voices: [Voice]) {
        self.fps = fps
        self.sampleRate = sampleRate
        self.voices = voices
    }

    /// The audible clips of `project`. Media without sound is skipped, as
    /// are clips on muted tracks and disabled clips; a crossfade only shapes
    /// two clips that both sound, as in `CompositionBuilder`.
    init(project: Project) {
        fps = project.settings.fps
        sampleRate = project.settings.sampleRate
        var voices: [Voice] = []
        for track in project.audioTracks where !track.muted {
            let sounding = track.clips.filter { clip in
                clip.enabled && (project.media(clip.mediaID)?.hasAudio ?? false)
            }
            let ids = Set(sounding.map(\.id))
            let transitions = track.transitions.filter { ids.contains($0.leftClip) && ids.contains($0.rightClip) }
            let incoming = Dictionary(transitions.map { ($0.rightClip, $0) }, uniquingKeysWith: { first, _ in first })
            let outgoing = Dictionary(transitions.map { ($0.leftClip, $0) }, uniquingKeysWith: { first, _ in first })
            for clip in sounding {
                let head = incoming[clip.id], tail = outgoing[clip.id]
                let before = head?.kind == .crossDissolve ? head!.framesBeforeCut : 0
                let after = tail?.kind == .crossDissolve ? tail!.framesAfterCut : 0
                let frames = (clip.start - before)..<(clip.end + after)
                let envelope = Envelope(clip: clip, frames: frames, kind: .audio, head: head, tail: tail)
                voices.append(Voice(mediaID: clip.mediaID, frames: frames,
                                    sourceOffset: clip.sourceIn.seconds - fps.seconds(ofFrame: clip.start), envelope: envelope))
            }
        }
        self.voices = voices
    }

    /// The media whose audio a grain may need.
    var mediaIDs: Set<String> { Set(voices.map(\.mediaID)) }

    /// The gain of a voice at a fractional timeline frame (the envelope is
    /// linear between whole frames).
    static func gain(_ voice: Voice, atFrame frame: Double) -> Double {
        let lower = Int(frame.rounded(.down))
        let fraction = frame - Double(lower)
        let a = voice.envelope.value(at: lower)
        guard fraction > 0 else { return a }
        return a + (voice.envelope.value(at: lower + 1) - a) * fraction
    }

    /// Mixes `count` stereo frames (interleaved L/R floats) of what sounds
    /// from timeline second `start`, reading the media at `rate` (negative
    /// plays backwards, 2 is twice as fast and an octave up, as tape does),
    /// shaped by a Hann window when `windowed`. Media missing from `audio`
    /// is silent. `output` must hold `count * 2` floats; it is overwritten.
    func render(at start: Double, rate: Double, count: Int, audio: [String: ScrubAudio], windowed: Bool = true,
                into output: UnsafeMutablePointer<Float>) {
        output.update(repeating: 0, count: count * 2)
        guard count > 0 else { return }
        let rate = rate == 0 ? 1 : rate
        let sampleRate = Double(self.sampleRate)
        let span = rate * Double(count) / sampleRate
        let end = start + span
        let low = min(start, end), high = max(start, end)
        let fps = self.fps.framesPerSecond
        for voice in voices {
            let voiceStart = self.fps.seconds(ofFrame: voice.frames.lowerBound)
            let voiceEnd = self.fps.seconds(ofFrame: voice.frames.upperBound)
            guard voiceEnd > low, voiceStart < high, let pcm = audio[voice.mediaID], pcm.frameCount > 1 else { continue }
            // The envelope barely moves across a grain: interpolate it linearly.
            let gainStart = Float(Self.gain(voice, atFrame: start * fps))
            let gainEnd = Float(Self.gain(voice, atFrame: end * fps))
            let pcmRate = Double(pcm.sampleRate)
            pcm.withSamples { samples in
                let frames = pcm.frameCount
                for index in 0..<count {
                    let t = start + rate * Double(index) / sampleRate
                    guard t >= voiceStart, t < voiceEnd else { continue }
                    let position = (voice.sourceOffset + t) * pcmRate
                    guard position >= 0 else { continue }
                    let base = Int(position)
                    guard base + 1 < frames else { continue }
                    let fraction = Float(position - Double(base))
                    let gain = gainStart + (gainEnd - gainStart) * Float(index) / Float(count)
                    let l0 = Float(samples[base * 2]), l1 = Float(samples[base * 2 + 2])
                    let r0 = Float(samples[base * 2 + 1]), r1 = Float(samples[base * 2 + 3])
                    output[index * 2] += (l0 + (l1 - l0) * fraction) / 32768 * gain
                    output[index * 2 + 1] += (r0 + (r1 - r0) * fraction) / 32768 * gain
                }
            }
        }
        if windowed {
            for index in 0..<count {
                let w = Float(Self.hann(index, count) * Self.overlapGain)
                output[index * 2] *= w
                output[index * 2 + 1] *= w
            }
        }
    }

    /// Grains start a quarter of a grain apart (`GrainClock.hop`): four
    /// overlap at any moment, and four periodic Hann windows a quarter
    /// apart sum to exactly 2, so each is scaled by a half to keep steady
    /// scrubbing at the original level.
    static let overlap = 4
    static let overlapGain = 0.5

    /// The periodic Hann window.
    static func hann(_ index: Int, _ count: Int) -> Double {
        0.5 - 0.5 * cos(2 * .pi * Double(index) / Double(count))
    }
}

/// Where the next scrub grain starts, in output samples. Grains are
/// `length` long and start `hop` (a quarter of that) apart while the scrub
/// keeps moving, so their scaled Hann windows overlap-add to unity and a
/// new position is heard within a hop; after a pause the next one starts
/// as soon as the output can play it.
struct GrainClock: Equatable, Sendable {
    let length: Int
    var hop: Int { length / ScrubMix.overlap }
    /// The start of the newest grain, if any.
    var lastStart: Int64?

    /// A grain asked for when the output is about to play sample `head`.
    /// - Returns the sample it should start at: right away when nothing is
    ///   playing (or what played has ended), else one hop after the last.
    func nextStart(head: Int64) -> Int64 {
        guard let lastStart else { return head }
        let next = lastStart + Int64(hop)
        return max(head, next)
    }
}
