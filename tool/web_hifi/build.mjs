// Rebuilds web/lazer_hifi_dsp.wasm from lazer_hifi_dsp.ts.
// Run: npm --prefix tool/web_hifi install && npm --prefix tool/web_hifi run build
import { spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const repo = resolve(here, '..', '..');
const asc = join(here, 'node_modules', 'assemblyscript', 'bin', 'asc.js');
if (!existsSync(asc)) {
  console.error('Missing assemblyscript. Run npm --prefix tool/web_hifi install first.');
  process.exit(1);
}

const result = spawnSync(process.execPath, [
  asc,
  join(here, 'lazer_hifi_dsp.ts'),
  '--outFile', join(repo, 'web', 'lazer_hifi_dsp.wasm'),
  '--textFile', join(repo, 'web', 'lazer_hifi_dsp.wat'),
  '--optimize',
  '--noAssert',
], { cwd: here, stdio: 'inherit' });

process.exit(result.status ?? 1);
