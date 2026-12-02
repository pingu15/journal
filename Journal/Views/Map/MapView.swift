import MapKit
import SwiftData
import SwiftUI

/// Every entry with a place, as dots on a map (`EntryMap`). Long-pressing the map starts an entry
/// there.
struct MapView: View {
    @Environment(\.modelContext) private var context
    @Environment(AppRouter.self) private var router
    @Query(filter: #Predicate<Entry> { $0.deletedAt == nil && $0.latitude != nil }, sort: \Entry.createdAt, order: .reverse)
    private var entries: [Entry]

    @State private var path: [Entry] = []
    @State private var listed: ListedEntries?
    /// Entries started from a long press: their place came with them, so if nothing else is added
    /// they're still discarded (see `EntryEditorView.placeIsProvisional`).
    @State private var startedHere: Set<PersistentIdentifier> = []
    @State private var newEntryCount = 0
    @State private var recenterCount = 0
    @State private var locationDenied = false

    var body: some View {
        NavigationStack(path: $path) {
            EntryMap(pins: pins, recenterCount: recenterCount, onOpen: open(_:), onLongPress: newEntry(at:within:))
                .pageTitle()
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        InsightsButton()
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Current Location", systemImage: "location", action: recenter)
                            .onSandBar()
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        SettingsButton()
                    }
                }
                .navigationDestination(for: Entry.self) { entry in
                    EntryEditorView(entry: entry, placeIsProvisional: startedHere.contains(entry.persistentModelID))
                }
        }
        // Hidden from the stack, not the editor, so it returns as soon as the editor starts closing.
        .toolbar(path.isEmpty ? .visible : .hidden, for: .tabBar)
        .sensoryFeedback(.impact(weight: .medium), trigger: newEntryCount)
        .alert("Location access is off", isPresented: $locationDenied) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("You can turn it on in Settings.")
        }
        .sheet(item: $listed) { listed in
            // Live, so an entry trashed or moved from the sheet's editor leaves the list.
            PlaceEntriesSheet(entries: entries.filter { listed.ids.contains($0.persistentModelID) })
        }
        .onChange(of: path) { _, path in
            if path.isEmpty {
                startedHere.removeAll()
                Entry.deleteBlankEntries(in: context, keeping: router.openEntries)
            }
        }
    }

    private var pins: [EntryPin] {
        entries.compactMap { entry in
            guard let latitude = entry.latitude, let longitude = entry.longitude else { return nil }
            return EntryPin(id: entry.persistentModelID, coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude))
        }
    }

    /// One entry opens; several are listed first.
    private func open(_ ids: [PersistentIdentifier]) {
        let chosen = entries.filter { ids.contains($0.persistentModelID) }
        if chosen.count == 1, let entry = chosen.first {
            path.append(entry)
        } else if !chosen.isEmpty {
            listed = ListedEntries(ids: Set(chosen.map(\.persistentModelID)))
        }
    }

    /// Asks for access the first time, and says so if it's refused rather than doing nothing.
    private func recenter() {
        Task {
            if await LocationService.shared.requestAuthorization() {
                recenterCount += 1
            } else {
                locationDenied = true
            }
        }
    }

    /// At the place held (a shop, a park), as Apple Maps names it; anywhere else, at the spot, named
    /// by its neighbourhood or city.
    private func newEntry(at coordinate: CLLocationCoordinate2D, within reach: CLLocationDistance) {
        newEntryCount += 1
        Task {
            let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
            let place: (name: String, coordinate: CLLocationCoordinate2D)
            if let poi = await LocationService.shared.pointOfInterest(near: location, within: reach) {
                place = poi
            } else {
                place = (await LocationService.shared.placeName(for: location) ?? "Dropped Pin", coordinate)
            }
            let entry = Entry.create(in: context)
            entry.setPlace(name: place.name, coordinate: place.coordinate)
            startedHere.insert(entry.persistentModelID)
            path.append(entry)
        }
    }
}

private struct ListedEntries: Identifiable {
    let id = UUID()
    let ids: Set<PersistentIdentifier>
}

/// The entries in one of the map's groups, newest first, in a sheet that swipes down to close, laid
/// out like the journal. An entry slides in over the sheet, which stays where it is (`EntryCover`).
private struct PlaceEntriesSheet: View {
    let entries: [Entry]

    @Environment(\.dismiss) private var dismiss
    @State private var openEntry: Entry?
    /// The area the group covers (`areaName`), once looked up.
    @State private var area: String?

    /// Their place when they share one; otherwise the area they cover, not one entry's own place.
    private var title: String {
        let places = Set(entries.compactMap(\.placeName))
        if places.count == 1, let place = places.first { return place }
        return area ?? ""
    }

    /// Named at the scale the entries spread over, from their middle: the neighbourhood when they're
    /// within a few kilometers, the city within fifty, else the state or country.
    private func areaName() async -> String {
        let points = entries.compactMap { entry -> CLLocation? in
            guard let latitude = entry.latitude, let longitude = entry.longitude else { return nil }
            return CLLocation(latitude: latitude, longitude: longitude)
        }
        guard !points.isEmpty else { return "Entries" }
        let center = CLLocation(
            latitude: points.map(\.coordinate.latitude).reduce(0, +) / Double(points.count),
            longitude: points.map(\.coordinate.longitude).reduce(0, +) / Double(points.count)
        )
        let spread = points.map { $0.distance(from: center) }.max() ?? 0
        guard let placemark = await PlaceAddress.lookup(center.coordinate) else { return "Entries" }
        let name: String?
        switch spread {
        case ..<3_000: name = placemark.subLocality ?? placemark.locality
        case ..<50_000: name = placemark.locality ?? placemark.subAdministrativeArea
        default: name = placemark.administrativeArea ?? placemark.country
        }
        return name ?? placemark.locality ?? placemark.administrativeArea ?? placemark.country ?? "Entries"
    }

    /// Every entry was trashed or moved, from the list or the editor, which has closed.
    private var isEmptied: Bool { openEntry == nil && entries.isEmpty }

    var body: some View {
        NavigationStack {
            // Its month labels closer to the title: with nothing between them, a label's usual room
            // above it read as a gap.
            EntryMonthList(entries: entries, raisedBy: Spacing.m + Spacing.xs) { show($0) }
                .background(Theme.background)
                .sheetTitle(title)
                // Solid, so rows pass cleanly under it and the pinned month label just below it.
                .toolbarBackground(Theme.background, for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
        }
        .tint(Theme.primaryText)
        .presentationDetents([.medium, .large])
        // The list scrolls at either height; only the grabber resizes the sheet.
        .presentationContentInteraction(.scrolls)
        .sheetBackdrop(grabber: true)
        .fullScreenCover(item: $openEntry) { entry in
            EntryCover(entry: entry) { show(nil) }
        }
        .task(id: entries.count) { area = await areaName() }
        .onChange(of: isEmptied) {
            if isEmptied { dismiss() }
        }
    }

    /// With no animation of the cover's own: the slide is the push inside it.
    private func show(_ entry: Entry?) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { openEntry = entry }
    }
}
