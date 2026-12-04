import fs from 'fs-extra'
import path from 'path'
import os from 'os'
import { execFile } from 'child_process'
import { promisify } from 'util'
import type { Readable, Writable } from 'stream'
import type { FileInfo, FileStats, IFileSystemAdapter, SearchQuery } from './types'
import { LOCAL_CAPABILITIES, type DeviceCapabilities } from './capabilities'
import { buildSpotlightQuery } from './spotlightQuery'

const execFileAsync = promisify(execFile)
const LIST_STAT_CONCURRENCY = 32
const SPOTLIGHT_MAX_RESULTS = 500
const SPOTLIGHT_TIMEOUT_MS = 4000

export class LocalAdapter implements IFileSystemAdapter {
  readonly type = 'local'
  readonly deviceId = 'local'
  readonly name: string

  constructor() {
    this.name = os.hostname()
  }

  getCapabilities(): DeviceCapabilities {
    return LOCAL_CAPABILITIES
  }

  async connect(): Promise<void> {
    // Local filesystem is always connected
  }

  async disconnect(): Promise<void> {
    // No-op for local filesystem
  }

  isConnected(): boolean {
    return true
  }

  async list(dirPath: string): Promise<FileInfo[]> {
    const entries = await fs.readdir(dirPath, { withFileTypes: true })
    const files: FileInfo[] = []
    let nextIndex = 0

    // Metadata is needed for the list columns, but awaiting every stat in
    // sequence makes large or network-backed directories feel stalled. Workers
    // preserve a bounded amount of filesystem pressure while filling the list.
    const worker = async () => {
      while (nextIndex < entries.length) {
        const entry = entries[nextIndex++]
        const fullPath = path.join(dirPath, entry.name)

        try {
          const stats = await fs.stat(fullPath)
          // 符号链接：链接自身标记 + 原始目标（readdir withFileTypes 已给出）
          const isSymlink = entry.isSymbolicLink()
          let symlinkTarget: string | undefined
          if (isSymlink) {
            try {
              symlinkTarget = await fs.readlink(fullPath)
            } catch {
              symlinkTarget = undefined
            }
          }
          files.push({
            name: entry.name,
            path: fullPath,
            isDirectory: entry.isDirectory(),
            isFile: entry.isFile(),
            size: stats.size,
            modifiedTime: stats.mtime.toISOString(),
            createdTime: stats.birthtime.toISOString(),
            mode: stats.mode,
            extension: entry.isFile() ? path.extname(entry.name).toLowerCase() : undefined,
            isSymlink,
            symlinkTarget
          })
        } catch {
          // Skip files we can't access
        }
      }
    }

    await Promise.all(Array.from(
      { length: Math.min(LIST_STAT_CONCURRENCY, entries.length) },
      () => worker()
    ))

    // Sort: directories first, then by name
    return files.sort((a, b) => {
      if (a.isDirectory !== b.isDirectory) {
        return a.isDirectory ? -1 : 1
      }
      return a.name.localeCompare(b.name)
    })
  }

  async mkdir(dirPath: string): Promise<void> {
    await fs.ensureDir(dirPath)
  }

  async rmdir(dirPath: string, recursive = false): Promise<void> {
    if (recursive) {
      await fs.remove(dirPath)
    } else {
      await fs.rmdir(dirPath)
    }
  }

  async readFile(filePath: string): Promise<Buffer> {
    return fs.readFile(filePath)
  }

  async writeFile(filePath: string, data: Buffer): Promise<void> {
    await fs.ensureDir(path.dirname(filePath))
    await fs.writeFile(filePath, data)
  }

  async delete(targetPath: string): Promise<void> {
    await fs.remove(targetPath)
  }

  async rename(oldPath: string, newPath: string): Promise<void> {
    await fs.move(oldPath, newPath)
  }

  async copy(srcPath: string, dstPath: string): Promise<void> {
    await fs.ensureDir(path.dirname(dstPath))
    await fs.copy(srcPath, dstPath)
  }

  async openReadStream(filePath: string): Promise<Readable> {
    return fs.createReadStream(filePath)
  }

  async openWriteStream(filePath: string): Promise<Writable> {
    await fs.ensureDir(path.dirname(filePath))
    return fs.createWriteStream(filePath)
  }

  async stat(targetPath: string): Promise<FileStats> {
    const stats = await fs.stat(targetPath)
    return {
      size: stats.size,
      isDirectory: stats.isDirectory(),
      isFile: stats.isFile(),
      modifiedTime: stats.mtime.toISOString(),
      createdTime: stats.birthtime.toISOString(),
      mode: stats.mode
    }
  }

