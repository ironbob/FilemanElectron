let workerURL
self.MonacoEnvironment = {
  getWorker() {
    workerURL ??= URL.createObjectURL(new Blob([__EDITOR_WORKER__], { type: 'text/javascript' }))
    return new Worker(workerURL, { name: 'fileman-editor' })
  }
}

export function releaseWorkerURL() {
  if (workerURL) URL.revokeObjectURL(workerURL)
  workerURL = undefined
}
