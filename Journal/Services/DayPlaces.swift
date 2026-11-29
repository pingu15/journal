import CoreLocation

/// A place the user stayed on a day, with every stay there that day counted together.
struct VisitedPlace: Identifiable {
    let id: Int
    let coordinate: CLLocationCoordinate2D
    /// Each stay, in order.
    let visits: [DateInterval]

    var duration: TimeInterval {
        visits.reduce(0) { $0 + $1.duration }
    }

    var location: CLLocation {
        CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
    }
}

/// Works out a day's places from `PlaceTracker`'s samples: a stay is at least `minimumSamples`
/// readings in a row within `radius` of each other (ten minutes or more, a reading every five), and
/// stays close together are the same place. iOS's own visits (`PlaceVisit`) then set when the user
/// arrived and left, and add the stays whose readings wandered too much to make one. Stays one after
/// the other at one big place (a mall) join into one: near each other, or named the same point of
/// interest by Apple.
enum DayPlaces {
    static let radius: CLLocationDistance = 120
    static let minimumSamples = 3
    /// How far apart, and how far apart in time, two stays one after the other can be and still be
    /// one stay at a big place (`joined`).
    private static let joinRadius: CLLocationDistance = 2 * radius
    private static let joinGap: TimeInterval = 20 * 60
    /// How far apart two stays can be and still be one stay when Apple names the same point of
    /// interest at both (`joinedByName`): a place too big for `joinRadius`, like an airport or a campus.
    /// Still a limit, so a name two places share doesn't join stays across town.
    private static let nameJoinRadius: CLLocationDistance = 1000

    /// Worked out once a day, as the day sheet builds its card on every update; `PlaceTracker` drops a
    /// day when it notes a sample on it.
    private static var cache: [Date: [VisitedPlace]] = [:]

    /// In the order the user first got there.
    static func places(on day: Date) -> [VisitedPlace] {
        let key = Calendar.current.startOfDay(for: day)
        if let places = cache[key] { return places }
        let places = places(from: PlaceTracker.samples(on: day), visits: PlaceTracker.visits, on: day)
        cache[key] = places
        return places
    }

    static func forget(_ day: Date) {
        cache[Calendar.current.startOfDay(for: day)] = nil
    }

    static func forgetAll() {
        cache = [:]
    }

    /// Looks up the point of interest at each of `day`'s stays, which `joinedByName` goes by. True when
    /// one was new, and `day`'s places have been forgotten so they're worked out again.
    static func lookUpNames(on day: Date) async -> Bool {
        let samples = PlaceTracker.samples(on: day).sorted { $0.time < $1.time }
        var found = false
        for stay in joined(runs(in: samples), samples: samples) where !PlaceNames.isLookedUp(stay.location.coordinate) {
            _ = await PlaceNames.name(for: stay.location.coordinate)
            if PlaceNames.cachedPointOfInterest(for: stay.location.coordinate) != nil { found = true }
        }
        if found { forget(day) }
        return found
    }

    static func places(from samples: [LocationSample], visits: [PlaceVisit], on day: Date) -> [VisitedPlace] {
        let samples = samples.sorted { $0.time < $1.time }
        var stays = joinedByName(joined(runs(in: samples), samples: samples))
        stays += visitStays(visits, besides: stays, samples: samples, on: day)
        stays.sort { ($0.first ?? .distantPast) < ($1.first ?? .distantPast) }
        stays = timed(stays, by: visits, on: day)

        var places: [Cluster] = []
        for stay in stays {
            if let match = places.firstIndex(where: { $0.location.distance(from: stay.location) <= radius }) {
                places[match].merge(stay)
            } else {
                places.append(stay)
            }
        }
        return places.enumerated().map { index, place in
            VisitedPlace(id: index, coordinate: place.location.coordinate, visits: place.visits)
        }
    }

