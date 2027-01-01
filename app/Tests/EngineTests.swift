import XCTest
@testable import MacfeelEngine

private final class MemoryBackend: PreferencesBackend {
    let name = "memory"
    let canRestartShell = true
    var values: [String: [String: Any]] = [:]
    var restarts: [String] = []
    var ignoreWrites = false
    var failExport = false

    func exportDomain(_ domain: String) -> [String: Any]? { failExport ? nil : values[domain] ?? [:] }
    func write(_ tweak: Tweak, _ value: TweakValue) {
        if !ignoreWrites { values[tweak.effectiveDomain, default: [:]][tweak.key] = value.preferencesObject }
    }
    func delete(_ tweak: Tweak) {
        if !ignoreWrites { values[tweak.effectiveDomain]?[tweak.key] = nil }
    }
    func restart(_ hint: String) -> Bool { restarts.append(hint); return true }
}

final class EngineTests: XCTestCase {
    private let row = Tweak(id: "test", profiles: [], domain: "test.example", key: "key",
                            type: .int, value: .int(1), needs: "dock", label: "test")
    private let backend = MemoryBackend()
    private let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("build").appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    @MainActor private func engine() -> Engine {
        Engine(catalog: Catalog(tweaks: [row], i18n: [:], language: "en"), backend: backend, snapshotDir: dir)
    }

    @MainActor func testImmediateSnapshotsPreserveFirstAndLast() throws {
        let engine = engine()
        let first = try XCTUnwrap(engine.takeSnapshot())
        backend.write(row, .int(4))
        let last = try XCTUnwrap(engine.takeSnapshot())
        XCTAssertNotEqual(first, last)
        XCTAssertEqual(engine.earliestSnapshot()?.0, first)
        XCTAssertEqual(engine.latestSnapshot()?.0, last)
        XCTAssertEqual(engine.latestSnapshot()?.1.entries.first?.value, "4")
    }

    @MainActor func testFailedSnapshotBlocksApplyAndRevert() throws {
        try Data().write(to: dir)
        backend.write(row, .int(7))
        let engine = engine()
        XCTAssertNil(engine.takeSnapshot())
        let result = engine.apply(engine.plan(for: [row]))
        XCTAssertEqual(result.failed, [row.id])
        XCTAssertFalse(engine.applyRow(row, value: .int(3)))
        engine.revertRow(row)
        XCTAssertEqual(engine.value(for: row), .int(7))
        XCTAssertTrue(backend.restarts.isEmpty)
    }

    @MainActor func testCorruptOldestDoesNotRestoreAnotherBackup() throws {
        let engine = engine()
        let first = try XCTUnwrap(engine.takeSnapshot())
        backend.write(row, .int(3))
        _ = try XCTUnwrap(engine.takeSnapshot())
        try Data().write(to: first)
        backend.write(row, .int(9))
        XCTAssertEqual(engine.restoreEarliest(), 0)
        XCTAssertEqual(backend.values[row.domain]?[row.key] as? Int, 9)
    }

    @MainActor func testRestoresStoredTypesAndAbsence() throws {
        let engine = engine()
        for original in [TweakValue.int(9007199254740993), .double(2), .bool(true), .string("custom"), nil] {
            if let original { backend.write(row, original) } else { backend.delete(row) }
            engine.refresh()
            _ = try XCTUnwrap(engine.takeSnapshot())
            backend.write(row, .int(1))
            XCTAssertEqual(engine.restoreLatest(), 1)
            XCTAssertEqual(engine.value(for: row), original)
        }
    }

    @MainActor func testCustomRowVerifiesRequestedValue() {
        let engine = engine()
        let change = Change(tweak: row, from: nil, to: .int(4))
        XCTAssertTrue(engine.apply([change]).stillDifferent.isEmpty)
        backend.ignoreWrites = true
        let ignored = engine.apply([Change(tweak: row, from: .int(4), to: .int(1))])
        XCTAssertEqual(ignored.stillDifferent, [row.id])
        XCTAssertEqual(ignored.changed, 0)
        XCTAssertEqual(backend.restarts, ["dock"])
    }

