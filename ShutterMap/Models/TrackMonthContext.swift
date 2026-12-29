import Foundation

struct TrackCalendarSignature: Equatable {
    let identifier: String
    let localeIdentifier: String
    let timeZoneIdentifier: String
    let firstWeekday: Int
    let minimumDaysInFirstWeek: Int

    init(calendar: Calendar) {
        identifier = String(describing: calendar.identifier)
        localeIdentifier = calendar.locale?.identifier ?? ""
        timeZoneIdentifier = calendar.timeZone.identifier
        firstWeekday = calendar.firstWeekday
        minimumDaysInFirstWeek = calendar.minimumDaysInFirstWeek
    }
}

enum TrackSelectionPolicy {
    static func reconciledSelection(
        current: DayTrack.ID?,
        trackIDs: Set<DayTrack.ID>
    ) -> DayTrack.ID? {
        if let current, trackIDs.contains(current) {
            return current
        }
        return trackIDs.max()
    }

    static func rebasedCalendarDay(
        _ day: Date?,
        from previousTimeZone: TimeZone,
        to currentTimeZone: TimeZone,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Date? {
        guard let day else { return nil }
        var previousCalendar = calendar
        previousCalendar.timeZone = previousTimeZone
        let fields: Set<Calendar.Component> = [.era, .year, .month, .day, .isLeapMonth]
        let components = previousCalendar.dateComponents(
            fields,
            from: day
        )
        var currentCalendar = calendar
        currentCalendar.timeZone = currentTimeZone
        guard let rebased = currentCalendar.date(from: components) else {
            return nil
        }
        // Date-line changes can remove an entire civil day. Foundation may
        // normalize that missing date to the following day, which must not
        // take selection away from the previous track's actual observations.
        let roundTrip = currentCalendar.dateComponents(fields, from: rebased)
        guard roundTrip.era == components.era,
              roundTrip.year == components.year,
              roundTrip.month == components.month,
              roundTrip.day == components.day,
              (roundTrip.isLeapMonth ?? false) == (components.isLeapMonth ?? false) else {
            return nil
        }
        return currentCalendar.startOfDay(for: rebased)
    }

    static func reconciledSelectionAfterTimeZoneChange(
        current: DayTrack.ID?,
        previousTrack: DayTrack?,
        trackIDs: Set<DayTrack.ID>,
        previousTimeZone: TimeZone,
        currentTimeZone: TimeZone,
        calendar: Calendar = .autoupdatingCurrent
    ) -> DayTrack.ID? {
        guard !trackIDs.isEmpty else { return nil }
        let rebased = rebasedCalendarDay(
            current,
            from: previousTimeZone,
            to: currentTimeZone,
            calendar: calendar
        )
        if let rebased, trackIDs.contains(rebased) {
            return rebased
        }

        var currentCalendar = calendar
        currentCalendar.timeZone = currentTimeZone
        if let previousTrack {
            let pointsByRebasedDay = Dictionary(grouping: previousTrack.points) {
                currentCalendar.startOfDay(for: $0.timestamp)
            }
            let overlappingDays = pointsByRebasedDay.filter {
                trackIDs.contains($0.key)
            }
            if let bestOverlap = overlappingDays.max(by: { lhs, rhs in
                if lhs.value.count != rhs.value.count {
                    return lhs.value.count < rhs.value.count
                }
                let lhsDistance = rebased.map {
                    abs(lhs.key.timeIntervalSince($0))
                } ?? 0
                let rhsDistance = rebased.map {
                    abs(rhs.key.timeIntervalSince($0))
                } ?? 0
                if lhsDistance != rhsDistance {
                    return lhsDistance > rhsDistance
                }
                return lhs.key < rhs.key
            }) {
                return bestOverlap.key
            }
        }

        return trackIDs.max()
    }
}

struct TrackMonthContext: Equatable {
    let revision: UInt64
    let calendarSignature: TrackCalendarSignature
    let visibleMonth: Date
    let tracksByID: [DayTrack.ID: DayTrack]
    let trackIDs: Set<DayTrack.ID>
    let tracksByMonth: [Date: [DayTrack]]
    let visibleMonthTracks: [DayTrack]
    let visibleMonthTrackIDs: Set<DayTrack.ID>
    let availableMonths: [Date]
    let weekdaySymbols: [String]
    let monthGridDates: [Date?]

