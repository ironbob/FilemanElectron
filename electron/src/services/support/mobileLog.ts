/**
 * 移动设备日志抓取纯函数工具（Android logcat / HarmonyOS hilog）。
 */

export const DEFAULT_DEVICE_LOG_LINES = 2000

export function buildAdbLogcatArgs(serial: string, maxLines = DEFAULT_DEVICE_LOG_LINES): string[] {
  const safeLines = Math.max(50, Math.min(20000, Math.floor(maxLines)))
  return ['-s', serial, 'logcat', '-d', '-t', String(safeLines), '-v', 'time']
}

export function buildHdcHilogArgs(connectKey: string): string[] {
  return ['-t', connectKey, 'shell', 'hilog', '-x']
}

/** 仅保留末尾 maxLines 行，避免超长 hilog 撑爆预览内存。 */
export function trimLogLines(content: string, maxLines = DEFAULT_DEVICE_LOG_LINES): string {
  const safeLines = Math.max(50, Math.min(20000, Math.floor(maxLines)))
  const lines = content.split(/\r?\n/)
  if (lines.length <= safeLines) return content
  return lines.slice(-safeLines).join('\n')
}

export function formatDeviceLogFilename(deviceName: string, now = new Date()): string {
  const safeName = deviceName
    .trim()
    .replace(/[^a-zA-Z0-9\u4e00-\u9fa5_-]+/g, '_')
    .replace(/^_+|_+$/g, '') || 'device'
  const pad = (n: number) => String(n).padStart(2, '0')
  const stamp = [
    now.getFullYear(),
    pad(now.getMonth() + 1),
    pad(now.getDate()),
    '-',
    pad(now.getHours()),
    pad(now.getMinutes()),
    pad(now.getSeconds())
  ].join('')
  return `${safeName}-${stamp}.log`
}