  async exists(targetPath: string): Promise<boolean> {
    return fs.pathExists(targetPath)
  }

  async search(dirPath: string, query: SearchQuery): Promise<FileInfo[]> {
    // macOS 优先走 Spotlight (mdfind -onlyin) 毫秒级检索；若未建索引/超时/返回空则优雅回退递归扫描
    if (process.platform === 'darwin') {
      const spotlightResults = await this.searchWithSpotlight(dirPath, query)
      if (spotlightResults && spotlightResults.length > 0) {
        return spotlightResults
      }
    }

    const results: FileInfo[] = []
    const pattern = query.pattern.toLowerCase()
    const fileTypes = query.fileTypes || []

    const searchRecursive = async (currentPath: string): Promise<void> => {
      if (results.length >= SPOTLIGHT_MAX_RESULTS) return
      try {
        const entries = await fs.readdir(currentPath, { withFileTypes: true })

        for (const entry of entries) {
          if (results.length >= SPOTLIGHT_MAX_RESULTS) return
          const fullPath = path.join(currentPath, entry.name)

          // Check if name matches pattern
          const nameMatches = entry.name.toLowerCase().includes(pattern) ||
                             this.matchWildcard(entry.name, pattern)

          // Check file type
          const ext = path.extname(entry.name).toLowerCase()
          const typeMatches = fileTypes.length === 0 || fileTypes.includes(ext)

          if (nameMatches && typeMatches) {
            try {
              const stats = await fs.stat(fullPath)
              results.push({
                name: entry.name,
                path: fullPath,
                isDirectory: entry.isDirectory(),
                isFile: entry.isFile(),
                size: stats.size,
                modifiedTime: stats.mtime.toISOString(),
                createdTime: stats.birthtime.toISOString(),
                extension: entry.isFile() ? ext : undefined
              })
            } catch {
              // Skip files we can't access
            }
          }

          // Recurse into directories
          if (entry.isDirectory()) {
            await searchRecursive(fullPath)
          }
        }
      } catch {
        // Skip directories we can't access
      }
    }

    await searchRecursive(dirPath)
    return results
  }

  private async searchWithSpotlight(dirPath: string, query: SearchQuery): Promise<FileInfo[] | null> {
    const predicate = buildSpotlightQuery(query.pattern, query.fileTypes)
    if (!predicate) return null
    try {
      const { stdout } = await execFileAsync('mdfind', ['-onlyin', dirPath, predicate], {
        timeout: SPOTLIGHT_TIMEOUT_MS,
        maxBuffer: 8 * 1024 * 1024
      })
      const lines = stdout
        .split('\n')
        .map(line => line.trim())
        .filter(line => line.length > 0 && line !== dirPath)
        .slice(0, SPOTLIGHT_MAX_RESULTS)

      if (lines.length === 0) return []

      const results: FileInfo[] = []
      await Promise.all(lines.map(async (fullPath) => {
        try {
          const stats = await fs.lstat(fullPath)
          const name = path.basename(fullPath)
          const isDir = stats.isDirectory()
          const isFile = stats.isFile()
          const ext = isFile ? path.extname(name).toLowerCase() : undefined
          results.push({
            name,
            path: fullPath,
            isDirectory: isDir,
            isFile,
            size: stats.size,
            modifiedTime: stats.mtime.toISOString(),
            createdTime: stats.birthtime.toISOString(),
            extension: ext,
            mode: stats.mode,
            isSymlink: stats.isSymbolicLink()
          })
        } catch {
          // Spotlight 索引可能短暂滞后于已删除条目，静默跳过
        }
      }))
      return results
    } catch {
      return null
    }
  }

  private matchWildcard(name: string, pattern: string): boolean {
    const regex = new RegExp(
      '^' + pattern
        .replace(/\*/g, '.*')
        .replace(/\?/g, '.')
        .replace(/[.+^${}()|[\]\\]/g, '\\$&') + '$',
      'i'
    )
    return regex.test(name)
  }
  // ── Symlink / 权限（M5；能力位 canSymlink/canChmod/canChown 门控）──

  async symlink(targetPath: string, linkPath: string): Promise<void> {
    await fs.symlink(targetPath, linkPath)
  }

  async readlink(linkPath: string): Promise<string> {
    return fs.readlink(linkPath)
  }

  async chmod(targetPath: string, mode: number): Promise<void> {
    await fs.chmod(targetPath, mode)
  }

  async chown(targetPath: string, uid: number, gid: number): Promise<void> {
    await fs.chown(targetPath, uid, gid)
  }
}
