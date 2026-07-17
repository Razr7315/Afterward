import SwiftUI

struct CaptureView: View {
    @ObservedObject var model: CaptureModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Afterward").font(.title2.bold())
                Spacer()
                Button { Task { await model.refreshSources() } } label: { Image(systemName: "arrow.clockwise") }
                    .help("Refresh windows and displays")
                    .disabled(model.isBuffering)
            }
            Picker("Buffer", selection: $model.selectedSourceID) {
                ForEach(model.sources) { source in Text(source.title).tag(source.id) }
            }
            .disabled(model.isBuffering)

            Picker("Save previous", selection: $model.duration) {
                Text("15 seconds").tag(15)
                Text("30 seconds").tag(30)
                Text("1 minute").tag(60)
                Text("2 minutes").tag(120)
                Text("5 minutes").tag(300)
            }


            GroupBox("Audio") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Computer audio", isOn: $model.computerAudioEnabled)
                    if model.selectedSourceIsWindow {
                        Picker("Capture", selection: $model.computerAudioScope) {
                            ForEach(ComputerAudioScope.allCases) { scope in
                                Text(scope.title).tag(scope)
                            }
                        }
                        .disabled(!model.computerAudioEnabled || model.isBuffering)
                        .help(model.isBuffering ? "Stop the replay buffer to change the audio source." : "Choose whether to record all system audio or only the selected window.")
                    }
                    HStack {
                        Toggle("Microphone", isOn: $model.microphoneEnabled)
                        Spacer()
                        Button {
                            model.microphoneMuted.toggle()
                        } label: {
                            Image(systemName: model.microphoneMuted ? "mic.slash.fill" : "mic.fill")
                        }
                        .buttonStyle(.borderless)
                        .help(model.microphoneMuted ? "Unmute microphone" : "Mute microphone")
                        .disabled(!model.microphoneEnabled)
                    }
                    Picker("Input", selection: $model.selectedAudioInputID) {
                        ForEach(model.audioInputs) { input in Text(input.title).tag(input.id) }
                    }
                    .disabled(!model.microphoneEnabled || model.audioInputs.isEmpty)
                    HStack {
                        Text("Mic boost")
                        Slider(value: $model.microphoneGain, in: 1...16, step: 0.5)
                        Text("\(Int(model.microphoneGain * 100))%")
                            .monospacedDigit()
                            .frame(width: 50, alignment: .trailing)
                    }
                    .disabled(!model.microphoneEnabled)
                    HStack(spacing: 8) {
                        Image(systemName: "waveform")
                            .foregroundColor(.secondary)
                        GeometryReader { geometry in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.secondary.opacity(0.18))
                                Capsule()
                                    .fill(model.microphoneMuted ? Color.secondary : Color.green)
                                    .frame(width: geometry.size.width * CGFloat(model.microphoneLevel))
                            }
                        }
                        .frame(height: 6)
                        Text(model.microphoneMuted ? "Muted" : "Mic level")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .frame(width: 54, alignment: .trailing)
                    }
                    .opacity(model.microphoneEnabled ? 1 : 0.45)
                }
                .padding(.top, 2)
            }

            if model.selectedSourceIsWindow {
                Toggle("Hide when app is out of focus", isOn: $model.privacyWhenOutOfFocus)
                    .help("Saved video shows an Out of Focus card while another app is frontmost.")
            }

            HStack {
                Toggle("Clip hotkey", isOn: $model.hotKeyEnabled)
                Spacer()
                Picker("", selection: $model.hotKeyChoice) {
                    ForEach(HotKeyChoice.allCases) { choice in
                        Text(choice.title).tag(choice)
                    }
                }
                .labelsHidden()
                .frame(width: 90)
                .disabled(!model.hotKeyEnabled)
            }

            if model.isBuffering {
                Button { Task { await model.saveReplay() } } label: {
                    Label(model.isSaving ? "Saving…" : "Save last \(model.duration) seconds", systemImage: "arrow.counterclockwise.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.isSaving)
                Button("Stop replay buffer") { Task { await model.stopBuffering() } }
            } else {
                Button { Task { await model.startBuffering() } } label: {
                    Label("Start replay buffer", systemImage: "record.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.selectedSourceID.isEmpty)
            }

            Text(model.status).font(.caption).foregroundColor(.secondary)
            if model.lastClip != nil {
                HStack {
                    Button("Edit last clip") { model.editLastClip() }
                    Button("Show in Finder") { model.revealLastClip() }
                }
            }
            Divider()
            Button("Quit Afterward") { Task { await model.quit() } }
        }
        .padding()
        .task { await model.refreshSources() }
    }
}
