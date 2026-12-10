import SwiftData
import SwiftUI
import UIKit

/// The home screen: entries grouped by month, newest first — or Recently Deleted.
struct EntriesView: View {
    @Environment(\.modelContext) private var context
    @Environment(AppRouter.self) private var router
    @Query(filter: #Predicate<Entry> { $0.deletedAt == nil }, sort: \Entry.createdAt, order: .reverse)
    private var entries: [Entry]
    /// Oldest deletion first: fewest days left at the top.
    @Query(filter: #Predicate<Entry> { $0.deletedAt != nil }, sort: \Entry.deletedAt)
    private var trashed: [Entry]

    @State private var searchText = ""
    @State private var searchActive = false
    /// The field, which outlasts `searchActive`: the card starts down as it starts to shrink.
    @State private var searchBarShown = false
    /// Changes as search closes, for a new search button: the bar was hidden as the old one was
    /// pressed, so it would come back big and shrink.
    @State private var searchButtonID = 0
    /// What the list leaves above it for the field.
    @State private var searchRoom: CGFloat = 0
    @FocusState private var isSearching: Bool
    @State private var filter = JournalFilter.all
    @State private var newEntryCount = 0
    /// Where the bar's search button is, for the field to grow out of.
    @State private var searchButtonFrame: CGRect = .zero
    @State private var labelTops = LabelTops()
    /// The entries picked while selecting (started by holding a row); nil when not
    /// selecting.
    @State private var selection: Set<PersistentIdentifier>?
    @State private var confirmingDelete = false
    @State private var shareFailed = false
    @AppStorage(JournalName.storageKey) private var journalName = JournalName.default
    /// The row swiped open to show its buttons, if any.
    @State private var swipedOpen: PersistentIdentifier?

    private static let topID = "top"
    /// How far in from the screen's edges row separators and month labels start and end. Rows' text
    /// and swipe buttons end there too.
    nonisolated static let contentInset = Spacing.content
    /// Above and below each row's content, as the list would give it, but inside the row so that its
    /// highlight reaches from separator to separator. The sides too: it spans the screen.
    static let rowInset: CGFloat = 15

    var body: some View {
        @Bindable var router = router

        NavigationStack(path: $router.journalPath) {
            ScrollViewReader { proxy in
                content
                    // While searching the card is full screen, with the field over its top.
                    .padding(.top, searchRoom)
                    .onChange(of: searchActive) { _, active in
                        if active {
                            withAnimation { proxy.scrollTo(Self.topID, anchor: .top) }
                        }
                    }
            }
            .pageTitle(filter == .all ? nil : "Recently Deleted", isFullScreen: searchActive)
            .toolbar { toolbarContent }
            .navigationDestination(for: Entry.self) { entry in
                EntryEditorView(entry: entry)
            }
            .overlay {
                if searchBarShown {
                    ExpandingSearchBar(
                        text: $searchText,
                        isFocused: $isSearching,
                        prompt: "Search entries",
                        buttonFrame: searchButtonFrame,
                        onClosing: closingSearch,
                        onClose: closeSearch
                    )
                    .padding(.horizontal, Spacing.m)
                    .belowNotch()
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
                }
            }
            .overlay(alignment: .bottomTrailing) {
                ZStack {
                    if filter == .all && !searchActive && selection == nil {
                        NewEntryButton(action: newEntry)
                            .padding(.trailing, Spacing.l)
                            .padding(.bottom, Spacing.l)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .animation(.snappy, value: searchActive)
                .animation(.snappy, value: selection == nil)
            }
            .alert(deleteTitle, isPresented: $confirmingDelete) {
                Button("Cancel", role: .cancel) {}
                Button("Delete", role: .destructive, action: deleteSelection)
            } message: {
                Text(deleteMessage)
            }
            .alert("Couldn't export these entries", isPresented: $shareFailed) {
                Button("OK", role: .cancel) {}
            }
        }
        // Hidden from the stack rather than the editor, so it's back as soon as the editor starts
        // closing (a pushed view's own setting only lifts once its pop animation ends). While
        // selecting, the selection's actions take its place.
        .toolbar(router.journalPath.isEmpty && selection == nil ? .visible : .hidden, for: .tabBar)
        .onChange(of: filter) { selection = nil }
        .sensoryFeedback(.impact(weight: .light), trigger: newEntryCount)
        .onChange(of: router.journalPath) { _, path in
            if path.isEmpty {
                Entry.deleteBlankEntries(in: context, keeping: router.openEntries)
                try? context.save()
                WidgetSync.update(in: context)
            }
        }
        .onChange(of: router.pendingNewEntry, initial: true) { _, pending in
            guard pending else { return }
            router.pendingNewEntry = false
            router.journalPath.removeAll()
            filter = .all
            selection = nil
            newEntry()
        }
    }

    // MARK: - Content

    /// These stay while searching, when the bar is hidden: taken out, they'd fly off on their own.
    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if selection != nil {
            selectionToolbar
        } else {
            pageToolbar
        }
    }

    @ToolbarContentBuilder
    private var pageToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            InsightsButton()
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button("Search", systemImage: "magnifyingglass", action: openSearch)
                .onSandBar()
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { searchButtonFrame = $0 }
                .id(searchButtonID)
        }
        ToolbarItem(placement: .topBarTrailing) {
            filterMenu
                .onSandBar()
        }
        ToolbarItem(placement: .topBarTrailing) {
            SettingsButton()
        }
    }

    /// Select All and Done (a checkmark) in the bar; below, in the tab bar's place, what can be done with the
    /// selected entries: Share and Delete, or in Recently Deleted, Restore and Delete.
    @ToolbarContentBuilder
    private var selectionToolbar: some ToolbarContent {
        let allSelected = !selectable.isEmpty && selectedEntries.count == selectable.count
        ToolbarItem(placement: .topBarLeading) {
            Button(allSelected ? "Deselect All" : "Select All") {
                withAnimation(.snappy) {
                    selection = allSelected ? [] : Set(selectable.map(\.persistentModelID))
                }
            }
            .onSandBar()
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button("Done", systemImage: "checkmark") {
                withAnimation(.snappy) { selection = nil }
            }
            .onSandBar()
        }

        ToolbarItem(placement: .bottomBar) {
            if filter == .all {
                Button("Share", systemImage: "square.and.arrow.up", action: shareSelection)
                .disabled(selectedEntries.isEmpty)
            } else {
                Button("Restore", systemImage: "arrow.uturn.backward", action: restoreSelection)
                    .disabled(selectedEntries.isEmpty)
            }
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            Text(selectionCount)
                .font(Typography.action)
                .foregroundStyle(Theme.primaryText)
                // Changes at once, not with the rows' animation.
                .transaction { $0.animation = nil }
        }
        .sharedBackgroundVisibility(.hidden)
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            Button("Delete", systemImage: "trash", role: .destructive) {
                confirmingDelete = true
            }
            .tint(Theme.destructive)
            .disabled(selectedEntries.isEmpty)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch filter {
        case .all:
            timeline
        case .recentlyDeleted:
            TrashList(entries: trashed.filter { $0.matches(searchText) }, selection: $selection, canSelect: !searchActive) {
                topMarker
            }
        }
    }

    private var timeline: some View {
        List {
            topMarker

            // Section labels are ordinary rows; the one for the section at the top is drawn again,
            // pinned, over the list (`PinnedSectionLabel`). A list's own pinned headers faded out, under
            // the rows, as the next one came up.
            ForEach(labelledSections, id: \.id) { section in
                Section {
                    SectionLabel(section.title, isFirst: section.id == labelledSections.first?.id) { top in
                        labelTops.report(top, for: section.id)
                    }
                    ForEach(section.entries) { entry in
                        row(for: entry, dateStyle: section.dateStyle)
                    }
                }
            }
        }
        .pinnedSectionLabels(labelledSections.map { ($0.id, $0.title) }, tops: labelTops)
        .selectionBarFade(selection != nil)
        .onScrollPhaseChange { _, phase in
            if phase == .interacting { swipedOpen = nil }
        }
        .overlay {
            Group {
            // Search works on an empty journal too, and says it found nothing.
            if entries.isEmpty && searchText.trimmingCharacters(in: .whitespaces).isEmpty {
                EmptyState(title: "A brand new journal", systemImage: "book", message: "Write a few lines about today.")
            } else if sections.isEmpty {
                // The system's own, as Mail and Notes show it: centered in the card (as the list's
                // first row it sat at the top). The system's layout and wording, its line under the title as small as the app's
                // other notes.
                ContentUnavailableView {
                    Label {
                        // At most two lines: a long search is cut short with "…".
                        Text("No Results for “\(searchText)”")
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, Spacing.content)
                    } icon: {
                        Image(systemName: "magnifyingglass")
                    }
                } description: {
                    Text("Check the spelling or try a new search.")
                        .font(Typography.note)
                }
                    .allowsHitTesting(false)
            }
            }
            // The card runs under the keyboard: centered in what shows of it, between the search
            // field and the keyboard.
            .centeredAboveKeyboard()
        }
    }

