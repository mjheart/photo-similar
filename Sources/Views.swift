import SwiftUI

// Wide enough for a date and a file description side by side.
private let columns = [GridItem(.adaptive(minimum: 220), spacing: 8, alignment: .top)]

private func when(_ date: Date?) -> String {
    date?.formatted(date: .abbreviated, time: .shortened) ?? "no date"
}

struct ContentView: View {
    @Bindable var model: AppModel

    var body: some View {
        switch model.phase {
        case .starting:
            ProgressView("Waiting for Photos…")
        case .denied:
            ContentUnavailableView {
                Label("No Access to Photos", systemImage: "lock")
            } description: {
                Text("Allow it in System Settings > Privacy & Security > Photos, then open the app again.")
            } actions: {
                Link("Open System Settings",
                     destination: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos")!)
            }
        case .failed(let reason):
            ContentUnavailableView("Photo Similar Could Not Start", systemImage: "exclamationmark.triangle",
                                   description: Text(reason))
        case .ready:
            browser
        }
    }

    private var browser: some View {
        VStack(spacing: 0) {
            FilterBar(model: model)
            Divider()
            // Both tabs stay alive underneath, so each keeps its scroll position.
            ZStack {
                layer(LibraryView(model: model), shown: model.search == nil && model.tab == .library)
                layer(DuplicatesView(model: model), shown: model.search == nil && model.tab == .duplicates)
                if model.search != nil { SearchView(model: model) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            StatusBar(model: model)
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button("Back", systemImage: "chevron.left") { model.search = nil }
                    .disabled(model.search == nil)
                    .keyboardShortcut("[")
            }
            ToolbarItem(placement: .principal) {
                Picker("View", selection: $model.tab) {
                    Text("Library").tag(Tab.library)
                    Text("Duplicates").tag(Tab.duplicates)
                }
                .pickerStyle(.segmented)
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Rescan Library", systemImage: "arrow.clockwise") { Task { await model.rescan() } }
                    .disabled(!model.canRescan)
                    .keyboardShortcut("r")
                    .help("Rescan library")
            }
        }
        .sheet(item: $model.comparison) { _ in CompareView(model: model) }
    }

    private func layer(_ view: some View, shown: Bool) -> some View {
        view.opacity(shown ? 1 : 0)
            .allowsHitTesting(shown)
            .disabled(!shown)
            .accessibilityHidden(!shown)
    }
}

private struct FilterBar: View {
    @Bindable var model: AppModel

    var body: some View {
        HStack(spacing: 16) {
            if model.search == nil {
                Toggle("Show from", isOn: Binding(
                    get: { model.from != nil },
                    set: { model.from = $0 ? Date() : nil }))
                DatePicker("Show from", selection: Binding(
                    get: { model.from ?? Date() },
                    set: { model.from = $0 }), displayedComponents: .date)
                    .labelsHidden()
                    .fixedSize()
                    .disabled(model.from == nil)
            }
            if model.search != nil || model.tab == .duplicates {
                Slider(value: $model.threshold, in: 0...1.4) {
                    Text("Match threshold")
                } onEditingChanged: { editing in
                    if !editing { model.loadDuplicates() }
                }
                .frame(maxWidth: 320)
                Text(model.threshold, format: .number.precision(.fractionLength(2)))
                    .monospacedDigit()
            }
            if model.search != nil {
                Picker("Taken within", selection: $model.minutes) {
                    Text("any time").tag(Int?.none)
                    Text("1 minute").tag(Int?.some(1))
                    Text("10 minutes").tag(Int?.some(10))
                    Text("1 hour").tag(Int?.some(60))
                    Text("1 day").tag(Int?.some(1440))
                }
                .fixedSize()
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .frame(height: 40)
    }
}

private struct StatusBar: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 16) {
            Text(model.notice).fontWeight(.semibold).lineLimit(2)
            Spacer(minLength: 0)
            let status = model.indexing
            if !status.finished { ProgressView().controlSize(.small) }
            Text("\(status.indexed) of \(status.total) indexed" + (status.failed > 0 ? ", \(status.failed) failed" : ""))
                .foregroundStyle(.secondary)
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }
}

private struct LibraryView: View {
    let model: AppModel

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(model.listed) { photo in
                    Card(model: model, photo: photo, caption: when(photo.taken)) { model.find(photo) }
                }
            }
            .padding(16)
        }
    }
}

