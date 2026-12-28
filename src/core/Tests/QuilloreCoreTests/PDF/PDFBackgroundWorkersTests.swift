import CoreGraphics
import CoreText
import Foundation
import ImageIO
import PDFKit
import Testing
@testable import QuilloreCore

private final class WorkerThreadRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _invocations = 0
    private var _observedMainThread = false

    func recordCurrentThread() {
        let isMain = Thread.isMainThread
        lock.lock()
        _invocations += 1
        if isMain {
            _observedMainThread = true
        }
        lock.unlock()
    }

    var invocations: Int {
        lock.lock()
        defer { lock.unlock() }
        return _invocations
    }

    var observedMainThread: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _observedMainThread
    }
}

private enum PDFWorkerTestError: Error {
    case couldNotCreateContext
}

private func makeTextPDF(pageTexts: [String], pageSize: CGSize = CGSize(width: 612, height: 792)) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("quillore-pdf-worker-\(UUID().uuidString).pdf")
    var mediaBox = CGRect(origin: .zero, size: pageSize)
    guard let context = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else {
        throw PDFWorkerTestError.couldNotCreateContext
    }

    let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
    let attributes: [CFString: Any] = [kCTFontAttributeName: font]

    for text in pageTexts {
        context.beginPDFPage(nil)
        if !text.isEmpty {
            let attrString = CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary)!
            let framesetter = CTFramesetterCreateWithAttributedString(attrString)
            let frameRect = CGRect(x: 90, y: 120, width: pageSize.width - 180, height: pageSize.height - 240)
            let path = CGPath(rect: frameRect, transform: nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
            CTFrameDraw(frame, context)
        }
        context.endPDFPage()
    }
    context.closePDF()
    return url
}

private func makeVectorOnlyPDF(contentRect: CGRect, pageSize: CGSize = CGSize(width: 600, height: 800)) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("quillore-pdf-vector-\(UUID().uuidString).pdf")
    var mediaBox = CGRect(origin: .zero, size: pageSize)
    guard let context = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else {
        throw PDFWorkerTestError.couldNotCreateContext
    }
    context.beginPDFPage(nil)
    context.setFillColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1.0)
    context.fill(contentRect)
    context.endPDFPage()
    context.closePDF()
    return url
}

@Test func workflowGenerationsInvalidateStaleOpenFindAndCropTokens() {
    var generations = PDFWorkflowGenerations()

    let open1 = generations.beginOpen()
    #expect(generations.isOpenValid(open1))

    let find1 = generations.beginFind()
    #expect(generations.isFindValid(find1, openToken: open1))

    let find2 = generations.beginFind()
    #expect(!generations.isFindValid(find1, openToken: open1))
    #expect(generations.isFindValid(find2, openToken: open1))

    generations.invalidateFind()
    #expect(!generations.isFindValid(find2, openToken: open1))

    let crop1 = generations.beginCrop()
    #expect(generations.isCropValid(crop1, openToken: open1))

    let crop2 = generations.beginCrop()
    #expect(!generations.isCropValid(crop1, openToken: open1))
    #expect(generations.isCropValid(crop2, openToken: open1))

    // Switching documents invalidates prior open, find, and crop tokens.
    let open2 = generations.beginOpen()
    #expect(!generations.isOpenValid(open1))
    #expect(generations.isOpenValid(open2))
    #expect(!generations.isCropValid(crop2, openToken: open1))
    #expect(!generations.isCropValid(crop2, openToken: open2))

    // Closing invalidates everything.
    generations.invalidateAll()
    #expect(!generations.isOpenValid(open2))
}

@MainActor
@Test func sendablePDFDocumentBoxLoadsOffMainActor() async throws {
    let url = try makeTextPDF(pageTexts: (1...8).map { "Page \($0) content for background parse test." })
    defer { try? FileManager.default.removeItem(at: url) }

    let recorder = WorkerThreadRecorder()
    let box = await SendablePDFDocumentBox.load(url: url) {
        recorder.recordCurrentThread()
    }

    #expect(recorder.invocations == 1)
    #expect(!recorder.observedMainThread)
    #expect(box.document?.pageCount == 8)
}

