# E17: The Password With an Invisible Character

**Difficulty:** Easy · **Time:** ~10-15 min · **Concepts:** Secret encoding, `data` vs `stringData`, decoding a Secret safely, env vars from Secrets need a restart

> **Signature:** Pods `Running`, no restarts, no events. The app logs `login FAILED … HTTP 401`. The database logs `auth failed for user 'billing_svc' (got password of length 15)`. The password everyone *knows* is 14 characters. `kubectl describe secret` says `password:  15 bytes`. Decoded, it ends in `\n`.

## The story

The billing API couldn't log in to the meter database after the credentials were rotated. The DBA swears the password is `Gr1dP0wer-2026`, and when they paste it into `psql`, it works. The on-call engineer re-creates the Secret by following the runbook step for step, `echo "Gr1dP0wer-2026" | base64`, and the API still fails. Two people have looked at the YAML, and both say the password "is right there."

## Break it

```bash
kubectl apply -f practice/easy/e17-secret-trailing-newline/broken.yaml
kubectl rollout status deploy/billing-api -n practice-e17
kubectl logs -n practice-e17 deploy/billing-api
kubectl logs -n practice-e17 deploy/meter-db
```

(`meter-db` is a tiny stand-in for a real database. Its own copy of the password is correct.)

## Investigate

```bash
kubectl describe secret billing-db-credentials -n practice-e17        # sizes only, never values
kubectl get secret billing-db-credentials -n practice-e17 -o jsonpath='{.data.password}'
```

Now decode it and show every byte.

bash / zsh (macOS and Linux):

```bash
kubectl get secret billing-db-credentials -n practice-e17 -o jsonpath='{.data.password}' | base64 -d | od -c
```

PowerShell:

```powershell
$b64 = kubectl get secret billing-db-credentials -n practice-e17 -o jsonpath='{.data.password}'
$pw  = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64))
$pw.Length
$pw | ConvertTo-Json          # shows control characters as \n, \r, \t
```

> On a real system, think before you print a production secret to your terminal (and your shell history, and your screen share). Comparing lengths and the last bytes is usually enough.

<details>
<summary>What you should find</summary>

```
billing-api: meter-db unreachable: <urlopen error [Errno 111] Connection refused>
billing-api: meter-db login FAILED for billing_svc: HTTP 401
```

(The first line is a harmless startup race: billing-api tried before meter-db was listening. The 401s are the real problem.)

```
meter-db listening on 0.0.0.0:5432
meter-db: auth failed for user 'billing_svc' (got password of length 15)
```

`Gr1dP0wer-2026` is 14 characters. `describe` agrees with the database, and it doesn't show the value:

```
Data
====
password:  15 bytes
username:  11 bytes
```

The raw value:

```
R3IxZFAwd2VyLTIwMjYK
```

Base64 that ends in `K` (or `Cg==`) often means an encoded trailing newline. Decoded:

```
0000000    G   r   1   d   P   0   w   e   r   -   2   0   2   6  \n
0000017
```

PowerShell:

```
15
"Gr1dP0wer-2026\n"
```

**`echo` adds a newline, and `base64` encodes it along with everything else.** The Secret holds 15 bytes: the password plus `\n`. Kubernetes passes those exact bytes into the env var, and the app sends them to the database. The YAML looked right because nobody can see a newline inside a base64 string.

You can confirm what the process got:

```bash
kubectl exec -n practice-e17 deploy/billing-api -- printenv DB_PASSWORD | od -c
```

```
0000000    G   r   1   d   P   0   w   e   r   -   2   0   2   6  \n  \n
```

There are two `\n`s here: one from the Secret, and one that `printenv` itself adds after every value. That's why decoding the Secret directly is the cleaner check.
</details>

## Fix it

Use `stringData` (plain text that the API server encodes for you) instead of encoding it by hand:

```bash
kubectl apply -f practice/easy/e17-secret-trailing-newline/fixed.yaml
kubectl describe secret billing-db-credentials -n practice-e17
kubectl logs -n practice-e17 deploy/billing-api --tail=2        # still failing. Why?
```

```
password:  14 bytes
```

```
billing-api: meter-db login FAILED for billing_svc: HTTP 401
billing-api: meter-db login FAILED for billing_svc: HTTP 401
```

The Secret is fixed, but **env vars are copied in when the container starts**, so the running process still has the old value (Lab 03 is about the same thing). Restart it:

```bash
kubectl rollout restart deploy/billing-api -n practice-e17
kubectl rollout status deploy/billing-api -n practice-e17
kubectl logs -n practice-e17 deploy/billing-api
```

```
billing-api: connected to meter-db as billing_svc
```

```
meter-db: login ok for user 'billing_svc'
```

Other ways to get it right:

```bash
kubectl create secret generic billing-db-credentials -n practice-e17 --from-literal=username=billing_svc --from-literal=password='Gr1dP0wer-2026' --dry-run=client -o yaml
printf '%s' 'Gr1dP0wer-2026' | base64          # or: echo -n 'Gr1dP0wer-2026' | base64
```

PowerShell doesn't add a newline if you encode the string directly: `[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('Gr1dP0wer-2026'))`.

## Seen in the wild

This usually starts with a runbook or README that says `echo "secret" | base64` (no `-n`), followed exactly as written. You get the same bug from `kubectl create secret --from-file=password.txt` when an editor saved the file with a final newline, and Windows adds `\r\n` instead. It survives code review because base64 hides it. It's often "fixed" by an app-side `.strip()` that nobody remembers adding, so the next app to use that Secret breaks.

## Takeaways

- `echo` adds `\n`. Use `echo -n`, `printf '%s'`, `--from-literal`, or `stringData`.
- `kubectl describe secret` shows byte counts without showing values. If the count is 1 (or 2) too high, suspect a newline.
- Decode with `base64 -d | od -c` (bash) or `FromBase64String` + `ConvertTo-Json` (PowerShell) to see invisible characters.
- Updating a Secret doesn't update env vars in running pods, so restart them. (Mounted Secret **files** do update, after a delay.)
- When you're debugging credentials, log lengths and outcomes, never the values.

## Clean up

```bash
kubectl delete namespace practice-e17
```
