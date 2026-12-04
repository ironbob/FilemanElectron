import { app, BrowserWindow, Menu, screen } from 'electron'
import { join } from 'path'
import { ConfigService } from './src/services/ConfigService'
import { CredentialService } from './src/services/CredentialService'
import { DeviceManager } from './src/services/DeviceManager'
import { FileOperationManager } from './src/services/FileOperationManager'
import { ThumbnailService } from './src/services/ThumbnailService'
import { ImageDecodeService } from './src/services/ImageDecodeService'
import { ImageEditService } from './src/services/ImageEditService'
import { VideoConvertService } from './src/services/VideoConvertService'
import { ApkInstallService } from './src/services/ApkInstallService'
import { HapInstallService } from './src/services/HapInstallService'
import { ApkInfoService } from './src/services/ApkInfoService'
import { ZipService } from './src/services/ZipService'
import { VolumeScanner } from './src/services/VolumeScanner'
import { HostShellService } from './src/services/HostShellService'
import { SystemClipboardService } from './src/services/SystemClipboardService'
import { FileMetadataService } from './src/services/FileMetadataService'
import { ArchiveService } from './src/services/ArchiveService'
import { SevenZipService } from './src/services/SevenZipService'
import { XattrService } from './src/services/XattrService'
import { MobileScreenshotService } from './src/services/MobileScreenshotService'
import { MobileLogService } from './src/services/MobileLogService'
import { ContentVerificationService } from './src/services/ContentVerificationService'
import { DirectoryStatsService } from './src/services/DirectoryStatsService'
import { MediaInfoService } from './src/services/MediaInfoService'
import { WatchService } from './src/services/WatchService'
import { GitStatusService } from './src/services/GitStatusService'
import { ChecksumService } from './src/services/ChecksumService'
import { DuplicateFinderService } from './src/services/DuplicateFinderService'
import { GrepService } from './src/services/GrepService'
import { SpaceAnalyzerService } from './src/services/SpaceAnalyzerService'
import { ToolPathResolver } from './src/services/ToolPathResolver'
import { CH } from './src/ipc/channels'
import { setMainLocale, t } from './src/i18n'
import { registerSystemAndShellHandlers } from './src/ipc/handlers/systemHandlers'
import { registerFileSystemHandlers } from './src/ipc/handlers/fsHandlers'
import { registerDeviceAndMobileHandlers } from './src/ipc/handlers/deviceHandlers'
import { registerToolsAndOpsHandlers } from './src/ipc/handlers/toolHandlers'
import type { MainContext } from './src/ipc/handlers/context'
import type { FileInfoWindowContext } from '@shared/types'

const isDev = !app.isPackaged

// 真实 App 端到端验证/自动化的会话隔离钩子：指定 FILEMAN_USER_DATA_DIR 时把
// userData 整体指到独立目录，避免驱动到真实用户数据。必须在服务实例化与 app ready 之前生效。
if (process.env.FILEMAN_USER_DATA_DIR) {
  app.setPath('userData', process.env.FILEMAN_USER_DATA_DIR)
}

// ── 窗口注册表（支持多主窗口 + 独立非模态简介窗口）────────────────────────────
const mainWindows = new Set<BrowserWindow>()
const fileInfoWindowContexts = new Map<number, FileInfoWindowContext>()

function getPrimaryMainWindow(): BrowserWindow | null {
  const focused = BrowserWindow.getFocusedWindow()
  if (focused && mainWindows.has(focused) && !focused.isDestroyed()) return focused
  for (const win of mainWindows) {
    if (!win.isDestroyed()) return win
  }
  return null
}

function broadcastToMainWindows(channel: string, ...args: unknown[]): void {
  for (const win of mainWindows) {
    if (!win.isDestroyed()) {
      win.webContents.send(channel, ...args)
    }
  }
}

function hasFocusedMainWindow(): boolean {
  for (const win of mainWindows) {
    if (!win.isDestroyed() && win.isFocused()) return true
  }
  return false
}

