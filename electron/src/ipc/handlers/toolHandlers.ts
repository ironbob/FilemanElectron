import { ipcMain } from 'electron'
import { CH } from '../channels'
import { isZipVirtualPath, parseZipVirtualPath } from '@shared/zipPath'
import type { CreateTaskParams, FileOperationTask } from '../../services/FileOperationManager'
import type {
  ChecksumRequest,
  DuplicateScanRequest,
  EditCompressParams,
  EditOps,
  EditSaveSpec,
  GrepRequest,
  ImageEditBatchRequest,
  SpaceAnalysisRequest
} from '@shared/types'
import type { MainContext } from './context'

/** Watch / Git / Checksum / Dupes / Grep / Space / 文件任务队列 / 缩略图与图片编辑 IPC。 */
export function registerToolsAndOpsHandlers(ctx: MainContext): void {
  const {
    deviceManager,
    fileOperationManager,
    thumbnailService,
    imageDecodeService,
    imageEditService,
    zipService,
    watchService,
    gitStatusService,
    checksumService,
    duplicateFinderService,
    grepService,
    spaceAnalyzerService
  } = ctx

  // ============ Watch & Git ============
  ipcMain.handle(CH.invoke.watchSubscribe, (_, deviceId: string, dirPath: string) => {
    return watchService.subscribe(deviceId, dirPath)
  })

  ipcMain.handle(CH.invoke.watchUnsubscribe, (_, deviceId: string, dirPath: string) => {
    watchService.unsubscribe(deviceId, dirPath)
  })

  ipcMain.handle(CH.invoke.gitStatus, (_, deviceId: string, dirPath: string) => {
    if (deviceId !== 'local') return { isRepo: false, entries: [] }
    return gitStatusService.getStatus(dirPath)
  })

  // ============ Long-running Analysis Tools ============
  ipcMain.handle(CH.invoke.checksumStart, (event, request: ChecksumRequest) => {
    return checksumService.start(request, progress => {
      if (!event.sender.isDestroyed()) event.sender.send(CH.push.checksumProgress, progress)
    })
  })
  ipcMain.handle(CH.invoke.checksumCancel, (_, taskId: string) => checksumService.cancel(taskId))

  ipcMain.handle(CH.invoke.dupesStart, (event, request: DuplicateScanRequest) => {
    return duplicateFinderService.start(request, progress => {
      if (!event.sender.isDestroyed()) event.sender.send(CH.push.dupesProgress, progress)
    })
  })
  ipcMain.handle(CH.invoke.dupesCancel, (_, taskId: string) => duplicateFinderService.cancel(taskId))

  ipcMain.handle(CH.invoke.grepStart, (event, request: GrepRequest) => {
    return grepService.start(request, progress => {
      if (!event.sender.isDestroyed()) event.sender.send(CH.push.grepProgress, progress)
    })
  })
  ipcMain.handle(CH.invoke.grepCancel, (_, taskId: string) => grepService.cancel(taskId))

  ipcMain.handle(CH.invoke.spaceStart, (event, request: SpaceAnalysisRequest) => {
    return spaceAnalyzerService.start(request, progress => {
      if (!event.sender.isDestroyed()) event.sender.send(CH.push.spaceProgress, progress)
    })
  })
  ipcMain.handle(CH.invoke.spaceCancel, (_, taskId: string) => spaceAnalyzerService.cancel(taskId))

  // ============ File Operation Queue ============
  ipcMain.handle(CH.invoke.fileOperationCreate, async (_, params: CreateTaskParams): Promise<FileOperationTask> => {
    return fileOperationManager.addTask(params)
  })
  ipcMain.handle(CH.invoke.fileOperationCancel, async (_, taskId: string): Promise<void> => {
    fileOperationManager.cancelTask(taskId)
  })
  ipcMain.handle(CH.invoke.fileOperationRetry, async (_, taskId: string): Promise<FileOperationTask | null> => {
    return fileOperationManager.retryTask(taskId)
  })
  ipcMain.handle(CH.invoke.fileOperationGetQueue, async (): Promise<FileOperationTask[]> => {
    return fileOperationManager.getAllTasks()
  })
  ipcMain.handle(CH.invoke.fileOperationGetHistory, async (): Promise<FileOperationTask[]> => {
    return fileOperationManager.getHistory()
  })
  ipcMain.handle(CH.invoke.fileOperationClearHistory, async (): Promise<void> => {
    fileOperationManager.clearHistory()
  })
  ipcMain.handle(CH.invoke.fileOperationSetQueuePaused, async (_, paused: boolean): Promise<boolean> => {
    return fileOperationManager.setQueuePaused(paused)
  })
  ipcMain.handle(CH.invoke.fileOperationGetQueuePaused, async (): Promise<boolean> => {
    return fileOperationManager.isQueuePaused()
  })

  // ============ Thumbnails & Image Decode/Edit ============
  async function streamRemoteFileHead(deviceId: string, filePath: string, maxBytes: number): Promise<Buffer | null> {
    const adapter = await deviceManager.getReadyAdapter(deviceId)
    const capabilities = adapter.getCapabilities()
    if (!capabilities.canStream || !adapter.openReadStream) return null
    const stream = await adapter.openReadStream(filePath)
    const chunks: Buffer[] = []
    let received = 0
    for await (const chunkRaw of stream) {
      const chunk = chunkRaw as Buffer
      const take = Math.min(chunk.length, maxBytes - received)
      chunks.push(chunk.subarray(0, take))
      received += take
      if (received >= maxBytes) {
        stream.destroy()
        break
      }
    }
    return Buffer.concat(chunks)
  }

  ipcMain.handle(CH.invoke.thumbnailGet, async (_, deviceId: string, filePath: string, size: number, mtime: string, thumbnailSize: 'small' | 'large') => {
    return thumbnailService.getThumbnail(
      deviceId,
      filePath,
      size,
      mtime,
      thumbnailSize,
      (devId, targetPath) => {
        if (isZipVirtualPath(targetPath)) {
          const { zipFilePath, innerPath } = parseZipVirtualPath(targetPath)
          return zipService.readEntry(zipFilePath, innerPath)
        }
        return deviceManager.readFile(devId, targetPath)
      },
      streamRemoteFileHead
    )
  })

  ipcMain.handle(CH.invoke.thumbnailClearCache, async () => {
    await thumbnailService.clearCache()
  })

  ipcMain.handle(CH.invoke.thumbnailGetCacheSize, async () => {
    return thumbnailService.getCacheSize()
  })

  ipcMain.handle(CH.invoke.imageDecodeNative, async (_, deviceId: string, filePath: string, opts?: { maxDim?: number }) => {
    return imageDecodeService.decodeToRaster(deviceId, filePath, opts)
  })

  ipcMain.handle(CH.invoke.imageEditEstimate, (_, filePath: string, params: EditCompressParams) => {
    return imageEditService.estimate(filePath, params)
  })

  ipcMain.handle(CH.invoke.imageEditApply, (_, filePath: string, ops: EditOps, save: EditSaveSpec) => {
    return imageEditService.apply(filePath, ops, save)
  })

  ipcMain.handle(CH.invoke.imageEditBatchStart, (event, request: ImageEditBatchRequest) => {
    return imageEditService.start(request, progress => {
      if (!event.sender.isDestroyed()) event.sender.send(CH.push.imageEditBatchProgress, progress)
    })
  })

  ipcMain.handle(CH.invoke.imageEditBatchCancel, (_, taskId: string) => {
    return imageEditService.cancel(taskId)
  })
}