    /// "On this day" (when it shows), then each month, newest first.
    private var labelledSections: [LabelledSection] {
        var result: [LabelledSection] = []
        if searchText.isEmpty && !onThisDay.isEmpty {
            result.append(LabelledSection(id: .distantFuture, title: "On this day", entries: onThisDay, dateStyle: .dayAndYear))
        }
        for section in sections {
            result.append(LabelledSection(id: section.month, title: section.title, entries: section.entries, dateStyle: .day))
        }
        return result
    }

    /// The top of the list, for scrolling back to when search opens.
    private var topMarker: some View {
        Color.clear
            .frame(height: 0)
            .id(Self.topID)
            .background(NoTapToTop())
        .listRowInsets(EdgeInsets(top: 0, leading: Spacing.m, bottom: 0, trailing: Spacing.m))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func openSearch() {
        // Not in an animation: the field takes the button's place as it is, and animates from there.
        searchBarShown = true
        searchActive = true
        // On the next turn, with the card (`PageTitle.move(up:)`): started here, it isn't animated.
        DispatchQueue.main.async {
            withAnimation(.snappy) { searchRoom = ExpandingSearchBar.room }
        }
    }

    /// The field has started to shrink, so everything else starts back.
    private func closingSearch() {
        searchButtonID += 1
        searchActive = false
        withAnimation(.smooth(duration: 0.25)) { searchRoom = 0 }
    }

    private func closeSearch() {
        searchText = ""
        isSearching = false
        searchActive = false
        searchRoom = 0
        // Fading into the button, which it only nearly matches.
        withAnimation(.easeOut(duration: 0.15)) { searchBarShown = false }
    }

    private func row(for entry: Entry, dateStyle: EntryRow.DateStyle = .day) -> some View {
        SelectableEntryRow(
            row: EntryRow(entry: entry, dateStyle: dateStyle),
            kind: .journal,
            selection: $selection,
            swipedOpen: $swipedOpen,
            canSelect: !searchActive
        ) {
            router.journalPath.append(entry)
        }
    }

    private var filterMenu: some View {
        Menu {
            Picker("Show", selection: $filter.animation()) {
                ForEach(JournalFilter.allCases, id: \.self) { option in
                    Label(option.label, systemImage: option.symbol).tag(option)
                }
            }
        } label: {
            Label("Filter", systemImage: filter == .all
                  ? "line.3.horizontal.decrease"
                  : "line.3.horizontal.decrease.circle.fill")
        }
    }

    // MARK: - Selection

    /// The entries the page shows, to select from.
    private var selectable: [Entry] { filter == .all ? entries : trashed }

    private var selectedEntries: [Entry] {
        guard let selection else { return [] }
        return selectable.filter { selection.contains($0.persistentModelID) }
    }

    private var selectionCount: String {
        switch selectedEntries.count {
        case 0: "Select Entries"
        case 1: "1 Entry"
        case let count: "\(count) Entries"
        }
    }

    private var deleteTitle: String {
        selectedEntries.count == 1 ? "Delete this entry?" : "Delete \(selectedEntries.count) entries?"
    }

    private var deleteMessage: String {
        let subject = selectedEntries.count == 1 ? "It" : "They"
        return filter == .all
            ? "\(subject) will stay in Recently Deleted for \(Entry.trashRetentionDays) days."
            : "\(subject) will be deleted permanently. This can't be undone."
    }

    /// The selection as a PDF, made as Settings exports the whole journal: its name and the
    /// selection's dates on the title page, then the entries, oldest first.
    private func shareSelection() {
        let entries = selectedEntries
        let name = JournalName.display(journalName)
        Task {
            do {
                let url = try JournalExport.write(.pdf, entries: entries, journalName: name)
                await ShareSheet.present(url)
            } catch {
                shareFailed = true
            }
        }
    }

    // Saved in the animation too: that's what takes the rows out of the list.

    /// To Recently Deleted from the journal; for good from Recently Deleted.
    private func deleteSelection() {
        let entries = selectedEntries
        withAnimation {
            for entry in entries {
                if filter == .all { entry.moveToTrash() } else { context.delete(entry) }
            }
            try? context.save()
            selection = nil
        }
        WidgetSync.update(in: context)
    }

    private func restoreSelection() {
        let entries = selectedEntries
        withAnimation {
            for entry in entries { entry.restore() }
            try? context.save()
            selection = nil
        }
        WidgetSync.update(in: context)
    }

    // MARK: - Data

    private var sections: [EntryMonth] {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        return EntryMonth.grouping(query.isEmpty ? entries : entries.filter { $0.matches(query) })
    }

    private var onThisDay: [Entry] {
        let calendar = Calendar.current
        let today = calendar.dateComponents([.month, .day, .year], from: .now)
        return entries.filter { entry in
            let date = calendar.dateComponents([.month, .day, .year], from: entry.createdAt)
            return date.month == today.month && date.day == today.day && date.year != today.year
        }
    }

    private func newEntry() {
        closeSearch()
        let entry = Entry.create(in: context)
        newEntryCount += 1
        router.journalPath.append(entry)
    }
}

/// An entry's row in a journal-style list: a plain button rather than a NavigationLink, so it carries
/// no disclosure chevron, swiping open to Share and Delete, with the same in its context menu.
struct JournalEntryRow: View {
    let entry: Entry
    var dateStyle: EntryRow.DateStyle = .day
    @Binding var swipedOpen: PersistentIdentifier?
    let open: () -> Void

