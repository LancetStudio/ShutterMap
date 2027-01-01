import Foundation
@testable import ShutterMap
import XCTest

final class PlatformResourceRegressionTests: XCTestCase {
    private static let locationUsageKeys = [
        "NSLocationWhenInUseUsageDescription",
        "NSLocationAlwaysAndWhenInUseUsageDescription"
    ]

    func testMacGPXRoutingRegistersBothAnExistingMainWindowAndAColdLaunchScene() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(contentsOf: repository.appendingPathComponent(
            "ShutterMap/App/ShutterMapApp.swift"
        ), encoding: .utf8)
        let mainScene = try XCTUnwrap(app.range(of: "WindowGroup {"))
        let settingsScene = try XCTUnwrap(app.range(of: "Window(\"ShutterMap 设置\","))
        XCTAssertTrue(app[mainScene.upperBound..<settingsScene.lowerBound].contains(
            ".handlesExternalEvents(matching:"
        ))
        let root = try XCTUnwrap(app.range(of: "private var appContent: some View {"))
        let environments = try XCTUnwrap(app.range(of: ".environmentObject(store)",
                                                  range: root.upperBound..<app.endIndex))
        let routingBlock = app[root.upperBound..<environments.lowerBound]
        XCTAssertTrue(routingBlock.contains(
            ".handlesExternalEvents(preferring: Set([\"*\"]), allowing: Set([\"*\"]))"
        ))
        XCTAssertTrue(routingBlock.contains("allowing: Set([\"*\"])"))
    }

    func testPlatformInfoPlistSourcesKeepLocationUsageIOSOnly() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let resources = repository.appendingPathComponent("ShutterMap/Resources")

        for locale in ["en", "zh-Hans"] {
            let ios = try stringsDictionary(
                at: resources.appendingPathComponent("\(locale).lproj/InfoPlist.strings")
            )
            let macOS = try stringsDictionary(
                at: resources.appendingPathComponent(
                    "macOS/\(locale).lproj/InfoPlist.strings"
                )
            )

            for key in Self.locationUsageKeys {
                XCTAssertFalse(try XCTUnwrap(ios[key]).isEmpty, "Missing iOS \(locale) \(key)")
                XCTAssertNil(macOS[key], "macOS \(locale) must not contain \(key)")
            }
            XCTAssertFalse(try XCTUnwrap(macOS["NSPhotoLibraryUsageDescription"]).isEmpty)
            XCTAssertFalse(try XCTUnwrap(macOS["NSPhotoLibraryAddUsageDescription"]).isEmpty)

            let mediaWords = locale == "en"
                ? ["photo", "video"]
                : ["照片", "视频"]
            for dictionary in [ios, macOS] {
                let readCopy = try XCTUnwrap(dictionary["NSPhotoLibraryUsageDescription"])
                let addCopy = try XCTUnwrap(dictionary["NSPhotoLibraryAddUsageDescription"])
                for word in mediaWords {
                    XCTAssertTrue(
                        readCopy.localizedCaseInsensitiveContains(word),
                        "\(locale) Photos read permission must mention \(word)."
                    )
                    XCTAssertTrue(
                        addCopy.localizedCaseInsensitiveContains(word),
                        "\(locale) Photos add permission must mention \(word)."
                    )
                }
            }
        }
    }

    func testBaseInfoPlistsMatchChinesePermissionFallbacks() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let resources = repository.appendingPathComponent("ShutterMap/Resources")
        let iosBase = try plistDictionary(
            at: repository.appendingPathComponent("Config/Info.plist")
        )
        let phoneModes = try XCTUnwrap(iosBase["UIBackgroundModes"] as? [String])
        let iPadModes = try XCTUnwrap(iosBase["UIBackgroundModes~ipad"] as? [String])
        XCTAssertTrue(phoneModes.contains("location"))
        XCTAssertEqual(Set(iPadModes), ["fetch", "remote-notification"])
        let macOSBase = try plistDictionary(
            at: repository.appendingPathComponent("Config/Info-macOS.plist")
        )
        let iosChinese = try stringsDictionary(
            at: resources.appendingPathComponent("zh-Hans.lproj/InfoPlist.strings")
        )
        let macOSChinese = try stringsDictionary(
            at: resources.appendingPathComponent(
                "macOS/zh-Hans.lproj/InfoPlist.strings"
            )
        )

        for key in Self.locationUsageKeys {
            XCTAssertEqual(iosBase[key] as? String, iosChinese[key])
            XCTAssertNil(macOSBase[key])
        }
        for key in [
            "NSPhotoLibraryUsageDescription",
            "NSPhotoLibraryAddUsageDescription"
        ] {
            XCTAssertEqual(iosBase[key] as? String, iosChinese[key])
            XCTAssertEqual(macOSBase[key] as? String, macOSChinese[key])
        }
    }

    func testProjectFiltersEachInfoPlistStringsVariantByPlatform() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let project = try String(
            contentsOf: repository.appendingPathComponent(
                "ShutterMap.xcodeproj/project.pbxproj"
            ),
            encoding: .utf8
        )

        XCTAssertTrue(project.contains(
            "InfoPlist.strings (iOS) in Resources */ = {isa = PBXBuildFile; "
                + "fileRef = A10000000000000000000220 /* InfoPlist.strings (iOS) */; "
                + "platformFilters = (ios, ); };"
        ))
        XCTAssertTrue(project.contains(
            "InfoPlist.strings (macOS) in Resources */ = {isa = PBXBuildFile; "
                + "fileRef = A1000000000000000000022D /* InfoPlist.strings (macOS) */; "
                + "platformFilters = (macos, ); };"
        ))
        let buildVersionRegex = try NSRegularExpression(
            pattern: #"CURRENT_PROJECT_VERSION = ([0-9]+);"#
        )
        let projectRange = NSRange(project.startIndex..<project.endIndex, in: project)
        let buildVersions = buildVersionRegex.matches(in: project, range: projectRange)
            .compactMap { match -> String? in
                guard let range = Range(match.range(at: 1), in: project) else { return nil }
                return String(project[range])
            }

        XCTAssertEqual(buildVersions.count, 2)
        XCTAssertEqual(Set(buildVersions).count, 1)
        let buildVersion = try XCTUnwrap(buildVersions.first.flatMap(Int.init))
        XCTAssertGreaterThan(buildVersion, 0)
    }

    func testBuiltHostBundleResolvesOnlyPlatformAppropriateLocationUsageKeys() {
        let bundle = Bundle.main
        #if os(macOS)
        for key in Self.locationUsageKeys {
            XCTAssertNil(bundle.infoDictionary?[key], "macOS base Info.plist contains \(key)")
            XCTAssertNil(
                bundle.localizedInfoDictionary?[key],
                "macOS localizedInfoDictionary contains \(key)"
            )
            XCTAssertNil(
                bundle.object(forInfoDictionaryKey: key),
                "macOS Bundle lookup resolves \(key)"
            )
        }
        #elseif os(iOS)
        for key in Self.locationUsageKeys {
            XCTAssertFalse(
                (bundle.infoDictionary?[key] as? String)?.isEmpty ?? true,
                "iOS base Info.plist is missing \(key)"
            )
            XCTAssertFalse(
                (bundle.localizedInfoDictionary?[key] as? String)?.isEmpty ?? true,
                "iOS localizedInfoDictionary is missing \(key)"
            )
            XCTAssertFalse(
                (bundle.object(forInfoDictionaryKey: key) as? String)?.isEmpty ?? true,
                "iOS Bundle lookup is missing \(key)"
            )
        }
        #endif
    }

    func testBackgroundSchedulerDropsTrackedDateBeforeReplacementSubmission() throws {
        let source = try sourceText(at: "ShutterMap/App/BackgroundScheduler.swift")

        XCTAssertTrue(source.contains(
            """
                    BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.identifier)
                    // The system request is gone before the replacement is submitted.
                    // Drop the in-memory mirror at the same boundary so a submit failure
                    // cannot make a later pass believe the cancelled request still exists.
                    submittedEarliestDate = nil
                    let request = BGAppRefreshTaskRequest(identifier: Self.identifier)
            """
        ))
    }

    func testPendingGPXMutationCompactionDropsNonFiniteDates() {
        let valid = Date(timeIntervalSince1970: 1_728_000)
        let compacted = DailyGPXPlan.compactedMutationTimestamps([
            valid,
            Date(timeIntervalSince1970: .nan),
            Date(timeIntervalSince1970: .infinity),
            Date(timeIntervalSince1970: -.infinity),
            Date(timeIntervalSince1970: .greatestFiniteMagnitude),
            Date(timeIntervalSince1970: -.greatestFiniteMagnitude)
        ])

        XCTAssertEqual(compacted, [valid])
    }

    private func sourceText(at relativePath: String) throws -> String {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(
            contentsOf: repository.appendingPathComponent(relativePath),
            encoding: .utf8
        )
    }

    private func stringsDictionary(at url: URL) throws -> [String: String] {
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: String]
        )
    }

    private func plistDictionary(at url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any]
        )
    }
}
