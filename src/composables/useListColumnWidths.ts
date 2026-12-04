import { onUnmounted, reactive } from 'vue'

export type ResizableColumnKey = 'modified' | 'size' | 'kind' | 'permissions'

export interface ListColumnWidths {
  modified: number
  size: number
  kind: number
  permissions: number
}

const STORAGE_KEY = 'fileman-list-col-widths'

export const DEFAULT_COLUMN_WIDTHS: Readonly<ListColumnWidths> = {
  modified: 160,
  size: 84,
  kind: 96,
  permissions: 112
}

const COLUMN_BOUNDS: Record<ResizableColumnKey, { min: number; max: number }> = {
  modified: { min: 110, max: 280 },
  size: { min: 60, max: 180 },
  kind: { min: 68, max: 220 },
  permissions: { min: 84, max: 220 }
}

function clampWidth(key: ResizableColumnKey, value: number): number {
  const { min, max } = COLUMN_BOUNDS[key]
  return Math.max(min, Math.min(max, Math.round(value)))
}

function loadWidths(): ListColumnWidths {
  if (typeof localStorage === 'undefined') return { ...DEFAULT_COLUMN_WIDTHS }
  try {
    const raw = localStorage.getItem(STORAGE_KEY)
    if (!raw) return { ...DEFAULT_COLUMN_WIDTHS }
    const parsed = JSON.parse(raw) as Partial<Record<ResizableColumnKey, unknown>>
    const result = { ...DEFAULT_COLUMN_WIDTHS }
    for (const key of Object.keys(COLUMN_BOUNDS) as ResizableColumnKey[]) {
      const val = parsed[key]
      if (typeof val === 'number' && Number.isFinite(val)) {
        result[key] = clampWidth(key, val)
      }
    }
    return result
  } catch {
    return { ...DEFAULT_COLUMN_WIDTHS }
  }
}

function saveWidths(widths: ListColumnWidths): void {
  if (typeof localStorage === 'undefined') return
  try {
    localStorage.setItem(STORAGE_KEY, JSON.stringify(widths))
  } catch {
    // storage quota / private mode
  }
}

/**
 * 列表视图列宽拖拽调节（带边界钳制、双击恢复默认与 localStorage 持久化）。
 * 名称列为 flex-1 弹性占据剩余空间，其余元数据列通过本 composable 独立调宽。
 */
export function useListColumnWidths() {
  const widths = reactive<ListColumnWidths>(loadWidths())
  let activeKey: ResizableColumnKey | null = null
  let startX = 0
  let startWidth = 0

  function onMouseMove(e: MouseEvent) {
    if (!activeKey) return
    const delta = e.clientX - startX
    widths[activeKey] = clampWidth(activeKey, startWidth + delta)
  }

  function stopResize() {
    if (!activeKey) return
    activeKey = null
    document.removeEventListener('mousemove', onMouseMove)
    document.removeEventListener('mouseup', stopResize)
    document.body.style.cursor = ''
    saveWidths({ ...widths })
  }

  function startResize(key: ResizableColumnKey, e: MouseEvent) {
    if (e.button !== 0) return
    e.preventDefault()
    e.stopPropagation()
    activeKey = key
    startX = e.clientX
    startWidth = widths[key]
    document.body.style.cursor = 'col-resize'
    document.addEventListener('mousemove', onMouseMove)
    document.addEventListener('mouseup', stopResize)
  }

  function resetWidth(key: ResizableColumnKey) {
    widths[key] = DEFAULT_COLUMN_WIDTHS[key]
    saveWidths({ ...widths })
  }

  onUnmounted(() => {
    stopResize()
  })

  return {
    widths,
    startResize,
    resetWidth
  }
}
