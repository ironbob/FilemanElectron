#!/usr/bin/env node
/**
 * 本地一键校验脚本：
 *   npm run check           → renderer vue-tsc + main tsc + 全部单元测试
 *   npm run check -- --e2e  → 在上述基础上追加全量 Playwright E2E
 */
import fs from 'node:fs'
import path from 'node:path'
import { spawnSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'

const rootDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..')
const pkg = JSON.parse(fs.readFileSync(path.join(rootDir, 'package.json'), 'utf8'))
const withE2e = process.argv.includes('--e2e')

function runStep(label, command, args) {
  const started = Date.now()
  process.stdout.write(`\n==> ${label}\n`)
  const result = spawnSync(command, args, {
    cwd: rootDir,
    stdio: 'inherit',
    env: process.env
  })
  const elapsed = ((Date.now() - started) / 1000).toFixed(1)
  if (result.status !== 0) {
    console.error(`\n✗ ${label} 失败 (${elapsed}s)`)
    process.exit(result.status ?? 1)
  }
  console.log(`✓ ${label} (${elapsed}s)`)
}

runStep('Renderer typecheck (vue-tsc)', 'npm', ['run', 'typecheck'])
runStep('Main typecheck (tsc -p tsconfig.node.json)', 'npm', ['run', 'typecheck:main'])

const unitScripts = Object.keys(pkg.scripts || {})
  .filter(name => name.startsWith('test:') && !name.startsWith('test:e2e') && name !== 'test:unit')

runStep(`Unit tests (${unitScripts.length} suites)`, 'node', ['-e', `
  const { execSync } = require('node:child_process');
  const scripts = ${JSON.stringify(unitScripts)};
  for (const name of scripts) {
    try {
      execSync('npm run ' + name, { stdio: 'pipe' });
      console.log('  ✓ ' + name);
    } catch (err) {
      console.error('  ✗ ' + name);
      if (err.stdout) process.stderr.write(err.stdout);
      if (err.stderr) process.stderr.write(err.stderr);
      process.exit(1);
    }
  }
`])

if (withE2e) {
  runStep('Playwright E2E', 'npm', ['run', 'test:e2e'])
}

console.log('\n全部校验通过 ✓')
