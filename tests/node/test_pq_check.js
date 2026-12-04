// Drives bin/pq-check against local TLS servers; no outside network.
'use strict';

const assert = require('node:assert/strict');
const { execFile, execFileSync } = require('node:child_process');
const fs = require('node:fs');
const net = require('node:net');
const os = require('node:os');
const path = require('node:path');
const tls = require('node:tls');

const HELPER = path.resolve(__dirname, '..', '..', 'bin', 'pq-check');
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'pq-check-test-'));
const servers = [];

function selfSigned(name, keyArgs) {
  const key = path.join(tmp, `${name}.key`);
  const cert = path.join(tmp, `${name}.crt`);
  execFileSync('openssl', [
    'req', '-x509', '-nodes', '-days', '2', '-subj', '/CN=localhost',
    '-addext', 'subjectAltName=DNS:localhost', ...keyArgs, '-keyout', key, '-out', cert,
  ], { stdio: 'ignore' });
  return { key: fs.readFileSync(key), cert: fs.readFileSync(cert) };
}

function listen(server) {
  servers.push(server);
  return new Promise((resolve) => server.listen(0, '127.0.0.1', () => resolve(server.address().port)));
}

function tlsServer(options) {
  const server = tls.createServer(options, (socket) => socket.end());
  server.on('tlsClientError', () => {});
  return listen(server);
}

function run(args, env) {
  return new Promise((resolve) => {
    execFile(process.execPath, [HELPER, ...args], { env: { ...process.env, ...env } },
      (error, stdout, stderr) => resolve({ status: error ? error.code : 0, stdout, stderr }));
  });
}

async function main() {
  const rsa = selfSigned('rsa', ['-newkey', 'rsa:3072']);
  const p256 = selfSigned('p256', ['-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1']);
  const trust = path.join(tmp, 'trust.pem');
  fs.writeFileSync(trust, Buffer.concat([rsa.cert, p256.cert]));
  const trusted = { NODE_EXTRA_CA_CERTS: trust };

  const good = await tlsServer({ ...rsa, minVersion: 'TLSv1.3' });
  const legacy = await tlsServer({ ...rsa, minVersion: 'TLSv1.2' });
  const classical = await tlsServer({ ...rsa, minVersion: 'TLSv1.3', ecdhCurve: 'X25519' });
  const weakKey = await tlsServer({ ...p256, minVersion: 'TLSv1.3' });
  const plain = await listen(net.createServer((socket) => socket.end('HTTP/1.1 400 Bad Request\r\n\r\n')));
  const closed = await listen(net.createServer());
  await new Promise((resolve) => servers.pop().close(resolve));

  let result = await run([`localhost:${good}`], trusted);
  assert.equal(result.status, 0, result.stdout + result.stderr);
  assert.match(result.stdout, /^ok /);
  assert.match(result.stdout, /hybrid X25519MLKEM768: yes/);
  assert.match(result.stdout, /TLS 1\.2 or older: refused/);
  assert.match(result.stdout, /cert key: RSA 3072$/m);

  result = await run([`localhost:${legacy}`], trusted);
  assert.equal(result.status, 1);
  assert.match(result.stdout, /^FAIL .*TLS 1\.2 or older: accepted \(TLSv1\.2\)/);

  result = await run([`localhost:${classical}`], trusted);
  assert.equal(result.status, 1);
  assert.match(result.stdout, /^FAIL .*hybrid X25519MLKEM768: no/);

  result = await run([`localhost:${weakKey}`], trusted);
  assert.equal(result.status, 0, result.stdout + result.stderr);
  assert.match(result.stdout, /cert key: EC prime256v1 \(warn: flagged class/);

  result = await run([`localhost:${good}`], {});
  assert.equal(result.status, 1);
  assert.match(result.stdout, /^FAIL .*certificate not trusted/);

  result = await run([`localhost:${plain}`], trusted);
  assert.equal(result.status, 1);
  assert.match(result.stdout, /^FAIL .*not a TLS endpoint/);

  result = await run([`localhost:${closed}`], trusted);
  assert.equal(result.status, 1);
  assert.match(result.stdout, /^FAIL .*unreachable \(ECONNREFUSED\)/);

  // One bad endpoint fails the run even when another passes.
  result = await run([`localhost:${good}`, `localhost:${legacy}`], trusted);
  assert.equal(result.status, 1);
  assert.match(result.stdout, /^ok /m);
  assert.match(result.stdout, /^FAIL /m);

  result = await run([], trusted);
  assert.equal(result.status, 2);
  result = await run(['localhost:99999'], trusted);
  assert.equal(result.status, 2);
  assert.match(result.stderr, /not a HOST\[:PORT\]/);
  result = await run(['--help'], trusted);
  assert.equal(result.status, 0);
}

main()
  .then(() => console.log('pq-check: all cases passed'))
  .catch((error) => { console.error(error); process.exitCode = 1; })
  .finally(() => {
    for (const server of servers) server.close();
    fs.rmSync(tmp, { recursive: true, force: true });
  });