    static let empty = TrackMonthContext(
        revision: UInt64.max,
        calendarSignature: TrackCalendarSignature(
            calendar: .autoupdatingCurrent
        ),
        visibleMonth: TrackCalendarData.startOfMonth(containing: Date()),
        tracksByID: [:],
        trackIDs: [],
        tracksByMonth: [:],
        visibleMonthTracks: [],
        visibleMonthTrackIDs: [],
        availableMonths: [],
        weekdaySymbols: [],
        monthGridDates: []
    )

    static func build(
        from tracks: [DayTrack],
        visibleMonth: Date,
        revision: UInt64,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Self {
        let normalizedMonth = TrackCalendarData.startOfMonth(
            containing: visibleMonth,
            calendar: calendar
        )
        var tracksByID: [DayTrack.ID: DayTrack] = [:]
        tracksByID.reserveCapacity(tracks.count)
        var trackIDs: Set<DayTrack.ID> = []
        trackIDs.reserveCapacity(tracks.count)
        var tracksByMonth: [Date: [DayTrack]] = [:]
        tracksByMonth.reserveCapacity(min(24, tracks.count))
        var availableMonthSet = Set<Date>()
        availableMonthSet.reserveCapacity(tracks.count)

        for track in tracks {
            tracksByID[track.id] = track
            trackIDs.insert(track.id)
            let trackMonth = TrackCalendarData.startOfMonth(
                containing: track.day,
                calendar: calendar
            )
            tracksByMonth[trackMonth, default: []].append(track)
            availableMonthSet.insert(trackMonth)
        }

        for month in Array(tracksByMonth.keys) {
            tracksByMonth[month]?.sort { $0.day > $1.day }
        }
        let visibleMonthTracks = tracksByMonth[normalizedMonth] ?? []
        let visibleMonthTrackIDs = Set(visibleMonthTracks.map { $0.id })
        let monthGridDates = TrackCalendarData.gridDates(for: normalizedMonth, calendar: calendar)
        let availableMonths = Array(availableMonthSet).sorted()

        let weekdaySymbols = TrackCalendarData.weekdaySymbols(calendar: calendar)

        return TrackMonthContext(
            revision: revision,
            calendarSignature: TrackCalendarSignature(calendar: calendar),
            visibleMonth: normalizedMonth,
            tracksByID: tracksByID,
            trackIDs: trackIDs,
            tracksByMonth: tracksByMonth,
            visibleMonthTracks: visibleMonthTracks,
            visibleMonthTrackIDs: visibleMonthTrackIDs,
            availableMonths: availableMonths,
            weekdaySymbols: weekdaySymbols,
            monthGridDates: monthGridDates
        )
    }

    func updatingVisibleMonth(
        to visibleMonth: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Self {
        let signature = TrackCalendarSignature(calendar: calendar)
        if signature != calendarSignature {
            return Self.build(
                from: Array(tracksByID.values),
                visibleMonth: visibleMonth,
                revision: revision,
                calendar: calendar
            )
        }
        let normalizedMonth = TrackCalendarData.startOfMonth(
            containing: visibleMonth,
            calendar: calendar
        )
        guard normalizedMonth != self.visibleMonth else { return self }

        let visibleMonthTracks = tracksByMonth[normalizedMonth] ?? []
        return TrackMonthContext(
            revision: revision,
            calendarSignature: signature,
            visibleMonth: normalizedMonth,
            tracksByID: tracksByID,
            trackIDs: trackIDs,
            tracksByMonth: tracksByMonth,
            visibleMonthTracks: visibleMonthTracks,
            visibleMonthTrackIDs: Set(visibleMonthTracks.map { $0.id }),
            availableMonths: availableMonths,
            weekdaySymbols: weekdaySymbols,
            monthGridDates: TrackCalendarData.gridDates(
                for: normalizedMonth,
                calendar: calendar
            )
        )
    }
}
