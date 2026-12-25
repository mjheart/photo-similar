import SwiftUI

@main
struct PhotoSimilarApp: App {
    @State private var model = AppModel()

    init() {
        // An app opened from Finder has nowhere to print, so it keeps its own log.
        let log = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/PhotoSimilar.log")
        if freopen(log.path, "a", stdout) != nil { dup2(STDOUT_FILENO, STDERR_FILENO) }
        setvbuf(stdout, nil, _IOLBF, 0)
    }

    var body: some Scene {
        // A single window: closing it quits the app.
        Window("Photo Similar", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 720, minHeight: 480)
                .task { await model.start() }
        }
        .defaultSize(width: 1100, height: 760)
    }
}
