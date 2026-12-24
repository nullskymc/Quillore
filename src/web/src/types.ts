/** Zotero `itemType`. The sample library uses the three common paper types. */
export type ItemKind = string

export type Collection = {
  key: string
  name: string
  parentKey: string | null
}

/** Zotero `linkMode`, as stored in `attachments.zotero_link_mode`. */
export type LinkMode = "imported_file" | "imported_url" | "linked_file" | "linked_url"

/** `attachments.local_state`. */
export type LocalState = "present" | "missing" | "downloading" | "dirty"

export type ReadStatus = "inbox" | "reading" | "read"
export type PaperTone = "pureWhite" | "warmMatte" | "smartDark"

/** One Zotero child attachment. A parent item can have any number of them. */
export type Attachment = {
  key: string
  title: string
  filename: string | null
  contentType: string
  linkMode: LinkMode
  localState: LocalState
  /** Set when a copy exists in the blob store, so a missing local file can be fetched. */
  remoteBackend: string | null
  url: string | null
  sizeBytes: number | null
  pageCount: number | null
  annotationCount: number
  lastReadPage?: number | null
  lastReadScale?: number | null
  lastReadZoomMode?: PdfZoomMode | null
  lastReadDestY?: number | null
  autoCrop?: boolean | null
}

/** One Zotero child note. */
export type Note = {
  key: string
  title: string
  /** Full markdown body; omitted from initial snapshots and loaded on demand via `notes.get`. */
  markdown?: string
  /** Short plain-text preview snippet computed from markdown for inspector & quick filter. */
  preview?: string
  updatedAt: string
}

export type LibraryItem = {
  key: string
  title: string
  authors: string[]
  year: number
  venue: string
  kind: ItemKind
  doi: string | null
  arxiv: string | null
  abstract: string
  tags: string[]
  collectionKeys: string[]
  attachments: Attachment[]
  notes: Note[]
  recent: boolean
  /** Milliseconds. Null when the item has never been opened. */
  lastOpenedAt?: number | null
  url?: string | null
  dateRaw?: string | null
  publisher?: string | null
  pages?: string | null
  volume?: string | null
  issue?: string | null
  proceedingsTitle?: string | null
  conferenceName?: string | null
  place?: string | null
  createdAt?: number | null
  updatedAt?: number | null
  starred?: boolean
  readStatus?: ReadStatus | null
  effectiveReadStatus?: ReadStatus
  trashedAt?: number | null
  coverAnnotationKey?: string | null
  primaryAttachmentKey?: string | null
}

export type BridgeMethod =
  | "version"
  | "ping"
  | "settings.get"
  | "settings.getLanguage"
  | "settings.setLanguage"
  | "settings.chooseVault"
  | "system.openExternal"
  | "system.showContextMenu"
  | "window.openReader"
  | "window.setTitle"
  | "window.close"
  | "library.snapshot"
  | "search.query"
  | "settings.blobConfig"
  | "settings.saveBlobConfig"
  | "settings.testPostgresSync"
  | "settings.chooseBlobDirectory"
  | "settings.googleDriveStatus"
  | "settings.saveGoogleDriveClient"
  | "settings.clearGoogleDriveClient"
  | "sync.googleDriveLogin"
  | "sync.googleDriveCancel"
  | "sync.googleDriveLogout"
  | "sync.status"
  | "sync.runNow"
  | "items.organize"
  | "items.create"
  | "items.update"
  | "items.updateState"
  | "items.trash"
  | "items.restore"
  | "items.purge"
  | "items.batchOrganize"
  | "items.refreshMetadata"
  | "items.reveal"
  | "items.ingest"
  | "items.importPDF"
  | "tags.rename"
  | "tags.delete"
  | "attachments.attachPDF"
  | "attachments.addFile"
  | "attachments.addLink"
  | "attachments.rename"
  | "attachments.setPrimary"
  | "attachments.delete"
  | "attachments.open"
  | "attachments.reveal"
  | "attachments.setDropTarget"
  | "collections.create"
  | "collections.rename"
  | "collections.delete"
  | "collections.setAutoExportBib"
  | "notes.get"
  | "notes.save"
  | "notes.delete"
  | "sync.listConflicts"
  | "sync.resolveConflict"
  | "attachments.materialize"
  | "cli.status"
  | "cli.install"
  | "cli.uninstall"
  | "model.status"
  | "model.install"
  | "model.cancel"
  | "model.uninstall"
  | "search.indexStatus"
  | "search.reindex"
  | "search.cancelIndex"
  | "remoteSearch.status"
  | "remoteSearch.saveClient"
  | "remoteSearch.testClient"
  | "remoteSearch.enableHost"
  | "remoteSearch.disableHost"
  | "remoteSearch.rotateToken"
  | "remoteSearch.copyToken"
  | "annotations.list"
  | "onboarding.inspect"
  | "onboarding.chooseLocation"
  | "onboarding.createEmpty"
  | "onboarding.openExisting"
  | "pdf.open"
  | "pdf.layout"
  | "pdf.close"
  | "pdf.goToPage"
  | "pdf.zoom"
  | "pdf.outline"
  | "pdf.setHighlightStyle"
  | "pdf.syncAnnotations"
  | "pdf.focusAnnotation"
  | "pdf.find"
  | "pdf.findNext"
  | "pdf.findPrevious"
  | "pdf.clearFind"
  | "pdf.goBack"
  | "pdf.goForward"
  | "pdf.setViewOptions"

