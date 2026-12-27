// Relay a verified local DMG to Apple's Notary API without exporting the team's key.
import { execFileSync } from 'node:child_process'
import { sign } from 'node:crypto'
import { setTimeout as sleep } from 'node:timers/promises'

const { DIGEST, YUJI_NOTARY_KEY: key, YUJI_NOTARY_KEY_ID: kid, YUJI_NOTARY_ISSUER_ID: iss } = process.env
if (!key || !kid || !iss || !/^[a-f0-9]{64}$/.test(DIGEST)) throw new Error('Missing signing configuration')

const submissions = 'https://appstoreconnect.apple.com/notary/v2/submissions'
const encode = obj => Buffer.from(JSON.stringify(obj)).toString('base64url')
async function apple(path, body) {
  const iat = Math.floor(Date.now() / 1000)
  const message = encode({ alg: 'ES256', kid, typ: 'JWT' }) + '.' +
    encode({ iss, iat, exp: iat + 300, aud: 'appstoreconnect-v1' })
  const signature = sign('sha256', Buffer.from(message), { key, dsaEncoding: 'ieee-p1363' })
  const response = await fetch(submissions + path, {
    method: body ? 'POST' : 'GET',
    headers: {
      Authorization: 'Bearer ' + message + '.' + signature.toString('base64url'),
      'Content-Type': 'application/json'
    },
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(30000)
  })
  if (!response.ok) throw new Error('Apple notary service returned HTTP ' + response.status)
  return (await response.json()).data
}

const submissionName = 'Yuji-arm64.dmg'
const { id, attributes: upload } = await apple('', { submissionName, sha256: DIGEST })
console.log('Apple submission ID:', id)
execFileSync('aws', ['s3', 'cp', submissionName, 's3://' + upload.bucket + '/' + upload.object, '--only-show-errors'], {
  env: {
    PATH: process.env.PATH,
    AWS_DEFAULT_REGION: 'us-west-2',
    AWS_ACCESS_KEY_ID: upload.awsAccessKeyId,
    AWS_SECRET_ACCESS_KEY: upload.awsSecretAccessKey,
    AWS_SESSION_TOKEN: upload.awsSessionToken
  },
  stdio: 'ignore'
})
for (;;) {
  await sleep(15000)
  const { attributes: { status } } = await apple('/' + id)
  if (status === 'Accepted') {
    console.log('Apple accepted', submissionName, DIGEST)
    break
  }
  if (status !== 'In Progress') throw new Error('Apple notarization: ' + status)
}