// ── 服务组合根 ────────────────────────────────────────────────────────────────
const configService = new ConfigService()
setMainLocale(configService.get('settings').locale)
const credentialService = new CredentialService()
const deviceManager = new DeviceManager(configService, credentialService)
const fileOperationManager = new FileOperationManager()
const thumbnailService = new ThumbnailService()
const imageDecodeService = new ImageDecodeService(deviceManager)
const imageEditService = new ImageEditService(imageDecodeService)
const videoConvertService = new VideoConvertService()
const apkInstallService = new ApkInstallService({
  adbPath: () => ToolPathResolver.getAdbPath(),
  deviceNameOf: deviceId => deviceManager.getDevice(deviceId)?.name
})
const hapInstallService = new HapInstallService({
  deviceNameOf: deviceId => deviceManager.getDevice(deviceId)?.name
})
const apkInfoService = new ApkInfoService()
const zipService = new ZipService()
const volumeScanner = new VolumeScanner({ scanInterval: 4000 })
const hostShellService = new HostShellService()
const systemClipboardService = new SystemClipboardService()
const fileMetadataService = new FileMetadataService(configService)
const archiveService = new ArchiveService(deviceManager)
const sevenZipService = new SevenZipService()
const xattrService = new XattrService()
const mobileScreenshotService = new MobileScreenshotService(deviceManager)
const mobileLogService = new MobileLogService({
  deviceNameOf: deviceId => deviceManager.getDevice(deviceId)?.name
})
const contentVerificationService = new ContentVerificationService(deviceManager)
const directoryStatsService = new DirectoryStatsService(deviceManager, zipService)
const mediaInfoService = new MediaInfoService()
const gitStatusService = new GitStatusService()
const checksumService = new ChecksumService(deviceManager)
const duplicateFinderService = new DuplicateFinderService(deviceManager)
const grepService = new GrepService(deviceManager)
const spaceAnalyzerService = new SpaceAnalyzerService(deviceManager)

fileOperationManager.setEventBroadcaster((channel, payload) => broadcastToMainWindows(channel, payload))
fileOperationManager.setArchiveService(archiveService)
fileOperationManager.setSevenZipService(sevenZipService)
fileOperationManager.setImageEditService(imageEditService)
fileOperationManager.setVideoConvertService(videoConvertService)
fileOperationManager.setApkInstallService(apkInstallService)
fileOperationManager.setHapInstallService(hapInstallService)
app.on('before-quit', () => videoConvertService.dispose())

const watchService = new WatchService(deviceManager, {
  emit: event => broadcastToMainWindows(CH.push.watchChanged, event),
  shouldSkipRemotePoll: () => mainWindows.size > 0 && !hasFocusedMainWindow()
})

const localAdapter = deviceManager.getAdapter('local')
if (localAdapter) {
  fileOperationManager.registerAdapter('local', localAdapter)
}

// ── 窗口创建工厂 ──────────────────────────────────────────────────────────────
function createMainWindow(initialLocation?: { deviceId?: string; path?: string }): BrowserWindow {
  const workArea = screen.getPrimaryDisplay().workAreaSize
  const existing = getPrimaryMainWindow()
  const cascadeOffset = mainWindows.size > 0 ? 28 : 0
  const baseBounds = existing && !existing.isDestroyed() ? existing.getBounds() : null

  const win = new BrowserWindow({
    width: baseBounds?.width ?? Math.round(workArea.width * 0.7),
    height: baseBounds?.height ?? Math.round(workArea.height * 0.7),
    ...(baseBounds ? { x: baseBounds.x + cascadeOffset, y: baseBounds.y + cascadeOffset } : {}),
    minWidth: 800,
    minHeight: 600,
    titleBarStyle: 'hiddenInset',
    trafficLightPosition: { x: 14, y: 12 },
    ...(process.platform === 'darwin'
      ? { vibrancy: 'sidebar' as const, visualEffectState: 'active' as const, backgroundColor: '#00000000' }
      : {}),
    webPreferences: {
      preload: join(__dirname, '../preload/index.js'),
      nodeIntegration: false,
      contextIsolation: true
    }
  })

  mainWindows.add(win)
  win.on('closed', () => {
    mainWindows.delete(win)
  })

  win.webContents.on('did-finish-load', () => {
    if (win.isDestroyed()) return
    if (process.platform === 'darwin') {
      win.webContents.executeJavaScript(`document.documentElement.setAttribute('data-vibrancy', 'sidebar')`).catch(() => {})
    }
    const currentMobileDevices = deviceManager.getDetectedMobileDevices()
    if (currentMobileDevices.length > 0) {
      win.webContents.send(CH.push.mobileDevicesChanged, currentMobileDevices)
    }
    const currentVolumes = volumeScanner.getVolumes()
    if (currentVolumes.length > 0) {
      win.webContents.send(CH.push.volumesChanged, currentVolumes)
    }
  })

  const query: Record<string, string> = {}
  if (mainWindows.size > 1) query.window = String(win.id)
  if (initialLocation?.deviceId) query.deviceId = initialLocation.deviceId
  if (initialLocation?.path) query.path = initialLocation.path
  const queryString = new URLSearchParams(query).toString()

  if (isDev) {
    const devServerUrl = process.env['ELECTRON_RENDERER_URL'] || 'http://localhost:5173'
    const separator = devServerUrl.includes('?') ? '&' : '?'
    void win.loadURL(queryString ? `${devServerUrl}${separator}${queryString}` : devServerUrl)
  } else {
    void win.loadFile(join(__dirname, '../renderer/index.html'), queryString ? { query } : undefined)
  }

  return win
}

