import assert from 'node:assert/strict'
import { sortFiles } from '../src/utils/fileSorting'
import type { FileInfo } from '../shared/types'

function item(over: Partial<FileInfo>): FileInfo {
  return {
    name: 'a.txt',
    path: '/a.txt',
    isDirectory: false,
    isFile: true,
    size: 10,
    modifiedTime: '2026-08-15T00:00:00Z',
    extension: '.txt',
    ...over
  }
}

const sample = [
  item({ name: 'file10.txt', path: '/file10.txt', size: 100, modifiedTime: '2026-08-10T00:00:00Z' }),
  item({ name: 'file2.txt', path: '/file2.txt', size: 20, modifiedTime: '2026-08-12T00:00:00Z' }),
  item({ name: 'zeta', path: '/zeta', isDirectory: true, isFile: false, size: 0, extension: undefined, modifiedTime: '2026-08-01T00:00:00Z' }),
  item({ name: 'alpha.md', path: '/alpha.md', size: 50, extension: '.md', modifiedTime: '2026-08-18T00:00:00Z' })
]

// 默认：文件夹优先 + 自然数字升序
assert.deepEqual(
  sortFiles(sample).map(f => f.name),
  ['zeta', 'alpha.md', 'file2.txt', 'file10.txt']
)

// 按大小降序，文件夹仍置顶
assert.deepEqual(
  sortFiles(sample, { field: 'size', direction: 'desc', foldersFirst: true }).map(f => f.name),
  ['zeta', 'file10.txt', 'alpha.md', 'file2.txt']
)

// 关闭 foldersFirst 时按修改时间降序
assert.deepEqual(
  sortFiles(sample, { field: 'modifiedTime', direction: 'desc', foldersFirst: false }).map(f => f.name),
  ['alpha.md', 'file2.txt', 'file10.txt', 'zeta']
)

console.log('✓ fileSorting 单元测试通过')
