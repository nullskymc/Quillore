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
}

/** One Zotero child note. */
export type Note = {
  key: string
  title: string
  markdown: string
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
}

export type BridgeMethod =
  | "version"
  | "ping"
  | "settings.get"
  | "settings.getLanguage"
  | "settings.setLanguage"
  | "settings.chooseVault"
  | "system.openExternal"
  | "system.revealInFinder"
  | "system.showContextMenu"
  | "window.openReader"
  | "window.setTitle"
  | "window.close"
  | "library.snapshot"
  | "search.query"
  | "settings.blobConfig"
  | "settings.saveBlobConfig"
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
  | "items.delete"
  | "items.reveal"
  | "items.ingest"
  | "items.importPDF"
  | "attachments.attachPDF"
  | "attachments.delete"
  | "attachments.reveal"
  | "collections.create"
  | "collections.rename"
  | "collections.delete"
  | "notes.save"
  | "notes.delete"
  | "attachments.materialize"
  | "cli.status"
  | "cli.install"
  | "cli.uninstall"
  | "model.status"
  | "model.install"
  | "model.cancel"
  | "model.uninstall"
  | "remoteSearch.status"
  | "remoteSearch.saveClient"
  | "remoteSearch.testClient"
  | "remoteSearch.enableHost"
  | "remoteSearch.disableHost"
  | "remoteSearch.rotateToken"
  | "remoteSearch.copyToken"
  | "annotations.list"
  | "annotations.create"
  | "annotations.update"
  | "annotations.delete"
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

export type PdfZoomMode = "fit-width" | "fit-page" | "manual"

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
}

export type PdfStateEvent = {
  currentPage: number
  pageCount: number
  scale: number
  fitMode: boolean
  zoomMode?: PdfZoomMode
}

/** `library.snapshot` result. Field names match `LibraryItem`. */
export type LibrarySnapshot = {
  vaultRoot: string
  collections: Collection[]
  items: LibraryItem[]
}

export type BridgeRequest = {
  id: string
  method: BridgeMethod
  params?: Record<string, unknown>
}

export type BridgeErrorBody = {
  message?: string
  category?: string
}

export type BridgeResponse = {
  id: string
  ok: boolean
  result?: unknown
  error?: string | BridgeErrorBody | null
}

export type ZoteroPermissions = {
  library: boolean
  files: boolean
  notes: boolean
  write: boolean
}

export type ZoteroAccountStatus = {
  connected: boolean
  userID?: string | null
  username?: string | null
  displayName?: string | null
  maskedKey?: string | null
  permissions?: ZoteroPermissions | null
  warnings?: string[] | null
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

export type OpenExternalResult = {
  opened: boolean
}

export type SearchMode = "hybrid" | "semantic" | "lexical"

export type SearchHit = {
  itemKey: string
  score: number
  page: number | null
  snippet: string
  attachmentKey?: string | null
}

export type SearchQueryResult = {
  results: SearchHit[]
  mode: SearchMode | string
  elapsedMs: number
  warning?: string | null
}

export type SyncState = "idle" | "syncing" | "error" | "offline" | "unconfigured"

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

export type SyncConflictField = {
  field: string
  localValue: string
  remoteValue: string
}

export type SyncConflict = {
  id: number
  entityType: string
  entityKey: string
  title: string
  fields: SyncConflictField[]
}

export type SyncNoteFile = {
  name: string
  path: string
}

export type SyncConflictList = {
  conflicts: SyncConflict[]
  noteFiles: SyncNoteFile[]
}

export type GoogleDriveState = "unconfigured" | "signedOut" | "signedIn"

export type GoogleDriveClientMode = "builtIn" | "custom"

export type GoogleDriveStatus = {
  state: GoogleDriveState
  rootFolderReady: boolean
  maskedClientId?: string | null
  maskedClientSecret?: string | null
  clientMode?: GoogleDriveClientMode
  relayHost?: string | null
  clientSecretSet?: boolean
  reloginRequired?: boolean
}

export type BlobSettings = {
  activeBlobBackend?: string | null
  cachePolicy?: string | null
  maxCacheGB?: number | null
  localBlobPath?: string | null
}

export type AttachmentDownloadState = "downloading" | "done" | "failed"

export type AttachmentDownloadEvent = {
  attachmentKey: string
  state: AttachmentDownloadState
  bytesCompleted: number
  totalBytes: number
  message?: string | null
}

export type CLIInstallState = "none" | "linked" | "otherLink" | "file"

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

export type RemoteSearchHealthz = {
  status: string
  version: string
  model_loaded: boolean
  matrix_loaded: boolean
  idle_seconds: number
}

export type RemoteSearchClientSettings = {
  policy: "off" | "remote" | string
  url: string
  timeoutSeconds: number
  tokenConfigured: boolean
  maskedToken?: string | null
}

export type RemoteSearchHostStatus = {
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

export type LinkedAttachmentBacklog = {
  missing: number
  /** Stored files that were synced through WebDAV and come back as `KEY.zip`. */
  stored?: number
  suggestedFolder?: string | null
  sampleNames: string[]
}

export type LinkedAttachmentImportReport = {
  cancelled?: boolean
  copied: number
  remaining: number
  unmatchedNames: string[]
}

export type OnboardingProgress = {
  phase: "reading" | "copying" | "catalog" | "done" | string
  completed?: number | null
  total?: number | null
}

export type LanguagePref = "system" | "zh-Hans" | "en"
export type AppLocale = "zh" | "en"

export type PdfAnnotationRecord = {
  key: string
  type: string
  color: string
  pageIndex: number
  rects: number[][]
  text?: string | null
  comment?: string | null
  pageLabel: string
  syncState: string
  updatedAt: number
  sortIndex?: string
}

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

export type PdfFindResult = {
  query: string
  total: number
  current: number
  page: number | null
}
