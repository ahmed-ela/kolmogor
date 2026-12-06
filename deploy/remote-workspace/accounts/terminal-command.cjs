const { spawn } = require('node:child_process');
const child = spawn('/bin/bash', ['--noprofile', '--norc', '-c', process.argv[1]], {
  cwd:'/workspace', env:{HOME:'/tmp',PATH:'/usr/local/bin:/usr/bin:/bin',LANG:'C.UTF-8'}, stdio:['ignore','pipe','pipe']
});
const parts = [];
let bytes = 0, truncated = false;
function capture(data) {
  const part = data.subarray(0, Math.max(0,64000 - bytes));
  if (part.length) parts.push(part);
  bytes += part.length;
  if (part.length !== data.length) truncated = true;
}
child.stdout.on('data', capture);
child.stderr.on('data', capture);
child.on('close', (code, signal) => {
  const output = '/workspace • ' + (signal ? 'signal ' + signal : 'exit ' + code) + '\n' +
    Buffer.concat(parts).toString() + (truncated ? '\n[Output truncated]' : '');
  process.stdout.write(JSON.stringify({ok:code === 0,output}) + '\n');
});

