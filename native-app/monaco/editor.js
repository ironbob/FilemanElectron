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
    diffEditor.getModifiedEditor().focus()
  } else {
    diffEditor?.setModel(null)
    originalModel?.dispose()
    diffEditor?.dispose()
    originalModel = diffEditor = null
    element('changes').hidden = true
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
  if (id === 'diff') return showDiff(!diffEditor)
  if (id === 'save') return send('save')
  if (id === 'cancel') return send('cancel')
  if (Object.hasOwn(toggles, id)) toggles[id] = !toggles[id]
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

function openDocument(text, name, encoding, labels) {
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
  initialVersion = model.getAlternativeVersionId()
  editor = monaco.editor.create(element('source'), { ...options(), model, ariaLabel: name })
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
  element('encoding').textContent = encoding + '   ·   ' + (model.getEOL() === '\r\n' ? 'CRLF' : 'LF')
  updateOptions()
  updateHistory()
  status()
  editor.focus()
}

function lock(value) {
  locked = value
  updateHistory()
  editor.updateOptions({ readOnly: value })
  if (!value) editor.focus()
}

function dispose() {
  if (diffEditor) showDiff(false)
  scheme.removeEventListener('change', setTheme)
  model?.dispose()
  editor?.dispose()
  model = editor = original = null
  releaseWorkerURL()
}

window.fileman = {
  openDocument, setPalette, command, dispose, unlock: () => lock(false),
  snapshot() {
    lock(true)
    return model.getValue(monaco.editor.EndOfLinePreference.LF)
  }
}
window.addEventListener('pagehide', dispose, { once: true })
window.addEventListener('keydown', event => {
  if (event.isComposing || !event.metaKey) return
  const id = { KeyS: 'save', KeyW: 'cancel', KeyF: event.altKey ? 'replace' : 'find' }[event.code]
  if (!id || event.shiftKey) return
  event.preventDefault()
  event.stopPropagation()
  command(id)
}, true)