export type PdfZoomMode = "fit-width" | "fit-page" | "manual"
export type PdfDisplayMode = "single" | "twoUp"

export type PdfOutlineNode = {
  title: string
  page: number | null
  children: PdfOutlineNode[]
}

export type PdfOpenResult = {
  status: "ready" | "missing" | "error" | "cancelled"
  downloadable?: boolean
  localState?: string
  message?: string
  pageCount?: number
  currentPage?: number
  scale?: number
  fitMode?: boolean
  zoomMode?: PdfZoomMode
  canGoBack?: boolean
  canGoForward?: boolean
  autoCrop?: boolean
  paperTone?: PaperTone
  displayMode?: PdfDisplayMode
  areaSelectMode?: boolean
  rotation?: number
}

export type IngestJobStatus = "queued" | "running" | "done" | "failed"

export type IngestJob = {
  jobId: string
  source: string
  title: string
  status: IngestJobStatus
  itemKey?: string | null
  duplicate?: boolean
  error?: string | null
}

export type PdfStateEvent = {
  currentPage: number
  pageCount: number
  scale: number
  fitMode: boolean
  zoomMode?: PdfZoomMode
  canGoBack?: boolean
  canGoForward?: boolean
  autoCrop?: boolean
  paperTone?: PaperTone
  displayMode?: PdfDisplayMode
  areaSelectMode?: boolean
  rotation?: number
}

/** `library.snapshot` result. Field names match `LibraryItem`. */
export type LibrarySnapshot = {
  vaultRoot: string
  collections: Collection[]
  items: LibraryItem[]
}

/** Targeted delta returned by item, tag, attachment, note, and collection mutation endpoints. */
export type LibraryDelta = {
  upsertItems?: LibraryItem[]
  removeItemKeys?: string[]
  upsertCollections?: Collection[]
  removeCollectionKeys?: string[]
}

export type VaultDidChangePayload = {
  type?: string
  source?: string
  mutationToken?: string | null
}

export type BridgeRequest = {
  id: string
  method: BridgeMethod
  params?: Record<string, unknown>
}

type BridgeErrorBody = {
  message?: string
  category?: string
}

export type BridgeResponse = {
  id: string
  ok: boolean
  result?: unknown
  error?: string | BridgeErrorBody | null
}

export type VaultStatus = {
  path: string | null
  exists: boolean
  isVault: boolean
  cachePolicy: string | null
  activeBlobBackend: string | null
}

export type SettingsSnapshot = {
  appVersion: string
  appBuild?: string
  gitCommit?: string
  buildDate?: string
  vault: VaultStatus
}

export type VaultChoiceResult = {
  cancelled: boolean
  path?: string | null
  exists?: boolean
  isVault?: boolean
  cachePolicy?: string | null
  activeBlobBackend?: string | null
}

export type SearchMode = "hybrid" | "semantic" | "lexical"

export type SearchPassage = {
  page: number | null
  text: string
  score: number
}

export type SearchHitSource = "pdf" | "note" | "annotation" | "meta"

export type SearchHit = {
  itemKey: string
  score: number
  page: number | null
  snippet: string
  attachmentKey?: string | null
  passages?: SearchPassage[]
  source?: SearchHitSource
}

export type SearchQueryResult = {
  results: SearchHit[]
  mode: SearchMode | string
  elapsedMs: number
  warning?: string | null
}

type SyncState = "idle" | "syncing" | "error" | "offline" | "unconfigured"

