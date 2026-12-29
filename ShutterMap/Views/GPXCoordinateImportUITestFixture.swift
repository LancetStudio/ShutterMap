#if DEBUG
import SwiftUI

/// Isolated UI driver for the production source picker and import/export path.
/// Run only on disposable test simulators; fixture packets contain no user data.
struct GPXCoordinateImportUITestFixture: View {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.arguments.contains("-uiTestGPXCoordinateImport")
    }

    @StateObject private var presentation = GPXCoordinateImportPresentation()
    @StateObject private var store = TrackStore.shared
    @State private var result = "ready"
    @State private var resultCoordinate = ""
    @State private var sourceBytes = Data()
    @State private var fixtureURL: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Coordinate import fixture")
            Button("Open GCJ-02 sample") { prepare(markedWGS84: false) }
                .accessibilityIdentifier("coordinate.fixture.open-gcj")
                .disabled(store.isLoadingHistory || presentation.isChoosing)
            Button("Open marked WGS84 sample") { prepare(markedWGS84: true) }
                .accessibilityIdentifier("coordinate.fixture.open-wgs")
                .disabled(store.isLoadingHistory || presentation.isChoosing)
            Text(result).accessibilityIdentifier("coordinate.fixture.result")
            Text(resultCoordinate).accessibilityIdentifier("coordinate.fixture.value")
            Text(String(store.points.count)).accessibilityIdentifier("coordinate.fixture.count")
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .gpxCoordinateImportSheet(presentation: presentation) { selection in
            guard let selection else {
                result = "cancelled"
                return
            }
            do {
                let points = try GPXImporter.points(from: selection.request.url,
                                                    coordinateSystem: selection.coordinateSystem)
                let committed = try store.importNewPoints(points)
                let exported = GPXExporter.string(points: points, name: "Normalized fixture")
                let reloaded = try GPXImporter.points(from: Data(exported.utf8))
                let originalUnchanged = try Data(contentsOf: selection.request.url) == sourceBytes
                guard let first = reloaded.first, originalUnchanged,
                      exported.contains("<shuttermap:coordinateSystem>WGS84</shuttermap:coordinateSystem>") else {
                    result = "verification-failed"
                    return
                }
                resultCoordinate = String(format: "%.9f,%.9f", locale: Locale(identifier: "en_US_POSIX"),
                                          first.latitude, first.longitude)
                result = "imported:\(committed.count):\(selection.coordinateSystem.rawValue):original-preserved"
            } catch {
                result = "error: \(error.localizedDescription)"
            }
        }
    }

    private func prepare(markedWGS84: Bool) {
        let metadata = markedWGS84
            ? "<metadata><extensions><shuttermap:coordinateSystem>WGS84</shuttermap:coordinateSystem></extensions></metadata>"
            : ""
        // Fixed upstream reference vector: WGS(39.915,116.404) → GCJ sample.
        // These are formula fixtures, not live or surveyed GPS observations.
        let latitude = markedWGS84 ? "39.915" : "39.91640428150164"
        let longitude = markedWGS84 ? "116.404" : "116.41024449916938"
        let data = Data("""
        <gpx version="1.1" creator="fixture" xmlns="http://www.topografix.com/GPX/1/1" xmlns:shuttermap="https://lancet.studio/shuttermap/1">
        \(metadata)<trk><trkseg><trkpt lat="\(latitude)" lon="\(longitude)">
        <time>2026-09-08T01:02:03Z</time><ele>10</ele>
        </trkpt></trkseg></trk></gpx>
        """.utf8)
        do {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("Coordinate-\(UUID().uuidString).gpx")
            try data.write(to: url)
            if presentation.present(url: url) {
                fixtureURL = url
                sourceBytes = data
                result = "choosing"
            }
        } catch {
            result = "error: \(error.localizedDescription)"
        }
    }
}
#endif
