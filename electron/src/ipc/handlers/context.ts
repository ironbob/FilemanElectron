import type { BrowserWindow } from 'electron'
import type { FileInfoWindowContext } from '@shared/types'
import type { ConfigService } from '../../services/ConfigService'
import type { CredentialService } from '../../services/CredentialService'
import type { DeviceManager } from '../../services/DeviceManager'
import type { FileOperationManager } from '../../services/FileOperationManager'
import type { ThumbnailService } from '../../services/ThumbnailService'
import type { ImageDecodeService } from '../../services/ImageDecodeService'
import type { ImageEditService } from '../../services/ImageEditService'
import type { VideoConvertService } from '../../services/VideoConvertService'
import type { ApkInstallService } from '../../services/ApkInstallService'
import type { HapInstallService } from '../../services/HapInstallService'
import type { ApkInfoService } from '../../services/ApkInfoService'
import type { ZipService } from '../../services/ZipService'
import type { VolumeScanner } from '../../services/VolumeScanner'
import type { HostShellService } from '../../services/HostShellService'
import type { SystemClipboardService } from '../../services/SystemClipboardService'
import type { FileMetadataService } from '../../services/FileMetadataService'
import type { ArchiveService } from '../../services/ArchiveService'
import type { SevenZipService } from '../../services/SevenZipService'
import type { XattrService } from '../../services/XattrService'
import type { MobileScreenshotService } from '../../services/MobileScreenshotService'
import type { MobileLogService } from '../../services/MobileLogService'
import type { ContentVerificationService } from '../../services/ContentVerificationService'
import type { DirectoryStatsService } from '../../services/DirectoryStatsService'
import type { MediaInfoService } from '../../services/MediaInfoService'
import type { WatchService } from '../../services/WatchService'
import type { GitStatusService } from '../../services/GitStatusService'
import type { ChecksumService } from '../../services/ChecksumService'
import type { DuplicateFinderService } from '../../services/DuplicateFinderService'
import type { GrepService } from '../../services/GrepService'
import type { SpaceAnalyzerService } from '../../services/SpaceAnalyzerService'

/**
 * 主进程组合根向各域 IPC handler 模块注入的统一上下文。
 * 窗口访问一律通过方法委托，天然支持多主窗口广播与聚焦定位。
 */
export interface MainContext {
  configService: ConfigService
  credentialService: CredentialService
  deviceManager: DeviceManager
  fileOperationManager: FileOperationManager
  thumbnailService: ThumbnailService
  imageDecodeService: ImageDecodeService
  imageEditService: ImageEditService
  videoConvertService: VideoConvertService
  apkInstallService: ApkInstallService
  hapInstallService: HapInstallService
  apkInfoService: ApkInfoService
  zipService: ZipService
  volumeScanner: VolumeScanner
  hostShellService: HostShellService
  systemClipboardService: SystemClipboardService
  fileMetadataService: FileMetadataService
  archiveService: ArchiveService
  sevenZipService: SevenZipService
  xattrService: XattrService
  mobileScreenshotService: MobileScreenshotService
  mobileLogService: MobileLogService
  contentVerificationService: ContentVerificationService
  directoryStatsService: DirectoryStatsService
  mediaInfoService: MediaInfoService
  watchService: WatchService
  gitStatusService: GitStatusService
  checksumService: ChecksumService
  duplicateFinderService: DuplicateFinderService
  grepService: GrepService
  spaceAnalyzerService: SpaceAnalyzerService
  fileInfoWindowContexts: Map<number, FileInfoWindowContext>
  getPrimaryMainWindow: () => BrowserWindow | null
  broadcastToMainWindows: (channel: string, ...args: unknown[]) => void
  createMainWindow: (initialLocation?: { deviceId?: string; path?: string }) => BrowserWindow
  createFileInfoWindow: (parent: BrowserWindow | null, context: FileInfoWindowContext) => void
}