@MainActor
@Test func backgroundSearchWorkerSearchesOffMainActorPreservesOrderAndMaterializesSelections() async throws {
    let url = try makeTextPDF(pageTexts: [
        "Introduction to Transformer attention and café notation.",
        "Background section without target keyword.",
        "Second mention of transformer scaling laws.",
        "Another neutral page.",
        "Final TRANSFORMER conclusion on page five.",
    ])
    defer { try? FileManager.default.removeItem(at: url) }

    let worker = PDFBackgroundSearchWorker()
    let recorder = WorkerThreadRecorder()
    let descriptors = await worker.search(
        fileURL: url,
        fingerprint: "fp-1",
        query: "transformer"
    ) {
        recorder.recordCurrentThread()
    }

    #expect(recorder.invocations == 1)
    #expect(!recorder.observedMainThread)

    let matches = try #require(descriptors)
    #expect(matches.count == 3)
    #expect(matches.compactMap(\.firstPageIndex) == [0, 2, 4])

    // Verify diacritic-insensitive matching as well.
    let accentMatches = try #require(await worker.search(fileURL: url, fingerprint: "fp-1", query: "cafe"))
    #expect(accentMatches.count == 1)
    #expect(accentMatches[0].firstPageIndex == 0)

    // Verify selections materialize cleanly onto an independent live PDFDocument.
    let liveDoc = try #require(PDFDocument(url: url))
    let selections = matches.compactMap { $0.materialize(in: liveDoc) }
    #expect(selections.count == 3)
    #expect(selections.compactMap { $0.pages.first.map { liveDoc.index(for: $0) } } == [0, 2, 4])

    // Verify pre-cancelled search returns nil.
    let cancelledTask = Task<[PDFSearchMatchDescriptor]?, Never> {
        await worker.search(fileURL: url, fingerprint: "fp-1", query: "transformer")
    }
    cancelledTask.cancel()
    let cancelledResult = await cancelledTask.value
    #expect(cancelledResult == nil)

    await worker.invalidate()
}

@MainActor
@Test func autoCropEngineComputesTextAndPixelBoundsOffMainActor() async throws {
    // 1. Text-layer path
    let bodyParagraph = [
        "Centered body paragraph with wide margins around the text frame.",
        "Second line of academic content describing experimental methodology.",
        "Third line discussing benchmark evaluation and ablation results.",
        "Fourth line detailing statistical significance across datasets.",
        "Fifth line summarizing related work in document layout analysis.",
        "Sixth line explaining margin detection and crop box calculation.",
        "Seventh line concluding the section with reproducibility notes.",
    ].joined(separator: "\n")
    let textURL = try makeTextPDF(pageTexts: [
        bodyParagraph,
        bodyParagraph,
    ])
    defer { try? FileManager.default.removeItem(at: textURL) }

    let textRecorder = WorkerThreadRecorder()
    let textPlan = try #require(await PDFAutoCropEngine.computeAutoCropPlanAsync(fileURL: textURL) {
        textRecorder.recordCurrentThread()
    })
    #expect(textRecorder.invocations == 1)
    #expect(!textRecorder.observedMainThread)
    #expect(textPlan.originalCropBoxes.count == 2)
    #expect(textPlan.pageCropBoxes.count == 2)
    let page0Crop = try #require(textPlan.pageCropBoxes[0])
    #expect(page0Crop.width < 612)
    #expect(page0Crop.width >= 80)
    #expect(page0Crop.height >= 80)

    // 2. Vector-only (no text layer) CoreGraphics CGContext pixel-sampling path
    let drawnRect = CGRect(x: 150, y: 200, width: 300, height: 400)
    let vectorURL = try makeVectorOnlyPDF(contentRect: drawnRect, pageSize: CGSize(width: 600, height: 800))
    defer { try? FileManager.default.removeItem(at: vectorURL) }

    let pixelRecorder = WorkerThreadRecorder()
    let pixelPlan = try #require(await PDFAutoCropEngine.computeAutoCropPlanAsync(fileURL: vectorURL) {
        pixelRecorder.recordCurrentThread()
    })
    #expect(pixelRecorder.invocations == 1)
    #expect(!pixelRecorder.observedMainThread)

    // Expected normalized bounds: x ~= 0.25, y ~= 0.25, width ~= 0.5, height ~= 0.5
    #expect(abs(pixelPlan.normalizedContentBounds.minX - 0.25) < 0.03)
    #expect(abs(pixelPlan.normalizedContentBounds.minY - 0.25) < 0.03)
    #expect(abs(pixelPlan.normalizedContentBounds.width - 0.50) < 0.04)
    #expect(abs(pixelPlan.normalizedContentBounds.height - 0.50) < 0.04)

    let croppedVector = try #require(pixelPlan.pageCropBoxes[0])
    // Padded by 18pt on each side: ~132..468 x ~182..618
    #expect(abs(croppedVector.minX - (150 - 18)) < 10)
    #expect(abs(croppedVector.minY - (200 - 18)) < 10)
    #expect(abs(croppedVector.width - (300 + 36)) < 16)
    #expect(abs(croppedVector.height - (400 + 36)) < 16)
}

