import { BrowserWindow, dialog, ipcMain } from 'electron'
import os from 'os'
import { basename } from 'path'
import fs from 'fs-extra'
import { CH } from '../channels'
import { setMainLocale, t } from '../../i18n'
import { isZipVirtualPath } from '@shared/zipPath'
import type { ClipboardData, ClipboardProbe, FileInfoWindowContext, OpenWithApp } from '@shared/types'
import type { MainContext } from './context'

/** 系统集成、剪贴板、文件对话框、窗口管理、Shell、配置与外接卷 IPC。 */
export function registerSystemAndShellHandlers(ctx: MainContext): void {
  const {
    configService,
    hostShellService,
    systemClipboardService,
    volumeScanner,
    fileInfoWindowContexts
  } = ctx

  // ============ System & Clipboard ============
  ipcMain.handle(CH.invoke.systemGetHomeDir, () => os.homedir())

  ipcMain.handle(CH.invoke.systemWriteFileClipboard, async (_, paths: string[]): Promise<boolean> => {
    return systemClipboardService.writeLocalFiles(paths)
  })

  ipcMain.handle(CH.invoke.systemReadFileClipboard, async (): Promise<string[]> => {
    return systemClipboardService.readLocalFiles()
  })

  ipcMain.handle(CH.invoke.systemClearFileClipboard, async (): Promise<boolean> => {
    return systemClipboardService.clearFileClipboard()
  })

  ipcMain.handle(CH.invoke.systemWriteImageClipboard, (_, base64: string, mime: string): boolean => {
    return systemClipboardService.writeImage(base64, mime)
  })

  ipcMain.handle(CH.invoke.systemProbeClipboardContent, async (): Promise<ClipboardProbe> => {
    return systemClipboardService.probeContent()
  })

  ipcMain.handle(CH.invoke.systemReadClipboardData, async (): Promise<ClipboardData> => {
    return systemClipboardService.readData()
  })

  ipcMain.handle(CH.invoke.systemSaveFileDialog, async (event, options: {
    defaultPath?: string
    filters?: Array<{ name: string; extensions: string[] }>
  }) => {
    const win = BrowserWindow.fromWebContents(event.sender)
    const result = win
      ? await dialog.showSaveDialog(win, { defaultPath: options.defaultPath, filters: options.filters })
      : await dialog.showSaveDialog({ defaultPath: options.defaultPath, filters: options.filters })
    return result.canceled || !result.filePath ? null : result.filePath
  })

  ipcMain.handle(CH.invoke.systemPickDirectory, async (event, defaultPath?: string) => {
    const win = BrowserWindow.fromWebContents(event.sender)
    const result = win
      ? await dialog.showOpenDialog(win, { properties: ['openDirectory', 'createDirectory'], defaultPath })
      : await dialog.showOpenDialog({ properties: ['openDirectory', 'createDirectory'], defaultPath })
    return result.canceled || !result.filePaths?.length ? null : result.filePaths[0]
  })

  // ============ Windows ============
  ipcMain.handle(CH.invoke.windowNew, (_, initialLocation?: { deviceId?: string; path?: string }): void => {
    ctx.createMainWindow(initialLocation)
  })

  ipcMain.handle(CH.invoke.fileInfoWindowOpen, (event, context: FileInfoWindowContext): void => {
    if (!context || !Array.isArray(context.files) || context.files.length === 0) {
      throw new Error(t('errors.main.fileInfoNoSelection'))
    }
    const parent = BrowserWindow.fromWebContents(event.sender)
    ctx.createFileInfoWindow(parent, context)
  })

  ipcMain.handle(CH.invoke.fileInfoWindowGetContext, event => {
    const context = fileInfoWindowContexts.get(event.sender.id)
    if (!context) throw new Error(t('errors.main.fileInfoNoContext'))
    return context
  })

  // ============ Host Shell Integration ============
  ipcMain.handle(CH.invoke.shellShowInFolder, (_, targetPath: string): void => {
    return hostShellService.showInFolder(targetPath)
  })

  ipcMain.handle(CH.invoke.shellOpenInTerminal, async (_, dirPath: string): Promise<void> => {
    return hostShellService.openInTerminal(dirPath)
  })

  ipcMain.handle(CH.invoke.shellOpenWith, async (_, appPath: string, targetPath: string): Promise<void> => {
    return hostShellService.openWith(appPath, targetPath)
  })

  ipcMain.handle(CH.invoke.shellOpenDefault, async (_, targetPath: string): Promise<void> => {
    return hostShellService.openDefault(targetPath)
  })

  ipcMain.handle(CH.invoke.shellGetOpenWithApps, async (_, targetPath: string): Promise<OpenWithApp[]> => {
    return hostShellService.getOpenWithApps(targetPath)
  })

  ipcMain.handle(CH.invoke.shellQuickLook, (event, targetPath: string): boolean => {
    if (process.platform !== 'darwin' || !targetPath || isZipVirtualPath(targetPath)) return false
    const win = BrowserWindow.fromWebContents(event.sender) ?? ctx.getPrimaryMainWindow()
    if (!win || win.isDestroyed() || !fs.existsSync(targetPath)) return false
    win.previewFile(targetPath, basename(targetPath))
    return true
  })

  // ============ Config ============
  ipcMain.handle(CH.invoke.configGet, () => configService.getConfig())
  ipcMain.handle(CH.invoke.configSave, (_, config) => {
    configService.saveConfig(config)
    setMainLocale(configService.get('settings').locale)
  })

  // ============ External Volumes ============
  ipcMain.handle(CH.invoke.volumesList, () => volumeScanner.getVolumes())
  ipcMain.handle(CH.invoke.volumesEject, async (_e, mountPath: string) => {
    return hostShellService.ejectVolume(mountPath)
  })
}