    /// The runs of readings close together, oldest first: `samples` is in order.
    private static func runs(in samples: [LocationSample]) -> [Cluster] {
        var stays: [Cluster] = []
        var run = Cluster()

        func endRun() {
            if run.count >= minimumSamples, let first = run.first, let last = run.last {
                run.visits = [DateInterval(start: first, end: last)]
                stays.append(run)
            }
            run = Cluster()
        }

        var index = 0
        while index < samples.count {
            let sample = samples[index]
            if run.count > 0 {
                let center = run.location
                if sample.location.distance(from: center) > radius {
                    // One stray reading in the middle of a stay doesn't end it.
                    if index + 1 < samples.count, samples[index + 1].location.distance(from: center) <= radius {
                        index += 1
                        continue
                    }
                    endRun()
                }
            }
            run.add(sample)
            index += 1
        }
        endRun()
        return stays
    }

    /// Joins stays that are one stay at a big place (a mall, a campus, a big park). Indoors, readings
    /// wander past `radius`, and two strays in a row end a run, so the next run starts there again a few
    /// minutes later: one afternoon read as a string of short stays. Stays one after the other join when
    /// they're near each other, a short time apart, and every reading between them stayed near too.
    private static func joined(_ stays: [Cluster], samples: [LocationSample]) -> [Cluster] {
        var joined: [Cluster] = []
        for stay in stays {
            guard let previous = joined.last, let start = previous.first, let end = previous.last,
                  let next = stay.first, let last = stay.last,
                  next.timeIntervalSince(end) <= joinGap,
                  previous.location.distance(from: stay.location) <= joinRadius,
                  samples.allSatisfy({ sample in
                      !(end...next).contains(sample.time)
                          || sample.location.distance(from: previous.location) <= joinRadius
                          || sample.location.distance(from: stay.location) <= joinRadius
                  })
            else {
                joined.append(stay)
                continue
            }
            joined[joined.count - 1] = previous.joined(with: stay, from: start, to: last)
        }
        return joined
    }

    /// Then joins stays one after the other that Apple names the same point of interest (a mall, an
    /// airport, a park), when they're a short time apart: a place too big for `joinRadius`. Only a
    /// point of interest: two stays on the same street, or in the same city, are still two. Names are
    /// looked up later (`lookUpNames`), so until then this joins nothing.
    private static func joinedByName(_ stays: [Cluster]) -> [Cluster] {
        var joined: [Cluster] = []
        for var stay in stays {
            stay.pointOfInterest = PlaceNames.cachedPointOfInterest(for: stay.location.coordinate)
            guard let previous = joined.last, let start = previous.first, let end = previous.last,
                  let next = stay.first, let last = stay.last,
                  let name = stay.pointOfInterest, name == previous.pointOfInterest,
                  next.timeIntervalSince(end) <= joinGap,
                  previous.location.distance(from: stay.location) <= nameJoinRadius
            else {
                joined.append(stay)
                continue
            }
            joined[joined.count - 1] = previous.joined(with: stay, from: start, to: last)
        }
        return joined
    }

    /// The last minute of `day`'s interval: a stay that runs into the next day ends at 11:59 PM, not
    /// 12 AM, which reads as the next day.
    private static func lastMinute(of dayInterval: DateInterval) -> Date {
        dayInterval.end.addingTimeInterval(-60)
    }

