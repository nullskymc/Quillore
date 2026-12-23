import { bridgeAvailable, callBridge } from "../bridge"
import type { BridgeMethod, PaperTone, PdfDisplayMode } from "../types"
import { selectPdfRenderMode } from "./pdfMode"

export type PdfZoomCommand =
  | { action: "in" | "out" }
  | { mode: "actual" | "fit-width" | "fit-page" }

export type PdfViewOptionsPatch = {
  displayMode?: PdfDisplayMode
  autoCrop?: boolean
  paperTone?: PaperTone
  rotateDelta?: number
  areaSelectMode?: boolean
}

export type PdfControllerCapabilities = {
  readonly autoCrop: boolean
  readonly areaSelect: boolean
}

export interface PdfController {
  readonly kind: "native-pdfkit" | "pdfjs"
  readonly capabilities: PdfControllerCapabilities
  goToPage(page: number): Promise<void>
  zoom(command: PdfZoomCommand): Promise<void>
  setViewOptions(options: PdfViewOptionsPatch): Promise<void>
  focusAnnotation(key: string): Promise<void>
  goBack(): Promise<void>
  goForward(): Promise<void>
}

export type BridgeInvoker = (
  method: BridgeMethod,
  params?: Record<string, unknown>,
) => Promise<unknown>

export type PdfJsControllerHandlers = {
  goToPage: (page: number) => void | Promise<void>
  zoom: (command: PdfZoomCommand) => void | Promise<void>
  setViewOptions: (options: PdfViewOptionsPatch) => void | Promise<void>
  focusAnnotation: (key: string) => void | Promise<void>
  goBack: () => void | Promise<void>
  goForward: () => void | Promise<void>
}

/**
 * macOS WKWebView implementation of PdfController that delegates to the native
 * PDFKit host over existing `pdf.*` bridge RPCs.
 */
export function createNativePdfController(
  invoke: BridgeInvoker = callBridge,
): PdfController {
  return {
    kind: "native-pdfkit",
    capabilities: {
      autoCrop: true,
      areaSelect: true,
    },
    async goToPage(page: number): Promise<void> {
      await invoke("pdf.goToPage", { page })
    },
    async zoom(command: PdfZoomCommand): Promise<void> {
      await invoke("pdf.zoom", command as Record<string, unknown>)
    },
    async setViewOptions(options: PdfViewOptionsPatch): Promise<void> {
      await invoke("pdf.setViewOptions", options as Record<string, unknown>)
    },
    async focusAnnotation(key: string): Promise<void> {
      await invoke("pdf.focusAnnotation", { key })
    },
    async goBack(): Promise<void> {
      await invoke("pdf.goBack")
    },
    async goForward(): Promise<void> {
      await invoke("pdf.goForward")
    },
  }
}

/**
 * Windows WebView2 / browser PDF.js implementation of PdfController that drives
 * the mounted PdfJsStage directly without invoking macOS-only `pdf.*` RPCs.
 */
export function createPdfJsController(handlers: PdfJsControllerHandlers): PdfController {
  return {
    kind: "pdfjs",
    capabilities: {
      autoCrop: false,
      areaSelect: false,
    },
    async goToPage(page: number): Promise<void> {
      await handlers.goToPage(page)
    },
    async zoom(command: PdfZoomCommand): Promise<void> {
      await handlers.zoom(command)
    },
    async setViewOptions(options: PdfViewOptionsPatch): Promise<void> {
      await handlers.setViewOptions(options)
    },
    async focusAnnotation(key: string): Promise<void> {
      await handlers.focusAnnotation(key)
    },
    async goBack(): Promise<void> {
      await handlers.goBack()
    },
    async goForward(): Promise<void> {
      await handlers.goForward()
    },
  }
}

const defaultNativeController = createNativePdfController()
const UNSUPPORTED_CAPABILITIES: PdfControllerCapabilities = {
  autoCrop: false,
  areaSelect: false,
}
let registeredController: PdfController | null = null

export function setActivePdfController(controller: PdfController | null): void {
  registeredController = controller
}

export function clearActivePdfController(controller: PdfController): void {
  if (registeredController === controller) {
    registeredController = null
  }
}

/**
 * Returns the active PdfController for the current platform/renderer.
 * - If a stage (e.g. PdfJsStage) or test has registered a controller, returns it.
 * - Otherwise, on macOS with the native bridge available, returns the WKWebView
 *   native PDFKit controller.
 * - Returns null when in PDF.js mode before PdfJsStage has mounted.
 */
export function getPdfController(opts?: {
  platform?: string
  nativeBridgeAvailable?: boolean
}): PdfController | null {
  if (registeredController) return registeredController
  const hasBridge = opts?.nativeBridgeAvailable ?? bridgeAvailable()
  if (selectPdfRenderMode({ platform: opts?.platform, nativeBridgeAvailable: hasBridge }) === "native-pdfkit") {
    return defaultNativeController
  }
  return null
}

export function getPdfControllerCapabilities(opts?: {
  platform?: string
  nativeBridgeAvailable?: boolean
}): PdfControllerCapabilities {
  return getPdfController(opts)?.capabilities ?? UNSUPPORTED_CAPABILITIES
}

export type PdfControllerErrorReporter = (action: string, error: unknown) => void

let errorReporter: PdfControllerErrorReporter = (action, error) => {
  console.error(`[PdfController] ${action} failed:`, error)
}

export function setPdfControllerErrorReporter(reporter: PdfControllerErrorReporter | null): void {
  errorReporter =
    reporter ??
    ((action, error) => {
      console.error(`[PdfController] ${action} failed:`, error)
    })
}

/**
 * Executes a command against the active PdfController, reporting real failures
 * rather than silently swallowing them.
 */
export async function invokePdfController(
  action: string,
  run: (controller: PdfController) => Promise<void>,
): Promise<void> {
  const controller = getPdfController()
  if (!controller) return
  try {
    await run(controller)
  } catch (error) {
    errorReporter(action, error)
  }
}
