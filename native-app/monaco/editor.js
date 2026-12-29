import { releaseWorkerURL } from './environment.js'
import * as monaco from 'monaco-editor/esm/vs/editor/edcore.main.js'
import 'monaco-editor/esm/vs/basic-languages/monaco.contribution.js'
import { getLanguageForFile } from '../../shared/fileKinds.ts'
import './editor.css'

// Tokenize JSON locally, without loading the JSON language service or remote schemas.
monaco.languages.register({ id: 'json', aliases: ['JSON'], extensions: ['.json', '.jsonl', '.geojson'] })
monaco.languages.setMonarchTokensProvider('json', {
  tokenizer: {
    root: [
      [/"(?:[^"\\]|\\.)*"(?=\s*:)/, 'string.key.json'],
      [/"(?:[^"\\]|\\.)*"/, 'string.value.json'],
      [/-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/, 'number'],
      [/\b(?:true|false|null)\b/, 'keyword'],
      [/[{}[\]]/, '@brackets'],
      [/[,:]/, 'delimiter']
    ]
  }
})

const element = id => document.getElementById(id)
const send = value => window.webkit.messageHandlers.filemanEditor.postMessage(value)
const scheme = matchMedia('(prefers-color-scheme: dark)')
let customTheme = false
const setTheme = () => monaco.editor.setTheme(customTheme ? 'fileman' : (scheme.matches ? 'vs-dark' : 'vs'))

function setPalette({ base, background, chrome, ink, accent }) {
  customTheme = Boolean(base)
  const style = document.body.style
  style.backgroundColor = chrome ?? ''
  style.color = ink ?? ''
  if (customTheme) {
    style.setProperty('--accent', accent)
    monaco.editor.defineTheme('fileman', {
      base, inherit: true, rules: [],
      colors: {
        'editor.background': background,
        'editor.foreground': ink,
        'editorGutter.background': chrome,
        'editor.selectionBackground': accent + '44',
        'editor.lineHighlightBackground': accent + '0d',
        'editorCursor.foreground': accent,
        'focusBorder': accent
      }
    })
  } else {
    style.removeProperty('--accent')
  }
  setTheme()
}

const actions = { find: 'actions.find', replace: 'editor.action.startFindReplaceAction', goto: 'editor.action.gotoLine' }
const toggles = { wrap: true, numbers: true, minimap: false }
let fontSize = 13
let editor, model, diffEditor, originalModel, original, initialVersion
let dirty = false
let reading = false

function updateHistory() {
  element('undo').disabled = locked || !!diffEditor || !model.canUndo()
  element('redo').disabled = locked || !!diffEditor || !model.canRedo()
}

let locked = false

function options() {
  return {
    automaticLayout: true,
    fontFamily: 'SFMono-Regular, Menlo, monospace',
    fontSize,
    lineNumbers: toggles.numbers ? 'on' : 'off',
    minimap: { enabled: toggles.minimap },
    wordWrap: toggles.wrap ? 'on' : 'off',
    scrollBeyondLastLine: false,
    links: false,
    dragAndDrop: false,
    dropIntoEditor: { enabled: false },
    copyWithSyntaxHighlighting: false,
    smoothScrolling: false,
    hover: { enabled: false },
    quickSuggestions: false,
    parameterHints: { enabled: false },
    suggestOnTriggerCharacters: false,
    wordBasedSuggestions: false,
    padding: { top: 8 }
  }
}

function updateOptions() {
  for (const id of Object.keys(toggles)) {
    element(id).setAttribute('aria-pressed', String(toggles[id]))
  }
  element('size').textContent = fontSize + ' px'
  editor.updateOptions(options())
  diffEditor?.updateOptions({ ...options(), diffWordWrap: toggles.wrap ? 'on' : 'off' })
}

function showDiff(visible) {
  if (visible) {
    originalModel = monaco.editor.createModel(original, model.getLanguageId())
    element('changes').hidden = false
    diffEditor = monaco.editor.createDiffEditor(element('changes'), {
      ...options(),
      readOnly: true,
      originalEditable: false,
      ignoreTrimWhitespace: false,
      renderSideBySide: true,
      diffWordWrap: toggles.wrap ? 'on' : 'off'
    })
    diffEditor.setModel({ original: originalModel, modified: model })
    diffEditor.getModifiedEditor().onDidChangeCursorSelection(({ selection }) => {
      element('exportSelection').disabled = selection.isEmpty()
    })
    element('exportSelection').disabled = true
    diffEditor.getModifiedEditor().focus()
  } else {
    diffEditor?.setModel(null)
    originalModel?.dispose()
    diffEditor?.dispose()
    originalModel = diffEditor = null
    element('changes').hidden = true
    element('exportSelection').disabled = !editor.getSelections()?.some(range => !range.isEmpty())
  }
  element('source').hidden = visible
  element('diff').setAttribute('aria-pressed', String(visible))
  element('replace').disabled = visible
  updateHistory()
  if (!visible) {
    editor.layout()
    editor.focus()
  }
}

