import type { AndroidInstallTarget } from '@shared/types'
import { runHdc, runHdcShell } from './support/hdcRunner'
import { bmInstallCommand, hdcInstallArgs, ohosConnectKeyOf, parseHapInstallOutput, parseHdcListTargets } from './support/hapInstall'

export interface HapInstallDeps {
  deviceNameOf: (deviceId: string) => string | undefined
}

export interface HapInstallInput {
  sourceDeviceId: string
  sourcePath: string
  targetDeviceId: string
}

/**
 * HapInstallService —— HarmonyOS `.hap` 安装执行器（app-install 任务的 OHOS 引擎）。
 *  - 本机 HAP：直接执行 `hdc -t <connectKey> install -r <localPath>`；
 *  - 鸿蒙设备上的 HAP：通过 `hdc -t <connectKey> shell bm install -p <remotePath> -r`。
 */
export class HapInstallService {
  private readonly deps: HapInstallDeps

  constructor(deps: HapInstallDeps) {
    this.deps = deps
  }

  async listTargets(): Promise<AndroidInstallTarget[]> {
    try {
      const { stdout } = await runHdc(['list', 'targets'], { timeoutMs: 8000 })
      const keys = parseHdcListTargets(stdout.toString('utf8'))
      return keys.map(serial => {
        const deviceId = `ohos:${serial}`
        return {
          deviceId,
          serial,
          name: this.deps.deviceNameOf(deviceId) || serial,
          authorized: true
        }
      })
    } catch {
      return []
    }
  }

  async install(input: HapInstallInput): Promise<void> {
    const connectKey = ohosConnectKeyOf(input.targetDeviceId)
    if (!connectKey) throw new Error('Invalid HarmonyOS target device')

    if (input.sourceDeviceId === 'local') {
      const { stdout, stderr } = await runHdc(hdcInstallArgs(connectKey, input.sourcePath), { timeoutMs: 120_000 })
      const combined = `${stdout.toString('utf8')}\n${stderr}`.trim()
      const parsed = parseHapInstallOutput(combined)
      if (!parsed.ok) {
        throw new Error(parsed.reason || 'HAP install failed')
      }
      return
    }

    if (input.sourceDeviceId !== input.targetDeviceId) {
      throw new Error('Cross-device HAP install only supports local → HarmonyOS or on-device installation')
    }

    const output = await runHdcShell(connectKey, bmInstallCommand(input.sourcePath), { timeoutMs: 120_000 })
    const parsed = parseHapInstallOutput(output)
    if (!parsed.ok) {
      throw new Error(parsed.reason || 'HAP install failed')
    }
  }
}
