import { expect, test } from '@playwright/test'

test.beforeEach(async ({ page }) => {
  await page.addInitScript(() => {
    const files = [
      {
        name: 'archive.zip',
        path: '/archive.zip',
        isDirectory: false,
        isFile: true,
        size: 1024,
        modifiedTime: '2026-08-16T08:00:00Z',
        extension: '.zip'
      },
      ...Array.from({ length: 80 }, (_, i) => {
        const n = String(i + 1).padStart(2, '0')
        return {
          name: `item-${n}.txt`,
          path: `/item-${n}.txt`,
          isDirectory: false,
          isFile: true,
          size: 120 + i,
          modifiedTime: '2026-08-16T08:00:00Z',
          extension: '.txt'
        }
      })
    ]

    const api: Record<string, unknown> = {
      getHomeDir: async () => '/',
      getConfig: async () => ({}),
      saveConfig: async () => undefined,
      getDevices: async () => [{ id: 'local', type: 'local', name: '本机', status: 'connected', rootPath: '/' }],
      listFiles: async () => files,
      getDeviceCapabilities: async () => ({ canRead: true, canWrite: true, canDelete: true, canRename: true }),
      quickLookNative: async (filePath: string) => {
        ;(window as any).__lastQuickLookNative = filePath
        return true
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
    localStorage.removeItem('fileman-list-col-widths')
  })

  await page.goto('/')
  await expect(page.locator('[data-file-path="/archive.zip"]')).toBeVisible()
})

test('unsupported Quick Look offers macOS native Quick Look fallback for local files', async ({ page }) => {
  await page.locator('[data-file-path="/archive.zip"]').click()
  await page.keyboard.press('Space')

  const overlay = page.getByRole('dialog', { name: '快速预览' })
  const nativeBtn = overlay.locator('[data-testid="quick-look-system"]')
  await expect(nativeBtn).toBeVisible()
  await nativeBtn.click()

  await expect.poll(() => page.evaluate(() => (window as any).__lastQuickLookNative)).toBe('/archive.zip')
})

test('list column width can be dragged, persisted, and double-clicked to reset', async ({ page }) => {
  const handle = page.locator('[data-testid="col-resize-modified"]')
  await expect(handle).toBeVisible()
  const box = (await handle.boundingBox())!
  const headerCell = handle.locator('..')
  const before = (await headerCell.boundingBox())!.width

  await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2)
  await page.mouse.down()
  await page.mouse.move(box.x + box.width / 2 + 50, box.y + box.height / 2, { steps: 5 })
  await page.mouse.up()

  const after = (await headerCell.boundingBox())!.width
  expect(after).toBeGreaterThan(before + 30)

  const persisted = await page.evaluate(() => JSON.parse(localStorage.getItem('fileman-list-col-widths') || '{}'))
  expect(persisted.modified).toBeGreaterThan(190)

  await handle.dblclick()
  const reset = (await headerCell.boundingBox())!.width
  expect(Math.round(reset)).toBe(160)
})

test('rubber-band drag near bottom edge auto-scrolls and selects off-screen rows', async ({ page }) => {
  const scroller = page.locator('.vue-recycle-scroller').first()
  const box = (await scroller.boundingBox())!
  const tail = page.locator('[data-file-path="/archive.zip"] .finder-rubber-tail')
  const tailBox = (await tail.boundingBox())!

  await page.mouse.move(tailBox.x + tailBox.width / 2, tailBox.y + tailBox.height / 2)
  await page.mouse.down()
  // 拖到滚动容器底缘触发自动向下滚动
  await page.mouse.move(tailBox.x + tailBox.width / 2, box.y + box.height - 6, { steps: 6 })
  await page.waitForTimeout(450)
  await page.mouse.up()

  const scrollTop = await scroller.evaluate(el => el.scrollTop)
  expect(scrollTop).toBeGreaterThan(40)

  // 状态栏应反映已跨视口选中大量条目（中文 Finder 状态栏：「已选 N 项，共 M 个项目」）
  const selectedText = await page.locator('text=/已选\\s+\\d+\\s+项/').first().textContent()
  const count = Number(selectedText?.match(/\d+/)?.[0] ?? 0)
  expect(count).toBeGreaterThan(15)
})
