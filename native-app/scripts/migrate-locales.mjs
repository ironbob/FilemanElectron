#!/usr/bin/env node
/**
 * Convert the Electron shared/locales/{zh-CN,en-US}.ts catalogs into an Apple
 * String Catalog (Localizable.xcstrings), preserving every leaf entry verbatim.
 *
 * Usage:
 *   node native-app/scripts/migrate-locales.mjs
 *   node native-app/scripts/migrate-locales.mjs --check
 *   node native-app/scripts/migrate-locales.mjs --out path/to/Localizable.xcstrings
 */
import { readFileSync, writeFileSync, existsSync } from 'node:fs'
import { dirname, resolve, relative } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { stripTypeScriptTypes } from 'node:module'

const __dirname = dirname(fileURLToPath(import.meta.url))
const repoRoot = resolve(__dirname, '../..')
const nativeRoot = resolve(__dirname, '..')
const args = process.argv.slice(2)

function argValue(flag, fallback) {
  const i = args.indexOf(flag)
  return i >= 0 && args[i + 1] ? args[i + 1] : fallback
}

const checkOnly = args.includes('--check')
const outPath = resolve(
  process.cwd(),
  argValue('--out', resolve(nativeRoot, 'apps/macos/Resources/Localizable.xcstrings'))
)
const zhPath = resolve(repoRoot, 'shared/locales/zh-CN.ts')
const enPath = resolve(repoRoot, 'shared/locales/en-US.ts')
const supplementPath = resolve(__dirname, 'native-locale-supplement.json')

async function loadLocaleModule(path) {
  const source = readFileSync(path, 'utf8')
  let js = stripTypeScriptTypes(source, { mode: 'strip' })
  // Only `import type` is used by these catalogs and has no runtime binding.
  js = js.replace(/^\s*import\s+type\s+[\s\S]*?from\s+['"][^'"]+['"]\s*;?\s*$/gm, '')
  const dataUrl = `data:text/javascript;base64,${Buffer.from(js).toString('base64')}#${encodeURIComponent(path)}`
  const mod = await import(dataUrl)
  return mod.default
}

/** vue-i18n literal escapes such as `{'|'}` become their raw character. */
function unescapeVueMessage(value) {
  return value.replace(/\{'(.)'\}/g, '$1')
}

function flatten(object, prefix = '', out = new Map(), errors = []) {
  if (object === null || typeof object !== 'object' || Array.isArray(object)) {
    errors.push(`Expected nested object at "${prefix || '<root>'}"`)
    return out
  }
  for (const [key, value] of Object.entries(object)) {
    const fullKey = prefix ? `${prefix}.${key}` : key
    if (typeof value === 'string') {
      out.set(fullKey, unescapeVueMessage(value))
    } else if (value !== null && typeof value === 'object' && !Array.isArray(value)) {
      flatten(value, fullKey, out, errors)
    } else {
      errors.push(`Unsupported leaf type at "${fullKey}" (${typeof value})`)
    }
  }
  return out
}

function placeholdersIn(value) {
  return [...new Set([...value.matchAll(/\{([A-Za-z0-9_]+)\}/g)].map((m) => m[1]))].sort()
}

function sameMembers(a, b) {
  return a.length === b.length && a.every((value, index) => value === b[index])
}

/**
 * The legacy English catalog encodes plural pairs as `singular | plural` for
 * keys that interpolate `{count}`. The catalog keeps those pairs as literal
 * strings because `{count}` is not a printf-style format token that Xcode's
 * String Catalog plural variations accept; the runtime `L10n.t` helper selects
 * the right side using the `count` argument.
 */
function pluralVariants(value) {
  const parts = value.split(' | ')
  if (parts.length !== 2) return null
  return { one: parts[0], other: parts[1] }
}

const [zhRaw, enRaw, supplement] = await Promise.all([
  loadLocaleModule(zhPath),
  loadLocaleModule(enPath),
  Promise.resolve(existsSync(supplementPath) ? JSON.parse(readFileSync(supplementPath, 'utf8')) : {})
])

