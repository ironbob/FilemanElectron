import fs from 'node:fs'
import { chromium, defineConfig, devices } from '@playwright/test'

const hasBundledChromium = fs.existsSync(chromium.executablePath())
const fallbackChannel =
  process.env.PLAYWRIGHT_CHANNEL ||
  (!hasBundledChromium && fs.existsSync('/Applications/Google Chrome.app') ? 'chrome' : undefined)

export default defineConfig({
  testDir: './e2e',
  fullyParallel: true,
  forbidOnly: Boolean(process.env.CI),
  retries: process.env.CI ? 2 : 0,
  workers: process.env.CI ? 1 : undefined,
  reporter: [['html', { outputFolder: 'playwright-report', open: 'never' }], ['list']],
  use: {
    baseURL: 'http://127.0.0.1:4173',
    // 套件断言以默认中文（zh-CN）书写；Playwright 无头浏览器默认 locale 是
    // en-US，会把应用 bootstrap 成英文界面导致断言失败。固定为 zh-CN。
    locale: 'zh-CN',
    screenshot: 'only-on-failure',
    video: hasBundledChromium ? 'retain-on-failure' : 'off',
    trace: 'on-first-retry'
  },
  projects: [
    {
      name: 'chromium',
      use: {
        ...devices['Desktop Chrome'],
        ...(fallbackChannel ? { channel: fallbackChannel } : {})
      }
    }
  ],
  webServer: {
    command: 'npm run dev:renderer',
    url: 'http://127.0.0.1:4173',
    reuseExistingServer: false,
    timeout: 60_000
  }
})
