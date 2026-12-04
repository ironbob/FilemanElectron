import { expect, test } from '@playwright/test'

test('clicking device log button captures logcat and opens it in log analyzer preview tab', async ({ page }) => {
  await page.addInitScript(() => {
    const sampleLog = [
      '08-16 10:00:01.100 I/ActivityManager(1000): Start proc com.example.app',
      '08-16 10:00:02.250 E/NetworkClient(1000): Connection timeout after 5000ms'
    ].join('\n')

    const api: Record<string, unknown> = {
      getHomeDir: async () => '/',
      getConfig: async () => ({}),
      saveConfig: async () => undefined,
      getDevices: async () => [
        { id: 'local', type: 'local', name: '本机', status: 'connected', rootPath: '/' },
        { id: 'android:EMU1', type: 'android', name: 'Pixel 8', status: 'connected', rootPath: '/sdcard' }
      ],
      listFiles: async () => [],
      getDeviceCapabilities: async () => ({ canRead: true, canWrite: true }),
      scanMobileDevicesNow: async () => [],
      onMobileDevicesChanged: (cb: (list: unknown[]) => void) => {
        setTimeout(() => cb([
          { id: 'android:EMU1', type: 'android', name: 'Pixel 8', model: 'Pixel 8', connected: true }
        ]), 20)
        return () => undefined
      },
      captureMobileLog: async (deviceId: string) => {
        ;(window as any).__capturedLogDevice = deviceId
        return {
          name: 'Pixel_8-20260816-100001.log',
          path: '/tmp/fileman-device-logs/Pixel_8-20260816-100001.log',
          isDirectory: false,
          isFile: true,
          size: sampleLog.length,
          modifiedTime: '2026-08-16T10:00:02Z',
          extension: '.log'
        }
      },
      readFile: async (_deviceId: string, filePath: string) => {
        if (filePath.endsWith('.log')) {
          return btoa(unescape(encodeURIComponent(sampleLog)))
        }
        return ''
      },
      getFileOperationQueue: async () => [],
      getFileOperationHistory: async () => [],
      volumes: { list: async () => [], onChanged: () => () => undefined },
      thumbnail: { get: async () => '', clearCache: async () => {}, getCacheSize: async () => 0 }
    }

    ;(window as any).fileman = new Proxy(api, {
      get(target, prop) {
        if (prop in target) return target[prop as string]
        if (String(prop).startsWith('on')) return () => () => undefined
        return async () => undefined
      }
    })
    localStorage.removeItem('fileman-tabs-state')
  })

  await page.goto('/')
  const logBtn = page.locator('[data-testid="sidebar-device-log"]').first()
  await expect(logBtn).toBeVisible()
  await expect(logBtn).toBeEnabled()
  await logBtn.click()

  await expect.poll(() => page.evaluate(() => (window as any).__capturedLogDevice)).toBe('android:EMU1')
  await expect(page.getByRole('tab', { name: /Pixel_8-20260816-100001\.log/ })).toBeVisible()
  await expect(page.locator('.monaco-editor').first()).toBeVisible()
})