    /// Stays the samples missed, from iOS's visits: readings that wander more than `radius` while the
    /// user stays put (a walk around a park, a big building) never make a run. A visit counts when iOS
    /// knows both ends (or it's the latest, still open: an older open one is a departure iOS never sent),
    /// it's as long as a stay, no stay from the samples falls in it, and a sample in it agrees, so a
    /// guess from cell towers alone adds nothing.
    private static func visitStays(
        _ visits: [PlaceVisit], besides stays: [Cluster], samples: [LocationSample], on day: Date
    ) -> [Cluster] {
        guard let dayInterval = Calendar.current.dateInterval(of: .day, for: day) else { return [] }
        let latestArrival = visits.compactMap(\.arrival).max()
        let minimum = TimeInterval(minimumSamples - 1) * PlaceTracker.interval
        var added: [Cluster] = []
        for visit in visits.sorted(by: { ($0.arrival ?? .distantPast) < ($1.arrival ?? .distantPast) }) {
            guard let arrival = visit.arrival, visit.departure != nil || arrival == latestArrival else { continue }
            let start = max(arrival, dayInterval.start)
            let end = min(visit.departure ?? .now, lastMinute(of: dayInterval), .now)
            guard end.timeIntervalSince(start) >= minimum else { continue }
            func overlaps(_ cluster: Cluster) -> Bool {
                guard let first = cluster.first, let last = cluster.last else { return false }
                return first < end && start < last
            }
            // Covered already (iOS sent the same visit twice, too).
            guard !stays.contains(where: overlaps), !added.contains(where: overlaps) else { continue }
            guard samples.contains(where: {
                (start...end).contains($0.time) && $0.location.distance(from: visit.location) <= radius + visit.accuracy
            }) else { continue }
            var stay = Cluster()
            stay.add(LocationSample(time: start, latitude: visit.latitude, longitude: visit.longitude, accuracy: visit.accuracy))
            stay.last = end
            added.append(stay)
        }
        return added
    }

    /// Moves each stay's ends out to when iOS says the user arrived and left. Samples come every five
    /// minutes, and none at all while iOS has stopped the app, so a stay's first and last samples can
    /// be well inside it. A stay only stretches into the time around it, never past the samples of the
    /// stays on either side.
    private static func timed(_ stays: [Cluster], by visits: [PlaceVisit], on day: Date) -> [Cluster] {
        guard !visits.isEmpty, let dayInterval = Calendar.current.dateInterval(of: .day, for: day) else { return stays }
        let latest = min(lastMinute(of: dayInterval), .now)
        var timed: [Cluster] = []
        for (index, stay) in stays.enumerated() {
            guard let first = stay.first, let last = stay.last else { continue }
            var start = first, end = last
            // The stays somewhere else on either side, where the user was instead. A stay at the same
            // place is the same stay split by stray readings.
            let previousElsewhere = stays[..<index].last { $0.location.distance(from: stay.location) > radius }?.last
            let nextElsewhere = stays[(index + 1)...].first { $0.location.distance(from: stay.location) > radius }?.first
            for visit in visits where visit.location.distance(from: stay.location) <= radius + visit.accuracy {
                // Only a visit that overlaps the stay is the same one.
                guard visit.arrival ?? .distantPast <= last, first <= visit.departure ?? .distantFuture else { continue }
                // Nor one that reaches back past a stay somewhere else, or on past one: the user was
                // there in between, so it's an earlier or later visit here. An open visit whose
                // departure iOS never sent would otherwise pull every later stay here back to it.
                if let arrival = visit.arrival, let previousElsewhere, arrival < previousElsewhere { continue }
                if let nextElsewhere, visit.departure ?? .distantFuture > nextElsewhere { continue }
                if let arrival = visit.arrival { start = min(start, arrival) }
                if let departure = visit.departure { end = max(end, departure) }
            }
            let previousLast = index > 0 ? stays[index - 1].last : nil
            let nextFirst = index + 1 < stays.count ? stays[index + 1].first : nil
            start = max(start, previousLast ?? dayInterval.start, dayInterval.start)
            end = max(start, min(end, nextFirst ?? latest, latest))
            var stay = stay
            stay.visits = [DateInterval(start: start, end: end)]
            // Both stretched into the time between them.
            if let previous = timed.last, let before = previous.visits.first, before.end > start {
                if previous.location.distance(from: stay.location) <= radius {
                    // The same stay, split by stray readings.
                    var merged = previous
                    merged.merge(stay)
                    merged.visits = [DateInterval(start: before.start, end: max(before.end, end))]
                    timed[timed.count - 1] = merged
                    continue
                }
                let middle = Date(timeIntervalSinceReferenceDate:
                    (before.end.timeIntervalSinceReferenceDate + start.timeIntervalSinceReferenceDate) / 2)
                timed[timed.count - 1].visits = [DateInterval(start: before.start, end: middle)]
                stay.visits = [DateInterval(start: middle, end: max(middle, end))]
            }
            timed.append(stay)
        }
        return timed
    }

