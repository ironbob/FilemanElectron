import assert from 'node:assert/strict'
import { buildSpotlightQuery } from '../electron/src/adapters/spotlightQuery'

assert.equal(buildSpotlightQuery(''), null)
assert.equal(buildSpotlightQuery('   '), null)
assert.equal(buildSpotlightQuery('report'), 'kMDItemFSName == "*report*"cd')
assert.equal(buildSpotlightQuery('*.log'), 'kMDItemFSName == "*.log"cd')
assert.equal(buildSpotlightQuery('a"b\\c'), 'kMDItemFSName == "*a\\"b\\\\c*"cd')
assert.equal(
  buildSpotlightQuery('invoice', ['.pdf', 'docx']),
  '(kMDItemFSName == "*invoice*"cd) && (kMDItemFSName == "*.pdf"c || kMDItemFSName == "*.docx"c)'
)

console.log('✓ spotlightQuery 单元测试通过')
