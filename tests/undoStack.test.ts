import assert from 'node:assert/strict'
import { buildUndoEntryFromTask } from '../src/utils/undoStack'
import type { FileOperationTask } from '../src/types/fileOperation'

function makeTask(over: Partial<FileOperationTask>): FileOperationTask {
  return {
    id: 't-1',
    type: 'rename',
    sourceDeviceId: 'local',
    sourcePaths: ['/dir/old.txt'],
    status: 'completed',
    progress: {
      currentFile: '',
      currentFileIndex: 0,
      totalFiles: 1,
      bytesTransferred: 0,
      totalBytes: 0,
      speed: 0,
      itemResults: [{ sourcePath: '/dir/old.txt', targetPath: '/dir/new.txt', status: 'success' }]
    },
    createdAt: Date.now(),
    ...over
  }
}

// 单文件重命名撤销
const renameEntry = buildUndoEntryFromTask(makeTask({ type: 'rename' }))
assert.deepEqual(renameEntry, {
  kind: 'rename',
  taskId: 't-1',
  deviceId: 'local',
  newPath: '/dir/new.txt',
  oldName: 'old.txt'
})

// 批量重命名倒序还原，跳过失败项
const batchEntry = buildUndoEntryFromTask(makeTask({
  id: 't-2',
  type: 'batch-rename',
  sourcePaths: ['/dir/a.txt', '/dir/b.txt', '/dir/c.txt'],
  progress: {
    currentFile: '',
    currentFileIndex: 3,
    totalFiles: 3,
    bytesTransferred: 0,
    totalBytes: 0,
    speed: 0,
    itemResults: [
      { sourcePath: '/dir/a.txt', targetPath: '/dir/01-a.txt', status: 'success' },
      { sourcePath: '/dir/b.txt', targetPath: '/dir/02-b.txt', status: 'failed', error: 'exists' },
      { sourcePath: '/dir/c.txt', targetPath: '/dir/03-c.txt', status: 'success' }
    ]
  }
}))
assert.deepEqual(batchEntry, {
  kind: 'batch-rename',
  taskId: 't-2',
  deviceId: 'local',
  pairs: [
    { sourcePath: '/dir/03-c.txt', newName: 'c.txt' },
    { sourcePath: '/dir/01-a.txt', newName: 'a.txt' }
  ]
})

// 跨设备 move 不可撤销
assert.equal(buildUndoEntryFromTask(makeTask({
  type: 'move',
  sourceDeviceId: 'local',
  targetDeviceId: 'ssh-1',
  sourcePaths: ['/a/1.txt'],
  progress: {
    currentFile: '', currentFileIndex: 1, totalFiles: 1, bytesTransferred: 0, totalBytes: 0, speed: 0,
    itemResults: [{ sourcePath: '/a/1.txt', targetPath: '/remote/1.txt', status: 'success' }]
  }
})), null)

// copy 不可撤销
assert.equal(buildUndoEntryFromTask(makeTask({ type: 'copy' })), null)

console.log('✓ undoStack 单元测试通过')