export type SyncStatus = {
  state: SyncState
  lastSyncedAt?: number | null
  message?: string | null
  conflicts: number
  pending: number
  phase?: string | null
  completed?: number | null
  total?: number | null
}

type GoogleDriveState = "unconfigured" | "signedOut" | "signedIn"

type GoogleDriveClientMode = "builtIn" | "custom"

export type GoogleDriveStatus = {
  state: GoogleDriveState
  rootFolderReady: boolean
  maskedClientId?: string | null
  maskedClientSecret?: string | null
  clientMode?: GoogleDriveClientMode
  relayHost?: string | null
  clientSecretSet?: boolean
  reloginRequired?: boolean
  email?: string | null
  displayName?: string | null
}

export type BlobSettings = {
  activeBlobBackend?: string | null
  cachePolicy?: string | null
  maxCacheGB?: number | null
  localBlobPath?: string | null
  pendingLegacyLocalBlobPath?: string | null
  postgresSyncURL?: string | null
  pendingLegacyPostgresSyncURL?: string | null
  postgresTokenConfigured?: boolean
  postgresAuthMode?: "google" | "token" | "none"
  proxyURL?: string | null
}

type AttachmentDownloadState = "downloading" | "done" | "failed"

export type AttachmentDownloadEvent = {
  attachmentKey: string
  state: AttachmentDownloadState
  bytesCompleted: number
  totalBytes: number
  message?: string | null
}

type CLIInstallState = "none" | "linked" | "otherLink" | "file"

export type CLIStatus = {
  bundled: boolean
  bundledPath: string
  linkPath: string
  installed: CLIInstallState
  target?: string | null
  pathContainsBin: boolean
}

export type ModelStatus = {
  embedderID: string
  installed: boolean
  isManagedInstall: boolean
  neuralEngineAvailable: boolean
  acceleratorLabel?: string | null
  path: string
  installDirectory: string
  diskBytes: number
  downloadURL: string
  expectedDownloadBytes: number
  expectedSHA256: string
}

export type ModelDownloadProgress = {
  phase: "downloading" | "verifying" | "extracting" | "done" | string
  bytesCompleted: number
  totalBytes: number
}

export type SearchIndexStatus = {
  indexedAttachments: number
  totalLocalPdfs: number
  totalAttachments: number
  totalChunks: number
  staleAttachments: number
  indexing: boolean
  embedderId: string
}

export type SearchIndexProgress = {
  state: "indexing" | "done" | "cancelled" | "error" | string
  indexed: number
  skipped: number
  failed: number
  total: number
  currentTitle?: string | null
  message?: string | null
}

type RemoteSearchHealthz = {
  status: string
  version: string
  model_loaded: boolean
  matrix_loaded: boolean
  idle_seconds: number
}

type RemoteSearchClientSettings = {
  policy: "off" | "remote" | string
  url: string
  timeoutSeconds: number
  tokenConfigured: boolean
  maskedToken?: string | null
}

type RemoteSearchHostStatus = {
  installed: boolean
  running: boolean
  plistPath: string
  executablePath?: string | null
  host: string
  port: number
  idleTimeoutSeconds: number
  vaultPath?: string | null
  tokenConfigured: boolean
  maskedToken?: string | null
  health?: RemoteSearchHealthz | null
}

export type RemoteSearchSettingsSnapshot = {
  client: RemoteSearchClientSettings
  host: RemoteSearchHostStatus
}

export type RemoteSearchTestResult = {
  ok: boolean
  authVerified: boolean
  latencyMs: number
  message: string
  health?: RemoteSearchHealthz | null
}

export type RemoteSearchTokenReply = {
  token: string
  status?: RemoteSearchSettingsSnapshot | null
}

export type OnboardingInspection = {
  defaultPath: string
  locationEmpty: boolean
  freeBytes?: number | null
}

export type OnboardingLocationChoice = {
  cancelled: boolean
  path?: string | null
  empty?: boolean
  freeBytes?: number | null
}

export type LanguagePref = "system" | "zh-Hans" | "en"
export type AppLocale = "zh" | "en"

export type DeepLinkPayload =
  | {
      action: "open"
      itemKey: string
      page?: number
      tab?: "read" | "overview" | "notes" | "cite"
      noteKey?: string
      annotationKey?: string
      newWindow?: boolean
    }
  | {
      action: "search"
      query: string
      mode?: SearchMode
      collection?: string
      tag?: string
    }
  | {
      action: "ingest"
      source: string
      collection?: string
      tags?: string[]
    }

export type PdfFindResult = {
  query: string
  total: number
  current: number
  page: number | null
}
