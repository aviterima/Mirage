import AVFoundation
import Speech
import SwiftUI
import MirageCore

@MainActor
private final class TripDictation: ObservableObject {
    private static weak var owner: TripDictation?
    @Published private(set) var active = false
    @Published private(set) var message = ""
    private var token = UUID()
    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognizer: SFSpeechRecognizer?
    private var recognition: SFSpeechRecognitionTask?
    private var ownsAudio = false
    private var tapInstalled = false
    private var finishingInput = false

    func start(receive: @escaping (String) -> Void) async {
        guard !active else { return }
        guard Self.owner == nil else {
            message = "Finish dictation in the other field first."
            return
        }
        Self.owner = self
        active = true
        message = ""
        let current = UUID()
        token = current
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.supportsOnDeviceRecognition else {
            finish("On-device English dictation is unavailable. Type your instruction instead.")
            return
        }
        self.recognizer = recognizer
        let speechPermission = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { result in continuation.resume(returning: result) }
        }
        guard token == current else { return }
        guard speechPermission == .authorized else {
            finish("Speech recognition permission is required to dictate.")
            return
        }
        let microphone = await AVAudioApplication.requestRecordPermission()
        guard token == current else { return }
        guard microphone else { finish("Microphone access is required to dictate."); return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement)
            try session.setActive(true)
            ownsAudio = true
            let audio = AVAudioEngine()
            let source = audio.inputNode
            let format = source.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                finish("No microphone input is available.")
                return
            }
            let input = SFSpeechAudioBufferRecognitionRequest()
            input.requiresOnDeviceRecognition = true
            input.shouldReportPartialResults = true
            input.taskHint = .dictation
            request = input
            engine = audio
            // Install from a non-actor-isolated function; AVAudioEngine calls this on its render thread.
            Self.installTap(on: source, format: format, request: input)
            tapInstalled = true
            audio.prepare()
            try audio.start()
            recognition = recognizer.recognitionTask(with: input) { [weak self] result, error in
                let words = result?.bestTranscription.formattedString
                let done = result?.isFinal == true
                let failed = error != nil
                Task { @MainActor in
                    guard let self, self.token == current else { return }
                    if let words, !words.isEmpty { receive(words) }
                    if done || failed { self.finish(failed && !done ? "Dictation stopped. Check the text or type your instruction." : "") }
                }
            }
        } catch {
            finish("The microphone could not start. Check access in Settings, or type your instruction.")
        }
    }

    nonisolated private static func installTap(on source: AVAudioInputNode, format: AVAudioFormat,
                                               request: SFSpeechAudioBufferRecognitionRequest) {
        source.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
    }

    private func endInput() {
        engine?.stop()
        if tapInstalled { engine?.inputNode.removeTap(onBus: 0); tapInstalled = false }
        request?.endAudio()
        request = nil
    }

    func finishInput() {
        guard recognition != nil else { finish(); return }
        guard !finishingInput else { return }
        finishingInput = true
        endInput()
        let current = token
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, self.token == current else { return }
            self.finish()
        }
    }

    func finish(_ feedback: String = "") {
        token = UUID()
        endInput()
        recognition?.cancel()
        recognition = nil
        recognizer = nil
        engine = nil
        finishingInput = false
        if ownsAudio {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            ownsAudio = false
        }
        if Self.owner === self { Self.owner = nil }
        active = false
        message = feedback
    }
}

/// Replace only the dictated suffix on partial callbacks. A tap inside the text
/// field to edit during dictation takes ownership back from the recognizer.
struct VoiceFieldButton: View {
    @Binding var text: String
    var field = "text"
    var input: VoiceFieldInput = .text
    var recordingChanged: (Bool) -> Void = { _ in }
    @StateObject private var microphone = TripDictation()
    @Environment(\.scenePhase) private var phase

    var body: some View {
        VStack(alignment: .leading) {
            Button {
                if microphone.active { microphone.finishInput(); return }
                let initial = text.trimmingCharacters(in: .whitespacesAndNewlines)
                var previous = text
                Task {
                    await microphone.start { words in
                        guard text == previous else { microphone.finish(); return }
                        let update = input.value(initial: initial, hypothesis: words) ?? initial
                        previous = update
                        text = update
                    }
                }
            } label: {
                Image(systemName: microphone.active ? "stop.circle.fill" : "mic")
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(microphone.active ? "Finish dictation" : "Dictate " + field)
            if !microphone.message.isEmpty { Text(microphone.message).font(.caption) }
        }
        .onChange(of: microphone.active) { _, active in recordingChanged(active) }
        .onDisappear { microphone.finish(); recordingChanged(false) }
        .onChange(of: phase) { _, next in if next == .background { microphone.finish() } }
    }
}

extension View {
    func voiceInput(_ text: Binding<String>, field: String, input: VoiceFieldInput = .text) -> some View {
        HStack(alignment: .center) {
            self
            VoiceFieldButton(text: text, field: field, input: input)
        }
    }
}

struct VoiceNameSheet: View {
    let title: String
    let label: String
    let identifier: String
    let saveLabel: String
    @Binding var name: String
    let save: @MainActor () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var saving = false
    @State private var listening = false

    var body: some View {
        NavigationStack {
            Form {
                HStack {
                    TextField(label, text: $name).accessibilityIdentifier(identifier)
                    VoiceFieldButton(text: $name, field: label.lowercased()) { listening = $0 }
                }
            }
            .disabled(saving)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saveLabel) {
                        saving = true
                        Task { await save(); dismiss() }
                    }.disabled(saving || listening || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.utf16.count > 160)
                }
            }
        }
        .presentationDetents([.medium])
        .interactiveDismissDisabled(saving)
    }
}

struct VoiceTripControls: View {
    let perform: @MainActor (TripVoiceCommand) async -> String
    @State private var words = ""
    @State private var feedback = ""
    @State private var applying = false
    @State private var listening = false
    @State private var open = false

    var body: some View {
        DisclosureGroup("Trip commands", isExpanded: $open) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    TextField("Type or dictate an instruction", text: $words)
                        .textFieldStyle(.roundedBorder)
                    VoiceFieldButton(text: $words, field: "trip instruction") { listening = $0 }
                }.disabled(applying)
                if let command = TripVoiceCommand.parse(words) {
                    Text(command.review).font(.subheadline)
                    Button("Confirm") {
                        guard !applying, !listening else { return }
                        applying = true
                        Task {
                            feedback = await perform(command)
                            applying = false
                            words = ""
                        }
                    }.disabled(applying || listening)
                } else {
                    Text(words.isEmpty ? "Try “add saved Home”, “move stop two to one”, or “pause trip”." :
                            "Edit the instruction. Try “add saved Home” or “extend stay by ten minutes”.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !words.isEmpty { Button("Clear instruction") { words = ""; feedback = "" }.disabled(applying || listening) }
                if !feedback.isEmpty { Text(feedback).font(.callout) }
            }
        }
    }
}