    @Environment(\.modelContext) private var context
    @State private var taps = 0
    @State private var confirmingDelete = false
    /// When a row last started opening its entry: a tap on another row in the moment before the
    /// entry opens is ignored, or both would open, one over the other.
    private static var openingSince = Date.distantPast

    var body: some View {
        Button {
            // A tap while a row is swiped open just closes it.
            if swipedOpen != nil {
                swipedOpen = nil
            } else if Date.now.timeIntervalSince(Self.openingSince) > 0.5 {
                // The press shows first, then the entry opens.
                taps += 1
                Self.openingSince = .now
                Task {
                    try? await Task.sleep(for: SwipeRowButtonStyle.tapDuration)
                    open()
                }
            }
        } label: {
            EntryRow(entry: entry, dateStyle: dateStyle)
                .entryRowPadding()
        }
        .buttonStyle(SwipeRowButtonStyle())
        .environment(\.rowTaps, taps)
        .rowSwipeActions(
            id: entry.persistentModelID,
            openRow: $swipedOpen,
            trailingInset: EntriesView.contentInset,
            actions: [
                RowSwipeAction(title: "Share", symbol: "square.and.arrow.up", tint: Theme.accent, removesRow: false) {
                    Task { await JournalExport.sharePDF(of: entry) }
                },
                // Leaves the row in place while it asks.
                RowSwipeAction(title: "Delete", symbol: "trash", tint: Theme.destructive, removesRow: false) {
                    confirmingDelete = true
                },
            ]
        )
        .entryListRow()
        // A list's context menu covers the whole row, so none while its buttons are showing.
        .contextMenu {
            if swipedOpen != entry.persistentModelID {
                // A PDF of the entry, as from the editor (a `ShareLink` needs its file before the
                // menu opens).
                Button("Share", systemImage: "square.and.arrow.up") {
                    Task { await JournalExport.sharePDF(of: entry) }
                }
                Button("Delete", systemImage: "trash", role: .destructive) {
                    confirmingDelete = true
                }
            }
        }
        .deleteEntryAlert(isPresented: $confirmingDelete, action: moveToTrash)
    }

