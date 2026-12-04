import type { FileOperationTask } from '../types/fileOperation'
import { dirname } from './taskDisplay'

export type UndoKind = 'recycle' | 'move' | 'rename' | 'batch-rename'

export type UndoEntry =
  | {
      kind: 'recycle'
      taskId: string
      deviceId: string
      items: Array<{ trashPath: string; originalPath: string }>
    }
  | {
      kind: 'move'
      taskId: string
      deviceId: string
      movedPaths: string[]
      originalDir: string
    }
  | {
      kind: 'rename'
      taskId: string
      deviceId: string
      newPath: string
      oldName: string
    }
  | {
      kind: 'batch-rename'
      taskId: string
      deviceId: string
      pairs: Array<{ sourcePath: string; newName: string }>
    }

function posixBasename(filePath: string): string {
  const trimmed = filePath.replace(/\/+$/, '')
  const idx = trimmed.lastIndexOf('/')
  return idx >= 0 ? trimmed.slice(idx + 1) : trimmed
}

/**
 * 从已完成的文件任务构建对应的反向撤销条目。
 * 支持：远程 recycle → restore、同设备单父目录 move → 反向 move、
 * 单文件 rename → 改回原名、batch-rename → 倒序改回原名。
 */
export function buildUndoEntryFromTask(task: FileOperationTask): UndoEntry | null {
  if (task.status !== 'completed') return null
  const succeeded = task.progress.itemResults.filter(r => r.status === 'success' && r.targetPath)
  if (succeeded.length === 0) return null

  if (task.type === 'recycle' && task.sourceDeviceId !== 'local') {
    return {
      kind: 'recycle',
      taskId: task.id,
      deviceId: task.sourceDeviceId,
      items: succeeded.map(r => ({ trashPath: r.targetPath!, originalPath: r.sourcePath }))
    }
  }

  if (task.type === 'move') {
    const targetDevice = task.targetDeviceId ?? task.sourceDeviceId
    if (targetDevice !== task.sourceDeviceId) return null
    const parents = new Set(task.sourcePaths.map(p => dirname(p)))
    if (parents.size !== 1) return null
    return {
      kind: 'move',
      taskId: task.id,
      deviceId: task.sourceDeviceId,
      movedPaths: succeeded.map(r => r.targetPath!),
      originalDir: [...parents][0]
    }
  }

  if (task.type === 'rename') {
    const first = succeeded[0]
    const oldName = posixBasename(first.sourcePath)
    if (!oldName || !first.targetPath) return null
    return {
      kind: 'rename',
      taskId: task.id,
      deviceId: task.sourceDeviceId,
      newPath: first.targetPath,
      oldName
    }
  }

  if (task.type === 'batch-rename') {
    // 倒序还原，避免 A→B, B→C 链式重命名回退时目标冲突
    const pairs = [...succeeded]
      .reverse()
      .map(r => ({ sourcePath: r.targetPath!, newName: posixBasename(r.sourcePath) }))
      .filter(p => p.sourcePath && p.newName)
    if (pairs.length === 0) return null
    return {
      kind: 'batch-rename',
      taskId: task.id,
      deviceId: task.sourceDeviceId,
      pairs
    }
  }

  return null
}