function command(id) {
  if (locked || !editor) return
  if (reading && ['save', 'replace', 'diff', 'undo', 'redo'].includes(id)) return
  if (id === 'diff') return showDiff(!diffEditor)
  if (['copy', 'exportFull', 'exportSelection'].includes(id)) return send(id)
  if (id === 'save') return send('save')
  if (id === 'cancel') return send('cancel')
  if (Object.hasOwn(toggles, id)) toggles[id] = !toggles[id]
  else if (id === 'resetSize') fontSize = 13
  else if (id === 'larger') fontSize = Math.min(32, fontSize + 1)
  else if (id === 'smaller') fontSize = Math.max(9, fontSize - 1)
  else {
    if (id === 'replace' && diffEditor) showDiff(false)
    const target = diffEditor?.getModifiedEditor() ?? editor
    target.focus()
    if (id === 'undo' || id === 'redo') {
      if (!diffEditor) target.trigger('keyboard', id, null)
    } else if (actions[id]) target.getAction(actions[id])?.run()
    return
  }
  updateOptions()
  const active = diffEditor?.getModifiedEditor() ?? editor
  active.focus()
}

function openDocument(text, name, encoding, labels, readOnly = false, location = {}) {
  reading = readOnly
  if (reading) {
    for (const id of ['replace', 'diff', 'undo', 'redo']) element(id).style.display = 'none'
  }
  if (model) throw new Error('Document already open')
  document.documentElement.lang = labels.locale
  setTheme()
  scheme.addEventListener('change', setTheme)
  const select = element('language')
  select.setAttribute('aria-label', labels.syntax)
  const languages = monaco.languages.getLanguages()
  const extension = name.includes('.') ? name.split('.').pop().toLowerCase() : ''
  const detected = getLanguageForFile(name, extension)
  const fallback = languages.find(lang => lang.extensions?.includes('.' + extension))
  const language = languages.find(lang => lang.id === detected && detected !== 'plaintext') ?? fallback
  for (const lang of languages.sort((a, b) => a.id.localeCompare(b.id))) {
    select.add(new Option(lang.aliases?.[0] || lang.id, lang.id))
  }
  select.value = language?.id ?? 'plaintext'
  select.onchange = () => {
    monaco.editor.setModelLanguage(model, select.value)
    if (originalModel) monaco.editor.setModelLanguage(originalModel, select.value)
  }
  for (const button of document.querySelectorAll('#tools button')) {
    if (button.id === 'undo' || button.id === 'redo') {
      button.title = labels[button.id]
      button.setAttribute('aria-label', button.title)
    } else if (labels[button.id]) button.textContent = labels[button.id]
    button.onclick = () => command(button.id)
  }
  original = text
  model = monaco.editor.createModel(text, select.value)
  if (location.line > 0) {
    if (location.line > model.getLineCount()) throw new Error('Stale search result')
    const line = model.getLineContent(location.line)
    const column = location.column - 1
    if (column < 0 || column + location.length > line.length ||
        !line.slice(column, column + location.length).startsWith(location.expected)) {
      throw new Error('Stale search result')
    }
  }
  initialVersion = model.getAlternativeVersionId()
  editor = monaco.editor.create(element('source'), { ...options(), model, ariaLabel: name, readOnly })
  model.onDidChangeContent(() => {
    queueMicrotask(() => { if (model) updateHistory() })
    const changed = model.getAlternativeVersionId() !== initialVersion
    if (changed !== dirty) {
      dirty = changed
      send(dirty ? 'changed' : 'clean')
    }
  })
  const status = () => {
    const position = editor.getPosition()
    element('position').textContent = labels.line + ' ' + position.lineNumber + '   ' + labels.column + ' ' + position.column
  }
  editor.onDidChangeCursorPosition(status)
  editor.onDidChangeCursorSelection(() => {
    element('exportSelection').disabled = !editor.getSelections()?.some(range => !range.isEmpty())
  })
  element('encoding').textContent = encoding + '   ·   ' + (model.getEOL() === '\r\n' ? 'CRLF' : 'LF')
  updateOptions()
  updateHistory()
  status()
  if (location.line > 0) {
    const column = location.column - 1
    editor.setSelection(new monaco.Range(location.line, column + 1, location.line, column + location.length + 1))
    editor.revealLineInCenter(location.line)
  }
  if (!reading) editor.focus()
}

