import AppKit
import Foundation
import QuilloreCore
import UniformTypeIdentifiers
import WebKit

/// Page script posts `{ id, method, params }` to `webkit.messageHandlers.quillore`.
/// Native answers by evaluating `window.quillore.__reply({ id, ok, result, error })`.
///
/// The bootstrap installs `window.quillore` only when the page has not set it.
/// That native object has a no-op `onVaultDidChange`, `call(method, params)`, and
/// `__pending` (a Map of id → `{ resolve, reject }`). `__reply` is attached even
/// when the page later replaces the object, and it resolves `__pending` or `pending`
/// on that object before the native map. An existing `__reply` is left in place.
@MainActor
final class QuilloreBridge: NSObject {
    static let handlerName = "quillore"

    weak var webView: WKWebView?
    weak var pdfContainer: NativePDFContainerView?
    var onSetWindowTitle: (@MainActor (String) -> Void)?
    var onSetAttachmentDropTarget: (@MainActor (_ itemKey: String?, _ rect: CGRect?) -> Void)?

    func receive(_ message: WKScriptMessage) {
        guard message.name == Self.handlerName else { return }
        let body: [String: Any]
        if let dictionary = message.body as? [String: Any] {
            body = dictionary
        } else if let text = message.body as? String,
                  let data = text.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            body = object
        } else {
            deliver(id: NSNull(), ok: false, result: nil, error: ["message": "Invalid request"])
            return
        }

