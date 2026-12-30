import { mkdirSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
mkdirSync('.work', { recursive: true });
const win = process.platform === 'win32';
const binary = win ? '.work/agent.exe' : '.work/agent';
const args = [
  'build',
  '-trimpath',
  '-buildvcs=false',
  '-ldflags',
  win ? '-H windowsgui -s -w' : '-s -w',
  '-o',
  binary,
  '.',
];
execFileSync('go', args, { stdio: 'inherit', env: { ...process.env, CGO_ENABLED: '0' } });