const errors = []
const zh = flatten(zhRaw, '', new Map(), errors)
const en = flatten(enRaw, '', new Map(), errors)

for (const key of zh.keys()) {
  if (!en.has(key)) errors.push(`Missing en-US key: ${key}`)
}
for (const key of en.keys()) {
  if (!zh.has(key)) errors.push(`Extra en-US key not present in zh-CN: ${key}`)
}

let pluralEntries = 0
for (const [key, zhValue] of zh) {
  const enValue = en.get(key)
  if (enValue === undefined) continue
  const variants = pluralVariants(enValue)
  const zhPlaceholders = placeholdersIn(zhValue)
  if (variants) {
    // Legacy singular forms may omit `{count}` (e.g. "Install"); only require
    // the plural form to match exactly and the singular to add no new tokens.
    const otherOk = sameMembers(zhPlaceholders, placeholdersIn(variants.other))
    const extraInSingular = placeholdersIn(variants.one).filter((p) => !zhPlaceholders.includes(p))
    if (!otherOk || extraInSingular.length > 0) {
      errors.push(
        `Placeholder mismatch at "${key}": zh={${zhPlaceholders.join(',')}} ` +
          `en={${placeholdersIn(variants.other).join(',')}}`
      )
    }
  } else {
    const enPlaceholders = placeholdersIn(enValue)
    if (!sameMembers(zhPlaceholders, enPlaceholders)) {
      errors.push(
        `Placeholder mismatch at "${key}": zh={${zhPlaceholders.join(',')}} en={${enPlaceholders.join(',')}}`
      )
    }
  }
  if (variants) pluralEntries += 1
}

for (const [key, pair] of Object.entries(supplement)) {
  if (zh.has(key)) errors.push(`Supplement key collides with shared locale: ${key}`)
  if (typeof pair['zh-Hans'] !== 'string' || typeof pair.en !== 'string') {
    errors.push(`Supplement key "${key}" must contain zh-Hans and en strings`)
    continue
  }
  zh.set(key, pair['zh-Hans'])
  en.set(key, pair.en)
}

if (errors.length > 0) {
  console.error(`Locale validation failed with ${errors.length} issue(s):`)
  for (const error of errors.slice(0, 30)) console.error(`  - ${error}`)
  if (errors.length > 30) console.error(`  ... and ${errors.length - 30} more`)
  process.exit(1)
}

const strings = {}
for (const key of [...zh.keys()].sort((a, b) => a.localeCompare(b, 'en'))) {
  const zhValue = zh.get(key)
  const enValue = en.get(key)
  const localizations = {
    'zh-Hans': {
      stringUnit: { state: 'translated', value: zhValue }
    },
    en: {
      stringUnit: { state: 'translated', value: enValue }
    }
  }
  strings[key] = {
    extractionState: 'manual',
    localizations
  }
}

const catalog = {
  sourceLanguage: 'zh-Hans',
  strings,
  version: '1.0'
}
const serialized = `${JSON.stringify(catalog, null, 2)}\n`

if (checkOnly) {
  if (!existsSync(outPath)) {
    console.error(`Catalog not found at ${relative(repoRoot, outPath)}`)
    process.exit(1)
  }
  const current = readFileSync(outPath, 'utf8')
  if (current !== serialized) {
    console.error('Localizable.xcstrings is stale. Re-run migrate-locales.mjs.')
    process.exit(1)
  }
  console.log(`OK: ${Object.keys(strings).length} entries are in sync (${relative(repoRoot, outPath)})`)
} else {
  writeFileSync(outPath, serialized)
  console.log(
    `Wrote ${relative(repoRoot, outPath)}: ${Object.keys(strings).length} keys ` +
      `(${Object.keys(supplement).length} native supplements, ${pluralEntries} plural entries).`
  )
}
