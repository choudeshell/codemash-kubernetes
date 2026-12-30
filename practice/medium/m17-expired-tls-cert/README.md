# M 17: The Certificate Expired at Midnight

**Difficulty:** Medium · **Time:** ~20-25 min · **Concepts:** TLS Secrets (`kubernetes.io/tls`), certificate validity and SANs, `openssl x509`, decoding Secrets with kubectl, Secrets don't reload apps

> **Signature:** Every pod `Running`, 0 restarts, all green. The **client** logs `[SSL: CERTIFICATE_VERIFY_FAILED] certificate verify failed: certificate has expired`. The **server** logs nothing wrong at all. After you replace the Secret, the error **stays** until the server pod restarts.

## The story

The meter-gateway accepts meter reads over HTTPS with a certificate from the internal "Utility Billing Test CA". The ingest client verifies it, as it should. A year ago someone generated the cert, stored it in a Secret, and moved on.

At midnight on September 30th every meter read started failing. The gateway's logs are clean, because from its side nothing is wrong: it presents its certificate and the client hangs up. The gateway team says "not us", the ingest team says "the gateway is rejecting us", and neither is looking at the certificate.

## Break it

```bash
kubectl apply -f practice/medium/m17-expired-tls-cert/broken.yaml -f practice/medium/m17-expired-tls-cert/ca-configmap.yaml -f practice/medium/m17-expired-tls-cert/tls-expired.yaml
kubectl -n practice-m17 get pods
kubectl -n practice-m17 logs deploy/meter-ingest-client -f          # Ctrl-C
```

> The certificates in `certs/` are test data only (they were made by `gen-certs.sh` / `gen-certs.ps1`, and the private keys are in the repo). The "expired" cert ends on 2026-09-30. If you want to regenerate everything, run `./practice/medium/m17-expired-tls-cert/gen-certs.sh` (or `gen-certs.ps1` in PowerShell; needs `openssl` on PATH, which Git for Windows includes).

## Investigate

```bash
kubectl -n practice-m17 logs deploy/meter-gateway
kubectl -n practice-m17 get secret meter-gateway-tls                 # TYPE, DATA
kubectl -n practice-m17 describe secret meter-gateway-tls            # sizes only, never contents
```

Next, look inside the certificate. If you have openssl on your machine (the pipe works the same in bash, zsh and PowerShell 7):

```bash
kubectl -n practice-m17 get secret meter-gateway-tls -o go-template='{{index .data "tls.crt" | base64decode}}' | openssl x509 -noout -dates -subject -ext subjectAltName
```

If you only have kubectl, ask the pod's Python to decode the file it actually mounted:

```bash
kubectl -n practice-m17 exec deploy/meter-gateway -- python -c "import ssl,pprint; pprint.pprint(ssl._ssl._test_decode_cert('/tls/tls.crt'))"
kubectl -n practice-m17 exec deploy/meter-ingest-client -- date -u
```

<details>
<summary>What you should find</summary>

```
03:16:08 ERROR https://meter-gateway.practice-m17.svc:443/: <urlopen error [SSL: CERTIFICATE_VERIFY_FAILED] certificate verify failed: certificate has expired (_ssl.c:1010)>
```

And from the gateway:

```
meter-gateway serving HTTPS on :8443 with /tls/tls.crt
```

That's all it logs. A TLS server doesn't validate its own certificate, and most servers don't log the failed handshakes. Certificate errors show up on the side that does the verifying, which is the client.

```
notBefore=Sep 30 00:00:00 2025 GMT
notAfter=Sep 30 00:00:00 2026 GMT
subject=CN=meter-gateway.practice-m17.svc
X509v3 Subject Alternative Name:
    DNS:meter-gateway, DNS:meter-gateway.practice-m17, DNS:meter-gateway.practice-m17.svc, DNS:meter-gateway.practice-m17.svc.cluster.local
```

```
{'issuer': ((('commonName', 'Utility Billing Test CA'),),),
 'notAfter': 'Sep 30 00:00:00 2026 GMT',
 'notBefore': 'Sep 30 00:00:00 2025 GMT',
 'subject': ((('commonName', 'meter-gateway.practice-m17.svc'),),),
 'subjectAltName': (('DNS', 'meter-gateway'),
                    ('DNS', 'meter-gateway.practice-m17'),
                    ('DNS', 'meter-gateway.practice-m17.svc'),
                    ('DNS', 'meter-gateway.practice-m17.svc.cluster.local')),
```

