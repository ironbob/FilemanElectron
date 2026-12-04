/**
 * macOS Spotlight (`mdfind`) 查询谓词构造纯函数。
 * 统一处理引号/反斜杠转义、通配符规范化与可选扩展名过滤。
 */

function escapeSpotlightString(input: string): string {
  return input.replace(/\\/g, '\\\\').replace(/"/g, '\\"')
}

export function buildSpotlightQuery(pattern: string, fileTypes: string[] = []): string | null {
  const trimmed = pattern.trim()
  if (!trimmed) return null

  const hasWildcard = trimmed.includes('*') || trimmed.includes('?')
  const namePattern = hasWildcard ? trimmed : `*${trimmed}*`
  const namePredicate = `kMDItemFSName == "${escapeSpotlightString(namePattern)}"cd`

  const normalizedTypes = fileTypes
    .map(ext => ext.trim().toLowerCase().replace(/^\./, ''))
    .filter(Boolean)

  if (normalizedTypes.length === 0) return namePredicate

  const extClauses = normalizedTypes.map(ext => `kMDItemFSName == "*.${escapeSpotlightString(ext)}"c`)
  return `(${namePredicate}) && (${extClauses.join(' || ')})`
}
