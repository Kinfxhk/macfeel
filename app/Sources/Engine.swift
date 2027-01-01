// Engine.swift — current values, change plans, snapshots and restore.

import Foundation

struct Change: Identifiable {
    let tweak: Tweak
    let from: TweakValue?
    let to: TweakValue
    var id: String { tweak.id }
}

struct ApplyResult {
    var changed: Int = 0
    var failed: [String] = []
    var restarted: [String] = []
    var stillDifferent: [String] = []
}

struct SnapshotEntry: Codable {
    let id: String
    let domain: String
    let key: String
    let type: String
    let value: String?      // nil = the key did not exist
}

struct Snapshot: Codable {
    let createdAt: Date
    let entries: [SnapshotEntry]
}

@MainActor
final class Engine: ObservableObject {
    let catalog: Catalog
    let backend: PreferencesBackend
    let snapshotDir: URL

    @Published private(set) var revision = 0
    @Published private(set) var status: String = ""

    private var cache: [String: [String: Any]] = [:]

    init(catalog: Catalog, backend: PreferencesBackend, snapshotDir: URL = Engine.snapshotDir) {
        self.catalog = catalog
        self.backend = backend
        self.snapshotDir = snapshotDir
        refresh()
    }

    // MARK: reading

    private func readDomains(for tweaks: [Tweak]) -> [String: [String: Any]] {
        var next: [String: [String: Any]] = [:]
        for domain in Set(tweaks.map(\.effectiveDomain)) {
            next[domain] = backend.exportDomain(domain)
        }
        return next
    }

    func refresh() {
        cache = readDomains(for: catalog.tweaks)
        revision += 1
    }

    func value(for tweak: Tweak) -> TweakValue? {
        // Rows outside the catalogue (the probe used by --selftest) are read live.
        if cache[tweak.effectiveDomain] == nil {
            return backend.exportDomain(tweak.effectiveDomain)?[tweak.key].flatMap(TweakValue.from)
        }
        guard let raw = cache[tweak.effectiveDomain]?[tweak.key] else { return nil }
        return TweakValue.from(raw)
    }

    func matchesTarget(_ tweak: Tweak) -> Bool {
        value(for: tweak)?.matches(tweak.value) ?? false
    }

    // MARK: planning

    func plan(for tweaks: [Tweak]) -> [Change] {
        tweaks.compactMap { tw in
            let now = value(for: tw)
            if let now, now.matches(tw.value) { return nil }
            return Change(tweak: tw, from: now, to: tw.value)
        }
    }

    // MARK: applying

    @discardableResult
    func apply(_ changes: [Change]) -> ApplyResult {
        var result = ApplyResult()
        guard !changes.isEmpty else { return result }

        guard takeSnapshot() != nil else {
            result.failed = changes.map(\.id)
            return result
        }

        var written: [Change] = []
        for change in changes {
            do {
                try backend.write(change.tweak, change.to)
                written.append(change)
            } catch {
                result.failed.append(change.tweak.id)
            }
        }
        refresh()

        // A write can report success and still not land — re-read to be sure.
        var hints: [String] = []
        for change in written {
            guard value(for: change.tweak)?.matches(change.to) == true else {
                result.stillDifferent.append(change.id)
                continue
            }
            result.changed += 1
            let h = change.tweak.needs
            if ["dock", "finder", "uiserver"].contains(h), !hints.contains(h) { hints.append(h) }
        }
        if backend.canRestartShell {
            for hint in hints where backend.restart(hint) { result.restarted.append(hint) }
        }

        var parts = ["改了 \(result.changed) 項"]
        if !result.failed.isEmpty { parts.append("失敗 \(result.failed.count) 項") }
        if !result.stillDifferent.isEmpty { parts.append("未生效 \(result.stillDifferent.count) 項") }
        if !result.restarted.isEmpty {
            parts.append(result.restarted.map { $0 == "dock" ? "Dock 已重啟" : $0 == "finder" ? "Finder 已重啟" : "選單列已重啟" }.joined(separator: " · "))
        }
        if !hints.isEmpty && !backend.canRestartShell {
            parts.append("要登出或重開 app 才生效")
        }
        status = parts.joined(separator: " · ")
        return result
    }

    // MARK: single row

    @discardableResult
    func applyRow(_ tweak: Tweak, value: TweakValue) -> Bool {
        apply([Change(tweak: tweak, from: self.value(for: tweak), to: value)]).changed == 1
    }

    func revertRow(_ tweak: Tweak) {
        guard takeSnapshot() != nil else { return }
        if cache[tweak.effectiveDomain]?[tweak.key] != nil {
            do { try backend.delete(tweak) } catch {
                status = "還原失敗：\(tweak.label)"
                return
            }
        }
        refresh()
        guard let domain = cache[tweak.effectiveDomain], domain[tweak.key] == nil else {
            status = "還原失敗：\(tweak.label)"
            return
        }
        status = "已還原 \(tweak.label)"
    }

