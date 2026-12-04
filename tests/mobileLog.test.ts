import assert from 'node:assert/strict'
import {
  buildAdbLogcatArgs,
  buildHdcHilogArgs,
  formatDeviceLogFilename,
  trimLogLines
} from '../electron/src/services/support/mobileLog'

assert.deepEqual(
  buildAdbLogcatArgs('emulator-5554', 500),
  ['-s', 'emulator-5554', 'logcat', '-d', '-t', '500', '-v', 'time']
)
assert.deepEqual(
  buildHdcHilogArgs('FMR0224A01001234'),
  ['-t', 'FMR0224A01001234', 'shell', 'hilog', '-x']
)

const lines = Array.from({ length: 120 }, (_, i) => `line-${i + 1}`).join('\n')
const trimmed = trimLogLines(lines, 50)
assert.equal(trimmed.split('\n').length, 50)
assert.equal(trimmed.split('\n')[0], 'line-71')
assert.equal(trimmed.split('\n')[49], 'line-120')

const fname = formatDeviceLogFilename('Pixel 8 Pro / USB', new Date(2026, 7, 16, 9, 5, 3))
assert.equal(fname, 'Pixel_8_Pro_USB-20260816-090503.log')

console.log('✓ mobileLog 单元测试通过')
