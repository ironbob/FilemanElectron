import { shellQuote } from '../../adapters/shellQuote'

/**
 * HarmonyOS (OHOS) HAP 安装纯函数工具：
 * 负责 connectKey 解析、hdc list targets 解析、hdc/bm 安装命令拼装与输出成败判定。
 */

export function ohosConnectKeyOf(deviceId: string): string {
  return deviceId.startsWith('ohos:') ? deviceId.slice('ohos:'.length) : deviceId
}

/** 解析 `hdc list targets` 输出（每行一个 connectKey；空设备返回 `[Empty]`）。 */
export function parseHdcListTargets(stdout: string): string[] {
  return stdout
    .split(/\r?\n/)
    .map(line => line.trim())
    .filter(line => line.length > 0 && line !== '[Empty]' && !line.startsWith('[') && !line.toLowerCase().includes('empty'))
}

/** 本机 HAP 直装命令参数：`hdc -t <connectKey> install -r <localPath>`。 */
export function hdcInstallArgs(connectKey: string, localHapPath: string): string[] {
  return ['-t', connectKey, 'install', '-r', localHapPath]
}

/** 鸿蒙设备端已存在 HAP 的本地安装命令：`bm install -p <remotePath> -r`。 */
export function bmInstallCommand(remoteHapPath: string): string {
  return `bm install -p ${shellQuote(remoteHapPath)} -r`
}

export interface HapInstallParseResult {
  ok: boolean
  reason?: string
}

/**
 * 解析 `hdc install` / `bm install` 标准输出判定安装成败。
 * HarmonyOS 成功输出包含 `install bundle successfully` 或 `msg:install bundle successfully`。
 */
export function parseHapInstallOutput(output: string): HapInstallParseResult {
  const trimmed = output.trim()
  if (/install\s+bundle\s+successfully/i.test(trimmed) || /\bSuccess\b/i.test(trimmed)) {
    return { ok: true }
  }
  const errorLine = trimmed
    .split(/\r?\n/)
    .map(l => l.trim())
    .find(l => /error|fail|code:/i.test(l))
  return { ok: false, reason: errorLine || trimmed || 'HAP install failed' }
}