        let id = Self.bridgeID(body["id"])
        let method = body["method"] as? String ?? ""
        let params = body["params"] as? [String: Any] ?? [:]
        switch method {
        case "version":
            let info = AppBuildInfo.current
            deliver(
                id: id,
                ok: true,
                result: [
                    "version": info.version,
                    "build": info.build,
                    "commit": info.commit,
                    "buildDate": info.buildDate,
                ],
                error: nil
            )
        case "ping":
            deliver(id: id, ok: true, result: ["pong": true], error: nil)
        case "settings.get":
            finish(id) { SettingsBridge.snapshot() }
        case "settings.getLanguage":
            deliver(
                id: id,
                ok: true,
                result: ["language": L10n.languageCode, "locale": L10n.resolvedWebLocale],
                error: nil
            )
        case "settings.setLanguage":
            L10n.languageCode = params["language"] as? String ?? L10n.systemLanguage
            deliver(
                id: id,
                ok: true,
                result: ["language": L10n.languageCode, "locale": L10n.resolvedWebLocale],
                error: nil
            )
        case "settings.chooseVault":
            let requestID = id
            Task { @MainActor in
                guard let path = self.pickVaultDirectory() else {
                    self.deliver(id: requestID, ok: true, result: ["cancelled": true], error: nil)
                    return
                }
                let previousVault = QuilloreVaultRoot.currentPath()
                let box = await Task.detached { SettingsBridge.chooseVault(path) }.value
                self.deliver(box, id: requestID)
                if box.ok,
                   let object = try? JSONSerialization.jsonObject(with: box.json) as? [String: Any],
                   (object["cancelled"] as? Bool) != true {
                    if let previousVault {
                        await AutoExportBibScheduler.shared.cancelPending(
                            vaultRoot: URL(fileURLWithPath: previousVault, isDirectory: true)
                        )
                    }
                    self.notifyVaultDidChange()
                }
            }
        case "system.openExternal":
            deliver(SettingsBridge.openExternal(params["url"] as? String ?? ""), id: id)
        case "system.showContextMenu":
            let requestID = id
            let x = (params["x"] as? NSNumber)?.doubleValue ?? 0
            let y = (params["y"] as? NSNumber)?.doubleValue ?? 0
            let rawItems = params["items"] as? [[String: Any]] ?? []
            showNativeContextMenu(x: x, y: y, rawItems: rawItems, requestID: requestID)
        case "window.openReader":
            let itemKey = (params["itemKey"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !itemKey.isEmpty else {
                deliver(id: id, ok: false, result: nil, error: ["message": "请指定文献", "category": "invalidFormat"])
                return
            }
            let request = ReaderWindowRequest(
                itemKey: itemKey,
                tab: params["tab"] as? String,
                page: Self.intParam(params["page"]),
                noteKey: params["noteKey"] as? String,
                annotationKey: params["annotationKey"] as? String
            )
            AppDelegate.shared?.openReaderWindow(request)
            deliver(id: id, ok: true, result: ["opened": true], error: nil)
        case "window.setTitle":
            let title = params["title"] as? String ?? ""
            onSetWindowTitle?(title)
            deliver(id: id, ok: true, result: ["ok": true], error: nil)
        case "window.close":
            webView?.window?.performClose(nil)
            deliver(id: id, ok: true, result: ["ok": true], error: nil)
        case "search.query":
            let request = SearchQueryRequest(params)
            finish(id) { await SearchBridge.query(request) }
        case "settings.blobConfig":
            finish(id) { BlobSettingsBridge.load() }
        case "settings.saveBlobConfig":
            let request = BlobSaveRequest(params)
            finish(id) { BlobSettingsBridge.save(request) }
        case "settings.testPostgresSync":
            let request = PostgresSyncTestRequest(params)
            finish(id) { await BlobSettingsBridge.testPostgres(request) }
        case "settings.chooseBlobDirectory":
            let requestID = id
            Task { @MainActor in
                guard let path = self.pickDirectory(message: L10n.tr("chooseBlobDir")) else {
                    self.deliver(.success(BlobDirectoryChoice(cancelled: true, path: nil)), id: requestID)
                    return
                }
                self.deliver(.success(BlobDirectoryChoice(cancelled: false, path: path)), id: requestID)
            }
        case "settings.googleDriveStatus":
            finish(id) { await GoogleDriveSettingsBridge.status() }
        case "settings.saveGoogleDriveClient":
            let request = GoogleClientRequest(params)
            finish(id) { GoogleDriveSettingsBridge.saveClient(request) }
        case "settings.clearGoogleDriveClient":
            finish(id) { GoogleDriveSettingsBridge.clearClient() }
        case "sync.googleDriveLogin":
            finish(id) { await GoogleDriveSettingsBridge.login() }
        case "sync.googleDriveCancel":
            deliver(GoogleDriveSettingsBridge.cancel(), id: id)
        case "sync.googleDriveLogout":
            finish(id) { await GoogleDriveSettingsBridge.logout() }
        case "sync.status":
            finish(id) { await BackgroundSync.shared.statusReply() }
        case "sync.runNow":
            finish(id) { await BackgroundSync.shared.runNow() }
        case "library.snapshot":
            let requestID = id
            Task { @MainActor in
                let box = await Task.detached { LibraryBridge.snapshot() }.value
                switch box {
                case .success(let data):
                    self.deliverPreEncoded(id: requestID, ok: true, rawJSON: data)
                case .failure(let message):
                    self.deliver(id: requestID, ok: false, result: nil, error: ["message": message, "category": "vault"])
                }
            }
        case "items.organize":
            let organizeID = id
            do {
                let organizeRequest = try LibraryEditRequest.organize(from: params)
                mutate(organizeID) { EditBridge.organize(organizeRequest) }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "items.create":
            let createItemID = id
            do {
                let input = try EditBridge.parseCreateItem(params)
                mutate(createItemID) { EditBridge.createItem(input) }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "items.update":
            let updateItemID = id
            do {
                let parsed = try EditBridge.parseUpdateItem(params)
                mutate(updateItemID) { EditBridge.updateItem(key: parsed.itemKey, patch: parsed.patch) }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "items.updateState":
            let updateStateID = id
            do {
                let parsed = try EditBridge.parseUpdateItemState(params)
                mutate(updateStateID, triggersAutoExport: false) {
                    EditBridge.updateItemState(
                        key: parsed.itemKey,
                        starred: parsed.starred,
                        readStatus: parsed.readStatus,
                        coverAnnotationKey: parsed.coverAnnotationKey
                    )
                }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "items.trash":
            let trashID = id
            do {
                let itemKeys = try EditBridge.parseItemKeys(params)
                mutate(trashID) { EditBridge.trashItems(keys: itemKeys) }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "items.restore":
            let restoreID = id
            do {
                let itemKeys = try EditBridge.parseItemKeys(params)
                mutate(restoreID) { EditBridge.restoreItems(keys: itemKeys) }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "items.purge":
            let purgeID = id
            do {
                let itemKeys = try EditBridge.parseItemKeys(params)
                mutate(purgeID) { EditBridge.purgeItems(keys: itemKeys) }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "items.batchOrganize":
            let batchOrgID = id
            do {
                let parsed = try EditBridge.parseBatchOrganize(params)
                mutate(batchOrgID) { EditBridge.batchOrganize(parsed) }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "tags.rename":
            let renameTagID = id
            do {
                let parsed = try EditBridge.parseRenameTag(params)
                mutate(renameTagID, triggersAutoExport: false) { EditBridge.renameTag(from: parsed.from, to: parsed.to) }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "tags.delete":
            let deleteTagID = id
            do {
                let tag = try EditBridge.requiredString(params, key: "tag", message: "请指定标签")
                mutate(deleteTagID, triggersAutoExport: false) { EditBridge.deleteTag(tag) }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "items.refreshMetadata":
            let refreshID = id
            let itemKey = (params["itemKey"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let apply = Self.boolParam(params["apply"])
            guard !itemKey.isEmpty else {
                deliver(id: id, ok: false, result: nil, error: ["message": "请指定文献", "category": "invalidFormat"])
                return
            }
            if apply {
                mutate(refreshID) { await EditBridge.refreshMetadata(itemKey: itemKey, apply: true) }
            } else {
                finish(refreshID) { await EditBridge.refreshMetadata(itemKey: itemKey, apply: false) }
            }
        case "collections.setAutoExportBib":
            let exportID = id
            let collectionKey = (params["collectionKey"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let enabled = params["enabled"] as? Bool ?? true
            let chooseFile = Self.boolParam(params["chooseFile"])
            var outputPath = (params["outputPath"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !collectionKey.isEmpty else {
                deliver(id: id, ok: false, result: nil, error: ["message": "请指定分类", "category": "invalidFormat"])
                return
            }
            Task { @MainActor in
                if enabled && (chooseFile || outputPath == nil || outputPath?.isEmpty == true) {
                    guard let chosen = self.pickBibOutputPath(suggestedName: "refs.bib") else {
                        self.deliver(id: exportID, ok: true, result: ["cancelled": true], error: nil)
                        return
                    }
                    outputPath = chosen
                }
                let finalPath = outputPath
                let reply = await Task.detached {
                    EditBridge.setAutoExportBib(collectionKey: collectionKey, outputPath: finalPath, enabled: enabled)
                }.value
                self.deliver(reply, id: exportID)
            }
        case "sync.listConflicts":
            finish(id) { EditBridge.listConflicts() }
        case "sync.resolveConflict":
            let resolveID = id
            let conflictID = (params["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let strategyRaw = (params["strategy"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let mergedContent = params["mergedContent"] as? String
            Task { @MainActor in
                let reply = await Task.detached {
                    EditBridge.resolveConflict(id: conflictID, strategyRaw: strategyRaw, mergedContent: mergedContent)
                }.value
                self.deliver(reply, id: resolveID)
                if reply.ok {
                    self.notifyVaultDidChange()
                    DarwinVaultChangeNotifier().vaultDidChange()
                    _ = await BackgroundSync.shared.statusReply()
                }
            }
        case "items.ingest":
            let ingestID = id
            do {
                let parsed = try EditBridge.parseIngest(params)
                mutate(ingestID) {
                    await EditBridge.ingest(
                        source: parsed.source,
                        collectionKeys: parsed.collectionKeys,
                        tags: parsed.tags
                    )
                }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "items.importPDF":
            let importID = id
            do {
                let parsed = try EditBridge.parseImportPDF(params)
                Task { @MainActor in
                    guard let fileURL = self.pickPDFFile(message: "选择要导入文献库的 PDF 文件") else {
                        self.deliver(id: importID, ok: true, result: ["cancelled": true], error: nil)
                        return
                    }
                    let reply = await Task.detached {
                        await EditBridge.importPDF(
                            fileURL: fileURL,
                            collectionKeys: parsed.collectionKeys,
                            tags: parsed.tags
                        )
                    }.value
                    self.deliver(reply, id: importID)
                    if reply.ok {
                        self.notifyLocalMutation()
                    }
                }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "attachments.attachPDF":
            let attachID = id
            do {
                let itemKey = try EditBridge.requiredString(params, key: "itemKey", message: "请指定文献")
                Task { @MainActor in
                    guard let fileURL = self.pickPDFFile(message: "选择要附加到该文献的 PDF 文件") else {
                        self.deliver(id: attachID, ok: true, result: ["cancelled": true], error: nil)
                        return
                    }
                    let reply = await Task.detached {
                        EditBridge.attachPDF(itemKey: itemKey, sourceURL: fileURL)
                    }.value
                    self.deliver(reply, id: attachID)
                    if reply.ok { self.notifyLocalMutation() }
                }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "attachments.addFile":
            let attachID = id
            do {
                let itemKey = try EditBridge.requiredString(params, key: "itemKey", message: "请指定文献")
                let directPath = (params["filePath"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let title = (params["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                Task { @MainActor in
                    let urls: [URL]
                    if let directPath, !directPath.isEmpty {
                        urls = [URL(fileURLWithPath: directPath)]
                    } else {
                        urls = self.pickAttachmentFiles(message: "选择要附加到该文献的文件（PDF、幻灯片、图片等）")
                    }
                    guard !urls.isEmpty else {
                        self.deliver(id: attachID, ok: true, result: ["cancelled": true], error: nil)
                        return
                    }
                    let reply = await Task.detached {
                        if urls.count == 1, let title, !title.isEmpty {
                            return EditBridge.attachFile(itemKey: itemKey, sourceURL: urls[0], title: title)
                        }
                        return EditBridge.attachFiles(itemKey: itemKey, sourceURLs: urls)
                    }.value
                    self.deliver(reply, id: attachID)
                    if reply.ok { self.notifyLocalMutation() }
                }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "attachments.addLink":
            let reqID = id
            do {
                let itemKey = try EditBridge.requiredString(params, key: "itemKey", message: "请指定文献")
                let url = try EditBridge.requiredString(params, key: "url", message: "请输入链接地址")
                let title = params["title"] as? String
                mutate(reqID, triggersAutoExport: false) {
                    EditBridge.addLinkAttachment(itemKey: itemKey, url: url, title: title)
                }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "attachments.rename":
            let reqID = id
            do {
                let attachmentKey = try EditBridge.requiredString(params, key: "attachmentKey", message: "请指定附件")
                let title = try EditBridge.requiredString(params, key: "title", message: "附件名称不能为空")
                mutate(reqID, triggersAutoExport: false) {
                    EditBridge.renameAttachment(attachmentKey: attachmentKey, title: title)
                }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "attachments.setPrimary":
            let reqID = id
            do {
                let itemKey = try EditBridge.requiredString(params, key: "itemKey", message: "请指定文献")
                let attachmentKey = try EditBridge.requiredString(params, key: "attachmentKey", message: "请指定附件")
                mutate(reqID, triggersAutoExport: false) {
                    EditBridge.setPrimaryAttachment(itemKey: itemKey, attachmentKey: attachmentKey)
                }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "attachments.delete":
            let reqID = id
            do {
                let attachmentKey = try EditBridge.requiredString(params, key: "attachmentKey", message: "请指定附件")
                mutate(reqID, triggersAutoExport: false) {
                    EditBridge.deleteAttachment(attachmentKey: attachmentKey)
                }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "attachments.open":
            let openID = id
            do {
                let attachmentKey = try EditBridge.requiredString(params, key: "attachmentKey", message: "请指定附件")
                Task { @MainActor in
                    let outcome = await Task.detached {
                        EditBridge.resolveAttachmentTarget(attachmentKey: attachmentKey)
                    }.value
                    switch outcome {
                    case .failure(let reply):
                        self.deliver(reply, id: openID)
                    case .success(.url(let url)):
                        guard let safeURL = ExternalURLPolicy.webURL(url) else {
                            self.deliver(id: openID, ok: false, result: nil, error: ["message": "链接地址无效，仅支持 http:// 或 https:// 链接", "category": "invalidFormat"])
                            return
                        }
                        NSWorkspace.shared.open(safeURL)
                        self.deliver(id: openID, ok: true, result: ["opened": true, "kind": "url"], error: nil)
                    case .success(.file(let fileURL, let localState, _)):
                        if localState == "missing" || !FileManager.default.fileExists(atPath: fileURL.path) {
                            let matReply = await AttachmentDownloadCenter.shared.materialize(attachmentKey: attachmentKey)
                            guard matReply.ok else {
                                self.deliver(matReply, id: openID)
                                return
                            }
                        }
                        guard FileManager.default.fileExists(atPath: fileURL.path) else {
                            self.deliver(id: openID, ok: false, result: nil, error: ["message": "找不到该附件的本地文件", "category": "notFound"])
                            return
                        }
                        if SafeFileOpenPolicy.shouldRevealInsteadOfOpen(fileURL) {
                            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                            self.deliver(id: openID, ok: true, result: ["opened": false, "revealed": true, "kind": "file"], error: nil)
                        } else {
                            NSWorkspace.shared.open(fileURL)
                            self.deliver(id: openID, ok: true, result: ["opened": true, "kind": "file"], error: nil)
                        }
                    }
                }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "attachments.reveal":
            let revealID = id
            do {
                let attachmentKey = try EditBridge.requiredString(params, key: "attachmentKey", message: "请指定附件")
                Task { @MainActor in
                    let outcome = await Task.detached {
                        EditBridge.resolveAttachmentTarget(attachmentKey: attachmentKey)
                    }.value
                    switch outcome {
                    case .failure(let reply):
                        self.deliver(reply, id: revealID)
                    case .success(.url):
                        self.deliver(id: revealID, ok: false, result: nil, error: ["message": "网页链接没有本地文件", "category": "invalidFormat"])
                    case .success(.file(let fileURL, _, _)):
                        guard FileManager.default.fileExists(atPath: fileURL.path) else {
                            self.deliver(id: revealID, ok: false, result: nil, error: ["message": "本地文件不存在或尚未下载", "category": "notFound"])
                            return
                        }
                        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                        self.deliver(id: revealID, ok: true, result: ["revealed": true], error: nil)
                    }
                }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "attachments.setDropTarget":
            let rawKey = (params["itemKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let rawKey, !rawKey.isEmpty, let rectDict = params["rect"] as? [String: Any],
               let x = Self.doubleParam(rectDict["x"]),
               let y = Self.doubleParam(rectDict["y"]),
               let width = Self.doubleParam(rectDict["width"]),
               let height = Self.doubleParam(rectDict["height"]),
               width > 0, height > 0 {
                onSetAttachmentDropTarget?(rawKey, CGRect(x: x, y: y, width: width, height: height))
            } else {
                onSetAttachmentDropTarget?(nil, nil)
            }
            deliver(id: id, ok: true, result: ["ok": true], error: nil)
        case "items.reveal":
            let revealItemID = id
            do {
                let itemKey = try EditBridge.requiredString(params, key: "itemKey", message: "请指定文献")
                Task { @MainActor in
                    let outcome = await Task.detached {
                        EditBridge.resolveItemFolderURL(itemKey: itemKey)
                    }.value
                    switch outcome {
                    case .success(let url):
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                        self.deliver(id: revealItemID, ok: true, result: ["revealed": true], error: nil)
                    case .failure(let reply):
                        self.deliver(reply, id: revealItemID)
                    }
                }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "collections.create":
            let createCollectionID = id
            do {
                let parsed = try EditBridge.parseCreateCollection(params)
                mutate(createCollectionID, triggersAutoExport: false) {
                    EditBridge.createCollection(name: parsed.name, parentKey: parsed.parentKey)
                }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "collections.rename":
            let renameCollectionID = id
            do {
                let parsed = try EditBridge.parseRenameCollection(params)
                mutate(renameCollectionID, triggersAutoExport: false) {
                    EditBridge.renameCollection(collectionKey: parsed.collectionKey, name: parsed.name)
                }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "collections.delete":
            let deleteCollectionID = id
            do {
                let collectionKey = try EditBridge.requiredString(params, key: "collectionKey", message: "请指定分类")
                mutate(deleteCollectionID) { EditBridge.deleteCollection(collectionKey: collectionKey) }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "notes.get":
            let getNoteID = id
            do {
                let noteKey = try LibraryEditRequest.noteGetKey(from: params)
                finish(getNoteID) { EditBridge.getNote(noteKey: noteKey) }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "notes.save":
            let saveID = id
            do {
                let saveRequest = try LibraryEditRequest.noteSave(from: params)
                mutate(saveID, triggersAutoExport: false) { EditBridge.saveNote(saveRequest) }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "notes.delete":
            let deleteID = id
            do {
                let noteKey = try LibraryEditRequest.noteDeleteKey(from: params)
                mutate(deleteID, triggersAutoExport: false) { EditBridge.deleteNote(noteKey: noteKey) }
            } catch {
                deliver(EditBridge.reply(for: error), id: id)
            }
        case "attachments.materialize":
            let attachmentKey = params["attachmentKey"] as? String ?? ""
            finish(id) { await AttachmentDownloadCenter.shared.materialize(attachmentKey: attachmentKey) }
        case "pdf.open":
            let openID = id
            let attachmentKey = params["attachmentKey"] as? String ?? ""
            let initialPage = Self.intParam(params["initialPage"])
            let highlightEnabled = Self.boolParam(params["highlightEnabled"])
            let highlightColor = params["highlightColor"] as? String ?? "#ffd400"
            Task { @MainActor in
                guard let pdfContainer = self.pdfContainer else {
                    self.deliver(id: openID, ok: false, result: nil, error: ["message": "PDF 阅读器不可用", "category": "unexpected"])
                    return
                }
                let reply = await pdfContainer.open(
                    attachmentKey: attachmentKey,
                    initialPage: initialPage,
                    highlightEnabled: highlightEnabled,
                    highlightColor: highlightColor
                )
                self.deliver(reply, id: openID)
            }
        case "pdf.layout":
            let visible = Self.boolParam(params["visible"])
            let x = Self.doubleParam(params["x"]) ?? 0
            let y = Self.doubleParam(params["y"]) ?? 0
            let width = Self.doubleParam(params["width"]) ?? 0
            let height = Self.doubleParam(params["height"]) ?? 0
            pdfContainer?.updateLayout(visible: visible, frame: NSRect(x: x, y: y, width: width, height: height))
            deliver(id: id, ok: true, result: ["ok": true], error: nil)
        case "pdf.close":
            pdfContainer?.close()
            deliver(id: id, ok: true, result: ["ok": true], error: nil)
        case "pdf.goToPage":
            let page = Self.intParam(params["page"]) ?? 1
            pdfContainer?.goToPage(page)
            deliver(id: id, ok: true, result: ["ok": true], error: nil)
        case "pdf.zoom":
            let mode = params["mode"] as? String
            let action = params["action"] as? String
            pdfContainer?.zoom(mode: mode, action: action)
            deliver(id: id, ok: true, result: ["ok": true], error: nil)
        case "pdf.outline":
            if let pdfContainer {
                deliver(pdfContainer.outline(), id: id)
            } else {
                deliver(id: id, ok: true, result: ["items": []], error: nil)
            }
        case "pdf.setHighlightStyle":
            let enabled = Self.boolParam(params["enabled"])
            let color = params["color"] as? String ?? "#ffd400"
            pdfContainer?.setHighlightStyle(enabled: enabled, color: color)
            deliver(id: id, ok: true, result: ["ok": true], error: nil)
        case "pdf.syncAnnotations":
            let syncID = id
            Task { @MainActor in
                await self.pdfContainer?.syncAnnotations()
                self.deliver(id: syncID, ok: true, result: ["ok": true], error: nil)
            }
        case "pdf.focusAnnotation":
            let focusID = id
            let key = params["key"] as? String ?? ""
            Task { @MainActor in
                await self.pdfContainer?.focusAnnotation(key: key)
                self.deliver(id: focusID, ok: true, result: ["ok": true], error: nil)
            }
        case "pdf.find":
            let findID = id
            let query = params["query"] as? String ?? ""
            let preferredPage = Self.intParam(params["preferredPage"])
            Task { @MainActor in
                guard let pdfContainer = self.pdfContainer else {
                    self.deliver(id: findID, ok: true, result: ["query": query, "total": 0, "current": 0, "page": NSNull()], error: nil)
                    return
                }
                let reply = await pdfContainer.find(query: query, preferredPage: preferredPage)
                self.deliver(reply, id: findID)
            }
        case "pdf.findNext":
            if let pdfContainer {
                deliver(pdfContainer.findStep(delta: 1), id: id)
            } else {
                deliver(id: id, ok: true, result: ["query": "", "total": 0, "current": 0, "page": NSNull()], error: nil)
            }
        case "pdf.findPrevious":
            if let pdfContainer {
                deliver(pdfContainer.findStep(delta: -1), id: id)
            } else {
                deliver(id: id, ok: true, result: ["query": "", "total": 0, "current": 0, "page": NSNull()], error: nil)
            }
        case "pdf.clearFind":
            pdfContainer?.clearFind()
            deliver(id: id, ok: true, result: ["ok": true], error: nil)
        case "pdf.goBack":
            pdfContainer?.goBack()
            deliver(id: id, ok: true, result: ["ok": true], error: nil)
        case "pdf.goForward":
            pdfContainer?.goForward()
            deliver(id: id, ok: true, result: ["ok": true], error: nil)
        case "pdf.setViewOptions":
            let autoCrop = params["autoCrop"] as? Bool
            let paperTone = params["paperTone"] as? String
            let rotateDelta = Self.intParam(params["rotateDelta"])
            let areaSelectMode = params["areaSelectMode"] as? Bool
            let displayMode = params["displayMode"] as? String
            pdfContainer?.setViewOptions(
                autoCrop: autoCrop,
                paperTone: paperTone,
                rotateDelta: rotateDelta,
                areaSelectMode: areaSelectMode,
                displayMode: displayMode
            )
            deliver(id: id, ok: true, result: ["ok": true], error: nil)
        case "cli.status":
            finish(id) { CLIBridge.status() }
        case "cli.install":
            let force = Self.boolParam(params["force"])
            finish(id) { CLIBridge.install(force: force) }
        case "cli.uninstall":
            finish(id) { CLIBridge.uninstall() }
        case "model.status":
            finish(id) { ModelBridge.status() }
        case "model.install":
            let modelURL = params["url"] as? String
            let skipVerify = Self.boolParam(params["skipVerify"])
            finish(id) { await ModelDownloadCenter.shared.install(urlString: modelURL, skipVerify: skipVerify, bridge: self) }
        case "model.cancel":
            deliver(ModelDownloadCenter.shared.cancel(), id: id)
        case "model.uninstall":
            finish(id) { await ModelBridge.uninstall() }
        case "remoteSearch.status":
            finish(id) { await RemoteSearchSettingsBridge.status() }
        case "remoteSearch.saveClient":
            let request = RemoteSearchClientSaveRequest(params)
            finish(id) { await RemoteSearchSettingsBridge.saveClient(request) }
        case "remoteSearch.testClient":
            let request = RemoteSearchClientSaveRequest(params)
            finish(id) { await RemoteSearchSettingsBridge.testClient(request) }
        case "remoteSearch.enableHost":
            let request = RemoteSearchHostEnableRequest(params)
            finish(id) { await RemoteSearchSettingsBridge.enableHost(request) }
        case "remoteSearch.disableHost":
            finish(id) { await RemoteSearchSettingsBridge.disableHost() }
        case "remoteSearch.rotateToken":
            finish(id) { await RemoteSearchSettingsBridge.rotateToken() }
        case "remoteSearch.copyToken":
            finish(id) { RemoteSearchSettingsBridge.copyToken() }
        case "annotations.list":
            let listKey = params["attachmentKey"] as? String ?? ""
            finish(id) { AnnotationBridge.list(attachmentKey: listKey) }
        case "annotations.create":
            let request = AnnotationCreateRequest(params)
            mutate(id, triggersAutoExport: false) { AnnotationBridge.create(request) }
        case "annotations.update":
            let request = AnnotationUpdateRequest(params)
            mutate(id, triggersAutoExport: false) { AnnotationBridge.update(request) }
        case "annotations.delete":
            let deleteKey = (params["key"] as? String) ?? (params["annotationKey"] as? String) ?? ""
            mutate(id, triggersAutoExport: false) { AnnotationBridge.delete(key: deleteKey) }
        case "onboarding.inspect":
            finish(id) { OnboardingBridge.inspect() }
        case "onboarding.chooseLocation":
            let locationID = id
            let start = params["path"] as? String
            Task { @MainActor in
                guard let path = self.pickDirectory(message: "选择文献库的位置", startingAt: start) else {
                    self.deliver(
                        .success(OnboardingLocationChoice(cancelled: true, path: nil, empty: true, freeBytes: nil)),
                        id: locationID
                    )
                    return
                }
                let box = await Task.detached { OnboardingBridge.describeLocation(path) }.value
                self.deliver(box, id: locationID)
            }
        case "onboarding.createEmpty":
            let createPath = params["path"] as? String ?? ""
            let createID = id
            Task { @MainActor in
                let previousVault = QuilloreVaultRoot.currentPath()
                let box = await Task.detached { OnboardingBridge.createEmpty(path: createPath) }.value
                self.deliver(box, id: createID)
                if box.ok {
                    if let previousVault {
                        await AutoExportBibScheduler.shared.cancelPending(
                            vaultRoot: URL(fileURLWithPath: previousVault, isDirectory: true)
                        )
                    }
                    self.notifyVaultDidChange()
                }
            }
        case "onboarding.openExisting":
            let openID = id
            Task { @MainActor in
                guard let path = self.pickDirectory(message: "打开已有文献库") else {
                    self.deliver(.success(VaultChoiceResult.cancelledChoice), id: openID)
                    return
                }
                let previousVault = QuilloreVaultRoot.currentPath()
                let box = await Task.detached { OnboardingBridge.openExisting(path: path) }.value
                self.deliver(box, id: openID)
                if box.ok {
                    if let previousVault {
                        await AutoExportBibScheduler.shared.cancelPending(
                            vaultRoot: URL(fileURLWithPath: previousVault, isDirectory: true)
                        )
                    }
                    self.notifyVaultDidChange()
                }
            }
        default:
            let text = method.isEmpty ? "Unknown method" : "Unknown method: \(method)"
            deliver(id: id, ok: false, result: nil, error: ["message": text])
        }
    }

    private var vaultNotify: DispatchWorkItem?
    private var pendingVaultChangeSource: String = "external"
    private var pendingVaultChangeToken: String?
    private var lastLocalDarwinPostTime: Date?

    /// Pushes `{type:"vaultDidChange"}` after 300ms, collapsing bursts into one event.
    private func showNativeContextMenu(x: Double, y: Double, rawItems: [[String: Any]], requestID: Any) {
        guard let webView, let hostView = webView.superview else {
            deliver(id: requestID, ok: false, result: nil, error: ["message": "WebView unavailable"])
            return
        }
        let target = NativeContextMenuTarget()
        let menu = Self.buildNativeMenu(from: rawItems, target: target)
        let point = NSPoint(x: x, y: y)
        // Pop up asynchronously on the next run-loop turn so the JS message handler returns cleanly.
        DispatchQueue.main.async { [weak self, weak hostView] in
            guard let self else { return }
            guard let hostView else {
                self.deliver(id: requestID, ok: true, result: ["selectedId": NSNull()], error: nil)
                return
            }
            _ = menu.popUp(positioning: nil, at: point, in: hostView)
            if let selected = target.selectedID {
                self.deliver(id: requestID, ok: true, result: ["selectedId": selected], error: nil)
            } else {
                self.deliver(id: requestID, ok: true, result: ["selectedId": NSNull()], error: nil)
            }
        }
    }

    private static func buildNativeMenu(from rawItems: [[String: Any]], target: NativeContextMenuTarget) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for entry in rawItems {
            let type = entry["type"] as? String ?? "item"
            if type == "separator" {
                menu.addItem(.separator())
                continue
            }
            let label = entry["label"] as? String ?? ""
            let disabled = (entry["disabled"] as? Bool) ?? false
            let danger = (entry["danger"] as? Bool) ?? false
            let checked = (entry["checked"] as? Bool) ?? false
            let shortcut = entry["shortcut"] as? String
            let children = entry["children"] as? [[String: Any]]

            let item = NSMenuItem(title: label, action: nil, keyEquivalent: "")
            item.isEnabled = !disabled
            item.state = checked ? .on : .off
            if let shortcut, !shortcut.isEmpty {
                Self.applyShortcut(shortcut, to: item)
            }
            if danger && !disabled {
                item.attributedTitle = NSAttributedString(
                    string: label,
                    attributes: [
                        .font: NSFont.menuFont(ofSize: 0),
                        .foregroundColor: NSColor.systemRed,
                    ]
                )
            }
            if let children, !children.isEmpty {
                item.submenu = buildNativeMenu(from: children, target: target)
            } else if let itemID = entry["id"] as? String, !disabled {
                item.representedObject = itemID
                item.target = target
                item.action = #selector(NativeContextMenuTarget.handleMenuItem(_:))
            }
            menu.addItem(item)
        }
        return menu
    }

    private static func applyShortcut(_ shortcut: String, to item: NSMenuItem) {
        var modifiers: NSEvent.ModifierFlags = []
        var remainder = shortcut
        if remainder.contains("⌘") {
            modifiers.insert(.command)
            remainder = remainder.replacingOccurrences(of: "⌘", with: "")
        }
        if remainder.contains("⇧") {
            modifiers.insert(.shift)
            remainder = remainder.replacingOccurrences(of: "⇧", with: "")
        }
        if remainder.contains("⌥") {
            modifiers.insert(.option)
            remainder = remainder.replacingOccurrences(of: "⌥", with: "")
        }
        if remainder.contains("⌃") {
            modifiers.insert(.control)
            remainder = remainder.replacingOccurrences(of: "⌃", with: "")
        }
        let key = remainder.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if key.count == 1 {
            item.keyEquivalent = key
            item.keyEquivalentModifierMask = modifiers
        }
    }

    func notifyVaultDidChange(source: String = "external", mutationToken: String? = nil) {
        if vaultNotify != nil && pendingVaultChangeSource == "external" && source == "local" {
            // Never downgrade a pending external refresh to local.
            return
        }
        pendingVaultChangeSource = source
        pendingVaultChangeToken = source == "local" ? mutationToken : nil
        vaultNotify?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let resolvedSource = self.pendingVaultChangeSource
                let resolvedToken = self.pendingVaultChangeToken
                self.vaultNotify = nil
                self.pendingVaultChangeSource = "external"
                self.pendingVaultChangeToken = nil
                var payload: [String: Any] = ["type": "vaultDidChange", "source": resolvedSource]
                if let resolvedToken {
                    payload["mutationToken"] = resolvedToken
                }
                self.emit(name: "vaultDidChange", payload: payload)
            }
        }
        vaultNotify = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    func notifyVaultDidChangeFromDarwin() {
        if let lastLocal = lastLocalDarwinPostTime, Date().timeIntervalSince(lastLocal) < 0.5 {
            return
        }
        notifyVaultDidChange(source: "external", mutationToken: nil)
    }

    private func notifyLocalMutation() {
        let token = UUID().uuidString
        lastLocalDarwinPostTime = Date()
        notifyVaultDidChange(source: "local", mutationToken: token)
        DarwinVaultChangeNotifier().vaultDidChange()
    }

    static func installScripts(on controller: WKUserContentController, bridge: QuilloreBridge) {
        controller.add(WeakScriptMessageHandler(bridge), name: handlerName)
        controller.addUserScript(WKUserScript(
            source: bootstrap,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        controller.addUserScript(WKUserScript(
            source: bootstrapEnd,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))
    }

    private func finish(_ id: Any, _ work: @escaping @Sendable () async -> SettingsReply) {
        Task { @MainActor in
            let reply = await Task.detached(operation: work).value
            self.deliver(reply, id: id)
        }
    }

    private func mutate(
        _ id: Any,
        triggersAutoExport: Bool = true,
        _ work: @escaping @Sendable () async -> SettingsReply
    ) {
        Task { @MainActor in
            let reply = await Task.detached(operation: work).value
            self.deliver(reply, id: id)
            if reply.ok {
                self.notifyLocalMutation()
                if triggersAutoExport, let vault = QuilloreVaultRoot.currentPath() {
                    await AutoExportBibScheduler.shared.schedule(
                        vaultRoot: URL(fileURLWithPath: vault, isDirectory: true)
                    )
                }
            }
        }
    }

    private func deliver(_ reply: SettingsReply, id: Any) {
        if reply.ok {
            deliverPreEncoded(id: id, ok: true, rawJSON: reply.json)
        } else {
            let object = (try? JSONSerialization.jsonObject(with: reply.json)) as? [String: Any]
            deliver(id: id, ok: false, result: nil, error: object ?? ["message": "操作失败", "category": "unexpected"])
        }
    }

    /// Folder panel stays on the main thread. Network and Keychain calls do not.
    private func pickVaultDirectory() -> String? {
        pickDirectory(message: "选择文献库文件夹")
    }

    private func pickPDFFile(message: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.pdf]
        panel.prompt = "选择"
        panel.message = message
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    private func pickAttachmentFiles(message: String) -> [URL] {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = []
        panel.prompt = "添加"
        panel.message = message
        guard panel.runModal() == .OK else { return [] }
        return panel.urls
    }

    private func pickBibOutputPath(suggestedName: String) -> String? {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = suggestedName
        if let bibType = UTType(filenameExtension: "bib") {
            panel.allowedContentTypes = [bibType]
        }
        panel.prompt = "绑定"
        panel.message = "选择自动导出 refs.bib 的保存位置"
        guard panel.runModal() == .OK else { return nil }
        return panel.url?.path
    }

    private func pickDirectory(message: String, startingAt: String? = nil) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "选择"
        panel.message = message
        if let startingAt, !startingAt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var url = URL(fileURLWithPath: (startingAt as NSString).expandingTildeInPath, isDirectory: true)
            var isDirectory: ObjCBool = false
            if !FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) || !isDirectory.boolValue {
                url = url.deletingLastPathComponent()
            }
            panel.directoryURL = url
        } else {
            let store = QuilloreUserConfigStore(directory: QuilloreUserConfigStore.defaultDirectory())
            if let current = try? store.vaultRoot(), !current.isEmpty {
                panel.directoryURL = URL(fileURLWithPath: current, isDirectory: true)
            }
        }
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.path
    }

    private static func intParam(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }

    private static func doubleParam(_ value: Any?) -> Double? {
        if value == nil || value is NSNull { return nil }
        if let number = value as? Double { return number }
        if let number = value as? Int { return Double(number) }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { return number.doubleValue }
        if let text = value as? String { return Double(text) }
        return nil
    }

    private static func boolParam(_ value: Any?) -> Bool {
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.boolValue }
        return false
    }

    private static func jsonLiteral(_ value: Any) -> String? {
        guard JSONSerialization.isValidJSONObject([value]),
              let data = try? JSONSerialization.data(withJSONObject: [value]),
              let wrapped = String(data: data, encoding: .utf8),
              wrapped.count >= 2
        else { return nil }
        return String(wrapped.dropFirst().dropLast())
    }

    /// Forwards pre-encoded JSON bytes directly to WKWebView without decoding/re-encoding on @MainActor.
    private func deliverPreEncoded(id: Any, ok: Bool, rawJSON: Data) {
        guard let idLiteral = Self.jsonLiteral(id),
              var payloadJSON = String(data: rawJSON, encoding: .utf8)
        else { return }
        if payloadJSON.contains("\u{2028}") {
            payloadJSON = payloadJSON.replacingOccurrences(of: "\u{2028}", with: "\\u2028")
        }
        if payloadJSON.contains("\u{2029}") {
            payloadJSON = payloadJSON.replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        }
        let envelope = ok
            ? "{\"id\":\(idLiteral),\"ok\":true,\"result\":\(payloadJSON),\"error\":null}"
            : "{\"id\":\(idLiteral),\"ok\":false,\"result\":null,\"error\":\(payloadJSON)}"
        evaluate("window.quillore&&typeof window.quillore.__reply===\"function\"&&window.quillore.__reply(\(envelope))")
    }

    private func deliver(id: Any, ok: Bool, result: [String: Any]?, error: [String: Any]?) {
        let payload: [String: Any] = [
            "id": id,
            "ok": ok,
            "result": result ?? NSNull(),
            "error": error ?? NSNull(),
        ]
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8)
        else { return }
        evaluate("window.quillore&&typeof window.quillore.__reply===\"function\"&&window.quillore.__reply(\(json))")
    }

    func emit(name: String, payload: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8),
              let nameData = try? JSONSerialization.data(withJSONObject: [name]),
              let nameJSON = String(data: nameData, encoding: .utf8),
              nameJSON.count >= 2
        else { return }
        let literal = String(nameJSON.dropFirst().dropLast())
        evaluate("window.quillore&&typeof window.quillore.__event===\"function\"&&window.quillore.__event(\(literal),\(json))")
    }

    private func evaluate(_ script: String) {
        guard let webView else { return }
        Task { @MainActor in
            _ = try? await webView.evaluateJavaScript(script)
        }
    }

    private static func bridgeID(_ value: Any?) -> Any {
        switch value {
        case nil, is NSNull:
            return NSNull()
        case let text as String:
            return text
        case let number as NSNumber:
            return number
        default:
            return String(describing: value!)
        }
    }
}

@MainActor
final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: QuilloreBridge?

    init(_ target: QuilloreBridge) {
        self.target = target
        super.init()
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.receive(message)
    }
}

extension QuilloreBridge {
    /// Runs before page scripts. Does not replace a `window.quillore` the page already created.
    static let bootstrap = #"""
    (function () {
      var pending = new Map();
      var current = window.quillore && typeof window.quillore === "object" ? window.quillore : null;
      var token = Symbol.for("quillore.native.bind");

      function take(bucket, id) {
        if (!(bucket instanceof Map) || id == null) return null;
        if (bucket.has(id)) return { bucket: bucket, key: id };
        var text = String(id);
        if (text !== id && bucket.has(text)) return { bucket: bucket, key: text };
        return null;
      }

      function dispatch(target, response) {
        if (!response) return;
        var id = response.id;
        var found = take(target && target.__pending, id)
          || take(target && target.pending, id)
          || take(pending, id);
        if (!found) return;
        var entry = found.bucket.get(found.key);
        found.bucket.delete(found.key);
        if (!entry) return;
        if (response.ok) entry.resolve(response.result);
        else entry.reject(response.error == null ? { message: "bridge error" } : response.error);
      }

      function bind(target) {
        if (!target || typeof target !== "object") return;
        if (typeof target.onVaultDidChange !== "function") {
          target.onVaultDidChange = function () {};
        }
        if (typeof target.__event !== "function") {
          target.__event = function (event) {
            if (event && event.type === "vaultDidChange" && typeof target.onVaultDidChange === "function") {
              target.onVaultDidChange();
            }
          };
        }
        if (typeof target.__reply === "function") return;
        function reply(response) { dispatch(target, response); }
        reply.__quilloreNative = true;
        target.__reply = reply;
      }

      function call(method, params) {
        var id = (globalThis.crypto && typeof crypto.randomUUID === "function")
          ? crypto.randomUUID()
          : String(Date.now()) + "-" + Math.random().toString(16).slice(2);
        return new Promise(function (resolve, reject) {
          pending.set(id, { resolve: resolve, reject: reject });
          window.webkit.messageHandlers.quillore.postMessage({
            id: id,
            method: method,
            params: params === undefined ? {} : params
          });
        });
      }

      function installNative() {
        var nativeBridge = {
          onVaultDidChange: function () {},
          __pending: pending,
          call: call
        };
        bind(nativeBridge);
        return nativeBridge;
      }

      if (!current) current = installNative();
      else bind(current);

      window[token] = function (target) {
        if (!target || typeof target !== "object") {
          if (!current) current = installNative();
          bind(current);
          return;
        }
        current = target;
        bind(target);
      };

      try {
        Object.defineProperty(window, "quillore", {
          configurable: true,
          enumerable: true,
          get: function () { return current; },
          set: function (value) {
            if (!value || typeof value !== "object") {
              current = installNative();
              return;
            }
            current = value;
            bind(current);
          }
        });
      } catch (error) {
        bind(current);
      }
    })();
    """#

    /// After page scripts, fill in a missing no-op and `__reply` without replacing the page object.
    static let bootstrapEnd = #"""
    (function () {
      var bind = window[Symbol.for("quillore.native.bind")];
      if (typeof bind !== "function") return;
      var existing = window.quillore;
      if (!existing || typeof existing !== "object") {
        bind(null);
        return;
      }
      bind(existing);
    })();
    """#
}

struct SettingsReply: Sendable {
    var ok: Bool
    var json: Data

    static func success(_ value: some Encodable) -> SettingsReply {
        guard let json = try? QuilloreJSON.encode(value) else {
            return failure(LocalizedBridgeError(message: "操作失败", category: "unexpected"))
        }
        return SettingsReply(ok: true, json: json)
    }

    static func failure(_ error: Error) -> SettingsReply {
        let message: String
        let category: String
        if error is CancellationError {
            message = "已取消 Google Drive 登录"
            category = "cancelled"
        } else if let error = error as? QuilloreUserConfigError {
            message = error.description
            category = "unexpected"
        } else if error is VaultBlobConfigError {
            message = "附件存储配置无法读取"
            category = "unexpected"
        } else if error is SyncCommandError {
            message = "不能写入受保护的文献库"
            category = "unexpected"
        } else if let error = error as? GoogleDriveAuthError {
            message = error.message
            category = googleCategory(error)
        } else if let error = error as? AppSearchError {
            message = error.description
            category = error.category
        } else if let error = error as? LocalizedBridgeError {
            message = error.message
            category = error.category
        } else if let error = error as? CLILinkError {
            switch error {
            case .needsConfirmation:
                message = "该位置已有其他文件。确认后才会替换成指向本 App 的链接。"
                category = "needsConfirmation"
            case .bundledCLIMissing:
                message = "App 里没有找到命令行工具"
                category = "notFound"
            case .notOurLink:
                message = "只能移除指向本 App 的链接"
                category = "unexpected"
            case .io(let text):
                message = text
                category = "unexpected"
            }
        } else if let error = error as? BlobStoreError {
            (message, category) = blobFailure(error)
        } else if let error = error as? BlobStoreFactoryError {
            switch error {
            case .googleDriveNotSignedIn:
                message = "未登录 Google Drive"
                category = "invalidKey"
            case .unknownBackend:
                message = "无法识别附件存储"
                category = "unexpected"
            case .invalidLocalBlobPath(let reason):
                message = "本地附件路径无效：\(reason)"
                category = "invalidFormat"
            }
        } else if error is URLError {
            message = "无法连接网络"
            category = "network"
        } else {
            message = "操作失败"
            category = "unexpected"
        }
        let object = ["message": message, "category": category]
        let json = (try? JSONSerialization.data(withJSONObject: object)) ?? Data(#"{"message":"操作失败","category":"unexpected"}"#.utf8)
        return SettingsReply(ok: false, json: json)
    }

    private static func blobFailure(_ error: BlobStoreError) -> (String, String) {
        switch error {
        case .objectNotFound:
            return ("找不到可下载的附件", "notFound")
        case .checksumMismatch:
            return ("附件校验没有通过", "unexpected")
        case .invalidObjectKey:
            return ("附件标识不正确", "invalidFormat")
        case .refusedProductionVault:
            return ("不能写入受保护的文献库", "unexpected")
        case .notADirectory:
            return ("附件存储路径不是文件夹", "unexpected")
        case .unauthorized:
            return ("附件存储拒绝了凭据", "invalidKey")
        case .unexpectedStatus(_, let status, _):
            let category = (status == 401 || status == 403) ? "invalidKey" : "network"
            return ("附件存储返回了 HTTP \(status)", category)
        case .missingUploadLocation:
            return ("附件上传没有返回地址", "network")
        case .io:
            return ("附件没有下载完成", "unexpected")
        }
    }

    private static func googleCategory(_ error: GoogleDriveAuthError) -> String {
        switch error {
        case .missingClientID, .invalidVerifierLength:
            return "invalidFormat"
        case .accessDenied:
            return "cancelled"
        case .timedOut, .tokenRequestFailed, .loopbackFailed, .rootFolderFailed, .brokerUnavailable:
            return "network"
        case .reauthenticationRequired, .stateMismatch, .missingAuthorizationCode, .authorizationFailed:
            return "invalidKey"
        case .invalidTokenResponse:
            return "unexpected"
        }
    }
}

extension SettingsReply: Error {}

private struct OpenedExternalURL: Encodable {
    var opened: Bool
}

private struct AppBuildInfo: Sendable {
    var version: String
    var build: String
    var commit: String
    var buildDate: String

    private struct EmbeddedBuildInfo: Decodable {
        var commit: String?
        var buildDate: String?
    }

    static var current: AppBuildInfo {
        let dict = Bundle.main.infoDictionary ?? [:]
        let version = (dict["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmpty ?? QuilloreVersion.current
        let build = (dict["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmpty ?? ""

        let embedded: EmbeddedBuildInfo? = {
            guard let url = Bundle.main.url(forResource: "BuildInfo", withExtension: "json"),
                  let data = try? Data(contentsOf: url) else {
                return nil
            }
            return try? JSONDecoder().decode(EmbeddedBuildInfo.self, from: data)
        }()

        let commit = embedded?.commit?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            ?? (dict["QuilloreGitCommit"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            ?? ""
        var buildDate = embedded?.buildDate?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            ?? (dict["QuilloreBuildDate"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            ?? ""
        if buildDate.isEmpty,
           let exeURL = Bundle.main.executableURL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: exeURL.path),
           let modDate = attrs[.modificationDate] as? Date {
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.dateFormat = "yyyy-MM-dd HH:mm"
            buildDate = fmt.string(from: modDate)
        }
        return AppBuildInfo(version: version, build: build, commit: commit, buildDate: buildDate)
    }
}

private extension String {
    var nonEmpty: String? {
        isEmpty ? nil : self
    }
}

private struct ExtendedSettingsSnapshot: Encodable {
    var appVersion: String
    var appBuild: String
    var gitCommit: String
    var buildDate: String
    var vault: VaultSnapshot
    var autoExportBib: [AutoExportBibRule]
}

/// Keychain and network work for the settings bridge. Not isolated to the main actor.
private enum SettingsBridge {
    static func snapshot() -> SettingsReply {
        do {
            let store = QuilloreUserConfigStore(directory: QuilloreUserConfigStore.defaultDirectory())
            let rules = (try? store.autoExportBibRules()) ?? []
            let info = AppBuildInfo.current
            let snapshot = ExtendedSettingsSnapshot(
                appVersion: info.version,
                appBuild: info.build,
                gitCommit: info.commit,
                buildDate: info.buildDate,
                vault: VaultInspector.inspect(try store.vaultRoot()),
                autoExportBib: rules
            )
            return .success(snapshot)
        } catch {
            return .failure(error)
        }
    }

    static func chooseVault(_ path: String) -> SettingsReply {
        do {
            let store = QuilloreUserConfigStore(directory: QuilloreUserConfigStore.defaultDirectory())
            try store.setVaultRoot(path)
            let choice = VaultChoiceResult.chosen(VaultInspector.inspect(try store.vaultRoot()))
            return .success(choice)
        } catch {
            return .failure(error)
        }
    }

    static func openExternal(_ urlString: String) -> SettingsReply {
        guard let url = ExternalURLPolicy.allowedURL(urlString) else {
            return .failure(LocalizedBridgeError(message: "只能打开受信任的 https 链接", category: "invalidFormat"))
        }
        guard NSWorkspace.shared.open(url) else {
            return .failure(LocalizedBridgeError(message: "无法打开链接", category: "unexpected"))
        }
        return .success(OpenedExternalURL(opened: true))
    }
}

/// Vault path for the shell. A debug build may point at a fixture with `QUILLORE_VAULT_OVERRIDE`
/// and never writes `~/.config/quillore/config.json`.
enum QuilloreVaultRoot {
    static func currentPath() -> String? {
        #if DEBUG
        if let override = ProcessInfo.processInfo.environment["QUILLORE_VAULT_OVERRIDE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return QuilloreUserConfigStore.absolutePath(override)
        }
        #endif
        let store = QuilloreUserConfigStore(directory: QuilloreUserConfigStore.defaultDirectory())
        guard let raw = try? store.vaultRoot() else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return QuilloreUserConfigStore.absolutePath(trimmed)
    }
}

private final class NativeContextMenuTarget: NSObject {
    var selectedID: String?

    @objc func handleMenuItem(_ sender: NSMenuItem) {
        selectedID = sender.representedObject as? String
    }
}

private enum LibrarySnapshotBox: Sendable {
    case success(Data)
    case failure(String)
}

private enum LibraryBridge {
    static func snapshot() -> LibrarySnapshotBox {
        guard let path = QuilloreVaultRoot.currentPath() else {
            return .failure("尚未连接文献库")
        }
        let inspected = VaultInspector.inspect(path)
        guard inspected.exists, inspected.isVault else {
            return .failure("文献库无效，找不到数据库")
        }
        do {
            let snapshot = try LibraryStore.appSnapshot(vaultRoot: URL(fileURLWithPath: path, isDirectory: true))
            return .success(try snapshot.jsonData())
        } catch {
            return .failure("无法读取文献库")
        }
    }
}