function lock(value) {
  locked = value
  updateHistory()
  editor.updateOptions({ readOnly: reading || value })
  if (!value) editor.focus()
}

function openComparison(left, right, leftName, rightName) {
  if (model) throw new Error('Document already open')
  element('tools').style.display = 'none'
  element('status').style.display = 'none'
  element('source').hidden = true
  element('changes').hidden = false
  scheme.addEventListener('change', setTheme)
  function create(text, name) {
    const id = getLanguageForFile(name, name.split('.').pop().toLowerCase())
    return monaco.editor.createModel(text, monaco.languages.getLanguages().some(l => l.id === id) ? id : 'plaintext')
  }
  originalModel = create(left, leftName)
  model = create(right, rightName)
  diffEditor = monaco.editor.createDiffEditor(element('changes'), {
    ...options(), readOnly: true, originalEditable: false, renderSideBySide: true,
    useInlineViewWhenSpaceIsLimited: false, ignoreTrimWhitespace: false
  })
  diffEditor.setModel({ original: originalModel, modified: model })
  for (const [side, pane] of [diffEditor.getOriginalEditor(), diffEditor.getModifiedEditor()].entries()) {
    pane.onMouseDown(e => {
      const line = e.target.position?.lineNumber
      if (line) send({ side, line })
    })
  }
}

let targetLine
function updateComparison({ inline, wrap, whitespace, trim, context, side, line, query, palette }) {
  setPalette(palette)
  diffEditor.updateOptions({
    renderSideBySide: !inline,
    wordWrap: wrap ? 'on' : 'off',
    diffWordWrap: wrap ? 'on' : 'off',
    renderWhitespace: whitespace ? 'all' : 'none',
    ignoreTrimWhitespace: trim,
    hideUnchangedRegions: { enabled: context }
  })
  const target = JSON.stringify([side, line, query, inline, context])
  if (!line || targetLine === target) return
  targetLine = target
  const pane = side ? diffEditor.getModifiedEditor() : diffEditor.getOriginalEditor()
  const row = Math.min(line, pane.getModel().getLineCount())
  const column = query ? pane.getModel().getLineContent(row).toLowerCase().indexOf(query.toLowerCase()) : -1
  if (column >= 0) pane.setSelection(new monaco.Range(row, column + 1, row, column + 1 + query.length))
  else pane.setPosition({ lineNumber: row, column: 1 })
  pane.revealLineInCenter(row)
}

function dispose() {
  if (diffEditor && editor) showDiff(false)
  if (diffEditor) {
    diffEditor.setModel(null)
    diffEditor.dispose()
    originalModel.dispose()
    diffEditor = originalModel = null
  }
  scheme.removeEventListener('change', setTheme)
  model?.dispose()
  editor?.dispose()
  model = editor = original = null
  releaseWorkerURL()
}

let noticeTimer
window.fileman = {
  output(kind) {
    const target = diffEditor?.getModifiedEditor() ?? editor
    const ranges = target.getSelections()?.filter(range => !range.isEmpty()) ?? []
    if (kind !== 'exportFull' && ranges.length) {
      return ranges.map(range => model.getValueInRange(range)).join(model.getEOL())
    }
    return kind === 'exportSelection' ? '' : model.getValue()
  },
  notify(text) {
    clearTimeout(noticeTimer)
    element('notice').textContent = text
    noticeTimer = setTimeout(() => { element('notice').textContent = '' }, 3500)
  },
  openDocument, openComparison, updateComparison, setPalette, command, dispose, unlock: () => lock(false),
  snapshot() {
    lock(true)
    return model.getValue(monaco.editor.EndOfLinePreference.LF)
  }
}
window.addEventListener('pagehide', dispose, { once: true })
window.addEventListener('keydown', event => {
  if (event.isComposing || !editor) return
  if (event.code === 'Escape') {
    // Give the find bar, Go to Line and other Monaco overlays the first Escape.
    const open = [...document.querySelectorAll('.find-widget.visible, .quick-input-widget, .context-view, .suggest-widget.visible, .monaco-hover')]
      .some(node => node.getClientRects().length && getComputedStyle(node).visibility !== 'hidden')
    if (open || event.defaultPrevented) return
    if (diffEditor) showDiff(false)
    else command('cancel')
    event.preventDefault()
    event.stopPropagation()
    return
  }
  if (!event.metaKey) return
  const id = { KeyS: 'save', KeyW: 'cancel', KeyF: event.altKey ? 'replace' : 'find' }[event.code]
  if (!id || event.shiftKey) return
  event.preventDefault()
  event.stopPropagation()
  command(id)
}, true)