```
Sat Oct  3 03:13:43 UTC 2026
```

`notAfter` is in the past. The SANs are fine and the issuer is the CA the client trusts, so expiry is the only problem.

Here's what to look for in `openssl x509` output:

| Field | Question it answers | Client error when wrong |
|---|---|---|
| `notBefore` / `notAfter` | Is it valid now? (Check the clocks too.) | `certificate has expired` / `certificate is not yet valid` |
| `subjectAltName` | Is it valid for the name the client used? (CN is ignored by modern clients.) | `Hostname mismatch` / `IP address mismatch` |
| `issuer` | Does the client trust whoever signed it? | `unable to get local issuer certificate` |

To capture the last two, the same client pod called the gateway after the fix, once by ClusterIP (not in the SANs) and once without the internal CA:

```
certificate verify failed: IP address mismatch, certificate is not valid for '10.43.196.76'. (_ssl.c:1010)
certificate verify failed: unable to get local issuer certificate (_ssl.c:1010)
```
</details>

## Fix it

Replace the Secret with the renewed certificate (same key, same SANs, valid for 10 years):

```bash
kubectl apply -f practice/medium/m17-expired-tls-cert/fixed.yaml
kubectl -n practice-m17 logs deploy/meter-ingest-client --tail=2       # wait a minute and check again
kubectl -n practice-m17 exec deploy/meter-gateway -- python -c "import ssl; print(ssl._ssl._test_decode_cert('/tls/tls.crt')['notAfter'])"
```

<details>
<summary>What you should find</summary>

Even after the file inside the pod has been updated:

```
Dec 27 03:36:21 2036 GMT
```

the client still fails:

```
03:14:51 ERROR https://meter-gateway.practice-m17.svc:443/: <urlopen error [SSL: CERTIFICATE_VERIFY_FAILED] certificate verify failed: certificate has expired (_ssl.c:1010)>
```

It's the same behavior as Lab 03. The kubelet did update the mounted Secret (that took about a minute). But the server read the certificate once, at startup, and keeps presenting the old one from memory. Most servers (nginx, many Go/Java/.NET/Python apps) behave this way unless they're specifically built to watch and reload.
</details>

Restart it to load the new certificate:

```bash
kubectl -n practice-m17 rollout restart deploy/meter-gateway
kubectl -n practice-m17 rollout status deploy/meter-gateway
kubectl -n practice-m17 logs deploy/meter-ingest-client --tail=2
```

```
03:15:06 OK meter-gateway-566f59cd98-z5hgc: meter reads accepted
03:15:11 OK meter-gateway-566f59cd98-z5hgc: meter reads accepted
```

## Takeaways

- TLS errors appear on the client. A server with an expired certificate looks perfectly healthy in its own logs and probes (unless the probe speaks TLS and verifies).
- Read a cert with `openssl x509 -noout -dates -subject -ext subjectAltName`. You can get it out of a Secret with `-o go-template='{{index .data "tls.crt" | base64decode}}'`. If you don't have openssl, decode it with whatever runtime is in the pod.
- There are three things to check, each with its own error message: whether the cert is valid now (dates), valid for this name (SAN), and signed by someone the client trusts (issuer).
- Updating a Secret updates the mounted file, not the running process. Plan a restart (or a reloader) as part of every rotation.
- You know the expiry date well in advance, so automate issuance and renewal (cert-manager or your platform's equivalent) and alert on `notAfter` well before it arrives.

## Seen in the wild

Internal certificates (service-to-service TLS, webhooks, mTLS between components, admission webhooks' serving certs) are often created by hand or by a one-time script with a one-year validity, and nobody owns renewal. When they expire, everything that verifies them goes down at once. Even with automated renewal, a common partial outage is the one in this exercise: the Secret was renewed on time but the app never reloaded it, so it fails at the old expiry date anyway.

## Clean up

```bash
kubectl delete namespace practice-m17
```
