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
            if model.lastClip != nil { Button("Show last clip in Finder") { model.revealLastClip() } }
            Divider()
            Button("Quit Afterward") { Task { await model.quit() } }
        }
        .padding()
        .task { await model.refreshSources() }
    }
}
