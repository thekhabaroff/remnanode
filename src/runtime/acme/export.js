'use strict';

const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');

const domain = process.env.ACME_DOMAIN;
const stateDirectory = '/var/cache/nginx/acme';
const outputDirectory = '/var/lib/remnawave/configs/xray/ssl';
const pollIntervalMs = 15_000;

if (!domain) {
    throw new Error('ACME_DOMAIN is required');
}

function ensureDirectory(directory) {
    fs.mkdirSync(directory, { recursive: true, mode: 0o700 });
    fs.chmodSync(directory, 0o700);
}

function readValidCertificatePairs() {
    const prefix = `${domain.toLowerCase()}-`;
    const pairs = [];

    for (const name of fs.readdirSync(stateDirectory)) {
        if (!name.toLowerCase().startsWith(prefix) || !name.endsWith('.crt')) {
            continue;
        }

        const certificatePath = path.join(stateDirectory, name);
        const keyPath = path.join(stateDirectory, `${name.slice(0, -4)}.key`);

        try {
            const certificatePem = fs.readFileSync(certificatePath);
            const privateKeyPem = fs.readFileSync(keyPath);
            const firstCertificate = certificatePem
                .toString('utf8')
                .match(/-----BEGIN CERTIFICATE-----[\s\S]+?-----END CERTIFICATE-----/);
            if (!firstCertificate) {
                continue;
            }

            const certificate = new crypto.X509Certificate(firstCertificate[0]);
            const privateKey = crypto.createPrivateKey(privateKeyPem);
            const validUntil = Date.parse(certificate.validTo);

            if (!certificate.checkHost(domain) || !Number.isFinite(validUntil) || validUntil <= Date.now()) {
                continue;
            }

            const certificatePublicKey = certificate.publicKey.export({ type: 'spki', format: 'der' });
            const privatePublicKey = crypto.createPublicKey(privateKey).export({ type: 'spki', format: 'der' });
            if (!certificatePublicKey.equals(privatePublicKey)) {
                continue;
            }

            pairs.push({
                certificatePem,
                privateKeyPem,
                modifiedAt: fs.statSync(certificatePath).mtimeMs,
            });
        } catch (_error) {
            // NGINX may be writing the certificate and key files separately. Retry on the next poll.
        }
    }

    return pairs.sort((left, right) => right.modifiedAt - left.modifiedAt);
}

function fileMatches(filePath, contents) {
    try {
        const stats = fs.lstatSync(filePath);
        return stats.isFile() && fs.readFileSync(filePath).equals(contents);
    } catch (error) {
        if (error.code === 'ENOENT') {
            return false;
        }
        throw error;
    }
}

function writeTemporaryFile(filePath, contents, mode) {
    const temporaryPath = path.join(
        outputDirectory,
        `.${path.basename(filePath)}.${process.pid}-${crypto.randomBytes(6).toString('hex')}.tmp`,
    );

    try {
        fs.writeFileSync(temporaryPath, contents, { mode, flag: 'wx' });
        fs.chmodSync(temporaryPath, mode);
        return temporaryPath;
    } catch (error) {
        fs.rmSync(temporaryPath, { force: true });
        throw error;
    }
}

function removeLegacyVersionLayout() {
    fs.rmSync(path.join(outputDirectory, 'current'), { force: true });
    fs.rmSync(path.join(outputDirectory, 'versions'), { recursive: true, force: true });
}

function publish(pair) {
    const certificatePath = path.join(outputDirectory, 'fullchain.pem');
    const privateKeyPath = path.join(outputDirectory, 'privkey.key');
    const changed = !fileMatches(certificatePath, pair.certificatePem)
        || !fileMatches(privateKeyPath, pair.privateKeyPem);

    if (changed) {
        let certificateTemporaryPath;
        let privateKeyTemporaryPath;

        try {
            certificateTemporaryPath = writeTemporaryFile(certificatePath, pair.certificatePem, 0o644);
            privateKeyTemporaryPath = writeTemporaryFile(privateKeyPath, pair.privateKeyPem, 0o600);
            fs.renameSync(certificateTemporaryPath, certificatePath);
            certificateTemporaryPath = undefined;
            fs.renameSync(privateKeyTemporaryPath, privateKeyPath);
            privateKeyTemporaryPath = undefined;
        } catch (error) {
            if (certificateTemporaryPath) {
                fs.rmSync(certificateTemporaryPath, { force: true });
            }
            if (privateKeyTemporaryPath) {
                fs.rmSync(privateKeyTemporaryPath, { force: true });
            }
            throw error;
        }
    }

    removeLegacyVersionLayout();
    return changed;
}

function syncCertificate() {
    ensureDirectory(outputDirectory);

    const pair = readValidCertificatePairs()[0];
    if (!pair) {
        return false;
    }

    if (publish(pair)) {
        console.log(`[acme-export] Published a valid ACME certificate for ${domain}`);
    }
    return true;
}

function sleep(milliseconds) {
    return new Promise((resolve) => setTimeout(resolve, milliseconds));
}

async function main() {
    let waitingLogged = false;

    for (;;) {
        try {
            if (syncCertificate()) {
                waitingLogged = false;
            } else if (!waitingLogged) {
                console.log(`[acme-export] Waiting for a valid ACME certificate for ${domain}`);
                waitingLogged = true;
            }
        } catch (error) {
            console.error(`[acme-export] Certificate sync failed: ${error.message}`);
        }

        await sleep(pollIntervalMs);
    }
}

main();