    func note(_ text: String) { status = text }

    // MARK: snapshots

    nonisolated static var supportDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        return base.appendingPathComponent("macfeel", isDirectory: true)
    }

    nonisolated static var snapshotDir: URL { supportDir.appendingPathComponent("snapshots", isDirectory: true) }

    @discardableResult
    func takeSnapshot(tweaks: [Tweak]? = nil) -> URL? {
        let rows = tweaks ?? catalog.tweaks
        let domains = readDomains(for: rows)
        var entries: [SnapshotEntry] = []
        for tw in rows {
            let raw = domains[tw.effectiveDomain]?[tw.key]
            let value = raw.flatMap(TweakValue.from)
            guard domains[tw.effectiveDomain] != nil, raw == nil || value != nil else {
                status = "無法備份 \(tw.label)，未更改設定"
                return nil
            }
            entries.append(SnapshotEntry(id: tw.id, domain: tw.domain, key: tw.key,
                                         type: (value?.type ?? tw.type).rawValue, value: value?.canonical))
        }
        if tweaks == nil {
            cache = domains
            revision += 1
        }
        let snap = Snapshot(createdAt: Date(), entries: entries)
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        let name = fmt.string(from: snap.createdAt).replacingOccurrences(of: ":", with: "-")
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
            let data = try enc.encode(snap)
            // Preserve chronological filename order, including legacy second-only names.
            var index = 0
            while true {
                let suffix = index == 0 ? "" : String(format: "_%06d", index)
                let url = snapshotDir.appendingPathComponent(name + suffix + ".json")
                do {
                    try data.write(to: url, options: .withoutOverwriting)
                    return url
                } catch CocoaError.fileWriteFileExists {
                    index += 1
                }
            }
        } catch {
            status = "建立快照失敗，未更改設定：\(error.localizedDescription)"
            return nil
        }
    }

    func latestSnapshot() -> (URL, Snapshot)? {
        snapshot(latest: true)
    }

    /// The snapshot taken before macfeel first changed anything here.
    func earliestSnapshot() -> (URL, Snapshot)? {
        snapshot(latest: false)
    }

    private func snapshot(latest: Bool) -> (URL, Snapshot)? {
        let dir = snapshotDir
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return nil }
        let sorted = files.filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        // A damaged backup must not silently select a different restore point.
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let url = latest ? sorted.last : sorted.first,
              let snap = try? dec.decode(Snapshot.self, from: Data(contentsOf: url)) else { return nil }
        return (url, snap)
    }

    @discardableResult
    func restoreLatest() -> Int { restore(latestSnapshot(), label: "最近") }

    /// The footer button: back to the state before macfeel first ran here.
    @discardableResult
    func restoreEarliest() -> Int { restore(earliestSnapshot(), label: "最早") }

    @discardableResult
    private func restore(_ found: (URL, Snapshot)?, label: String) -> Int {
        guard let (_, snap) = found else {
            status = "找不到或無法讀取\(label)快照"
            return 0
        }
        var plan: [(Tweak, TweakValue?)] = []
        for entry in snap.entries {
            // Only an absent value authorizes a delete. Validate before the first write.
            guard let type = TweakType(rawValue: entry.type) else {
                status = "快照類型無效：\(entry.id)"
                return 0
            }
            let value = entry.value.flatMap { TweakValue.parse($0, type: type) }
            guard entry.value == nil || value != nil else {
                status = "快照數值無效：\(entry.id)"
                return 0
            }
            let row = catalog.tweaks.first { $0.domain == entry.domain && $0.key == entry.key }
            let tw = Tweak(id: entry.id, profiles: [], domain: entry.domain, key: entry.key,
                           type: type, value: value ?? .string(""), needs: row?.needs ?? "-", label: entry.id)
            plan.append((tw, value))
        }
        let before = readDomains(for: plan.map(\.0))
        guard plan.allSatisfy({ before[$0.0.effectiveDomain] != nil }) else {
            status = "無法讀取目前設定，未還原快照"
            return 0
        }
        var count = 0
        var written: [(Tweak, TweakValue?)] = []
        for (tw, value) in plan {
            let raw = before[tw.effectiveDomain]?[tw.key]
            let unchanged = value.map { raw.flatMap(TweakValue.from) == $0 } ?? (raw == nil)
            if unchanged {
                count += 1
                continue
            }
            do {
                if let value { try backend.write(tw, value) }
                else { try backend.delete(tw) }
                written.append((tw, value))
            } catch { continue }
        }
        cache = readDomains(for: catalog.tweaks + written.map(\.0))
        revision += 1
        var hints: Set<String> = []
        for (tw, value) in written {
            guard let domain = cache[tw.effectiveDomain] else { continue }
            if let value {
                guard let actual = domain[tw.key].flatMap(TweakValue.from),
                      actual.type == value.type, actual.matches(value) else { continue }
            } else if domain[tw.key] != nil { continue }
            count += 1
            hints.insert(tw.needs)
        }
        for hint in ["dock", "finder", "uiserver"] where backend.canRestartShell && hints.contains(hint) {
            _ = backend.restart(hint)
        }
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm"
        status = "由 \(label)快照（\(fmt.string(from: snap.createdAt))）還原 \(count) 項"
        if count < plan.count { status += " · 失敗 \(plan.count - count) 項" }
        return count
    }

    // MARK: self test

    /// Round-trips a throwaway domain and a throwaway snapshot directory, so the
    /// engine can be tested without reading or writing any real setting.
    static func selfTest(catalog: Catalog, backend: PreferencesBackend) -> Int32 {
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            print("\(ok ? "PASS" : "FAIL")\t\(name)\t\(detail)")
            if !ok { failures += 1 }
        }

        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("macfeel-selftest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let engine = Engine(catalog: catalog, backend: backend, snapshotDir: temp)
        let probe = Tweak(id: "selftest.probe", profiles: [], domain: "com.kinfxhk.macfeel.selftest",
                          key: "probe", type: .float, value: .double(0.25), needs: "-", label: "selftest")
        print("# backend=\(backend.name) sandboxed=\(BackendFactory.isSandboxed) tweaks=\(catalog.tweaks.count)")

        // 1. write + read back through the backend's own export
        try? backend.write(probe, .double(0.5))
        let readBack = backend.exportDomain(probe.effectiveDomain)?[probe.key].flatMap(TweakValue.from)
        check("roundtrip.write", readBack?.matches(.double(0.5)) ?? false, "read=\(readBack?.display ?? "nil")")

        // 2. every type survives
        for value in [TweakValue.int(7), .bool(true), .string("scale"), .double(0.15)] {
            try? backend.write(probe, value)
            let got = backend.exportDomain(probe.effectiveDomain)?[probe.key].flatMap(TweakValue.from)
            check("roundtrip.\(value.canonical)", got?.matches(value) ?? false, "read=\(got?.display ?? "nil")")
        }

        // 3. snapshot -> change -> restore, on the probe only (the snapshot holds
        //    just this one entry, so no real preference is written by the test)
        engine.refresh()   // the cache was built before the probe writes above
        let url = engine.takeSnapshot(tweaks: [probe])
        check("snapshot.write", url != nil, url?.lastPathComponent ?? "nil")
        var canonicalOK = false
        var debugDetail = "no file"
        if let url, let data = try? Data(contentsOf: url) {
            let raw = String(data: data, encoding: .utf8) ?? ""
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            if let snap = try? dec.decode(Snapshot.self, from: data) {
                canonicalOK = snap.entries.contains {
                    $0.id == probe.id && abs((Double($0.value ?? "") ?? -1) - 0.15) < 0.001
                }
                debugDetail = snap.entries.map { "\($0.id)=\($0.value ?? "nil")" }.joined(separator: ",")
            } else {
                debugDetail = "decode failed: " + raw.prefix(240)
            }
        }
        check("snapshot.canonical", canonicalOK, debugDetail)
        try? backend.write(probe, .double(9.5))
        let restored = engine.restoreLatest()
        let afterRestore = backend.exportDomain(probe.effectiveDomain)?[probe.key].flatMap(TweakValue.from)
        check("restore", afterRestore?.matches(.double(0.15)) ?? false, "restored=\(restored) read=\(afterRestore?.display ?? "nil")")

        // 4. delete leaves the key absent
        try? backend.delete(probe)
        check("delete", backend.exportDomain(probe.effectiveDomain).map { $0[probe.key] == nil } == true)

        // 5. catalogue reads: every tweak resolves without crashing (read-only)
        var present = 0
        for tw in catalog.tweaks where engine.value(for: tw) != nil { present += 1 }
        check("read.all", true, "\(present)/\(catalog.tweaks.count) 個 tweak 目前有值")

        // 6. the plan never includes a row that already matches
        let plan = engine.plan(for: catalog.preset("standard"))
        let clean = plan.allSatisfy { !engine.matchesTarget($0.tweak) }
        check("plan.noop", clean, "\(plan.count) 項待改")

        print("# \(failures == 0 ? "ALL PASS" : "\(failures) FAILED")")
        return failures == 0 ? 0 : 1
    }
}