@MainActor
@Test func figureRasterizerRendersPNGAndWritesCacheOffMainActor() async throws {
    let url = try makeVectorOnlyPDF(
        contentRect: CGRect(x: 100, y: 100, width: 200, height: 120),
        pageSize: CGSize(width: 600, height: 800)
    )
    let vaultRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("quillore-vault-fig-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: vaultRoot, withIntermediateDirectories: true)
    defer {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: vaultRoot)
    }

    let recorder = WorkerThreadRecorder()
    let area = CGRect(x: 100, y: 100, width: 200, height: 120)
    let pngData = try #require(try await PDFFigureRasterizer.renderAndSaveCacheAsync(
        fileURL: url,
        pageIndex: 0,
        pdfRect: area,
        vaultRoot: vaultRoot,
        annotationKey: "ANNKEY01",
        scale: 2.5
    ) {
        recorder.recordCurrentThread()
    })

    #expect(recorder.invocations == 1)
    #expect(!recorder.observedMainThread)

    // Verify PNG magic signature
    let pngHeader: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    #expect(Array(pngData.prefix(8)) == pngHeader)

    // Verify dimensions match scale 2.5 (200 * 2.5 = 500, 120 * 2.5 = 300)
    let source = try #require(CGImageSourceCreateWithData(pngData as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(image.width == 500)
    #expect(image.height == 300)

    // Verify cache path matches .quillore/cache/figures/<key>.png
    let expectedURL = vaultRoot
        .appendingPathComponent(".quillore", isDirectory: true)
        .appendingPathComponent("cache", isDirectory: true)
        .appendingPathComponent("figures", isDirectory: true)
        .appendingPathComponent("ANNKEY01.png")
    #expect(PDFFigureRasterizer.cacheURL(vaultRoot: vaultRoot, annotationKey: "ANNKEY01") == expectedURL)
    let cached = try Data(contentsOf: expectedURL)
    #expect(cached == pngData)
}

@MainActor
@Test func large200PagePDFWorkflowsRunOffMainActor() async throws {
    let fillerLines = [
        "Standard academic prose paragraph discussing methodology and ablation studies.",
        "Additional experimental analysis covering throughput and latency measurements.",
        "Detailed breakdown of memory footprints across representative workloads.",
        "Comparative evaluation against baseline architectures on held-out splits.",
        "Error analysis highlighting edge cases and robustness under distribution shift.",
        "Summary of implementation details, hyperparameters, and validation metrics.",
    ].joined(separator: "\n")
    let pages = (1...200).map { idx in
        if idx % 50 == 0 {
            return "Chapter \(idx): Empirical evaluation of needleterm on benchmark suite.\n\(fillerLines)"
        }
        return "Page \(idx): \(fillerLines)"
    }
    let url = try makeTextPDF(pageTexts: pages)
    defer { try? FileManager.default.removeItem(at: url) }

    let openRecorder = WorkerThreadRecorder()
    let searchRecorder = WorkerThreadRecorder()
    let cropRecorder = WorkerThreadRecorder()
    let figureRecorder = WorkerThreadRecorder()

    let box = await SendablePDFDocumentBox.load(url: url) {
        openRecorder.recordCurrentThread()
    }
    #expect(!openRecorder.observedMainThread)
    #expect(box.document?.pageCount == 200)

    let worker = PDFBackgroundSearchWorker()
    let matches = try #require(await worker.search(fileURL: url, fingerprint: "200p", query: "needleterm") {
        searchRecorder.recordCurrentThread()
    })
    #expect(!searchRecorder.observedMainThread)
    #expect(matches.count == 4)
    #expect(matches.compactMap(\.firstPageIndex) == [49, 99, 149, 199])

    let plan = try #require(await PDFAutoCropEngine.computeAutoCropPlanAsync(fileURL: url) {
        cropRecorder.recordCurrentThread()
    })
    #expect(!cropRecorder.observedMainThread)
    #expect(plan.pageCropBoxes.count == 200)

    let png = try #require(await PDFFigureRasterizer.renderPNGAsync(
        fileURL: url,
        pageIndex: 199,
        pdfRect: CGRect(x: 80, y: 120, width: 400, height: 300),
        scale: 2.5
    ) {
        figureRecorder.recordCurrentThread()
    })
    #expect(!figureRecorder.observedMainThread)
    #expect(!png.isEmpty)

    await worker.invalidate()
}
