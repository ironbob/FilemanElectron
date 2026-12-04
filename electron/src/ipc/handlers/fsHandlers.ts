import { ipcMain, nativeImage } from 'electron'
import path, { basename, dirname, join } from 'path'
import fs from 'fs-extra'
import { CH } from '../channels'
import { t } from '../../i18n'
import { isZipVirtualPath, parseZipVirtualPath } from '@shared/zipPath'
import { DirectoryWalker } from '../../services/support/DirectoryWalker'
import type { ZipEntry } from '../../services/ZipService'
import type { FileOperationTask } from '../../services/FileOperationManager'
import type { ContentVerificationRequest } from '../../services/ContentVerificationService'
import type {
  DirectoryStatsRequest,
  HexSavePiece,
  ReadChunkResult,
  SaveHexFileResult,
  XattrEntry
} from '@shared/types'
import type { MainContext } from './context'

const log = console

const NATIVE_DRAG_ICON = nativeImage.createFromDataURL(
  'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLvkAAAAABJRU5ErkJggg=='
)

/** 按 innerPath 查 ZIP 条目（容错尾 '/'，与 parseZipVirtualPath 归一化一致）。 */
function findZipEntry(entries: ZipEntry[], innerPath: string): ZipEntry | undefined {
  const normalized = innerPath.replace(/\/+$/, '')
  return entries.find(e => e.path === normalized)
}

function assertXattrTarget(deviceId: string, targetPath: string): void {
  if (deviceId !== 'local') throw new Error(t('errors.main.xattrLocalOnly'))
  if (isZipVirtualPath(targetPath)) throw new Error(t('errors.main.xattrZipEntryUnsupported'))
}

