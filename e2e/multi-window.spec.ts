import { expect, test } from '@playwright/test'

function installMock(page: import('@playwright/test').Page) {
  return page.addInitScript(() => {
    const api: Record<string, unknown> = {
      getHomeDir: async () => '/home',
      getConfig: async () => ({}),
      saveConfig: async () => undefined,
      getDevices: async () => [{ id: 'local', type: 'local', name: '本机', status: 'connected', rootPath: '/' }],
      listFiles: async (_deviceId: string, dirPath: string) => [
        {
          name: 'readme.md',
          path: `${dirPath === '/' ? '' : dirPath}/readme.md`,
          isDirectory: false,
          isFile: true,
          size: 42,
          modifiedTime: '2026-08-16T00:00:00Z',
          extension: '.md'
        }
      ],
      getDeviceCapabilities: async () => ({ canRead: true, canWrite: true }),
      openNewWindow: async (loc?: { deviceId?: string; path?: string }) => {
        ;(window as any).__openedWindows = [...((window as any).__openedWindows ?? []), loc]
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
  })
}

test('⌘N and tab context menu trigger openNewWindow with current location', async ({ page }) => {
  await installMock(page)
  await page.addInitScript(() => {
    localStorage.setItem('fileman-tabs-state', JSON.stringify({
      activeTabId: 't1',
      tabs: [{
        id: 't1',
        title: 'work',
        activePaneId: 'p1',
        panes: [{ id: 'p1', deviceId: 'local', path: '/work', history: ['/work'], historyIndex: 0, viewMode: 'list', selectedFiles: [] }]
      }]
    }))
  })
  await page.goto('/')
  await expect(page.locator('[data-file-path="/work/readme.md"]')).toBeVisible()

  // ⌘N 触发新建窗口并携带当前路径
  await page.keyboard.press('Meta+n')
  await expect.poll(() => page.evaluate(() => (window as any).__openedWindows)).toEqual([
    { deviceId: 'local', path: '/work' }
  ])

  // 标签右键菜单「在新窗口中打开」同样生效
  await page.locator('.finder-tab-strip .tab-item').first().click({ button: 'right' })
  await page.locator('.context-menu .context-menu-item', { hasText: '在新窗口中打开' }).click()
  await expect.poll(() => page.evaluate(() => (window as any).__openedWindows?.length)).toBe(2)
})

test('secondary window bootstraps from URL params without overwriting primary localStorage', async ({ page }) => {
  await installMock(page)
  const primarySeed = JSON.stringify({
    activeTabId: 'primary-1',
    tabs: [{
      id: 'primary-1',
      title: 'primary',
      activePaneId: 'p1',
      panes: [{ id: 'p1', deviceId: 'local', path: '/primary', history: ['/primary'], historyIndex: 0, viewMode: 'list', selectedFiles: [] }]
    }]
  })
  await page.addInitScript((seed: string) => {
    localStorage.setItem('fileman-tabs-state', seed)
  }, primarySeed)

  await page.goto('/?window=2&deviceId=local&path=%2Fsecondary')
  await expect(page.locator('[data-file-path="/secondary/readme.md"]')).toBeVisible()

  // 在副窗口新建标签等待超过持久化防抖时间（300ms），主窗口 localStorage 不得被覆盖
  await page.getByRole('button', { name: '新建标签页' }).click()
  await page.waitForTimeout(450)
  const stored = await page.evaluate(() => localStorage.getItem('fileman-tabs-state'))
  expect(stored).toBe(primarySeed)
})
