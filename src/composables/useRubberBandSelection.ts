import { computed, onUnmounted, reactive, ref, type Ref } from 'vue'
import type { FileInfo } from '@/types'

export interface RubberBandOptions {
  containerRef: Ref<HTMLElement | null>
  getScrollerEl: () => HTMLElement | null
  getViewMode: () => 'list' | 'grid' | 'columns'
  getDisplayedFiles: () => FileInfo[]
  getSelectedFiles: () => string[]
  getListItemHeight: () => number
  getGridMetrics: () => { rowStride: number; itemsPerRow: number }
  onSelect: (paths: string[]) => void
  onClearSelection: () => void
  perfLog?: (label: string, ...args: unknown[]) => void
}

const AUTO_SCROLL_EDGE_PX = 36
const AUTO_SCROLL_MAX_SPEED = 18

/**
 * Finder 式橡皮筋框选（支持虚拟滚动跨视口自动滚动与内容坐标命中计算）：
 * - 指针靠近滚动容器上下边缘（<=36px 或拖出边界）时自动平滑滚动；
 * - 列表/网格视图结合内容坐标索引范围与可见 DOM 相交，确保滚出 RecycleScroller
 *   视口缓冲区的条目不会丢失选中态。
 */
export function useRubberBandSelection(options: RubberBandOptions) {
  const rubberBand = reactive({
    active: false,
    startX: 0,
    startY: 0,
    currentX: 0,
    currentY: 0,
    startClientX: 0,
    startClientY: 0,
    startScrollTop: 0,
    currentScrollTop: 0,
    cmdKey: false
  })

  const selectionBeforeDrag = ref<string[]>([])
  let suppressNextClick = false
  let rbRafId: number | null = null
  let autoScrollRafId: number | null = null
  let rbLastClientX = 0
  let rbLastClientY = 0
  let startContentY = 0
  let startScrollerTop = 0

  const rubberBandStyle = computed(() => {
    const scrollDelta = rubberBand.currentScrollTop - rubberBand.startScrollTop
    const containerH = options.containerRef.value?.clientHeight ?? 0
    const adjustedStartY = Math.max(0, Math.min(containerH || Infinity, rubberBand.startY - scrollDelta))
    const x = Math.min(rubberBand.startX, rubberBand.currentX)
    const y = Math.min(adjustedStartY, rubberBand.currentY)
    const w = Math.abs(rubberBand.currentX - rubberBand.startX)
    const h = Math.abs(rubberBand.currentY - adjustedStartY)
    return { left: x + 'px', top: y + 'px', width: w + 'px', height: h + 'px' }
  })

  function computeSelection(cx: number, cy: number) {
    if (!rubberBand.active || !options.containerRef.value) return
    const t0 = performance.now()
    const scroller = options.getScrollerEl()
    const viewMode = options.getViewMode()
    const files = options.getDisplayedFiles()
    const selected = new Set<string>(selectionBeforeDrag.value)
    const baseSet = new Set<string>(selectionBeforeDrag.value)

    if (scroller && files.length > 0 && (viewMode === 'list' || viewMode === 'grid')) {
      const scrollerRect = scroller.getBoundingClientRect()
      const currentContentY = cy - scrollerRect.top + scroller.scrollTop
      const topContentY = Math.min(startContentY, currentContentY)
      const bottomContentY = Math.max(startContentY, currentContentY)
      const selLeft = Math.min(cx, rubberBand.startClientX)
      const selRight = Math.max(cx, rubberBand.startClientX)

      if (viewMode === 'list') {
        const rowH = options.getListItemHeight()
        if (selRight >= scrollerRect.left && selLeft <= scrollerRect.right) {
          const firstIdx = Math.max(0, Math.floor(topContentY / rowH))
          const lastIdx = Math.min(files.length - 1, Math.floor(bottomContentY / rowH))
          for (let i = firstIdx; i <= lastIdx; i++) {
            const itemTop = i * rowH
            const itemBottom = itemTop + rowH
            if (itemBottom >= topContentY && itemTop <= bottomContentY) {
              selected.add(files[i].path)
            }
          }
        }
      } else {
        // grid 视图：行方向用内容坐标（跨虚拟滚动缓冲区不丢），列方向按等宽格槽计算
        const { rowStride, itemsPerRow } = options.getGridMetrics()
        if (rowStride > 0 && itemsPerRow > 0 && selRight >= scrollerRect.left && selLeft <= scrollerRect.right) {
          const colWidth = scrollerRect.width / itemsPerRow
          const firstCol = Math.max(0, Math.floor((selLeft - scrollerRect.left) / colWidth))
          const lastCol = Math.min(itemsPerRow - 1, Math.floor((selRight - scrollerRect.left) / colWidth))
          const firstRow = Math.max(0, Math.floor(topContentY / rowStride))
          const lastRow = Math.min(Math.ceil(files.length / itemsPerRow) - 1, Math.floor(bottomContentY / rowStride))
          for (let r = firstRow; r <= lastRow; r++) {
            for (let c = firstCol; c <= lastCol; c++) {
              const idx = r * itemsPerRow + c
              if (idx < files.length) {
                selected.add(files[idx].path)
              }
            }
          }
        }
      }
    } else {
      // 兜底：无 scroller 时按已挂载 DOM 相交判定
      const selLeft = Math.min(cx, rubberBand.startClientX)
      const selRight = Math.max(cx, rubberBand.startClientX)
      const selTop = Math.min(cy, rubberBand.startClientY)
      const selBottom = Math.max(cy, rubberBand.startClientY)
      const items = options.containerRef.value.querySelectorAll<HTMLElement>('[data-file-path]')
      for (const item of items) {
        const itemRect = item.getBoundingClientRect()
        const intersects = !(
          itemRect.right < selLeft ||
          itemRect.left > selRight ||
          itemRect.bottom < selTop ||
          itemRect.top > selBottom
        )
        const path = item.dataset.filePath!
        if (intersects) {
          selected.add(path)
        } else if (!baseSet.has(path)) {
          selected.delete(path)
        }
      }
    }

    options.onSelect(Array.from(selected))
    const elapsed = performance.now() - t0
    if (elapsed > 8) {
      options.perfLog?.(`rubber-band rAF slow: ${elapsed.toFixed(1)}ms selected=${selected.size}`)
    }
  }

  function stopAutoScroll() {
    if (autoScrollRafId !== null) {
      cancelAnimationFrame(autoScrollRafId)
      autoScrollRafId = null
    }
  }

  function autoScrollStep() {
    autoScrollRafId = null
    if (!rubberBand.active) return
    const scroller = options.getScrollerEl()
    if (!scroller) return
    const rect = scroller.getBoundingClientRect()
    let delta = 0
    if (rbLastClientY < rect.top + AUTO_SCROLL_EDGE_PX) {
      const ratio = Math.min(1, (rect.top + AUTO_SCROLL_EDGE_PX - rbLastClientY) / AUTO_SCROLL_EDGE_PX)
      delta = -Math.max(2, Math.round(ratio * AUTO_SCROLL_MAX_SPEED))
    } else if (rbLastClientY > rect.bottom - AUTO_SCROLL_EDGE_PX) {
      const ratio = Math.min(1, (rbLastClientY - (rect.bottom - AUTO_SCROLL_EDGE_PX)) / AUTO_SCROLL_EDGE_PX)
      delta = Math.max(2, Math.round(ratio * AUTO_SCROLL_MAX_SPEED))
    }

    if (delta !== 0) {
      const prev = scroller.scrollTop
      const maxScroll = Math.max(0, scroller.scrollHeight - scroller.clientHeight)
      const next = Math.max(0, Math.min(maxScroll, prev + delta))
      if (next !== prev) {
        scroller.scrollTop = next
        rubberBand.currentScrollTop = next
        computeSelection(rbLastClientX, rbLastClientY)
        autoScrollRafId = requestAnimationFrame(autoScrollStep)
      }
    }
  }

  function ensureAutoScroll() {
    if (autoScrollRafId !== null) return
    const scroller = options.getScrollerEl()
    if (!scroller) return
    const rect = scroller.getBoundingClientRect()
    const nearEdge =
      rbLastClientY < rect.top + AUTO_SCROLL_EDGE_PX ||
      rbLastClientY > rect.bottom - AUTO_SCROLL_EDGE_PX
    if (nearEdge) {
      autoScrollRafId = requestAnimationFrame(autoScrollStep)
    }
  }

  function handleMove(e: MouseEvent) {
    if (!rubberBand.active || !options.containerRef.value) return
    const rect = options.containerRef.value.getBoundingClientRect()
    rubberBand.currentX = e.clientX - rect.left
    rubberBand.currentY = e.clientY - rect.top
    const scroller = options.getScrollerEl()
    if (scroller) rubberBand.currentScrollTop = scroller.scrollTop

    rbLastClientX = e.clientX
    rbLastClientY = e.clientY
    ensureAutoScroll()

    if (rbRafId !== null) return
    rbRafId = requestAnimationFrame(() => {
      rbRafId = null
      computeSelection(rbLastClientX, rbLastClientY)
    })
  }

  function cleanupListeners() {
    document.removeEventListener('mousemove', handleMove)
    document.removeEventListener('mouseup', handleUp)
    if (rbRafId !== null) {
      cancelAnimationFrame(rbRafId)
      rbRafId = null
    }
    stopAutoScroll()
  }

  function handleUp(e: MouseEvent) {
    cleanupListeners()
    const dx = e.clientX - rubberBand.startClientX
    const dy = e.clientY - rubberBand.startClientY
    const scrollDelta = Math.abs(rubberBand.currentScrollTop - rubberBand.startScrollTop)
    const dist = Math.sqrt(dx * dx + dy * dy) + scrollDelta
    rubberBand.active = false
    if (dist < 4) {
      options.onClearSelection()
    } else {
      suppressNextClick = true
    }
  }

  function start(e: MouseEvent) {
    if (!options.containerRef.value) return
    suppressNextClick = false
    const rect = options.containerRef.value.getBoundingClientRect()
    const scroller = options.getScrollerEl()
    const scrollTop = scroller?.scrollTop ?? 0
    startScrollerTop = scroller?.getBoundingClientRect().top ?? rect.top
    startContentY = e.clientY - startScrollerTop + scrollTop

    rubberBand.startClientX = e.clientX
    rubberBand.startClientY = e.clientY
    rubberBand.startX = e.clientX - rect.left
    rubberBand.startY = e.clientY - rect.top
    rubberBand.currentX = rubberBand.startX
    rubberBand.currentY = rubberBand.startY
    rubberBand.startScrollTop = scrollTop
    rubberBand.currentScrollTop = scrollTop
    rubberBand.cmdKey = e.metaKey || e.ctrlKey
    selectionBeforeDrag.value = rubberBand.cmdKey ? [...options.getSelectedFiles()] : []
    rubberBand.active = true
    e.preventDefault()
    document.addEventListener('mousemove', handleMove)
    document.addEventListener('mouseup', handleUp)
  }

  function consumeSuppressedClick(): boolean {
    if (!suppressNextClick) return false
    suppressNextClick = false
    return true
  }

  onUnmounted(() => {
    cleanupListeners()
  })

  return {
    rubberBand,
    rubberBandStyle,
    start,
    consumeSuppressedClick
  }
}