    /// Saved in the animation too: that's what takes the row out of the list.
    private func moveToTrash() {
        withAnimation {
            entry.moveToTrash()
            try? context.save()
        }
    }
}

/// An entry's row on the journal page (the journal and Recently Deleted). A tap opens the entry or,
/// while selecting, picks it. Swiping it left opens its buttons: Share and Delete, or in Recently
/// Deleted, Restore and Delete. Holding it starts selecting, with it picked: the selection's bar then
/// acts on all of them.
private struct SelectableEntryRow: View {
    enum Kind {
        /// The journal's own entries.
        case journal
        /// Recently Deleted's: restored, or deleted for good.
        case trash
    }

    let row: EntryRow
    let kind: Kind
    @Binding var selection: Set<PersistentIdentifier>?
    /// The row swiped open to show its buttons, if any.
    @Binding var swipedOpen: PersistentIdentifier?
    /// Off while searching, when the search field covers the selection's bar.
    let canSelect: Bool
    let open: () -> Void

    @Environment(\.modelContext) private var context
    @State private var taps = 0
    @State private var starts = 0
    @State private var confirmingDelete = false

    private var entry: Entry { row.entry }
    private var id: PersistentIdentifier { entry.persistentModelID }
    private var isSelected: Bool { selection?.contains(id) == true }