private struct DuplicatesView: View {
    let model: AppModel

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if let days = model.days {
                    Text(summary(days)).font(.title3.bold())
                    ForEach(days) { day in
                        Text(day.date.formatted(date: .complete, time: .omitted)).font(.title2.bold())
                        ForEach(day.groups) { group in
                            GroupView(model: model, photos: group.photos)
                            Divider()
                        }
                    }
                } else {
                    ProgressView("Searching…")
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func summary(_ days: [Day]) -> String {
        let count = days.reduce(0) { $0 + $1.groups.count }
        return (count > 0 ? "\(count) groups on \(days.count) days" : "No groups of similar photos at this threshold")
            + (model.partial ? " (still indexing; more may appear)" : "")
    }
}

private struct GroupView: View {
    let model: AppModel
    let photos: [Photo]

    var body: some View {
        let selected = photos.filter { !model.skipped.contains($0.id) }
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 16) {
                Text("\(photos.count) similar photos").bold()
                Button("Delete all \(selected.count)", role: .destructive) { Task { await model.delete(selected) } }
                    .disabled(model.deleting || selected.isEmpty)
            }
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(Array(photos.enumerated()), id: \.element.id) { index, photo in
                    let inside = !model.skipped.contains(photo.id)
                    VStack(spacing: 4) {
                        Card(model: model, photo: photo, caption: when(photo.taken)) {
                            model.comparison = Comparison(left: photos[index == 0 ? 1 : 0], right: photo)
                        }
                        Actions(
                            inside: Binding(get: { inside }, set: { model.setMember(photo.id, $0) }),
                            canKeep: !model.deleting && inside && selected.count > 1
                        ) {
                            Task { await model.delete(selected.filter { $0.id != photo.id }, keeping: photo) }
                        }
                    }
                }
            }
        }
    }
}

private struct SearchView: View {
    let model: AppModel

    var body: some View {
        if let search = model.search {
            let threshold = model.threshold
            let group = search.group(threshold: threshold)
            let outside = search.matches.filter { !search.contains($0.id, distance: $0.distance, threshold: threshold) }
            let inside = search.matches.filter { search.contains($0.id, distance: $0.distance, threshold: threshold) }
            let seedInside = search.contains(search.seed.id, distance: nil, threshold: threshold)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 16) {
                        Text(summary(search, count: group.count)).font(.title3.bold())
                        Button("Delete all \(group.count)", role: .destructive) { Task { await model.delete(group) } }
                            .disabled(model.deleting || !search.searched || group.isEmpty)
                    }
                    LazyVGrid(columns: columns, spacing: 8) {
                        if seedInside { reference(search, group: group, inside: true) }
                        ForEach(inside) { tile($0, search: search, group: group, inside: true) }
                    }
                    if search.searched {
                        Text("\(outside.count + (seedInside ? 0 : 1)) not in group").font(.title3.bold())
                    }
                    LazyVGrid(columns: columns, spacing: 8) {
                        if !seedInside { reference(search, group: group, inside: false) }
                        ForEach(outside) { tile($0, search: search, group: group, inside: false) }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(search.seed.id)
        }
    }

    private func summary(_ search: Search, count: Int) -> String {
        if let failure = search.failure { return failure }
        if !search.searched { return "Searching…" }
        let capped = search.matches.count == Search.limit
            && search.matches.allSatisfy { search.contains($0.id, distance: $0.distance, threshold: model.threshold) }
        return "\(count) in group" + (capped ? " (only the closest \(Search.limit) matches are listed)" : "")
    }

    private func reference(_ search: Search, group: [Photo], inside: Bool) -> some View {
        VStack(spacing: 4) {
            Card(model: model, photo: search.seed, caption: "Reference · \(when(search.seed.taken))", isReference: true)
            actions(search.seed, search: search, group: group, inside: inside)
        }
    }

