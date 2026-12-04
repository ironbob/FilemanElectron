import { ipcMain } from 'electron'
import { CH } from '../channels'
import { getMainLocale } from '../../i18n'
import type { Credentials, DetectedDevice, Device, DeviceConfig } from '../../services/DeviceManager'
import type { AppInstallSpec, ImageConvertSpec, VideoConvertSpec } from '@shared/types'
import type { MainContext } from './context'

/** 设备生命周期、移动发现/配对/截屏、应用安装与音视频批量转换 IPC。 */
export function registerDeviceAndMobileHandlers(ctx: MainContext): void {
  const {
    deviceManager,
    credentialService,
    fileOperationManager,
    apkInstallService,
    hapInstallService,
    apkInfoService,
    mobileScreenshotService,
    mobileLogService
  } = ctx

  const notifyDevicesChanged = (): void => {
    ctx.broadcastToMainWindows(CH.push.deviceChanged, deviceManager.getDevices())
  }

  // ============ Device Management ============
  ipcMain.handle(CH.invoke.deviceList, (): Device[] => deviceManager.getDevices())

  ipcMain.handle(CH.invoke.deviceAdd, async (_, config: DeviceConfig, credentials?: Credentials): Promise<Device> => {
    return deviceManager.addDevice(config, credentials)
  })

  ipcMain.handle(CH.invoke.deviceUpdate, async (_, deviceId: string, config: Partial<DeviceConfig>, credentials?: Credentials): Promise<void> => {
    return deviceManager.updateDevice(deviceId, config, credentials)
  })

  ipcMain.handle(CH.invoke.deviceRemove, async (_, deviceId: string): Promise<void> => {
    fileOperationManager.unregisterAdapter(deviceId)
    return deviceManager.unregisterDevice(deviceId)
  })

  ipcMain.handle(CH.invoke.deviceConnect, async (_, deviceId: string): Promise<void> => {
    await deviceManager.connectDevice(deviceId)
    const adapter = deviceManager.getAdapter(deviceId)
    if (adapter) fileOperationManager.registerAdapter(deviceId, adapter)
  })

  ipcMain.handle(CH.invoke.deviceDisconnect, async (_, deviceId: string): Promise<void> => {
    fileOperationManager.unregisterAdapter(deviceId)
    return deviceManager.disconnectDevice(deviceId)
  })

  ipcMain.handle(CH.invoke.deviceHasCredentials, (_, deviceId: string): boolean => {
    return credentialService.has(deviceId)
  })

  ipcMain.handle(CH.invoke.deviceGetCapabilities, (_, deviceId: string) => {
    return deviceManager.getCapabilities(deviceId)
  })

  ipcMain.handle(CH.invoke.deviceCanTransferBetween, (_, sourceDeviceId: string, targetDeviceId: string, operation: 'copy' | 'move'): boolean => {
    return deviceManager.canTransferBetween(sourceDeviceId, targetDeviceId, operation)
  })

  ipcMain.handle(CH.invoke.devicePair, async (_, deviceId: string): Promise<{ success: boolean; error?: string }> => {
    return deviceManager.pairDevice(deviceId)
  })

  // ============ Mobile Discovery & Screenshot ============
  ipcMain.handle(CH.invoke.mobileStartScan, () => {
    deviceManager.startMobileDeviceScan()
  })

  ipcMain.handle(CH.invoke.mobileStopScan, () => {
    deviceManager.stopMobileDeviceScan()
  })

  ipcMain.handle(CH.invoke.mobileScanNow, async (): Promise<DetectedDevice[]> => {
    return deviceManager.scanMobileDevicesNow()
  })

  ipcMain.handle(CH.invoke.mobileRememberDevice, async (_, deviceId: string): Promise<void> => {
    await deviceManager.rememberMobileDevice(deviceId)
    notifyDevicesChanged()
  })

  ipcMain.handle(CH.invoke.mobileForgetDevice, async (_, deviceId: string): Promise<void> => {
    await deviceManager.forgetMobileDevice(deviceId)
    notifyDevicesChanged()
  })

  ipcMain.handle(CH.invoke.mobileCheckLibimobiledevice, async (): Promise<boolean> => {
    return deviceManager.isLibimobiledeviceInstalled()
  })

  ipcMain.handle(CH.invoke.mobileCaptureScreenshot, (_, deviceId: string, targetDirectory: string) =>
    mobileScreenshotService.captureToDirectory(deviceId, targetDirectory)
  )

  ipcMain.handle(CH.invoke.mobileCaptureScreen, async (_, deviceId: string) => {
    const shot = await mobileScreenshotService.capture(deviceId)
    return { base64: shot.data.toString('base64'), mime: shot.mime }
  })

  ipcMain.handle(CH.invoke.mobileCaptureLog, async (_, deviceId: string, options?: { maxLines?: number }) => {
    return mobileLogService.captureSnapshot(deviceId, options)
  })

  // ============ APK / Media Convert Tasks ============
  ipcMain.handle(CH.invoke.imageConvert, (_, deviceId: string, sourcePaths: string[], convert: ImageConvertSpec) =>
    fileOperationManager.addTask({
      type: 'image-convert',
      sourceDeviceId: deviceId,
      sourcePaths,
      convert
    })
  )

  ipcMain.handle(CH.invoke.videoConvert, (_, deviceId: string, sourcePaths: string[], videoConvert: VideoConvertSpec) =>
    fileOperationManager.addTask({
      type: 'video-convert',
      sourceDeviceId: deviceId,
      sourcePaths,
      videoConvert
    })
  )

  ipcMain.handle(CH.invoke.apkInstallTargets, () => apkInstallService.listTargets())
  ipcMain.handle(CH.invoke.hapInstallTargets, () => hapInstallService.listTargets())

  ipcMain.handle(CH.invoke.apkInstall, (_, sourceDeviceId: string, sourcePaths: string[], targetDeviceId: string, appInstall: AppInstallSpec) =>
    fileOperationManager.addTask({
      type: 'app-install',
      sourceDeviceId,
      sourcePaths,
      targetDeviceId,
      appInstall
    })
  )

  ipcMain.handle(CH.invoke.apkInfo, (_, deviceId: string, filePath: string) => {
    if (deviceId !== 'local') return null
    return apkInfoService.inspect(filePath, getMainLocale())
  })
}