    var body: some View {
        Button {
            // The release that ends a hold isn't a tap.
            if RowHold.endsTap { return }
            if swipedOpen != nil {
                // A tap while a row is swiped open just closes it.
                swipedOpen = nil
            } else if selection != nil {
                taps += 1
                withAnimation(.snappy) { toggle() }
            } else if Date.now.timeIntervalSince(RowOpening.since) > 0.5 {
                // The press shows first, then the entry opens. A tap on another row in the moment
                // before it opens is ignored, or both would open, one over the other.
                taps += 1
                RowOpening.since = .now
                Task {
                    try? await Task.sleep(for: SwipeRowButtonStyle.tapDuration)
                    open()
                }
            }
        } label: {
            // The row keeps its width and slides right, off the edge, making room for the mark.
            row
                .entryRowPadding()
                .offset(x: selection == nil ? 0 : SelectionMark.room)
                .overlay(alignment: .leading) {
                    if selection != nil {
                        SelectionMark(isSelected: isSelected)
                            .padding(.leading, EntriesView.contentInset)
                            .transition(.move(edge: .leading).combined(with: .opacity))
                    }
                }
                .clipped()
        }
        .buttonStyle(SwipeRowButtonStyle())
        .environment(\.rowTaps, taps)
        .rowSwipeActions(
            id: id,
            openRow: $swipedOpen,
            trailingInset: EntriesView.contentInset,
            // None while selecting: the selection's bar has them.
            actions: selection == nil ? swipeActions : []
        )
        .environment(\.rowIsSelecting, selection != nil)
        .environment(\.rowIsSelected, isSelected)
        // On the next turn: a change made in the gesture's callback isn't animated, so the held
        // row jumped while the others slid.
        .gesture(Hold { if canSelect { DispatchQueue.main.async { select() } } })
        .sensoryFeedback(.impact(weight: .medium), trigger: starts)
        .entryListRow()
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityAction(named: selection == nil ? "Select" : isSelected ? "Deselect" : "Select") {
            withAnimation(.snappy) { selection == nil ? select() : toggle() }
        }
        .alert("Delete this entry?", isPresented: $confirmingDelete) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive, action: delete)
        } message: {
            Text(deleteMessage)
        }
    }

    private var deleteMessage: String {
        switch kind {
        case .journal: "It will stay in Recently Deleted for \(Entry.trashRetentionDays) days."
        // Worded like the photo viewer's: the same question for the same kind of delete.
        case .trash: "It will be deleted permanently. This can't be undone."
        }
    }

    private var swipeActions: [RowSwipeAction] {
        switch kind {
        case .journal:
            [
                RowSwipeAction(title: "Share", symbol: "square.and.arrow.up", tint: Theme.accent, removesRow: false) {
                    Task { await JournalExport.sharePDF(of: entry) }
                },
                // Leaves the row in place while it asks.
                RowSwipeAction(title: "Delete", symbol: "trash", tint: Theme.destructive, removesRow: false) {
                    confirmingDelete = true
                },
            ]
        case .trash:
            [
                RowSwipeAction(title: "Restore", symbol: "arrow.uturn.backward", tint: Theme.accent) {
                    withAnimation {
                        entry.restore()
                        try? context.save()
                    }
                },
                RowSwipeAction(title: "Delete", accessibilityTitle: "Delete Permanently", symbol: "trash", tint: Theme.destructive, removesRow: false) {
                    confirmingDelete = true
                },
            ]
        }
    }

    /// Saved in the animation too: that's what takes the row out of the list.
    private func delete() {
        withAnimation {
            switch kind {
            case .journal: entry.moveToTrash()
            case .trash: context.delete(entry)
            }
            try? context.save()
        }
    }

    private func toggle() {
        guard var picked = selection else { return }
        if picked.remove(id) == nil { picked.insert(id) }
        selection = picked
    }

    /// Picks the row, starting to select if it wasn't already.
    private func select() {
        if selection == nil { starts += 1 }
        swipedOpen = nil
        withAnimation(.snappy) { selection = (selection ?? []).union([id]) }
    }
}

/// When a journal row last started opening its entry.
private enum RowOpening {
    static var since = Date.distantPast
}

/// A hold on a row, whose release the row's button still takes for a tap.
private enum RowHold {
    static var isHolding = false
    static var endedAt = Date.distantPast

    /// Whether a tap now is the release of a hold.
    static var endsTap: Bool { isHolding || Date.now.timeIntervalSince(endedAt) < 0.1 }
}

/// The button beside a row while selecting, a small circle in the swipe buttons' style: a quiet
/// wash, or once picked, the accent with a white check.
private struct SelectionMark: View {
    let isSelected: Bool

    static let size: CGFloat = 24
    /// How far the row slides right: as far in from the left edge as the swipe buttons are from the
    /// right, the mark, then the row's own leading padding as the gap.
    static var room: CGFloat { EntriesView.contentInset + size }

    var body: some View {
        Image(systemName: "checkmark")
            .font(Typography.selectionCheck)
            .foregroundStyle(Theme.onAccent)
            .opacity(isSelected ? 1 : 0)
            .scaleEffect(isSelected ? 1 : 0.5)
            .frame(width: Self.size, height: Self.size)
            .background(isSelected ? Theme.accent : Theme.surface, in: .circle)
            .accessibilityHidden(true)
    }
}

/// A long press, alongside the row's swipe. The row's button still sees its release as a tap
/// (`RowHold`).
private struct Hold: UIGestureRecognizerRepresentable {
    let onBegin: () -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let hold = UILongPressGestureRecognizer()
        hold.minimumPressDuration = 0.4
        hold.delegate = context.coordinator
        return hold
    }

    func handleUIGestureRecognizerAction(_ hold: UILongPressGestureRecognizer, context: Context) {
        switch hold.state {
        case .began:
            RowHold.isHolding = true
            onBegin()
        case .ended, .cancelled, .failed:
            RowHold.isHolding = false
            RowHold.endedAt = .now
        default:
            break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(
            _ gesture: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            !(other is UIPanGestureRecognizer && other.view is UIScrollView)
        }
    }
}

extension View {
    /// Asks before an entry goes to Recently Deleted, from a list or the editor.
    func deleteEntryAlert(isPresented: Binding<Bool>, action: @escaping () -> Void) -> some View {
        alert("Delete this entry?", isPresented: isPresented) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive, action: action)
        } message: {
            Text("It will stay in Recently Deleted for \(Entry.trashRetentionDays) days.")
        }
    }
}

