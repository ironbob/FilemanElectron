import type { FileInfo } from '../types'
import type { FileSortDescriptor } from '../types/fileBrowser'

export const DEFAULT_FILE_SORT: Readonly<FileSortDescriptor> = {
  field: 'name',
  direction: 'asc',
  foldersFirst: true
}

/**
 * 文件列表纯排序函数：支持按名称/大小/修改时间/扩展名排序、文件夹优先、自然数字序。
 */
export function sortFiles(files: readonly FileInfo[], sort: FileSortDescriptor = DEFAULT_FILE_SORT): FileInfo[] {
  return [...files].sort((left, right) => {
    if (sort.foldersFirst && left.isDirectory !== right.isDirectory) {
      return left.isDirectory ? -1 : 1
    }
    const leftValue =
      sort.field === 'size'
        ? left.size
        : sort.field === 'modifiedTime'
          ? Date.parse(left.modifiedTime)
          : sort.field === 'extension'
            ? left.extension || ''
            : left.name
    const rightValue =
      sort.field === 'size'
        ? right.size
        : sort.field === 'modifiedTime'
          ? Date.parse(right.modifiedTime)
          : sort.field === 'extension'
            ? right.extension || ''
            : right.name
    const comparison =
      typeof leftValue === 'number' && typeof rightValue === 'number'
        ? leftValue - rightValue
        : String(leftValue).localeCompare(String(rightValue), undefined, { numeric: true, sensitivity: 'base' })
    return sort.direction === 'asc' ? comparison : -comparison
  })
}