    private func tile(_ match: Match, search: Search, group: [Photo], inside: Bool) -> some View {
        VStack(spacing: 4) {
            Card(model: model, photo: match.photo,
                 caption: "\(String(format: "%.2f", match.distance)) · \(when(match.photo.taken))") {
                model.comparison = Comparison(left: search.seed, right: match.photo)
            }
            actions(match.photo, search: search, group: group, inside: inside)
        }
    }

    private func actions(_ photo: Photo, search: Search, group: [Photo], inside: Bool) -> some View {
        Actions(
            inside: Binding(get: { inside }, set: { model.setMember(photo.id, $0) }),
            canKeep: !model.deleting && search.searched && inside && group.count > 1
        ) {
            Task { await model.delete(group.filter { $0.id != photo.id }, keeping: photo) }
        }
    }
}

/// Adds a photo to its group or takes it out, or keeps it as the group's only survivor.
private struct Actions: View {
    @Binding var inside: Bool
    let canKeep: Bool
    let keep: () -> Void

    var body: some View {
        HStack {
            Toggle("In group", isOn: $inside)
            Spacer(minLength: 4)
            Button("Keep only this", action: keep).disabled(!canKeep)
        }
        .controlSize(.small)
    }
}

/// Such as "HEIC 4.5 MB".
private func describe(_ file: PhotoFile?) -> String {
    [file?.format, file?.bytes.map { $0.formatted(.byteCount(style: .file)) }]
        .compactMap { $0 }
        .joined(separator: " ")
}

private func dimensions(_ file: PhotoFile?) -> String {
    file.map { "\($0.width) × \($0.height)" } ?? ""
}

private struct Card: View {
    let model: AppModel
    let photo: Photo
    let caption: String
    var isReference = false
    var action: (() -> Void)?

    @State private var file: PhotoFile?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            let picture = Picture(model: model, photo: photo, maxSide: 512,
                                  border: isReference ? (.accentColor, 4) : nil)
                .aspectRatio(1, contentMode: .fit)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            if let action {
                Button(action: action) { picture.contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .accessibilityLabel(caption)
            } else {
                picture
            }
            HStack(spacing: 4) {
                Text(caption)
                    .fontWeight(isReference ? .bold : .regular)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                Text(describe(file))
                    .layoutPriority(1)
                    .help(dimensions(file))
            }
            .font(.caption)
            .foregroundStyle(isReference ? .primary : .secondary)
            .lineLimit(1)
        }
        .task(id: photo.modified) { file = await model.file(photo) }
    }
}

/// A photo letterboxed into the space given, with a heart on the corner of a favorite.
private struct Picture: View {
    let model: AppModel
    let photo: Photo
    let maxSide: Int
    var border: (color: Color, width: CGFloat)?
    /// Shrinks the heart to suit a thumbnail.
    var compact = false

    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            Color.clear
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .overlay(alignment: .topTrailing) {
                        if photo.favorite {
                            Image(systemName: "heart.fill")
                                .foregroundStyle(.red)
                                .font(compact ? .system(size: 9) : .title3)
                                .shadow(radius: 2)
                                .padding(compact ? 3 : 6)
                                .accessibilityLabel("Favorite")
                        }
                    }
                    .overlay { if let border { Rectangle().strokeBorder(border.color, lineWidth: border.width) } }
            } else if failed {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: photo.id) {
            let loaded = await model.images?.image(photo.id, maxSide: maxSide)
            guard !Task.isCancelled else { return }
            image = loaded
            failed = loaded == nil
        }
    }
}

/// The outline that marks the reference photo while comparing, in the search results' color.
private let referenceBorder: (color: Color, width: CGFloat) = (.accentColor, 3)