/// Entries under month labels, laid out like the journal (the map's group sheet): the top month's
/// label pinned, rows that swipe open.
struct EntryMonthList: View {
    let entries: [Entry]
    /// How much less room there is above the first label and the pinned one, under a solid bar.
    var raisedBy: CGFloat = 0
    let open: (Entry) -> Void

    @State private var labelTops = LabelTops()
    @State private var swipedOpen: PersistentIdentifier?

    var body: some View {
        let months = EntryMonth.grouping(entries)
        List {
            ForEach(months, id: \.month) { month in
                Section {
                    SectionLabel(month.title, isFirst: month.month == months.first?.month) { top in
                        labelTops.report(top, for: month.month)
                    }
                    ForEach(month.entries) { entry in
                        JournalEntryRow(entry: entry, swipedOpen: $swipedOpen) { open(entry) }
                    }
                }
            }
        }
        .pinnedSectionLabels(months.map { ($0.month, $0.title) }, tops: labelTops, bottomMargin: Spacing.l)
        // Taken off the labels' padding, not by starting the content above the list's top (a
        // negative content margin): that left the first row partly outside the list, and on a
        // device, after a bounce at the top, the list dropped it, label and pinned copy alike.
        .environment(\.sectionLabelRaise, raisedBy)
        .onScrollPhaseChange { _, phase in
            if phase == .interacting { swipedOpen = nil }
        }
    }
}

/// A month or "On this day" label, as a row of its own.
private struct SectionLabel: View {
    let text: String
    let isFirst: Bool
    /// Reports the label's top on screen as it scrolls (no coordinate space reaches into a list's
    /// rows from the list: a named one doesn't, and `.scrollView` is the screen's), and nil once
    /// its row has left the screen.
    let onTopChange: (CGFloat?) -> Void

    init(_ text: String, isFirst: Bool, onTopChange: @escaping (CGFloat?) -> Void) {
        self.text = text
        self.isFirst = isFirst
        self.onTopChange = onTopChange
    }

    var body: some View {
        SectionLabelContent(text: text, isFirst: isFirst)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.frame(in: .global).minY
            } action: { top in
                onTopChange(top)
            }
            .onDisappear { onTopChange(nil) }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A section label's look, shared by its row and the pinned copy over the list. The row ends in a
/// separator. The pinned copy stops just above that line, leaving it showing while the label is in
/// place, and it scrolls away under the copy with the rows.
private struct SectionLabelContent: View {
    let text: String
    /// The list's first label, which has no line above it.
    var isFirst = false
    var isPinned = false

    @Environment(\.sectionLabelRaise) private var raise

    /// Above and below a label between two lines alike, so it's centered between them.
    static let padding = (Spacing.l + Spacing.m) / 2

    /// Above the text. The first label keeps more room under the card's top (and the grabber), and
    /// the pinned copy always has that much, so a label's text sits as far down when pinned. Less by
    /// `raise` for both, under a bar.
    static func top(isFirst: Bool, raise: CGFloat = 0) -> CGFloat { isFirst ? Spacing.l - raise : padding }

    /// Above the pinned copy's text.
    static func pinnedTop(raise: CGFloat) -> CGFloat { Spacing.l - raise }

    /// Below the text. The first label's line stays where the Calendar's and Insights' match it.
    static func bottom(isFirst: Bool) -> CGFloat { isFirst ? Spacing.m : padding }

    var body: some View {
        MetaLabel(text)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, isPinned ? Self.pinnedTop(raise: raise) : Self.top(isFirst: isFirst, raise: raise))
            .padding(.bottom, Self.bottom(isFirst: isFirst) - (isPinned ? 1 : 0))
            .overlay(alignment: .bottom) {
                if !isPinned {
                    Rectangle()
                        .fill(Theme.hairline)
                        .frame(height: 1)
                }
            }
            // In line with the row separators.
            .padding(.horizontal, EntriesView.contentInset)
            // So rows passing under the pinned label don't show beside it, even while selecting,
            // when they slide over to the edge. (The scroll bar starts below it.)
            .background(Theme.background)
    }
}

/// Entries written in one month.
private struct EntryMonth {
    let month: Date
    let entries: [Entry]

    var title: String { month.formatted(.dateTime.month(.wide).year()) }

    /// `entries` by the month they were written, newest first.
    static func grouping(_ entries: [Entry]) -> [EntryMonth] {
        let calendar = Calendar.current
        let groups = Dictionary(grouping: entries) {
            calendar.dateInterval(of: .month, for: $0.createdAt)?.start ?? $0.createdAt
        }
        return groups
            .sorted { $0.key > $1.key }
            .map { EntryMonth(month: $0.key, entries: $0.value) }
    }
}

