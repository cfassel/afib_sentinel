import SwiftUI
import SentinelCore

/// Notes go into tonight's recording: one-tap quick notes, your own text, and an adjustable time
/// ("ate 30 minutes ago").
struct NotesView: View {
    @Environment(NightSession.self) private var session
    @Environment(SettingsStore.self) private var settings
    /// nil means "now" (the moment the note is saved).
    @State private var when: Date?
    @State private var text = ""
    @State private var saved: String?
    @FocusState private var typing: Bool

    private static let offsets = [5, 15, 30, 60, 120]

    var body: some View {
        NavigationStack {
            List {
                if !session.isRecording {
                    Section {
                        Label("Notes are saved with the current recording. Start one on the Record tab first.",
                              systemImage: "moon.zzz")
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            chip("Now", selected: when == nil) { when = nil }
                            ForEach(Self.offsets, id: \.self) { m in
                                chip(offsetLabel(m), selected: isOffset(m)) { when = Date().addingTimeInterval(-Double(m) * 60) }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .disabled(!session.isRecording)
                    DatePicker("Time", selection: Binding(get: { when ?? Date() }, set: { when = $0 }),
                               in: Date().addingTimeInterval(-24 * 3600)...Date(),
                               displayedComponents: [.date, .hourAndMinute])
                        .disabled(!session.isRecording)
                } header: {
                    Text("When")
                } footer: {
                    Text(whenDescription)
                }

                Section {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 8)], spacing: 8) {
                        ForEach(settings.app.quickNotes, id: \.self) { n in
                            Button { save(n, kind: "quick") } label: {
                                Text(n).frame(maxWidth: .infinity).lineLimit(1).minimumScaleFactor(0.8)
                            }
                            .buttonStyle(.bordered)
                            .tint(.gray)
                        }
                    }
                    .padding(.vertical, 4)
                    .disabled(!session.isRecording)
                    NavigationLink("Edit quick notes") { QuickNotesEditor() }
                } header: {
                    Text("Quick notes")
                }

                Section {
                    TextField("What happened?", text: $text, axis: .vertical)
                        .lineLimit(1...4)
                        .focused($typing)
                        .disabled(!session.isRecording)
                    Button("Save note") {
                        save(text.trimmingCharacters(in: .whitespacesAndNewlines), kind: "text")
                        text = ""
                        typing = false
                    }
                    .disabled(!session.isRecording || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } header: {
                    Text("Your own note")
                }

                if !session.notes.isEmpty {
                    Section("Notes in this recording") {
                        ForEach(session.notes, id: \.self) { n in
                            HStack(alignment: .firstTextBaseline) {
                                Text(Date(timeIntervalSince1970: n.t).formatted(date: .omitted, time: .shortened))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                Text(n.detail)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Notes")
            .overlay(alignment: .bottom) {
                if let saved {
                    Text(saved)
                        .font(.callout)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(Capsule().fill(Color(white: 0.2)))
                        .padding(.bottom, 12)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.default, value: saved)
        }
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.bordered)
            .tint(selected ? .accentColor : .gray)
            .fontWeight(selected ? .semibold : .regular)
    }

    private func offsetLabel(_ minutes: Int) -> String {
        minutes < 60 ? "\(minutes)\u{00A0}min ago" : "\(minutes / 60)\u{00A0}h ago"
    }

    /// The chip stays highlighted only while the picked time still matches it (to the minute).
    private func isOffset(_ minutes: Int) -> Bool {
        guard let when else { return false }
        return abs(Date().timeIntervalSince(when) - Double(minutes) * 60) < 60
    }

    private var whenDescription: String {
        guard let when else { return "The note gets the time you save it." }
        let ago = Int((Date().timeIntervalSince(when) / 60).rounded())
        let time = when.formatted(date: .omitted, time: .shortened)
        return ago < 1 ? "At \(time)." : "At \(time), \(Format.duration(Double(ago) * 60)) ago."
    }

    private func save(_ note: String, kind: String) {
        guard !note.isEmpty, session.isRecording else { return }
        let time = when ?? Date()
        session.addNote(note, kind: kind, at: time)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        saved = "Saved “\(note)” at \(time.formatted(date: .omitted, time: .shortened))"
        when = nil
        Task {
            try? await Task.sleep(for: .seconds(2))
            if saved?.contains(note) == true { saved = nil }
        }
    }
}

/// Add, remove and reorder the quick-note buttons.
private struct QuickNotesEditor: View {
    @Environment(SettingsStore.self) private var settings
    @State private var newNote = ""

    var body: some View {
        @Bindable var settings = settings
        List {
            Section {
                ForEach(settings.app.quickNotes, id: \.self) { Text($0) }
                    .onDelete { settings.app.quickNotes.remove(atOffsets: $0) }
                    .onMove { settings.app.quickNotes.move(fromOffsets: $0, toOffset: $1) }
            } footer: {
                Text("Swipe to delete. Drag to reorder.")
            }
            Section {
                HStack {
                    TextField("New quick note", text: $newNote)
                        .onSubmit(add)
                    Button("Add", action: add)
                        .disabled(newNote.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .navigationTitle("Quick notes")
        .toolbar { EditButton() }
    }

    private func add() {
        let n = newNote.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, !settings.app.quickNotes.contains(n) else { return }
        settings.app.quickNotes.append(n)
        newNote = ""
    }
}