private struct CompareView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var files: [String: PhotoFile] = [:]
    /// Why the last deletion from here did not happen.
    @State private var failure = ""

    var body: some View {
        if let comparison = model.comparison {
            content(comparison, members: model.members(around: comparison.left))
        }
    }

    private func content(_ comparison: Comparison, members: [Member]) -> some View {
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
        let left = members.first { $0.id == comparison.left.id }
        let right = members.first { $0.id == comparison.right.id }
        return VStack(spacing: 12) {
            HStack(spacing: 12) {
                side(left?.photo ?? comparison.left, members: members,
                     caption: (model.search != nil ? "Reference · " : "") + when(comparison.left.taken),
                     border: referenceBorder)
                side(right?.photo ?? comparison.right, members: members,
                     caption: (right?.distance.map { "Distance \(String(format: "%.2f", $0)) · " } ?? "")
                        + when(comparison.right.taken))
            }
            if !members.isEmpty {
                Gallery(model: model, members: members, referenceID: comparison.left.id,
                        selectedID: comparison.right.id) { model.comparison?.right = $0 }
            }
            HStack {
                Button("Find Photos Similar to Right") {
                    dismiss()
                    model.find(comparison.right)
                }
                if right?.inside == false {
                    Button("Add Right Photo to Group") { model.setMember(comparison.right.id, true) }
                }
                Text(failure).font(.callout.bold()).lineLimit(2)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: screen.width * 0.75, height: screen.height * 0.75)
        .task(id: comparison.right.id) {
            for photo in [comparison.left, comparison.right] { files[photo.id] = await model.file(photo) }
        }
    }

    private func side(_ photo: Photo, members: [Member], caption: String,
                      border: (color: Color, width: CGFloat)? = nil) -> some View {
        let group = members.filter(\.inside).map(\.photo)
        let inside = group.contains { $0.id == photo.id }
        return VStack(spacing: 4) {
            Picture(model: model, photo: photo, maxSide: 2048, border: border)
                .id(photo.id)
            Text(caption).font(.caption)
            // The metadata stays centered under the photo, whatever the button's width.
            ZStack {
                Text("\(dimensions(files[photo.id]))  \(describe(files[photo.id]))").font(.caption.bold())
                Button("Keep only this") {
                    Task {
                        if await model.delete(group.filter { $0.id != photo.id }, keeping: photo) {
                            dismiss()
                        } else {
                            failure = model.notice
                        }
                    }
                }
                .controlSize(.small)
                .disabled(model.deleting || !inside || group.count < 2)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }
}

/// A strip of thumbnails like Finder's Gallery view: choosing one shows it on the right.
/// Photos outside the group are faded. The arrow keys step through the strip.
private struct Gallery: View {
    let model: AppModel
    let members: [Member]
    let referenceID: String
    let selectedID: String
    let select: (Photo) -> Void

    var body: some View {
        ScrollViewReader { scroller in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                    ForEach(members) { member in
                        thumbnail(member).id(member.id)
                    }
                }
                .padding(.bottom, 4)
            }
            .frame(height: 80)
            .onAppear { scroller.scrollTo(selectedID) }
            .onChange(of: selectedID) { scroller.scrollTo(selectedID) }
        }
        .background {
            Group {
                // A shortcut may keep the closure it was first given, so these read the model.
                Button("Previous Photo") { model.stepComparison(-1) }.keyboardShortcut(.leftArrow, modifiers: [])
                Button("Next Photo") { model.stepComparison(1) }.keyboardShortcut(.rightArrow, modifiers: [])
            }
            .opacity(0)
            .accessibilityHidden(true)
        }
    }

    private func thumbnail(_ member: Member) -> some View {
        let isReference = member.id == referenceID
        return Button {
            if !isReference { select(member.photo) }
        } label: {
            Picture(model: model, photo: member.photo, maxSide: 512, border: isReference ? referenceBorder : nil,
                    compact: true)
                .frame(width: 64, height: 64)
                .opacity(member.inside ? 1 : 0.35)
                .padding(4)
                .background(member.id == selectedID ? Color.primary.opacity(0.18) : .clear,
                            in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel((isReference ? "Reference, " : "") + when(member.photo.taken)
            + (member.inside ? "" : ", not in group"))
        .accessibilityAddTraits(member.id == selectedID ? .isSelected : [])
    }
}
