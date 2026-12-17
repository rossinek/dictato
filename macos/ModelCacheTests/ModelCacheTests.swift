import XCTest

final class ModelCacheTests: XCTestCase {
    private var root: URL!
    private var cacheURL: URL!
    private var backupURL: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelCacheTests-\(UUID().uuidString)", isDirectory: true)
        cacheURL = root.appendingPathComponent("cache", isDirectory: true)
        backupURL = root.appendingPathComponent("backup", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheURL, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeCache(copiesData: Bool = false, osBuild: String = "26B1") -> CompiledModelCache {
        CompiledModelCache(
            cache: cacheURL, backup: backupURL, osBuild: osBuild, copiesData: copiesData, settleInterval: 0
        )
    }

    private func write(_ text: String, to path: String, in base: URL) throws {
        let url = base.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func read(_ path: String, in base: URL) -> String? {
        (try? Data(contentsOf: base.appendingPathComponent(path))).map { String(decoding: $0, as: UTF8.self) }
    }

    /// What the system's purge leaves behind: folders without files.
    private func purge(_ base: URL) throws {
        let enumerator = FileManager.default.enumerator(at: base, includingPropertiesForKeys: [.isRegularFileKey])!
        for case let url as URL in enumerator
        where (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true {
            try FileManager.default.removeItem(at: url)
        }
    }

    private let weights = "26B1/MODEL/AAAA.bundle/H15S.bundle/main/weights.bin"
    private let program = "26B1/MODEL/AAAA.bundle/H15S.bundle/H15S.e5"

    func testRestoresPurgedBundle() throws {
        try write("weights", to: weights, in: cacheURL)
        try write("program", to: program, in: cacheURL)
        try write("hash", to: "26B1/MODEL/model.milhash", in: cacheURL)
        XCTAssertEqual(makeCache().backUp().backedUp, 1)

        try purge(cacheURL)
        XCTAssertNil(read(weights, in: cacheURL))

        XCTAssertEqual(makeCache().restore(), .init(restored: 1))
        XCTAssertEqual(read(weights, in: cacheURL), "weights")
        XCTAssertEqual(read(program, in: cacheURL), "program")
        XCTAssertEqual(read("26B1/MODEL/model.milhash", in: cacheURL), "hash")
    }

    func testRestoresWhenCacheFolderIsGone() throws {
        try write("weights", to: weights, in: cacheURL)
        _ = makeCache().backUp()
        try FileManager.default.removeItem(at: cacheURL)

        XCTAssertEqual(makeCache().restore().restored, 1)
        XCTAssertEqual(read(weights, in: cacheURL), "weights")
    }

    func testLeavesBundleWithFilesAlone() throws {
        try write("weights", to: weights, in: cacheURL)
        try write("program", to: program, in: cacheURL)
        _ = makeCache().backUp()

        // Core ML is rebuilding the bundle: one file is back, with new content.
        try purge(cacheURL)
        try write("rebuilt", to: weights, in: cacheURL)

        XCTAssertEqual(makeCache().restore(), .init())
        XCTAssertEqual(read(weights, in: cacheURL), "rebuilt")
        XCTAssertNil(read(program, in: cacheURL))
    }

    func testBackupKeepsBundlePurgedFromCache() throws {
        try write("weights", to: weights, in: cacheURL)
        _ = makeCache().backUp()
        try purge(cacheURL)

        XCTAssertEqual(makeCache().backUp(), .init())
        XCTAssertEqual(read(weights, in: backupURL), "weights")
    }

    func testBackupIsRefreshedWhenBundleChanges() throws {
        try write("partial", to: weights, in: cacheURL)
        _ = makeCache().backUp()
        XCTAssertEqual(makeCache().backUp().backedUp, 0)

        try write("complete weights", to: weights, in: cacheURL)
        try write("program", to: program, in: cacheURL)
        XCTAssertEqual(makeCache().backUp().backedUp, 1)
        XCTAssertEqual(read(weights, in: backupURL), "complete weights")
        XCTAssertEqual(read(program, in: backupURL), "program")
    }

    func testSkipsBundleStillBeingWritten() throws {
        try write("weights", to: weights, in: cacheURL)
        var cache = makeCache()
        cache.settleInterval = 60

        XCTAssertEqual(cache.backUp().backedUp, 0)
        XCTAssertEqual(cache.backUp(now: Date().addingTimeInterval(120)).backedUp, 1)
    }

    func testRemovesBackupsOfOtherBuildsAndDroppedModels() throws {
        try write("weights", to: weights, in: cacheURL)
        try write("other", to: "26B1/DROPPED/BBBB.bundle/weights.bin", in: cacheURL)
        _ = makeCache().backUp()
        try write("old", to: "25A1/MODEL/AAAA.bundle/weights.bin", in: backupURL)
        try FileManager.default.removeItem(at: cacheURL.appendingPathComponent("26B1/DROPPED"))

        _ = makeCache().backUp()
        XCTAssertNil(read("25A1/MODEL/AAAA.bundle/weights.bin", in: backupURL))
        XCTAssertNil(read("26B1/DROPPED/BBBB.bundle/weights.bin", in: backupURL))
        XCTAssertEqual(read(weights, in: backupURL), "weights")
    }

    func testReportsPurgedBackup() throws {
        try write("weights", to: weights, in: cacheURL)
        _ = makeCache().backUp()
        try purge(backupURL)

        XCTAssertEqual(makeCache().restore(), .init(purgedBackups: 1))
        // The next pass copies the bundle again, this time as real data.
        XCTAssertEqual(makeCache(copiesData: true).backUp(), .init(backedUp: 1, purgedBackups: 1))
        XCTAssertEqual(read(weights, in: backupURL), "weights")
    }

    func testBackupSizeAndRemoval() throws {
        try write("12345", to: weights, in: cacheURL)
        try write("123", to: program, in: cacheURL)
        _ = makeCache(copiesData: true).backUp()
        XCTAssertEqual(makeCache().backupSize(), 8)

        makeCache().removeBackup()
        XCTAssertEqual(makeCache().backupSize(), 0)
        XCTAssertEqual(makeCache().restore(), .init())
    }

    func testFindsCompiledWeightsBySize() throws {
        let cpu = "26B1/ENC/A.bundle/H15S.bundle/main/main_bnns/bnns_program.bnnsir"
        let gpu = "26B1/ENC/B.bundle/H15S.bundle/main/main_mps_graph/main_mps_graph.mpsgraphpackage/resources.bin"
        try write(String(repeating: "c", count: 1_010), to: cpu, in: cacheURL)
        try write(String(repeating: "g", count: 999), to: gpu, in: cacheURL)
        try write(String(repeating: "x", count: 1_000), to: "26B1/ENC/C.tmp.1_2.bundle/main/main_bnns/bnns_program.bnnsir", in: cacheURL)
        try write(String(repeating: "o", count: 500), to: "26B1/OTHER/D.bundle/main/main_bnns/bnns_program.bnnsir", in: cacheURL)
        try write(String(repeating: "b", count: 1_000), to: "26B9/ENC/E.bundle/main/main_bnns/bnns_program.bnnsir", in: cacheURL)

        let found = makeCache().compiledWeightFiles(sizedLike: 1_000).map { $0.resolvingSymlinksInPath().path }
        XCTAssertEqual(found, [cpu, gpu].map { cacheURL.appendingPathComponent($0).resolvingSymlinksInPath().path })
    }
}