/** 文件系统 CRUD、ZIP 虚拟路径、符号链接/权限/xattr、分块/Hex、对比校验、归档与原生拖拽 IPC。 */
export function registerFileSystemHandlers(ctx: MainContext): void {
  const {
    deviceManager,
    fileOperationManager,
    zipService,
    xattrService,
    contentVerificationService,
    directoryStatsService,
    mediaInfoService,
    fileMetadataService,
    archiveService,
    sevenZipService
  } = ctx

  // ============ Symlink / Permission ============
  ipcMain.handle(CH.invoke.fsSymlink, async (_, deviceId: string, targetPath: string, linkPath: string): Promise<void> => {
    const adapter = await deviceManager.getReadyAdapter(deviceId)
    if (!adapter.getCapabilities().canSymlink || !adapter.symlink) {
      throw new Error(t('errors.main.symlinkUnsupported'))
    }
    return adapter.symlink(targetPath, linkPath)
  })

  ipcMain.handle(CH.invoke.fsReadlink, async (_, deviceId: string, linkPath: string): Promise<string> => {
    const adapter = await deviceManager.getReadyAdapter(deviceId)
    if (!adapter.getCapabilities().canSymlink || !adapter.readlink) {
      throw new Error(t('errors.main.readlinkUnsupported'))
    }
    return adapter.readlink(linkPath)
  })

  ipcMain.handle(CH.invoke.fsChmod, async (_, deviceId: string, targetPath: string, mode: number, recursive: boolean): Promise<void> => {
    const adapter = await deviceManager.getReadyAdapter(deviceId)
    if (!adapter.getCapabilities().canChmod || !adapter.chmod) {
      throw new Error(t('errors.main.chmodUnsupported'))
    }
    if (!recursive) return adapter.chmod(targetPath, mode)
    await adapter.chmod(targetPath, mode)
    const stat = await adapter.stat(targetPath)
    if (!stat.isDirectory) return
    const walker = new DirectoryWalker(deviceManager)
    await walker.walk(deviceId, targetPath, () => false, {
      onFile: async file => { await adapter.chmod!(file.path, mode) },
      onDirectory: async dir => { await adapter.chmod!(dir.path, mode) }
    })
  })

  ipcMain.handle(CH.invoke.fsChown, async (_, deviceId: string, targetPath: string, uid: number, gid: number): Promise<void> => {
    const adapter = await deviceManager.getReadyAdapter(deviceId)
    if (!adapter.getCapabilities().canChown || !adapter.chown) {
      throw new Error(t('errors.main.chownUnsupported'))
    }
    return adapter.chown(targetPath, uid, gid)
  })

  // ============ xattr ============
  ipcMain.handle(CH.invoke.fsXattrList, async (_, deviceId: string, targetPath: string): Promise<XattrEntry[]> => {
    assertXattrTarget(deviceId, targetPath)
    return xattrService.list(targetPath)
  })

  ipcMain.handle(CH.invoke.fsXattrRemove, async (_, deviceId: string, targetPath: string, name: string, recursive: boolean): Promise<void> => {
    assertXattrTarget(deviceId, targetPath)
    return xattrService.remove(targetPath, name, recursive)
  })

  ipcMain.handle(CH.invoke.fsXattrSet, async (_, deviceId: string, targetPath: string, name: string, value: string): Promise<void> => {
    assertXattrTarget(deviceId, targetPath)
    return xattrService.set(targetPath, name, value)
  })

  // ============ Read Chunk & Hex Save ============
  ipcMain.handle(CH.invoke.fsReadChunk, async (_, deviceId: string, filePath: string, offset: number, length: number): Promise<ReadChunkResult> => {
    if (isZipVirtualPath(filePath)) {
      const { zipFilePath, innerPath } = parseZipVirtualPath(filePath)
      const entry = findZipEntry(await zipService.getEntries(zipFilePath), innerPath)
      if (!entry) throw new Error(`ZIP entry not found: ${innerPath}`)
      if (entry.size > 32 * 1024 * 1024) {
        throw new Error(t('errors.main.readChunkStreamUnsupported'))
      }
      const buffer = await zipService.readEntry(zipFilePath, innerPath)
      const start = Math.max(0, Math.min(Math.floor(offset), entry.size))
      const end = Math.min(start + Math.max(1, Math.floor(length)), entry.size)
      const slice = end > start ? buffer.subarray(start, end) : Buffer.alloc(0)
      return { base64: slice.toString('base64'), bytesRead: slice.length, fileSize: entry.size }
    }
    const adapter = await deviceManager.getReadyAdapter(deviceId)
    const st = await adapter.stat(filePath)
    const fileSize = st.size
    const start = Math.max(0, Math.min(Math.floor(offset), fileSize))
    const end = Math.min(start + Math.max(1, Math.floor(length)), fileSize)
    if (end <= start) return { base64: '', bytesRead: 0, fileSize }

    if (adapter.type === 'local') {
      const stream = fs.createReadStream(filePath, { start, end: end - 1 })
      const chunks: Buffer[] = []
      for await (const chunk of stream) chunks.push(chunk as Buffer)
      const buffer = Buffer.concat(chunks)
      return { base64: buffer.toString('base64'), bytesRead: buffer.length, fileSize }
    }

    const capabilities = adapter.getCapabilities()
    if (capabilities.canStream && adapter.openReadStream) {
      const stream = await adapter.openReadStream(filePath)
      const chunks: Buffer[] = []
      let received = 0
      let skipped = 0
      for await (const chunkRaw of stream) {
        const chunk = chunkRaw as Buffer
        if (skipped < start) {
          const need = start - skipped
          if (chunk.length <= need) {
            skipped += chunk.length
            continue
          }
          const tail = chunk.subarray(need)
          skipped = start
          const take = Math.min(tail.length, end - start - received)
          chunks.push(tail.subarray(0, take))
          received += take
        } else if (received < end - start) {
          const take = Math.min(chunk.length, end - start - received)
          chunks.push(chunk.subarray(0, take))
          received += take
        }
        if (received >= end - start) {
          stream.destroy()
          break
        }
      }
      const buffer = Buffer.concat(chunks)
      return { base64: buffer.toString('base64'), bytesRead: buffer.length, fileSize }
    }

    if (fileSize > 32 * 1024 * 1024) {
      throw new Error(t('errors.main.readChunkStreamUnsupported'))
    }
    const full = await adapter.readFile(filePath)
    const slice = full.subarray(start, end)
    return { base64: slice.toString('base64'), bytesRead: slice.length, fileSize }
  })

  ipcMain.handle(CH.invoke.fsSaveHexFile, async (_, deviceId: string, filePath: string, pieces: HexSavePiece[]): Promise<SaveHexFileResult> => {
    const adapter = await deviceManager.getReadyAdapter(deviceId)
    if (adapter.type !== 'local') {
      throw new Error(t('errors.main.hexSaveUnsupported'))
    }
    const st = await adapter.stat(filePath)
    let bytesWritten = 0
    for (const piece of pieces) {
      if (piece.kind === 'base') {
        if (piece.start < 0 || piece.length < 0 || piece.start + piece.length > st.size) {
          throw new Error(t('errors.main.hexSavePieceOutOfBounds', { start: piece.start, length: piece.length, size: st.size }))
        }
        bytesWritten += piece.length
      } else {
        bytesWritten += Buffer.from(piece.base64, 'base64').length
      }
    }

    const tempPath = join(dirname(filePath), `.${basename(filePath)}.hexsave-${process.pid}-${Date.now()}.tmp`)
    const out = fs.createWriteStream(tempPath, { mode: st.mode })
    try {
      await new Promise<void>((resolve, reject) => {
        out.on('error', reject)
        void (async () => {
          const write = (chunk: Buffer): Promise<void> | void =>
            out.write(chunk) ? undefined : new Promise<void>(onDrain => out.once('drain', () => onDrain()))
          for (const piece of pieces) {
            if (piece.kind === 'edit') {
              await write(Buffer.from(piece.base64, 'base64'))
              continue
            }
            if (piece.length === 0) continue
            const src = fs.createReadStream(filePath, { start: piece.start, end: piece.start + piece.length - 1 })
            src.on('error', reject)
            for await (const chunkRaw of src) {
              await write(chunkRaw as Buffer)
            }
          }
          out.end()
          out.on('finish', () => resolve())
        })().catch(reject)
      })
      await fs.promises.rename(tempPath, filePath)
      return { bytesWritten }
    } catch (error) {
      out.destroy()
      await fs.promises.rm(tempPath, { force: true }).catch(() => undefined)
      throw error instanceof Error
        ? new Error(t('errors.main.hexSaveFailed', { message: error.message }))
        : new Error(t('errors.main.hexSaveFailedNoDetail'))
    }
  })

  // ============ Core File System ============
  ipcMain.handle(CH.invoke.fsList, async (_, deviceId: string, dirPath: string) => {
    return deviceManager.listFiles(deviceId, dirPath)
  })

  ipcMain.handle(CH.invoke.fsStat, async (_, deviceId: string, targetPath: string) => {
    if (isZipVirtualPath(targetPath)) {
      const { zipFilePath, innerPath } = parseZipVirtualPath(targetPath)
      const entry = findZipEntry(await zipService.getEntries(zipFilePath), innerPath)
      if (!entry) throw new Error(`ZIP entry not found: ${innerPath}`)
      return {
        name: entry.name,
        path: targetPath,
        isDirectory: entry.isDirectory,
        isFile: !entry.isDirectory,
        size: entry.size,
        modifiedTime: entry.modifiedTime,
        extension: entry.isDirectory ? undefined : entry.name.includes('.') ? '.' + entry.name.split('.').pop()!.toLowerCase() : undefined
      }
    }
    return deviceManager.getStats(deviceId, targetPath)
  })

  ipcMain.handle(CH.invoke.fsExists, async (_, deviceId: string, targetPath: string) => {
    if (isZipVirtualPath(targetPath)) {
      try {
        const { zipFilePath, innerPath } = parseZipVirtualPath(targetPath)
        if (!fs.existsSync(zipFilePath)) return false
        if (!innerPath) return true
        return findZipEntry(await zipService.getEntries(zipFilePath), innerPath) !== undefined
      } catch {
        return false
      }
    }
    return deviceManager.exists(deviceId, targetPath)
  })

  ipcMain.handle(CH.invoke.fsMkdir, async (_, deviceId: string, targetPath: string) => {
    return deviceManager.mkdir(deviceId, targetPath)
  })

  ipcMain.handle(CH.invoke.fsDelete, async (_, deviceId: string, targetPath: string) => {
    return deviceManager.delete(deviceId, targetPath)
  })

  ipcMain.handle(CH.invoke.fsRename, async (_, deviceId: string, oldPath: string, newPath: string) => {
    return deviceManager.rename(deviceId, oldPath, newPath)
  })

  ipcMain.handle(CH.invoke.fsReadFile, async (_, deviceId: string, targetPath: string) => {
    if (isZipVirtualPath(targetPath)) {
      const { zipFilePath, innerPath } = parseZipVirtualPath(targetPath)
      const buffer = await zipService.readEntry(zipFilePath, innerPath)
      return buffer.toString('base64')
    }
    const buffer = await deviceManager.readFile(deviceId, targetPath)
    return buffer.toString('base64')
  })

  ipcMain.handle(CH.invoke.fsWriteFile, async (_, deviceId: string, targetPath: string, data: string) => {
    const buffer = Buffer.from(data, 'base64')
    return deviceManager.writeFile(deviceId, targetPath, buffer)
  })

  ipcMain.handle(CH.invoke.fsCopy, async (_, deviceId: string, srcPath: string, dstPath: string) => {
    return deviceManager.copy(deviceId, srcPath, dstPath)
  })

  ipcMain.handle(CH.invoke.fsSearch, async (_, deviceId: string, dirPath: string, query) => {
    return deviceManager.search(deviceId, dirPath, query)
  })

  // ============ Compare, Dir Stats, Media Info, ZIP ============
  ipcMain.handle(CH.invoke.compareVerifyStart, (event, request: ContentVerificationRequest) => {
    log.info('[DirectoryCompareIPC] verification requested', { sessionId: request.sessionId, pairCount: request.pairs.length })
    return contentVerificationService.start(request, progress => {
      if (!event.sender.isDestroyed()) event.sender.send(CH.push.compareVerificationProgress, progress)
    })
  })

  ipcMain.handle(CH.invoke.compareVerifyCancel, (_, taskId: string) => {
    log.info('[DirectoryCompareIPC] verification cancellation requested', { taskId })
    return contentVerificationService.cancel(taskId)
  })

  ipcMain.handle(CH.invoke.fsDirStatsStart, (event, request: DirectoryStatsRequest) => {
    return directoryStatsService.start(request, progress => {
      if (!event.sender.isDestroyed()) event.sender.send(CH.push.dirStatsProgress, progress)
    })
  })

  ipcMain.handle(CH.invoke.fsDirStatsCancel, (_, taskId: string) => {
    return directoryStatsService.cancel(taskId)
  })

  ipcMain.handle(CH.invoke.fsMediaInfo, (_, deviceId: string, filePath: string) => {
    return mediaInfoService.analyze(deviceId, filePath)
  })

  ipcMain.handle(CH.invoke.zipList, async (_, zipFilePath: string, internalPath: string) => {
    try {
      const entries = await zipService.listDirectory(zipFilePath, internalPath)
      console.log(`[zip:list] ${zipFilePath} :: "${internalPath}" → ${entries.length} entries`)
      return entries
    } catch (err) {
      console.error('[zip:list] Error:', err)
      throw err
    }
  })

  ipcMain.handle(CH.invoke.zipReadEntry, async (_, zipFilePath: string, entryPath: string) => {
    const buffer = await zipService.readEntry(zipFilePath, entryPath)
    return buffer.toString('base64')
  })

  // ============ Metadata & Archive ============
  ipcMain.handle(CH.invoke.fileMetadataGet, (_, deviceId: string, filePath: string) =>
    fileMetadataService.get(deviceId, filePath)
  )

  ipcMain.handle(CH.invoke.fileMetadataSetTags, (_, deviceId: string, filePath: string, tags: string[]) =>
    fileMetadataService.setTags(deviceId, filePath, tags)
  )

  ipcMain.handle(CH.invoke.fileMetadataFindByTags, (_, tags: string[]) => fileMetadataService.findByTags(tags))

  ipcMain.handle(CH.invoke.archiveCreate, (_, deviceId: string, sourcePaths: string[], targetDirectory: string, archiveName: string, format?: 'zip' | '7z', password?: string) =>
    fileOperationManager.addTask({
      type: 'archive',
      sourceDeviceId: deviceId,
      sourcePaths,
      targetDeviceId: deviceId,
      targetPath: targetDirectory,
      newName: archiveName,
      format,
      password
    })
  )

  ipcMain.handle(CH.invoke.archiveExtract, async (_, deviceId: string, archivePath: string, targetDirectory: string, password?: string) => {
    const ext = archivePath.split('.').pop()?.toLowerCase()
    if (ext === '7z' || ext === 'rar') {
      if (deviceId !== 'local') throw new Error(t('errors.main.sevenZipLocalOnly'))
      if (!(await sevenZipService.isAvailable())) throw new Error(t('errors.main.sevenZipUnavailable'))
      return sevenZipService.extract(archivePath, targetDirectory, { password })
    }
    return archiveService.extractZip(deviceId, archivePath, targetDirectory)
  })

  ipcMain.handle(CH.invoke.archiveToolInfo, () =>
    sevenZipService.isAvailable().then(sevenZip => ({ sevenZip }))
  )

  // ============ Cross-Device Operations & Native Drag ============
  ipcMain.handle(CH.invoke.fsCopyBetween, async (_, srcDeviceId: string, srcPaths: string[], dstDeviceId: string, dstPath: string) => {
    await fileOperationManager.addTaskAndWait({
      type: 'copy',
      sourceDeviceId: srcDeviceId,
      sourcePaths: srcPaths,
      targetDeviceId: dstDeviceId,
      targetPath: dstPath
    })
  })

  ipcMain.handle(CH.invoke.fsMoveBetween, async (_, srcDeviceId: string, srcPaths: string[], dstDeviceId: string, dstPath: string) => {
    await fileOperationManager.addTaskAndWait({
      type: 'move',
      sourceDeviceId: srcDeviceId,
      sourcePaths: srcPaths,
      targetDeviceId: dstDeviceId,
      targetPath: dstPath
    })
  })

  ipcMain.handle(CH.invoke.fsImportExternal, async (_, sourcePaths: unknown, targetDeviceId: string, targetPath: string): Promise<FileOperationTask> => {
    if (!Array.isArray(sourcePaths)) {
      throw new Error(t('errors.main.dragInvalidPayload'))
    }
    const validSourcePaths = (await Promise.all(sourcePaths
      .filter((sourcePath): sourcePath is string => typeof sourcePath === 'string' && path.isAbsolute(sourcePath))
      .map(async sourcePath => (await fs.pathExists(sourcePath)) ? sourcePath : null)))
      .filter((sourcePath): sourcePath is string => sourcePath !== null)

    if (validSourcePaths.length === 0) {
      throw new Error(t('errors.main.dragNoImportableFiles'))
    }

    return fileOperationManager.addTask({
      type: 'copy',
      sourceDeviceId: 'local',
      sourcePaths: validSourcePaths,
      targetDeviceId,
      targetPath
    })
  })

  ipcMain.on(CH.send.dragStartNative, (event, sourcePaths: unknown, iconDataUrl?: unknown) => {
    if (!Array.isArray(sourcePaths)) {
      console.warn('[DnD][main] dragStartNative rejected: payload is not an array', { sourcePaths })
      return
    }
    const files = sourcePaths.filter(
      (sourcePath): sourcePath is string => typeof sourcePath === 'string' && path.isAbsolute(sourcePath) && fs.existsSync(sourcePath)
    )
    console.info('[DnD][main] dragStartNative', {
      received: sourcePaths.length,
      accepted: files.length,
      rejected: sourcePaths.filter(p => !files.includes(p as string))
    })
    if (files.length === 0) return

    const customIcon =
      typeof iconDataUrl === 'string' && iconDataUrl.startsWith('data:image/')
        ? nativeImage.createFromDataURL(iconDataUrl)
        : nativeImage.createEmpty()
    const icon = customIcon.isEmpty() ? NATIVE_DRAG_ICON : customIcon

    try {
      event.sender.startDrag({ file: files[0], files, icon })
      console.info('[DnD][main] startDrag invoked', { fileCount: files.length, customIcon: !customIcon.isEmpty() })
    } catch (error) {
      console.error('[DnD][main] startDrag failed', { files, error })
    }
  })
}