extension View {
    /// An entry's content inside its row, so that the row's highlight reaches past it. The text and
    /// photo end as far in from the right as the month labels start from the left.
    func entryRowPadding() -> some View {
        padding(.leading, Spacing.m)
            .padding(.trailing, EntriesView.contentInset)
            .padding(.vertical, EntriesView.rowInset)
    }
}

private extension View {
    /// While selecting, the bar sits over a fade, as the tab bar does, not iOS's band of its own; a
    /// deeper one than the page's, so the count, plain text, stays clear of the rows behind it.
    func selectionBarFade(_ isSelecting: Bool) -> some View {
        scrollEdgeEffectHidden(isSelecting, for: .bottom)
            .overlay(alignment: .bottom) {
                if isSelecting {
                    LinearGradient(
                        stops: [
                            .init(color: Theme.background.opacity(0), location: 0),
                            .init(color: Theme.background.opacity(0.9), location: 0.45),
                            .init(color: Theme.background, location: 0.6),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 150)
                    .ignoresSafeArea(edges: .bottom)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
    }

    /// A list of sections led by `SectionLabel`s, with the top section's label pinned over it.
    func pinnedSectionLabels(_ sections: [(id: Date, title: String)], tops: LabelTops, bottomMargin: CGFloat = 96) -> some View {
        listStyle(.plain)
            // Rows pass under the pinned label with a clean edge, not iOS 26's soft fade.
            .hidesTopScrollEdgeEffect()
            .listSectionSpacing(0)
            .environment(\.defaultMinListRowHeight, 0)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.immediately)
            // Room for the floating tab bar and new-entry button below the last row.
            .contentMargins(.bottom, bottomMargin, for: .scrollContent)
            // The scroll bar starts below the pinned label, which covers the list edge to edge.
            .contentMargins(.top, tops.pinnedHeight, for: .scrollIndicators)
            // How far it has scrolled, which places the labels whose rows are off screen.
            .onScrollGeometryChange(for: CGFloat.self, of: \.contentOffset.y) { _, offset in
                tops.offset = offset
            }
            .overlay {
                // Clipped to the list, so a label pushed up out of it doesn't show above the card.
                Color.clear
                    .overlay(alignment: .top) {
                        VStack(spacing: 0) {
                            PinnedSectionLabel(sections: sections, labelTops: tops)
                        }
                        .frame(maxWidth: .infinity)
                        // The list's top is where the pinned label is drawn, measured there: worked
                        // out from the list's frame and safe area, it came out lower than the label
                        // in a sheet at full height, so labels pinned late, leaving a gap with none.
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { tops.listTop = $0 }
                    }
                    .clipped()
            }
    }

    /// An entry's row in a list of months.
    func entryListRow() -> some View {
        let inset = EntriesView.contentInset // Read here: the alignment guides run off the main actor.
        // The row keeps its insets inside it (`entryRowPadding`).
        return listRowInsets(EdgeInsets())
        .listRowBackground(Theme.background)
        .listRowSeparatorTint(Theme.hairline)
        // Including under a month's last row, which a list leaves bare above the next header.
        .listRowSeparator(.visible, edges: .bottom)
        // Every separator starts at the same point (by default each follows its row's weekday
        // label, so they differed row to row) and ends where the row's content does, and the month
        // labels start where it does.
        .alignmentGuide(.listRowSeparatorLeading) { _ in inset }
        .alignmentGuide(.listRowSeparatorTrailing) { d in d.width - inset }
    }
}

private struct LabelledSection {
    let id: Date
    let title: String
    let entries: [Entry]
    let dateStyle: EntryRow.DateStyle
}

/// Where each section's label row sits in the list (its top).
/// Kept in an object the list only holds, so the scroll redraws just the pinned label.
///
/// A row on screen reports its own place as it scrolls. Once it has left the screen it reports
/// nothing more, and a fast swipe can carry it off between two reports, its last one still short of
/// where it went; so it's placed instead by how far the list has scrolled since that report, which
/// the list always knows. (Kept as last reported, a label swiped off the top never pinned, and
/// none showed until a swipe back brought its row in again.)
@Observable
private final class LabelTops {
    /// The on-screen rows' tops, from the list's top.
    private var tops: [Date: CGFloat] = [:]
    /// The off-screen rows' tops in the list's content, from the list's top when unscrolled.
    private var offscreen: [Date: CGFloat] = [:]
    /// How far the list has scrolled. Read only for off-screen rows, so while every label is on
    /// screen the scroll doesn't redraw the pinned label through it.
    var offset: CGFloat = 0
    /// The list's top on screen. It moves with the card, whose movement rows don't report, so a
    /// label's place is worked out when it's reported, not from its last place on screen later.
    @ObservationIgnored var listTop: CGFloat = 0
    /// The pinned label's height, where the scroll bar starts.
    var pinnedHeight: CGFloat = 0
    /// Each row's last report, with how far the list had scrolled then.
    @ObservationIgnored private var lastReport: [Date: (top: CGFloat, offset: CGFloat)] = [:]

    /// A label's top on screen, or nil once its row has left the screen.
    func report(_ top: CGFloat?, for id: Date) {
        if let top {
            let fromList = top - listTop
            lastReport[id] = (fromList, offset)
            offscreen[id] = nil
            tops[id] = fromList
        } else if let last = lastReport[id] {
            tops[id] = nil
            offscreen[id] = last.top + last.offset
        }
    }

    /// A label's top, from the list's top; nil if its row hasn't been on screen yet.
    func top(of id: Date) -> CGFloat? {
        if let top = tops[id] { return top }
        return offscreen[id].map { $0 - offset }
    }
}

/// The label of the section at the top of the list, drawn over it. It covers that section's own label
/// while it's in place, stays at the top once it has scrolled past, and is pushed up by the next
/// section's label as that one arrives — moving with it, never fading.
private struct PinnedSectionLabel: View {
    let sections: [(id: Date, title: String)]
    let labelTops: LabelTops
    @Environment(\.sectionLabelRaise) private var raise
    @State private var height: CGFloat = 0

    var body: some View {
        // The last section whose label's text has reached its pinned place (a label below the first
        // has less room above it, so it's pinned a little before its row reaches the top).
        if let index = sections.indices.last(where: { index in
            (labelTops.top(of: sections[index].id) ?? .infinity)
                <= SectionLabelContent.pinnedTop(raise: raise) - SectionLabelContent.top(isFirst: index == 0, raise: raise)
        }) {
            let nextTop = sections.indices.contains(index + 1) ? labelTops.top(of: sections[index + 1].id) : nil
            SectionLabelContent(text: sections[index].title, isFirst: index == 0, isPinned: true)
                .onGeometryChange(for: CGFloat.self, of: \.size.height) {
                    height = $0
                    labelTops.pinnedHeight = $0
                }
                .offset(y: min(0, (nextTop ?? .infinity) - height))
                // Drags go through to the list beneath.
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// Deleted entries, kept for `Entry.trashRetentionDays` days.
private struct TrashList<Header: View>: View {
    let entries: [Entry]
    @Binding var selection: Set<PersistentIdentifier>?
    let canSelect: Bool
    @ViewBuilder let header: Header

    @Environment(AppRouter.self) private var router
    @State private var labelTops = LabelTops()
    /// The row swiped open to show its buttons, if any.
    @State private var swipedOpen: PersistentIdentifier?

    /// The one pinned label's key: labels are keyed by date, for the journal's months.
    private static var labelID: Date { .distantPast }
    private var count: String { entries.count == 1 ? "1 entry" : "\(entries.count) entries" }

    var body: some View {
        List {
            header

            if !entries.isEmpty {
                Section {
                    SectionLabel(count, isFirst: true) { top in
                        labelTops.report(top, for: Self.labelID)
                    }
                    ForEach(entries) { entry in
                        row(for: entry)
                    }
                }
            }
        }
        .pinnedSectionLabels(entries.isEmpty ? [] : [(Self.labelID, count)], tops: labelTops)
        .selectionBarFade(selection != nil)
        .onScrollPhaseChange { _, phase in
            if phase == .interacting { swipedOpen = nil }
        }
        .overlay {
            // Centered on the screen rather than placed in the list.
            if entries.isEmpty {
                EmptyState(
                    title: "Nothing deleted",
                    systemImage: "trash",
                    message: "Deleted entries stay here for \(Entry.trashRetentionDays) days."
                )
            }
        }
    }

    private func row(for entry: Entry) -> some View {
        // Opens the entry to read (the editor is read-only until it's restored).
        SelectableEntryRow(
            row: EntryRow(entry: entry, warning: entry.daysUntilPurge == 1 ? "1 day left" : "\(entry.daysUntilPurge) days left"),
            kind: .trash,
            selection: $selection,
            swipedOpen: $swipedOpen,
            canSelect: canSelect
        ) {
            if router.journalPath.isEmpty { router.journalPath.append(entry) }
        }
    }
}

#if DEBUG
#Preview {
    EntriesView()
        .modelContainer(.preview)
        .environment(AppLock())
        .environment(AppRouter())
}
#endif

private extension EnvironmentValues {
    /// How much less room there is above a list's first section label and its pinned label: a list
    /// right under a solid bar, where the usual room read as a gap.
    @Entry var sectionLabelRaise: CGFloat = 0
}

/// Turns off iOS's scroll to the top on a tap at the top of the screen, for the list it sits in. The
/// page's bar is see-through and reaches over the title, so taps on the title set it off.
private struct NoTapToTop: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView { Probe() }
    func updateUIView(_ uiView: UIView, context: Context) {}

    private final class Probe: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            sequence(first: superview, next: { $0?.superview })
                .lazy.compactMap { $0 as? UIScrollView }.first?
                .scrollsToTop = false
        }
    }
}