    @MainActor func testMissingExportAndUnsupportedValuesBlockChanges() {
        let engine = engine()
        backend.failExport = true
        XCTAssertNil(engine.takeSnapshot())
        backend.failExport = false
        backend.values[row.domain] = [row.key: ["nested"]]
        XCTAssertEqual(engine.apply(engine.plan(for: [row])).failed, [row.id])
        XCTAssertEqual(backend.values[row.domain]?[row.key] as? [String], ["nested"])
    }

    @MainActor func testInvalidEntryCannotDeleteOrPartiallyRestore() throws {
        backend.write(row, .int(7))
        let engine = engine()
        let url = try XCTUnwrap(engine.takeSnapshot())
        let snap = Snapshot(createdAt: Date(), entries: [
            SnapshotEntry(id: row.id, domain: row.domain, key: row.key, type: "int", value: nil),
            SnapshotEntry(id: "bad", domain: row.domain, key: "other", type: "bool", value: "invalid")
        ])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(snap).write(to: url)
        XCTAssertEqual(engine.restoreLatest(), 0)
        XCTAssertEqual(engine.value(for: row), .int(7))
        XCTAssertTrue(backend.restarts.isEmpty)
    }

    @MainActor func testRestoreUsesSnapshotKeyAndDoesNotRestartForProbes() throws {
        let engine = engine()
        let probe = Tweak(id: row.id, profiles: [], domain: "test.probe", key: "old",
                          type: .string, value: .string("saved"), needs: "-", label: "old")
        backend.write(probe, probe.value)
        _ = try XCTUnwrap(engine.takeSnapshot(tweaks: [probe]))
        backend.delete(probe)
        backend.write(row, .int(7))
        XCTAssertEqual(engine.restoreLatest(), 1)
        XCTAssertEqual(engine.value(for: probe), probe.value)
        XCTAssertEqual(engine.value(for: row), .int(7))
        XCTAssertTrue(backend.restarts.isEmpty)
    }

    @MainActor func testFailedDeletionDoesNotReportSuccess() throws {
        let engine = engine()
        _ = try XCTUnwrap(engine.takeSnapshot())
        backend.write(row, .int(8))
        backend.ignoreWrites = true
        XCTAssertEqual(engine.restoreLatest(), 0)
        XCTAssertTrue(engine.status.contains("失敗"))
        engine.revertRow(row)
        XCTAssertTrue(engine.status.contains("失敗"))
        XCTAssertTrue(backend.restarts.isEmpty)
    }

    func testProcessExportsBinaryDataAndPropagatesErrors() throws {
        let data = try PropertyListSerialization.data(fromPropertyList: ["key": 4], format: .binary, options: 0)
        try data.write(to: dir.appendingPathExtension("plist"))
        defer { try? FileManager.default.removeItem(at: dir.appendingPathExtension("plist")) }
        let script = """
        #!/bin/sh
        /bin/dd if=/dev/zero bs=1024 count=512 >&2 2>/dev/null
        /bin/cat "$0.plist"
        [ "$1" = export ] && [ "$2" = test.example ]
        """
        try script.write(to: dir, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let cli = CLIBackend(defaults: dir.path)
        XCTAssertEqual(cli.exportDomain(row.domain)?[row.key] as? Int, 4)
        XCTAssertNil(cli.exportDomain("failed"))
        XCTAssertThrowsError(try cli.write(row, .int(2)))
        XCTAssertThrowsError(try cli.delete(row))
    }

    func testNumericDisplayDoesNotOverflow() {
        XCTAssertEqual(TweakValue.trim(.infinity), "inf")
        XCTAssertFalse(TweakValue.trim(Double(Int.max)).isEmpty)
        XCTAssertFalse(TweakValue.int(Int.max).matches(.int(Int.max - 1)))
    }

    func testBooleanDrift() {
        XCTAssertTrue(TweakValue.bool(true).matches(.int(1)))
        XCTAssertTrue(TweakValue.int(0).matches(.bool(false)))
        XCTAssertFalse(TweakValue.int(2).matches(.bool(true)))
    }
}
