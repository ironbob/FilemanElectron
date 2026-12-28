import { createRequire } from 'node:module'
import { copyFile, mkdir } from 'node:fs/promises'
import { join, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = fileURLToPath(new URL('../monaco/', import.meta.url))
const require = createRequire(import.meta.url)
const { build } = createRequire(require.resolve('vite'))('esbuild')
const monaco = dirname(require.resolve('monaco-editor/package.json'))
const outdir = join(process.env.TARGET_BUILD_DIR, process.env.UNLOCALIZED_RESOURCES_FOLDER_PATH, 'Monaco')
const options = {
  bundle: true,
  format: 'iife',
  platform: 'browser',
  minify: true,
  target: 'safari17',
  legalComments: 'eof'
}

// Local WKWebView pages cannot start file:// workers. Bundle the single editor
// worker as text so that each new editor can start it with a private blob URL.
const worker = await build({
  ...options,
  entryPoints: [join(monaco, 'esm/vs/editor/editor.worker.js')],
  write: false
})
await mkdir(outdir, { recursive: true })
await build({
  ...options,
  entryPoints: [join(root, 'editor.js')],
  define: { __EDITOR_WORKER__: JSON.stringify(worker.outputFiles[0].text) },
  loader: { '.ttf': 'dataurl', '.svg': 'dataurl' },
  outdir
})
await copyFile(join(root, 'index.html'), join(outdir, 'index.html'))
for (const file of ['LICENSE', 'ThirdPartyNotices.txt']) {
  await copyFile(join(monaco, file), join(outdir, file))
}