function createFileInfoWindow(parent: BrowserWindow | null, context: FileInfoWindowContext): void {
  const isSingle = context.files.length === 1
  const title = isSingle
    ? t('main.infoWindowTitle', { name: context.files[0].name })
    : t('main.infoWindowTitleMulti', { count: context.files.length })
  const infoWindow = new BrowserWindow({
    width: 560,
    height: 720,
    minWidth: 460,
    minHeight: 440,
    title,
    parent: parent && !parent.isDestroyed() ? parent : undefined,
    modal: false,
    show: false,
    backgroundColor: '#f5f5f7',
    titleBarStyle: 'hiddenInset',
    trafficLightPosition: { x: 16, y: 14 },
    webPreferences: {
      preload: join(__dirname, '../preload/index.js'),
      nodeIntegration: false,
      contextIsolation: true
    }
  })

  fileInfoWindowContexts.set(infoWindow.webContents.id, context)
  infoWindow.once('ready-to-show', () => infoWindow.show())
  infoWindow.on('closed', () => fileInfoWindowContexts.delete(infoWindow.webContents.id))

  if (isDev) {
    const devServerUrl = process.env['ELECTRON_RENDERER_URL'] || 'http://localhost:5173'
    const separator = devServerUrl.includes('?') ? '&' : '?'
    void infoWindow.loadURL(`${devServerUrl}${separator}file-info-window=1`)
  } else {
    void infoWindow.loadFile(join(__dirname, '../renderer/index.html'), { query: { 'file-info-window': '1' } })
  }
}

// ── 注册各域 IPC 处理器 ───────────────────────────────────────────────────────
const mainContext: MainContext = {
  configService,
  credentialService,
  deviceManager,
  fileOperationManager,
  thumbnailService,
  imageDecodeService,
  imageEditService,
  videoConvertService,
  apkInstallService,
  hapInstallService,
  apkInfoService,
  zipService,
  volumeScanner,
  hostShellService,
  systemClipboardService,
  fileMetadataService,
  archiveService,
  sevenZipService,
  xattrService,
  mobileScreenshotService,
  mobileLogService,
  contentVerificationService,
  directoryStatsService,
  mediaInfoService,
  watchService,
  gitStatusService,
  checksumService,
  duplicateFinderService,
  grepService,
  spaceAnalyzerService,
  fileInfoWindowContexts,
  getPrimaryMainWindow,
  broadcastToMainWindows,
  createMainWindow,
  createFileInfoWindow
}

registerSystemAndShellHandlers(mainContext)
registerFileSystemHandlers(mainContext)
registerDeviceAndMobileHandlers(mainContext)
registerToolsAndOpsHandlers(mainContext)

// ── 主进程推送广播 ────────────────────────────────────────────────────────────
deviceManager.onDeviceChange((devices) => {
  broadcastToMainWindows(CH.push.deviceChanged, devices)
  const mobileDevices = deviceManager.getDetectedMobileDevices()
  broadcastToMainWindows(CH.push.mobileDevicesChanged, mobileDevices)

  devices.forEach(device => {
    if (device.status === 'connected') {
      const adapter = deviceManager.getAdapter(device.id)
      if (adapter) fileOperationManager.registerAdapter(device.id, adapter)
    }
  })
})

volumeScanner.onVolumeChange((volumes) => {
  broadcastToMainWindows(CH.push.volumesChanged, volumes)
})

// ── 应用菜单与生命周期 ────────────────────────────────────────────────────────
Menu.setApplicationMenu(Menu.buildFromTemplate([
  { role: 'appMenu' },
  {
    label: 'File',
    submenu: [
      {
        label: 'New Window',
        accelerator: 'CmdOrCtrl+N',
        click: () => { createMainWindow() }
      }
    ]
  },
  {
    label: 'Edit',
    submenu: [
      { role: 'undo' },
      { role: 'redo' },
      { type: 'separator' },
      { role: 'cut' },
      { role: 'copy' },
      { role: 'paste' },
      { role: 'pasteAndMatchStyle' },
      { role: 'delete' },
      { type: 'separator' },
      {
        label: 'Speech',
        submenu: [
          { role: 'startSpeaking' },
          { role: 'stopSpeaking' }
        ]
      }
    ]
  },
  { role: 'viewMenu' },
  {
    label: 'Window',
    submenu: [
      { role: 'minimize' },
      { role: 'zoom' }
    ]
  }
]))

app.whenReady().then(() => {
  createMainWindow()
  deviceManager.startMobileDeviceScan()
  volumeScanner.start()

  app.on('activate', () => {
    if (mainWindows.size === 0) createMainWindow()
  })
})

app.on('window-all-closed', () => {
  if (process.platform !== 'darwin') app.quit()
})
