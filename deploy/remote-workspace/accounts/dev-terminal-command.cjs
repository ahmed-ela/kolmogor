const { spawn, execFileSync } = require('node:child_process');
const fs = require('node:fs');

const home = '/tmp';
const env = {
  HOME: home,
  PATH: '/usr/local/bin:/usr/bin:/bin',
  LANG: 'C.UTF-8',
  NPM_CONFIG_CACHE: '/tmp/.npm',
  XDG_CONFIG_HOME: '/tmp/.config',
  XDG_CACHE_HOME: '/tmp/.cache',
  GIT_TERMINAL_PROMPT: '0',
};
if (process.env.REPO_URL) env.REPO_URL = process.env.REPO_URL;
if (process.env.GIT_USER_NAME) {
  env.GIT_AUTHOR_NAME = process.env.GIT_USER_NAME;
  env.GIT_COMMITTER_NAME = process.env.GIT_USER_NAME;
}
if (process.env.GIT_USER_EMAIL) {
  env.GIT_AUTHOR_EMAIL = process.env.GIT_USER_EMAIL;
  env.GIT_COMMITTER_EMAIL = process.env.GIT_USER_EMAIL;
}
const ghToken = typeof process.env.GH_TOKEN === 'string' && process.env.GH_TOKEN.trim()
  ? process.env.GH_TOKEN.trim()
  : '';
if (ghToken) {
  env.GH_TOKEN = ghToken;
  env.GITHUB_TOKEN = ghToken;
  // Configure git to use gh as its HTTPS credential helper without writing any token to disk.
  try {
    fs.writeFileSync(
      '/tmp/.gitconfig',
      '[credential "https://github.com"]\n\thelper = \n\thelper = !/usr/local/bin/gh auth git-credential\n' +
      '[credential "https://gist.github.com"]\n\thelper = \n\thelper = !/usr/local/bin/gh auth git-credential\n',
      { mode: 0o600 },
    );
  } catch {}
} else if (process.env.GIT_USER_NAME || process.env.GIT_USER_EMAIL) {
  try {
    execFileSync('/usr/bin/git', ['config', '--global', 'user.name', process.env.GIT_USER_NAME || 'Kolmogor Dev'], { env });
    if (process.env.GIT_USER_EMAIL) {
      execFileSync('/usr/bin/git', ['config', '--global', 'user.email', process.env.GIT_USER_EMAIL], { env });
    }
  } catch {}
}

const child = spawn('/bin/bash', ['--noprofile', '--norc', '-c', process.argv[1]], {
  cwd: '/dev-workspace',
  env,
  stdio: ['ignore', 'pipe', 'pipe'],
});
const parts = [];
const maxBytes = 64000;
let bytes = 0;
let truncated = false;
function capture(data) {
  const part = data.subarray(0, Math.max(0, maxBytes - bytes));
  if (part.length) parts.push(part);
  bytes += part.length;
  if (part.length !== data.length) truncated = true;
}
child.stdout.on('data', capture);
child.stderr.on('data', capture);
child.on('close', (code, signal) => {
  let body = Buffer.concat(parts).toString('utf8');
  if (ghToken) body = body.split(ghToken).join('[REDACTED_GH_TOKEN]');
  const output = '/dev-workspace • ' + (signal ? 'signal ' + signal : 'exit ' + code) + '\n' +
    body + (truncated ? '\n[Output truncated]' : '');
  process.stdout.write(JSON.stringify({ ok: code === 0, output }) + '\n');
});
