import Foundation
import Testing
@testable import QuilloreCore

@Suite("AutoExportBibScheduler")
struct AutoExportBibSchedulerTests {
    private actor AsyncGate {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if opened { return }
            await withCheckedContinuation { continuation in
                if opened {
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                }
            }
        }

        func open() {
            opened = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending {
                waiter.resume()
            }
        }
    }

    private actor ExportProbe {
        private var active = 0
        private var maxActive = 0
        private var totalPasses = 0
        private var passesByPath: [String: Int] = [:]
        private var startWaiters: [Int: [CheckedContinuation<Void, Never>]] = [:]

        func enter(vaultRoot: URL) -> Int {
            active += 1
            if active > maxActive {
                maxActive = active
            }
            totalPasses += 1
            let pass = totalPasses
            let key = vaultRoot.standardizedFileURL.path
            passesByPath[key, default: 0] += 1

            if let waiters = startWaiters.removeValue(forKey: pass) {
                for waiter in waiters {
                    waiter.resume()
                }
            }
            return pass
        }

        func exit() {
            active = max(0, active - 1)
        }

        func waitForPassToStart(_ pass: Int) async {
            if totalPasses >= pass { return }
            await withCheckedContinuation { continuation in
                if totalPasses >= pass {
                    continuation.resume()
                } else {
                    startWaiters[pass, default: []].append(continuation)
                }
            }
        }

        func snapshot() -> (maxActive: Int, totalPasses: Int, passesByPath: [String: Int]) {
            (maxActive, totalPasses, passesByPath)
        }
    }

    private func makeTempVault(prefix: String = "quillore-autoexport") throws -> (root: URL, configDir: URL, store: LibraryStore) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("vault", isDirectory: true)
        let configDir = base.appendingPathComponent("config", isDirectory: true)
        try EmptyLibrary.create(at: root)
        let store = try LibraryStore.shared(vaultRoot: root)
        return (root, configDir, store)
    }

    @Test func rapidScheduleCallsCoalesceViaDebounceTimer() async throws {
        let vaultRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-debounce-timer-\(UUID().uuidString)", isDirectory: true)

        let probe = ExportProbe()
        let scheduler = AutoExportBibScheduler(
            debounceDelay: .milliseconds(150)
        ) { url in
            _ = await probe.enter(vaultRoot: url)
            await probe.exit()
        }

        // Default debounce delay contract matches Windows AutoExportBibScheduler (300ms).
        #expect(AutoExportBibScheduler.defaultDebounceDelay == .milliseconds(300))

        for _ in 0..<20 {
            await scheduler.schedule(vaultRoot: vaultRoot)
        }

        // Wait deterministically for the natural trailing debounce pass without relying on fixed sleeps.
        await probe.waitForPassToStart(1)
        await scheduler.flush(vaultRoot: vaultRoot)

        let stats = await probe.snapshot()
        #expect(stats.maxActive == 1)
        #expect(stats.totalPasses == 1)
    }

    @Test func rapidScheduleCallsCoalesceIntoSinglePassAndMatchDirectExport() async throws {
        let (root, configDir, store) = try makeTempVault(prefix: "quillore-coalesce")
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }

        let bibPath = root.deletingLastPathComponent().appendingPathComponent("exports/refs.bib").path
        let directBibPath = root.deletingLastPathComponent().appendingPathComponent("exports/direct.bib").path

        let cfg = QuilloreUserConfigStore(directory: configDir)
        try cfg.setAutoExportBibRule(AutoExportBibRule(collectionKey: "all", outputPath: bibPath, enabled: true))

        let itemKey = try store.createItem(CreateItemInput(
            itemType: "journalArticle",
            title: "Initial Coalesce Paper",
            authors: ["Ada Lovelace"],
            year: 2025,
            venue: "JMLR"
        ))

        let scheduler = AutoExportBibScheduler(
            debounceDelay: .seconds(5),
            configDirectory: configDir
        )

        for revision in 1...20 {
            try store.updateItem(key: itemKey, patch: UpdateItemInput(title: "Coalesced Revision \(revision)"))
            await scheduler.schedule(vaultRoot: root)
        }

        await scheduler.flush(vaultRoot: root)

        let passes = await scheduler.exportPassCount
        #expect(passes >= 1 && passes <= 2)

        let scheduledContent = try String(contentsOfFile: bibPath, encoding: .utf8)
        #expect(scheduledContent.contains("Coalesced Revision 20"))
        #expect(!scheduledContent.contains("Coalesced Revision 1}"))

        // Verify exact parity with direct AutoExportBibRunner.exportAll.
        let directCfgDir = root.deletingLastPathComponent().appendingPathComponent("direct-config", isDirectory: true)
        let directCfg = QuilloreUserConfigStore(directory: directCfgDir)
        try directCfg.setAutoExportBibRule(AutoExportBibRule(collectionKey: "all", outputPath: directBibPath, enabled: true))
        _ = AutoExportBibRunner.exportAll(vaultRoot: root, configDirectory: directCfgDir)
        let directContent = try String(contentsOfFile: directBibPath, encoding: .utf8)
        #expect(scheduledContent == directContent)
    }

    @Test func midExportTriggersRunSingleFlightAndExactlyOneTrailingPass() async throws {
        let vaultRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-sf-\(UUID().uuidString)", isDirectory: true)

        let probe = ExportProbe()
        let allowFirstFinish = AsyncGate()

        let scheduler = AutoExportBibScheduler(
            debounceDelay: .milliseconds(20)
        ) { url in
            let pass = await probe.enter(vaultRoot: url)
            if pass == 1 {
                await allowFirstFinish.wait()
            }
            await probe.exit()
        }

        await scheduler.schedule(vaultRoot: vaultRoot)
        await probe.waitForPassToStart(1)

        // Fire 5 triggers while pass 1 is actively running.
        for _ in 0..<5 {
            await scheduler.schedule(vaultRoot: vaultRoot)
        }

        await allowFirstFinish.open()
        await scheduler.flush(vaultRoot: vaultRoot)

        let stats = await probe.snapshot()
        #expect(stats.maxActive == 1)
        #expect(stats.totalPasses == 2)
    }

    @Test func flushWaitsForBothActiveAndPendingTrailingPasses() async throws {
        let vaultRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-flush-\(UUID().uuidString)", isDirectory: true)

        let probe = ExportProbe()
        let allowPass1 = AsyncGate()
        let allowPass2 = AsyncGate()

        let scheduler = AutoExportBibScheduler(
            debounceDelay: .milliseconds(25)
        ) { url in
            let pass = await probe.enter(vaultRoot: url)
            if pass == 1 {
                await allowPass1.wait()
            } else if pass == 2 {
                await allowPass2.wait()
            }
            await probe.exit()
        }

        await scheduler.schedule(vaultRoot: vaultRoot)
        await probe.waitForPassToStart(1)

        // Schedule a trailing pass while pass 1 is active.
        await scheduler.schedule(vaultRoot: vaultRoot)

        let flushTask = Task {
            await scheduler.flush(vaultRoot: vaultRoot)
        }

        // Release pass 1; pass 2 must start before flush completes.
        await allowPass1.open()
        await probe.waitForPassToStart(2)

        let midStats = await probe.snapshot()
        #expect(midStats.totalPasses == 2)
        #expect(midStats.maxActive == 1)

        // Release pass 2; flush must now complete cleanly.
        await allowPass2.open()
        await flushTask.value

        let finalStats = await probe.snapshot()
        #expect(finalStats.totalPasses == 2)
    }

    @Test func cancelPendingDropsUnstartedWorkOnVaultSwitch() async throws {
        let vaultA = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-cancel-a-\(UUID().uuidString)", isDirectory: true)
        let vaultB = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-cancel-b-\(UUID().uuidString)", isDirectory: true)

        let probe = ExportProbe()
        let scheduler = AutoExportBibScheduler(
            debounceDelay: .seconds(5)
        ) { url in
            _ = await probe.enter(vaultRoot: url)
            await probe.exit()
        }

        await scheduler.schedule(vaultRoot: vaultA)
        await scheduler.schedule(vaultRoot: vaultB)

        // Cancel pending export for vaultA (e.g. user switched away from vaultA).
        await scheduler.cancelPending(vaultRoot: vaultA)

        await scheduler.flush()
        await Task.yield()

        let stats = await probe.snapshot()
        #expect(stats.passesByPath[vaultA.standardizedFileURL.path, default: 0] == 0)
        #expect(stats.passesByPath[vaultB.standardizedFileURL.path, default: 0] == 1)
    }

    @Test func nonBibTeXMutationsScheduleZeroAutoExportPasses() async throws {
        let nonBibMethods = [
            "items.updateState",
            "notes.save",
            "notes.delete",
            "attachments.addLink",
            "attachments.rename",
            "attachments.setPrimary",
            "attachments.delete",
            "tags.rename",
            "tags.delete",
            "collections.create",
            "collections.rename",
        ]
        for method in nonBibMethods {
            #expect(!AutoExportBibMutationPolicy.triggersAutoExport(forMethod: method))
        }

        let bibMethods = [
            "items.create",
            "items.update",
            "items.trash",
            "items.restore",
            "items.purge",
            "items.organize",
            "items.batchOrganize",
            "items.ingest",
            "items.refreshMetadata",
            "collections.delete",
        ]
        for method in bibMethods {
            #expect(AutoExportBibMutationPolicy.triggersAutoExport(forMethod: method))
        }

        // End-to-end vault verification mirroring Windows AutoExportBibSchedulerTests.
        let (root, configDir, store) = try makeTempVault(prefix: "quillore-nonbib")
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }

        let bibPath = root.deletingLastPathComponent().appendingPathComponent("exports/state-check.bib").path
        let cfg = QuilloreUserConfigStore(directory: configDir)
        try cfg.setAutoExportBibRule(AutoExportBibRule(collectionKey: "all", outputPath: bibPath, enabled: true))

        let itemKey = try store.createItem(CreateItemInput(
            itemType: "journalArticle",
            title: "State Toggle Paper",
            authors: ["Grace Hopper"],
            year: 2025
        ))
        _ = AutoExportBibRunner.exportAll(vaultRoot: root, configDirectory: configDir)
        let beforeText = try String(contentsOfFile: bibPath, encoding: .utf8)

        let scheduler = AutoExportBibScheduler(
            debounceDelay: .milliseconds(50),
            configDirectory: configDir
        )

        func applyBridgeMutation(method: String, _ work: () throws -> Void) async throws {
            try work()
            if AutoExportBibMutationPolicy.triggersAutoExport(forMethod: method) {
                await scheduler.schedule(vaultRoot: root)
            }
        }

        try await applyBridgeMutation(method: "items.updateState") {
            try store.updateItemState(
                key: itemKey,
                starred: true,
                readStatus: .set("reading"),
                coverAnnotationKey: .set("ANN_STATE")
            )
        }
        var savedNoteKey: String?
        try await applyBridgeMutation(method: "notes.save") {
            let saved = try store.saveNote(itemKey: itemKey, noteKey: nil, markdown: "# Reading notes")
            savedNoteKey = saved.noteKey
        }
        if let noteKey = savedNoteKey {
            try await applyBridgeMutation(method: "notes.delete") {
                try store.deleteNote(noteKey: noteKey)
            }
        }
        try await applyBridgeMutation(method: "collections.create") {
            _ = try store.createCollection(name: "Empty Collection", parentKey: nil)
        }

        await scheduler.flush(vaultRoot: root)
        try await Task.sleep(for: .milliseconds(100))

        #expect(await scheduler.exportPassCount == 0)
        let afterText = try String(contentsOfFile: bibPath, encoding: .utf8)
        #expect(afterText == beforeText)
    }

    @Test func refreshMetadataApplySchedulesOnePassAndBatchIngestCoalesces() async throws {
        let (root, configDir, store) = try makeTempVault(prefix: "quillore-bridge-flow")
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }

        let bibPath = root.deletingLastPathComponent().appendingPathComponent("exports/bridge.bib").path
        let cfg = QuilloreUserConfigStore(directory: configDir)
        try cfg.setAutoExportBibRule(AutoExportBibRule(collectionKey: "all", outputPath: bibPath, enabled: true))

        let itemKey = try store.createItem(CreateItemInput(
            itemType: "preprint",
            title: "Preprint Title",
            authors: ["Alan Turing"],
            year: 2024
        ))

        let scheduler = AutoExportBibScheduler(
            debounceDelay: .seconds(5),
            configDirectory: configDir
        )

        // 1. items.refreshMetadata(apply: true): EditBridge updates metadata without direct export;
        //    QuilloreBridge.mutate schedules a single pass.
        try store.updateItem(key: itemKey, patch: UpdateItemInput(itemType: "conferencePaper", title: "Published Title", venue: "ICLR"))
        if AutoExportBibMutationPolicy.triggersAutoExport(forMethod: "items.refreshMetadata") {
            await scheduler.schedule(vaultRoot: root)
        }
        await scheduler.flush(vaultRoot: root)

        #expect(await scheduler.exportPassCount == 1)
        let refreshedBib = try String(contentsOfFile: bibPath, encoding: .utf8)
        #expect(refreshedBib.contains("Published Title"))

        // 2. Concurrent 2-worker batch ingest of 20 files (mirroring IngestQueueManager):
        let passesBeforeBatch = await scheduler.exportPassCount
        let batchCount = 20
        try await withThrowingTaskGroup(of: Void.self) { group in
            for worker in 0..<2 {
                group.addTask {
                    let workerStore = try LibraryStore.shared(vaultRoot: root)
                    for idx in stride(from: worker, to: batchCount, by: 2) {
                        let bibEntry = """
                        @article{BatchAuthor2025Paper\(idx),
                          title = {Batch Ingest Paper \(idx)},
                          author = {Batch Author \(idx)},
                          journal = {BatchConf},
                          year = {2025}
                        }
                        """
                        _ = try workerStore.importBibTeX(content: bibEntry)
                        await scheduler.schedule(vaultRoot: root)
                    }
                }
            }
            try await group.waitForAll()
        }

        await scheduler.flush(vaultRoot: root)
        let batchPasses = (await scheduler.exportPassCount) - passesBeforeBatch
        #expect(batchPasses >= 1 && batchPasses < batchCount)

        let finalBib = try String(contentsOfFile: bibPath, encoding: .utf8)
        for idx in 0..<batchCount {
            #expect(finalBib.contains("Batch Ingest Paper \(idx)"))
        }
    }

    @Test func beforeAndAfterBenchmarkOn1000ItemVaultWithTwoRules() async throws {
        let (root, configDir, store) = try makeTempVault(prefix: "quillore-bench-1000")
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }

        let subsetCol = try store.createCollection(name: "Selected", parentKey: nil)

        // Seed 1,000 items (half in `subsetCol`) using BibTeX batch import for realistic benchmark setup.
        var seedEntries: [String] = []
        seedEntries.reserveCapacity(1000)
        for i in 1...1000 {
            seedEntries.append("""
            @article{BenchAuthor\(i)2025,
              title = {Benchmark Paper \(i)},
              author = {Author \(i)},
              journal = {Bench Journal},
              year = {2025}
            }
            """)
        }
        let subsetSummary = try store.importBibTeX(
            content: seedEntries[0..<500].joined(separator: "\n\n"),
            collectionKeys: [subsetCol.key]
        )
        _ = try store.importBibTeX(
            content: seedEntries[500..<1000].joined(separator: "\n\n")
        )
        let targetItemKey = try #require(subsetSummary.itemKeys.first)

        let exportDir = root.deletingLastPathComponent().appendingPathComponent("bench-exports", isDirectory: true)
        let beforeAllPath = exportDir.appendingPathComponent("before-all.bib").path
        let beforeSubPath = exportDir.appendingPathComponent("before-sub.bib").path
        let afterAllPath = exportDir.appendingPathComponent("after-all.bib").path
        let afterSubPath = exportDir.appendingPathComponent("after-sub.bib").path

        let beforeCfgDir = configDir.appendingPathComponent("before", isDirectory: true)
        let beforeCfg = QuilloreUserConfigStore(directory: beforeCfgDir)
        try beforeCfg.setAutoExportBibRule(AutoExportBibRule(collectionKey: "all", outputPath: beforeAllPath, enabled: true))
        try beforeCfg.setAutoExportBibRule(AutoExportBibRule(collectionKey: subsetCol.key, outputPath: beforeSubPath, enabled: true))

        // --- Before (un-debounced per-mutation and per-import AutoExportBibRunner.exportAll) ---
        var beforePasses = 0
        let beforeStart = ContinuousClock.now
        for edit in 1...20 {
            try store.updateItem(key: targetItemKey, patch: UpdateItemInput(title: "Benchmark Edit \(edit)"))
            _ = AutoExportBibRunner.exportAll(vaultRoot: root, configDirectory: beforeCfgDir)
            beforePasses += 1
        }
        for batchIdx in 1...10 {
            let entry = """
            @inproceedings{BenchImportBefore\(batchIdx),
              title = {Batch Import Item \(batchIdx)},
              author = {Importer \(batchIdx)},
              booktitle = {BenchConf},
              year = {2026}
            }
            """
            _ = try store.importBibTeX(content: entry, collectionKeys: [subsetCol.key])
            _ = AutoExportBibRunner.exportAll(vaultRoot: root, configDirectory: beforeCfgDir)
            beforePasses += 1
        }
        let beforeElapsed = ContinuousClock.now - beforeStart

        // --- After (debounced single-flight AutoExportBibScheduler) ---
        let afterCfgDir = configDir.appendingPathComponent("after", isDirectory: true)
        let afterCfg = QuilloreUserConfigStore(directory: afterCfgDir)
        try afterCfg.setAutoExportBibRule(AutoExportBibRule(collectionKey: "all", outputPath: afterAllPath, enabled: true))
        try afterCfg.setAutoExportBibRule(AutoExportBibRule(collectionKey: subsetCol.key, outputPath: afterSubPath, enabled: true))

        let scheduler = AutoExportBibScheduler(
            debounceDelay: .seconds(5),
            configDirectory: afterCfgDir
        )

        let afterStart = ContinuousClock.now
        for edit in 1...20 {
            try store.updateItem(key: targetItemKey, patch: UpdateItemInput(title: "Benchmark Edit \(edit)"))
            await scheduler.schedule(vaultRoot: root)
        }
        for batchIdx in 1...10 {
            let entry = """
            @inproceedings{BenchImportAfter\(batchIdx),
              title = {Batch Import Item \(batchIdx)},
              author = {Importer \(batchIdx)},
              booktitle = {BenchConf},
              year = {2026}
            }
            """
            _ = try store.importBibTeX(content: entry, collectionKeys: [subsetCol.key])
            await scheduler.schedule(vaultRoot: root)
        }
        await scheduler.flush(vaultRoot: root)
        let afterElapsed = ContinuousClock.now - afterStart
        let afterPasses = await scheduler.exportPassCount

        // Verify exact output parity with direct exportAll at the end of the burst.
        let verifyCfgDir = configDir.appendingPathComponent("verify", isDirectory: true)
        let verifyAllPath = exportDir.appendingPathComponent("verify-all.bib").path
        let verifySubPath = exportDir.appendingPathComponent("verify-sub.bib").path
        let verifyCfg = QuilloreUserConfigStore(directory: verifyCfgDir)
        try verifyCfg.setAutoExportBibRule(AutoExportBibRule(collectionKey: "all", outputPath: verifyAllPath, enabled: true))
        try verifyCfg.setAutoExportBibRule(AutoExportBibRule(collectionKey: subsetCol.key, outputPath: verifySubPath, enabled: true))
        _ = AutoExportBibRunner.exportAll(vaultRoot: root, configDirectory: verifyCfgDir)

        #expect(beforePasses == 30)
        #expect(afterPasses >= 1 && afterPasses < beforePasses)
        #expect(try String(contentsOfFile: afterAllPath, encoding: .utf8) == String(contentsOfFile: verifyAllPath, encoding: .utf8))
        #expect(try String(contentsOfFile: afterSubPath, encoding: .utf8) == String(contentsOfFile: verifySubPath, encoding: .utf8))

        print("[AutoExportBib Benchmark] 1000 items, 2 rules, 20 edits + 10 imports: before=\(beforePasses) passes (\(beforeElapsed)), after=\(afterPasses) passes (\(afterElapsed))")
    }
}