    /// Samples kept as running sums, so the center of a growing run doesn't go back over all of it.
    private struct Cluster {
        var count = 0
        var latitudes = 0.0
        var longitudes = 0.0
        var first: Date?
        var last: Date?
        var visits: [DateInterval] = []
        /// Apple's name for the point of interest here, while stays are joined by name.
        var pointOfInterest: String?

        var location: CLLocation {
            let count = Double(max(count, 1))
            return CLLocation(latitude: latitudes / count, longitude: longitudes / count)
        }

        mutating func add(_ sample: LocationSample) {
            count += 1
            latitudes += sample.latitude
            longitudes += sample.longitude
            first = first ?? sample.time
            last = sample.time
        }

        mutating func merge(_ other: Cluster) {
            count += other.count
            latitudes += other.latitudes
            longitudes += other.longitudes
            visits += other.visits
        }

        /// This stay and the next one, as one stay from `start` to `end`.
        func joined(with next: Cluster, from start: Date, to end: Date) -> Cluster {
            var joined = self
            joined.merge(next)
            joined.last = end
            joined.visits = [DateInterval(start: start, end: end)]
            return joined
        }
    }
}

/// Names for the places on a day — the point of interest, or the street address — looked up once.
enum PlaceNames {
    private static var names: [String: String] = [:]
    /// The point of interest at each place looked up, or nil where Apple has none (just an address).
    private static var pointsOfInterest: [String: String?] = [:]
    /// Lookups under way, shared, so a place asked for twice at once gets one name.
    private static var lookups: [String: Task<(name: String, pointOfInterest: String?)?, Never>] = [:]

    private static func key(_ coordinate: CLLocationCoordinate2D) -> String {
        String(format: "%.4f,%.4f", coordinate.latitude, coordinate.longitude)
    }

    static func cachedName(for coordinate: CLLocationCoordinate2D) -> String? {
        names[key(coordinate)]
    }

    static func isLookedUp(_ coordinate: CLLocationCoordinate2D) -> Bool {
        names[key(coordinate)] != nil
    }

    /// The point of interest at `coordinate` (a mall, a park), once it's been looked up.
    static func cachedPointOfInterest(for coordinate: CLLocationCoordinate2D) -> String? {
        pointsOfInterest[key(coordinate)] ?? nil
    }

    static func name(for coordinate: CLLocationCoordinate2D) async -> String {
        let key = key(coordinate)
        if let name = names[key] { return name }
        let lookup = lookups[key] ?? Task {
            let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
            let placemark = try? await CLGeocoder().reverseGeocodeLocation(location).first
            let pointOfInterest = placemark?.areasOfInterest?.first
            return (pointOfInterest ?? placemark?.name ?? placemark?.locality).map { ($0, pointOfInterest) }
        }
        lookups[key] = lookup
        let found = await lookup.value
        lookups[key] = nil
        // Not kept when it fails, so it's tried again next time.
        guard let found else { return "Unknown Place" }
        names[key] = found.name
        pointsOfInterest[key] = found.pointOfInterest
        return found.name
    }

    /// Looks up a day's names ahead of time, so they're there when it slides in: the stays' first, as
    /// they can join stays into fewer places.
    static func preload(on day: Date) async {
        _ = await DayPlaces.lookUpNames(on: day)
        for place in DayPlaces.places(on: day) where cachedName(for: place.coordinate) == nil {
            _ = await name(for: place.coordinate)
        }
    }
}
