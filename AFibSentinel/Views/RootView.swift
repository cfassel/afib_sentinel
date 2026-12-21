import SwiftUI

struct RootView: View {
    @Environment(NightSession.self) private var session

    var body: some View {
        TabView {
            NightView()
                .tabItem { Label("Record", systemImage: "waveform.path.ecg") }
            HRVView()
                .tabItem { Label("HRV", systemImage: "heart.text.square") }
            NotesView()
                .tabItem { Label("Notes", systemImage: "square.and.pencil") }
            HistoryView()
                .tabItem { Label("History", systemImage: "list.bullet.rectangle") }
            SettingsView()
                .tabItem { Label("Settings", systemImage: "slider.horizontal.3") }
        }
        .fullScreenCover(isPresented: .constant(session.activeAlarm != nil)) {
            if let alarm = session.activeAlarm {
                AlarmView(alarm: alarm, awake: session.mode == .day, walk: session.walkProgress,
                          walkUnavailable: session.walkUnavailable) {
                    session.dismissAlarm(by: session.walkProgress != nil ? .escape : .tap)
                }
            }
        }
    }
}
