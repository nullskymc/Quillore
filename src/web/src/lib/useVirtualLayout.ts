import { useCallback, useEffect, useMemo, useRef, useState } from "preact/hooks"
import { buildOffsets, updateOffsetsFrom } from "./virtual-list"

export type VirtualLayout = {
  sizes: Float64Array
  offsets: Float64Array
}

export type MeasureEntryCallback = (
  entryIndex: number,
  el: HTMLElement | null,
  detachingEl?: HTMLElement | null,
) => void

export type UseVirtualLayoutOptions<T> = {
  entries: readonly T[]
  estimateHeight: (entry: T) => number
  measureKey: (entry: T) => string
  buildOffsetsImpl?: typeof buildOffsets
  updateOffsetsFromImpl?: typeof updateOffsetsFrom
}

export type UseVirtualLayoutResult = {
  layout: VirtualLayout
  layoutRef: { readonly current: VirtualLayout }
  layoutVersion: number
  measuredHeightsRef: { readonly current: Map<string, number> }
  onMeasure: MeasureEntryCallback
}

export function useVirtualLayout<T>({
  entries,
  estimateHeight,
  measureKey,
  buildOffsetsImpl = buildOffsets,
  updateOffsetsFromImpl = updateOffsetsFrom,
}: UseVirtualLayoutOptions<T>): UseVirtualLayoutResult {
  const measuredHeightsRef = useRef<Map<string, number>>(new Map())
  const [layoutVersion, setLayoutVersion] = useState(0)

  const layout = useMemo<VirtualLayout>(() => {
    const sizes = new Float64Array(entries.length)
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!
      const measured = measuredHeightsRef.current.get(measureKey(entry))
      sizes[i] = measured ?? estimateHeight(entry)
    }
    const offsets = buildOffsetsImpl(sizes)
    return { sizes, offsets }
  }, [entries, estimateHeight, measureKey, buildOffsetsImpl])

  const layoutRef = useRef<VirtualLayout>(layout)
  const generationRef = useRef(0)
  const pendingMinChangedRef = useRef(-1)
  const flushScheduledRef = useRef(false)
  const unmountedRef = useRef(false)

  if (layoutRef.current !== layout) {
    layoutRef.current = layout
    generationRef.current += 1
    pendingMinChangedRef.current = -1
    flushScheduledRef.current = false
  }

  const entriesRef = useRef(entries)
  entriesRef.current = entries
  const measureKeyRef = useRef(measureKey)
  measureKeyRef.current = measureKey
  const updateOffsetsFromRef = useRef(updateOffsetsFromImpl)
  updateOffsetsFromRef.current = updateOffsetsFromImpl

  const elToIndexRef = useRef<Map<HTMLElement, number>>(new Map())
  const indexToElRef = useRef<Map<number, HTMLElement>>(new Map())
  const measureRoRef = useRef<ResizeObserver | null>(null)

  useEffect(() => {
    unmountedRef.current = false
    return () => {
      unmountedRef.current = true
      generationRef.current += 1
      pendingMinChangedRef.current = -1
      flushScheduledRef.current = false
    }
  }, [])

  const scheduleBatchedFlush = useCallback(() => {
    if (flushScheduledRef.current) return
    flushScheduledRef.current = true
    const token = generationRef.current
    const targetLayout = layoutRef.current
    queueMicrotask(() => {
      if (
        unmountedRef.current ||
        generationRef.current !== token ||
        layoutRef.current !== targetLayout
      ) {
        return
      }
      flushScheduledRef.current = false
      const minChanged = pendingMinChangedRef.current
      if (minChanged < 0) return
      pendingMinChangedRef.current = -1
      updateOffsetsFromRef.current(targetLayout.offsets, targetLayout.sizes, minChanged)
      setLayoutVersion((v) => v + 1)
    })
  }, [])

  const queueMeasuredHeight = useCallback(
    (index: number, height: number) => {
      if (!Number.isFinite(height) || height <= 0) return
      const entry = entriesRef.current[index]
      if (!entry) return
      const key = measureKeyRef.current(entry)
      const prev = layoutRef.current.sizes[index] ?? 0
      if (Math.abs(prev - height) < 0.5) return
      measuredHeightsRef.current.set(key, height)
      layoutRef.current.sizes[index] = height
      if (pendingMinChangedRef.current < 0 || index < pendingMinChangedRef.current) {
        pendingMinChangedRef.current = index
      }
      scheduleBatchedFlush()
    },
    [scheduleBatchedFlush],
  )

  useEffect(() => {
    if (typeof ResizeObserver === "undefined") return
    const ro = new ResizeObserver((roEntries) => {
      if (unmountedRef.current) return
      let minChanged = pendingMinChangedRef.current
      let hasRoChange = false
      for (const roEntry of roEntries) {
        const el = roEntry.target as HTMLElement
        const idx = elToIndexRef.current.get(el)
        if (idx === undefined) continue
        const entry = entriesRef.current[idx]
        if (!entry) continue
        const measured =
          roEntry.borderBoxSize?.[0]?.blockSize ?? el.getBoundingClientRect().height
        if (!Number.isFinite(measured) || measured <= 0) continue
        const prev = layoutRef.current.sizes[idx] ?? 0
        if (Math.abs(prev - measured) < 0.5) continue
        measuredHeightsRef.current.set(measureKeyRef.current(entry), measured)
        layoutRef.current.sizes[idx] = measured
        hasRoChange = true
        if (minChanged < 0 || idx < minChanged) minChanged = idx
      }
      if (hasRoChange && minChanged >= 0) {
        pendingMinChangedRef.current = -1
        updateOffsetsFromRef.current(layoutRef.current.offsets, layoutRef.current.sizes, minChanged)
        setLayoutVersion((v) => v + 1)
      }
    })
    measureRoRef.current = ro
    for (const el of elToIndexRef.current.keys()) {
      ro.observe(el)
    }
    return () => {
      ro.disconnect()
      measureRoRef.current = null
    }
  }, [])

  const onMeasure = useCallback<MeasureEntryCallback>(
    (entryIndex, el, detachingEl) => {
      if (el === null) {
        const targetEl = detachingEl ?? indexToElRef.current.get(entryIndex)
        if (!targetEl) return
        if (indexToElRef.current.get(entryIndex) === targetEl) {
          indexToElRef.current.delete(entryIndex)
        }
        if (elToIndexRef.current.get(targetEl) === entryIndex) {
          elToIndexRef.current.delete(targetEl)
          measureRoRef.current?.unobserve(targetEl)
        }
        return
      }
      const prevIdxForEl = elToIndexRef.current.get(el)
      if (
        prevIdxForEl !== undefined &&
        prevIdxForEl !== entryIndex &&
        indexToElRef.current.get(prevIdxForEl) === el
      ) {
        indexToElRef.current.delete(prevIdxForEl)
      }
      const prevElForIdx = indexToElRef.current.get(entryIndex)
      if (
        prevElForIdx &&
        prevElForIdx !== el &&
        elToIndexRef.current.get(prevElForIdx) === entryIndex
      ) {
        measureRoRef.current?.unobserve(prevElForIdx)
        elToIndexRef.current.delete(prevElForIdx)
      }
      indexToElRef.current.set(entryIndex, el)
      elToIndexRef.current.set(el, entryIndex)
      measureRoRef.current?.observe(el)
      const rectHeight = el.getBoundingClientRect().height
      if (rectHeight > 0) {
        queueMeasuredHeight(entryIndex, rectHeight)
      }
    },
    [queueMeasuredHeight],
  )

  return {
    layout,
    layoutRef,
    layoutVersion,
    measuredHeightsRef,
    onMeasure,
  }
}
