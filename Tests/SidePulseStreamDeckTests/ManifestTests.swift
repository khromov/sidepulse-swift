import XCTest
import SidePulseCore
@testable import SidePulseStreamDeck

/// Pins what the Swift code, the manifest and the key settings page must agree on.
final class ManifestTests: XCTestCase {
    private let resources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources/StreamDeck", isDirectory: true)

    private func manifest() throws -> JSONValue {
        try JSONValue.parse(Data(contentsOf: resources.appendingPathComponent("manifest.json")))
    }

    func testIdentifiers() throws {
        let manifest = try manifest()
        let uuid = try XCTUnwrap(manifest["UUID"]?.stringValue)
        XCTAssertEqual(uuid, StreamDeckPlugin.uuid)
        let actions = try XCTUnwrap(manifest["Actions"]?.arrayValue)
        XCTAssertEqual(actions.compactMap { $0["UUID"]?.stringValue }, [StatusPlugin.actionUUID])
        XCTAssertTrue(StatusPlugin.actionUUID.hasPrefix(uuid + "."))
    }

    func testRequirements() throws {
        let manifest = try manifest()
        XCTAssertEqual(manifest["SDKVersion"]?.intValue, 3)
        let minimum = try XCTUnwrap(manifest["Software"]?["MinimumVersion"]?.stringValue)
        XCTAssertTrue(minimum.compare("6.9", options: .numeric) != .orderedAscending, minimum)
        XCTAssertEqual(manifest["Version"], .string("__VERSION__.0"), "build-app.sh fills in the app's version")
        XCTAssertEqual(manifest["Category"], manifest["Name"])
        XCTAssertEqual(manifest["OS"]?.arrayValue?.compactMap { $0["Platform"]?.stringValue }, ["mac"])
    }

    func testImagesAreTheGeneratedAssets() throws {
        let manifest = try manifest()
        let action = try XCTUnwrap(manifest["Actions"]?.arrayValue?.first)
        let referenced = [manifest["Icon"], manifest["CategoryIcon"], action["Icon"]] + (action["States"]?.arrayValue ?? []).map { $0["Image"] }
        XCTAssertEqual(Set(referenced.compactMap { $0?.stringValue }), Set(PluginAssets.all.map(\.path)))
    }

    func testCodePathAndPropertyInspector() throws {
        let manifest = try manifest()
        XCTAssertEqual(manifest["CodePath"], .string(StreamDeckPlugin.executableLink))
        let action = try XCTUnwrap(manifest["Actions"]?.arrayValue?.first)
        let inspector = try XCTUnwrap(action["PropertyInspectorPath"]?.stringValue)
        let html = try String(contentsOf: resources.appendingPathComponent(inspector), encoding: .utf8)
        XCTAssertTrue(html.contains("connectElgatoStreamDeckSocket"))
        for key in [KeySettings.providerKey, KeySettings.animateKey] {
            XCTAssertTrue(html.contains("settings.\(key)"), key)
        }
        for provider in HookProvider.allCases {
            XCTAssertTrue(html.contains("value=\"\(provider.rawValue)\""), provider.rawValue)
        }
    }
}
