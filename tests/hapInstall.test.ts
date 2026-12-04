import assert from 'node:assert/strict'
import {
  bmInstallCommand,
  hdcInstallArgs,
  ohosConnectKeyOf,
  parseHapInstallOutput,
  parseHdcListTargets
} from '../electron/src/services/support/hapInstall'

assert.equal(ohosConnectKeyOf('ohos:FMR0224A01001234'), 'FMR0224A01001234')
assert.equal(ohosConnectKeyOf('127.0.0.1:5555'), '127.0.0.1:5555')

assert.deepEqual(parseHdcListTargets('[Empty]\n'), [])
assert.deepEqual(parseHdcListTargets('FMR0224A01001234\n127.0.0.1:5555\n'), ['FMR0224A01001234', '127.0.0.1:5555'])

assert.deepEqual(
  hdcInstallArgs('DEV1', '/tmp/app release.hap'),
  ['-t', 'DEV1', 'install', '-r', '/tmp/app release.hap']
)
assert.equal(
  bmInstallCommand('/data/local/tmp/my app.hap'),
  `bm install -p '/data/local/tmp/my app.hap' -r`
)

assert.deepEqual(
  parseHapInstallOutput('[Info]App install path:/tmp/a.hap, msg:install bundle successfully.'),
  { ok: true }
)
const failed = parseHapInstallOutput('error: failed to install bundle. code:9568322 error: install parse profile prop check error.')
assert.equal(failed.ok, false)
assert.ok(failed.reason?.includes('9568322'))

console.log('✓ hapInstall 单元测试通过')
