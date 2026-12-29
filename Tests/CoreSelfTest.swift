import Foundation

@main
struct CoreSelfTest {
    static func main() throws {
        let source = [
            LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_725_000_000.125),
                latitude: 31.230416,
                longitude: 121.473701,
                altitude: 12.5,
                horizontalAccuracy: 42,
                source: .significantChange
            ),
            LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_725_003_600.875),
                latitude: 31.224361,
                longitude: 121.469170,
                altitude: 8,
                horizontalAccuracy: 18,
                source: .visitArrival
            ),
            LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_725_003_610.5),
                latitude: 31.225,
                longitude: 121.470,
                horizontalAccuracy: 600,
                source: .significantChange
            ),
            LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_725_003_620.5),
                latitude: 31.226,
                longitude: 121.471,
                horizontalAccuracy: 3_000,
                source: .refinedGPS
            )
        ]

        let outsideFallbackLimit = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_725_003_630.5),
            latitude: 31.227,
            longitude: 121.472,
            horizontalAccuracy: 3_000.01,
            source: .significantChange
        )
        precondition(source.allSatisfy(\.canBeWrittenToGPX))
        precondition(!outsideFallbackLimit.canBeWrittenToGPX)
        let xml = GPXExporter.string(points: source + [outsideFallbackLimit], name: "& 上海 <test>")
        precondition(xml.contains("&amp; 上海 &lt;test&gt;"))

        let reversedTrack = DayTrack(day: source[0].timestamp, points: source.reversed())
        precondition(reversedTrack.chronologicalPoints.map(\.id) == source.map(\.id))

        let timedA = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_725_010_000),
            latitude: 31.230000,
            longitude: 121.470000,
            horizontalAccuracy: 8,
            source: .timedGPS
        )
        let timedB = LocationPoint(
            timestamp: timedA.timestamp.addingTimeInterval(30),
            latitude: 31.230200,
            longitude: 121.470000,
            horizontalAccuracy: 8,
            source: .timedGPS
        )
        precondition(timedB.storageDecision(comparedTo: timedA) == .append)

        let rough = LocationPoint(
            timestamp: timedA.timestamp,
            latitude: 31.230000,
            longitude: 121.470000,
            horizontalAccuracy: 300,
            source: .significantChange
        )
        let betterRefinement = LocationPoint(
            timestamp: rough.timestamp.addingTimeInterval(10),
            latitude: 31.230010,
            longitude: 121.470010,
            horizontalAccuracy: 20,
            source: .refinedGPS
        )
        let worseRefinement = LocationPoint(
            timestamp: rough.timestamp.addingTimeInterval(15),
            latitude: 31.230010,
            longitude: 121.470010,
            horizontalAccuracy: 400,
            source: .refinedGPS
        )
        precondition(betterRefinement.storageDecision(comparedTo: rough) == .replace)
        precondition(worseRefinement.storageDecision(comparedTo: rough) == .discard)
        let identityPreservingRefinement = betterRefinement.preservingIdentity(of: rough)
        precondition(identityPreservingRefinement.id == rough.id)
        precondition(identityPreservingRefinement.needsUpload)
        precondition(identityPreservingRefinement.source == .refinedGPS)
        precondition(!LocationPoint(
            timestamp: rough.timestamp,
            latitude: .nan,
            longitude: 121.47,
            horizontalAccuracy: 10,
            source: .importedGPX
        ).hasValidCoordinate)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-CoreSelfTest.gpx")
        try Data(xml.utf8).write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }

        let imported = try GPXImporter.points(from: url)
        let importedFromData = try GPXImporter.points(from: Data(xml.utf8))
        precondition(imported.count == source.count)
        precondition(importedFromData.count == source.count)
        precondition(abs(imported[0].latitude - source[0].latitude) < 0.000_001)
        precondition(abs(imported[0].longitude - source[0].longitude) < 0.000_001)
        precondition(abs(imported[0].timestamp.timeIntervalSince(source[0].timestamp)) < 0.001)
        precondition(imported[0].horizontalAccuracy == 42)
        precondition(imported.map(\.horizontalAccuracy) == source.map(\.horizontalAccuracy))
        precondition(importedFromData.map(\.horizontalAccuracy) == source.map(\.horizontalAccuracy))
        precondition(imported.map(\.timestamp) == source.map(\.timestamp))
        precondition(imported.map(\.source) == source.map(\.source))
        precondition(importedFromData.map(\.source) == source.map(\.source))
        precondition((try? GPXImporter.points(from: Data("<gpx".utf8))) == nil)
        let partiallyInvalidGPX = Data("""
        <gpx version="1.1" creator="test">
          <trk><trkseg>
            <trkpt lat="bad" lon="121.0"><time>2026-08-01T00:00:00Z</time></trkpt>
            <trkpt lat="31.0" lon="121.0"><time>2026-08-01T00:01:00Z</time></trkpt>
          </trkseg></trk>
        </gpx>
        """.utf8)
        precondition((try? GPXImporter.points(from: partiallyInvalidGPX)) == nil)

        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let exportNow = utcCalendar.date(
            from: DateComponents(year: 2026, month: 8, day: 1, hour: 13, minute: 30)
        )!
        let currentDayPoints = DailyGPXPlan.currentDayPoints(
            from: [
                source[0],
                LocationPoint(
                    timestamp: exportNow.addingTimeInterval(60),
                    latitude: 31.2,
                    longitude: 121.4,
                    horizontalAccuracy: 10,
                    source: .importedGPX
                ),
                LocationPoint(
                    timestamp: exportNow.addingTimeInterval(-3_600),
                    latitude: 31.3,
                    longitude: 121.5,
                    horizontalAccuracy: 10,
                    source: .importedGPX
                )
            ],
            through: exportNow,
            calendar: utcCalendar
        )
        precondition(currentDayPoints.count == 1)
        precondition(currentDayPoints[0].timestamp == exportNow.addingTimeInterval(-3_600))
        precondition(DailyGPXPlan.filename(for: exportNow, calendar: utcCalendar) == "ShutterMap-2026-08-01.gpx")

        let existingDailyPoints = [
            LocationPoint(
                timestamp: exportNow.addingTimeInterval(-3 * 3_600),
                latitude: 31.2000,
                longitude: 121.4000,
                horizontalAccuracy: 20,
                source: .importedGPX
            ),
            LocationPoint(
                timestamp: exportNow.addingTimeInterval(-2 * 3_600),
                latitude: 31.2100,
                longitude: 121.4100,
                horizontalAccuracy: 20,
                source: .importedGPX
            ),
            LocationPoint(
                timestamp: exportNow.addingTimeInterval(-3_600),
                latitude: 31.2200,
                longitude: 121.4200,
                horizontalAccuracy: 20,
                source: .importedGPX
            )
        ]
        let duplicateOfExisting = LocationPoint(
            timestamp: existingDailyPoints[0].timestamp.addingTimeInterval(1),
            latitude: 31.20005,
            longitude: 121.40005,
            horizontalAccuracy: 10,
            source: .refinedGPS
        )
        let newLocalPoint = LocationPoint(
            timestamp: exportNow.addingTimeInterval(-1_800),
            latitude: 31.2300,
            longitude: 121.4300,
            horizontalAccuracy: 10,
            source: .timedGPS
        )
        let sameTimeButFarAway = LocationPoint(
            timestamp: existingDailyPoints[1].timestamp.addingTimeInterval(1),
            latitude: 32.2100,
            longitude: 121.4100,
            horizontalAccuracy: 10,
            source: .timedGPS
        )
        let mergedDailyPoints = DailyGPXPlan.mergedCurrentDayPoints(
            existing: existingDailyPoints,
            current: [duplicateOfExisting, newLocalPoint, sameTimeButFarAway],
            through: exportNow,
            calendar: utcCalendar
        )
        precondition(mergedDailyPoints.count == 5)
        precondition(Set(existingDailyPoints.map(\.id)).isSubset(of: Set(mergedDailyPoints.map(\.id))))
        precondition(mergedDailyPoints.contains { $0.id == newLocalPoint.id })
        precondition(mergedDailyPoints.contains { $0.id == sameTimeButFarAway.id })
        precondition(!mergedDailyPoints.contains { $0.id == duplicateOfExisting.id })

        let previousUpdate = exportNow.addingTimeInterval(-2 * 3_600)
        precondition(!DailyGPXPlan.updateIsDue(
            lastSuccessfulUpdate: previousUpdate,
            now: exportNow,
            intervalSeconds: 4 * 3_600,
            calendar: utcCalendar
        ))
        precondition(DailyGPXPlan.nextUpdateDate(
            lastSuccessfulUpdate: previousUpdate,
            now: exportNow,
            intervalSeconds: 4 * 3_600,
            calendar: utcCalendar
        ) == previousUpdate.addingTimeInterval(4 * 3_600))

        let intervalReached = exportNow.addingTimeInterval(2 * 3_600)
        precondition(DailyGPXPlan.updateIsDue(
            lastSuccessfulUpdate: previousUpdate,
            now: intervalReached,
            intervalSeconds: 4 * 3_600,
            calendar: utcCalendar
        ))

        let nextDay = exportNow.addingTimeInterval(24 * 3_600)
        precondition(DailyGPXPlan.updateIsDue(
            lastSuccessfulUpdate: exportNow,
            now: nextDay,
            intervalSeconds: 4 * 3_600,
            calendar: utcCalendar
        ))

        precondition(DailyGPXPlan.scheduledRefreshIsDue(
            automaticExportEnabled: true,
            lastSuccessfulExport: nil,
            lastCompletedRefresh: nil,
            retryAfter: nil,
            now: exportNow,
            intervalSeconds: 4 * 3_600,
            calendar: utcCalendar
        ))
        precondition(DailyGPXPlan.nextScheduledRefreshDate(
            automaticExportEnabled: true,
            lastSuccessfulExport: nil,
            lastCompletedRefresh: exportNow,
            retryAfter: nil,
            now: exportNow,
            intervalSeconds: 4 * 3_600,
            calendar: utcCalendar
        ) == exportNow.addingTimeInterval(4 * 3_600))
        precondition(DailyGPXPlan.scheduledRefreshIsDue(
            automaticExportEnabled: true,
            lastSuccessfulExport: nil,
            lastCompletedRefresh: exportNow,
            retryAfter: nil,
            now: nextDay,
            intervalSeconds: 4 * 3_600,
            calendar: utcCalendar
        ))

        print("CoreSelfTest passed: strict GPX data parsing, round-trip, chronological order, timed-point retention, refinement and daily-file merge deduplication, coordinate validation, and empty-day interval refresh planning.")
    }
}
