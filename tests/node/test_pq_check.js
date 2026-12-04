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
    '-addext', 'subjectAltName=DNS:localhost,DNS:pq.test,IP:127.0.0.1,IP:::1',
    ...keyArgs, '-keyout', key, '-out', cert,
  ], { stdio: 'ignore' });
  return { key: fs.readFileSync(key), cert: fs.readFileSync(cert) };
}

function listen(server, host = '127.0.0.1', port = 0) {
  servers.push(server);
  return new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(port, host, () => resolve(server.address().port));
  });
}

function tlsServer(options, host, port) {
  const server = tls.createServer(options, (socket) => socket.end());
  server.on('tlsClientError', () => {});
  return listen(server, host, port);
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

  // Servers listen on 127.0.0.1 only and are addressed by IP, so the result
  // does not depend on what "localhost" resolves to on the test machine.
  const good = await tlsServer({ ...rsa, minVersion: 'TLSv1.3' });
  const legacy = await tlsServer({ ...rsa, minVersion: 'TLSv1.2' });
  const classical = await tlsServer({ ...rsa, minVersion: 'TLSv1.3', ecdhCurve: 'X25519' });
  const weakKey = await tlsServer({ ...p256, minVersion: 'TLSv1.3' });
  // TLS 1.2 with one suite that OpenSSL's DEFAULT list leaves out.
  const rareCipher = await tlsServer({ ...rsa, minVersion: 'TLSv1.2', ciphers: 'TLS_AES_256_GCM_SHA384:AES128-CCM' });
  const plain = await listen(net.createServer((socket) => socket.end('HTTP/1.1 400 Bad Request\r\n\r\n')));
  const closed = await listen(net.createServer());
  await new Promise((resolve) => servers.pop().close(resolve));

  let result = await run([`127.0.0.1:${good}`], trusted);
  assert.equal(result.status, 0, result.stdout + result.stderr);
  assert.match(result.stdout, /^ok /);
  assert.match(result.stdout, /hybrid X25519MLKEM768: yes/);
  assert.match(result.stdout, /TLS 1\.2 or older: refused/);
  assert.match(result.stdout, /cert key: RSA 3072$/m);

  result = await run([`127.0.0.1:${legacy}`], trusted);
  assert.equal(result.status, 1);
  assert.match(result.stdout, /^FAIL .*TLS 1\.2 or older: accepted \(TLSv1\.2\)/);

  result = await run([`127.0.0.1:${rareCipher}`], trusted);
  assert.equal(result.status, 1, result.stdout);
  assert.match(result.stdout, /^FAIL .*TLS 1\.2 or older: accepted \(TLSv1\.2\)/);

  result = await run([`127.0.0.1:${classical}`], trusted);
  assert.equal(result.status, 1);
  assert.match(result.stdout, /^FAIL .*hybrid X25519MLKEM768: no/);

  result = await run([`127.0.0.1:${weakKey}`], trusted);
  assert.equal(result.status, 0, result.stdout + result.stderr);
  assert.match(result.stdout, /cert key: EC prime256v1 \(warn: flagged class/);

  result = await run([`127.0.0.1:${good}`], {});
  assert.equal(result.status, 1);
  assert.match(result.stdout, /^FAIL .*certificate not trusted/);

  result = await run([`127.0.0.1:${plain}`], trusted);
  assert.equal(result.status, 1);
  assert.match(result.stdout, /^FAIL .*not a TLS endpoint/);

  result = await run([`127.0.0.1:${closed}`], trusted);
  assert.equal(result.status, 1);
  assert.match(result.stdout, /^FAIL .*unreachable \(ECONNREFUSED\)/);

  // One bad endpoint fails the run even when another passes.
  result = await run([`127.0.0.1:${good}`, `127.0.0.1:${legacy}`], trusted);
  assert.equal(result.status, 1);
  assert.match(result.stdout, /^ok /m);
  assert.match(result.stdout, /^FAIL /m);

  // A name with two addresses. The lookup is stubbed in the child so the
  // result does not depend on this machine's resolver; it needs ::1.
  const preload = path.join(tmp, 'two-addresses.js');
  fs.writeFileSync(preload, "require('node:dns').promises.lookup = async () => "
    + "[{ address: '127.0.0.1', family: 4 }, { address: '::1', family: 6 }];\n");
  const twoAddresses = { ...trusted, NODE_OPTIONS: `--require ${preload}` };
  const pair = async (v6Options) => {
    const port = await tlsServer({ ...rsa, minVersion: 'TLSv1.3' });
    if (v6Options) await tlsServer(v6Options, '::1', port);
    return port;
  };
  try {
    // A compliant server on one address must not hide TLS 1.2 on the other.
    result = await run([`pq.test:${await pair({ ...rsa, minVersion: 'TLSv1.2' })}`], twoAddresses);
    assert.equal(result.status, 1, result.stdout);
    assert.match(result.stdout, /^FAIL .*::1: TLS 1\.2 or older: accepted/);
    assert.doesNotMatch(result.stdout, /127\.0\.0\.1: TLS 1\.2 or older: accepted/);

    // An address that cannot be reached fails the run: it was not checked.
    result = await run([`pq.test:${await pair(null)}`], twoAddresses);
    assert.equal(result.status, 1, result.stdout);
    assert.match(result.stdout, /^FAIL .*::1: not checked \(ECONNREFUSED\)/);

    // Notes that differ per address are all shown, labelled by address.
    result = await run([`pq.test:${await pair({ ...p256, minVersion: 'TLSv1.3' })}`], twoAddresses);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.match(result.stdout, /127\.0\.0\.1: cert key: RSA 3072/);
    assert.match(result.stdout, /::1: cert key: EC prime256v1 \(warn: flagged class/);
    assert.match(result.stdout, /checked 2 addresses/);

    // Identical results are shown once.
    result = await run([`pq.test:${await pair({ ...rsa, minVersion: 'TLSv1.3' })}`], twoAddresses);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.doesNotMatch(result.stdout, /::1: /);
    assert.match(result.stdout, /checked 2 addresses/);
  } catch (error) {
    if (!['EADDRNOTAVAIL', 'EADDRINUSE', 'EAFNOSUPPORT'].includes(error.code)) throw error;
    console.log(`two-address cases skipped: cannot bind ::1 (${error.code})`);
  }

  for (const bad of [[], ['127.0.0.1:99999'], ['[::1]:65536'], ['[::1]:0'], ['host:port']]) {
    result = await run(bad, trusted);
    assert.equal(result.status, 2, `${bad}: ${result.stdout}${result.stderr}`);
  }
  result = await run(['[::1]:65536'], trusted);
  assert.match(result.stderr, /not a HOST\[:PORT\]/);
  result = await run(['--help'], trusted);
  assert.equal(result.status, 0);
  assert.match(result.stdout, /-starttls postgres/);
}

main()
  .then(() => console.log('pq-check: all cases passed'))
  .catch((error) => { console.error(error); process.exitCode = 1; })
  .finally(() => {
    for (const server of servers) server.close();
    fs.rmSync(tmp, { recursive: true, force: true });
  });
