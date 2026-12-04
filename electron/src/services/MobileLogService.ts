import { execFile } from 'child_process'
import { promisify } from 'util'
import os from 'os'
import path from 'path'
import fs from 'fs-extra'
import type { FileInfo } from '@shared/types'
import { androidSerialOf } from '../adapters/androidTarget'
import { ohosConnectKeyOf } from './support/hapInstall'
import { runHdc } from './support/hdcRunner'
import { ToolPathResolver } from './ToolPathResolver'
import {
  buildAdbLogcatArgs,
  buildHdcHilogArgs,
  DEFAULT_DEVICE_LOG_LINES,
  formatDeviceLogFilename,
  trimLogLines
} from './support/mobileLog'

const execFileAsync = promisify(execFile)

export interface MobileLogDeps {
  deviceNameOf: (deviceId: string) => string | undefined
}

/**
 * 移动设备日志抓取服务：
 * 抓取 Android (`adb logcat -d`) / 鸿蒙 (`hdc shell hilog -x`) 最近日志并落盘为临时 `.log`，
 * 交由渲染层直接打开内置 Monaco 日志分析与着色过滤视图。
 */
export class MobileLogService {
  private readonly deps: MobileLogDeps

  constructor(deps: MobileLogDeps) {
    this.deps = deps
  }

  async captureSnapshot(deviceId: string, options?: { maxLines?: number }): Promise<FileInfo> {
    const maxLines = options?.maxLines ?? DEFAULT_DEVICE_LOG_LINES
    let text = ''

    if (deviceId.startsWith('android:')) {
      const serial = androidSerialOf(deviceId)
      const adbBin = ToolPathResolver.getAdbPath() || 'adb'
      const { stdout } = await execFileAsync(adbBin, buildAdbLogcatArgs(serial, maxLines), {
        timeout: 15_000,
        maxBuffer: 16 * 1024 * 1024
      })
      text = trimLogLines(stdout, maxLines)
    } else if (deviceId.startsWith('ohos:')) {
      const connectKey = ohosConnectKeyOf(deviceId)
      const { stdout } = await runHdc(buildHdcHilogArgs(connectKey), { timeoutMs: 15_000 })
      text = trimLogLines(stdout.toString('utf8'), maxLines)
    } else {
      throw new Error(`Device log capture is only supported for Android and HarmonyOS devices: ${deviceId}`)
    }

    const logDir = path.join(os.tmpdir(), 'fileman-device-logs')
    await fs.ensureDir(logDir)
    const displayName = this.deps.deviceNameOf(deviceId) || deviceId
    const filename = formatDeviceLogFilename(displayName)
    const fullPath = path.join(logDir, filename)
    await fs.writeFile(fullPath, text, 'utf8')
    const stat = await fs.stat(fullPath)

    return {
      name: filename,
      path: fullPath,
      isDirectory: false,
      isFile: true,
      size: stat.size,
      modifiedTime: stat.mtime.toISOString(),
      createdTime: stat.birthtime.toISOString(),
      extension: '.log'
    }
  }
}
