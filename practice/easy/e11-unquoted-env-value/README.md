# E11: The Port Number That Wasn't a String

**Difficulty:** Easy · **Time:** ~10-15 min · **Concepts:** YAML types vs API types, reading API validation errors, `--dry-run=server` vs `--dry-run=client`, `kubectl explain`

> **Signature:** `kubectl apply` fails with `Error from server (BadRequest): … cannot be handled as a Deployment: json: cannot unmarshal number into Go struct field EnvVar.spec.template.spec.containers.env.value of type string`. Nothing gets created except the Namespace. If the Deployment already exists, the same mistake produces a wall of `map[…]` text ending in `cannot convert int64 to string`.

## The story

The rate engine (it prices interval meter data against utility tariffs) has been running in docker-compose on a VM. A developer converts the compose file to a Deployment by hand, and `PORT: 8080` and `ENABLE_TOU_RATES: true` move straight into the container's `env:` list. The CI pipeline's `kubectl apply --dry-run=client` step passes, and then the real deploy fails.

## Break it

```bash
kubectl apply -f practice/easy/e11-unquoted-env-value/broken.yaml
kubectl get deploy,pods -n practice-e11
```

## Investigate

```bash
kubectl apply -f practice/easy/e11-unquoted-env-value/broken.yaml --dry-run=client   # what CI ran
kubectl apply -f practice/easy/e11-unquoted-env-value/broken.yaml --dry-run=server   # what the API server says
kubectl explain deployment.spec.template.spec.containers.env.value                 # what type does the API want?
```

It's easiest to read the error from right to left: what type was expected, which field, and what it got.

<details>
<summary>What you should find</summary>

```
namespace/practice-e11 created
Error from server (BadRequest): error when creating "practice/easy/e11-unquoted-env-value/broken.yaml": Deployment in version "v1" cannot be handled as a Deployment: json: cannot unmarshal number into Go struct field EnvVar.spec.template.spec.containers.env.value of type string
```

```
No resources found in practice-e11 namespace.
```

Here's what each part means:

| Part of the error | Means |
|---|---|
| `Error from server (BadRequest)` | the **API server** refused it, not kubectl |
| `cannot unmarshal number` | your YAML had a number here |
| `EnvVar.spec.template.spec.containers.env.value` | the field path: an `env[].value` |
| `of type string` | the API only accepts strings there |

YAML guessed the types, so `8080` is a number and `true` is a boolean. `EnvVar.value` is always a string (`kubectl explain` says `value <string>`), because environment variables are strings to the operating system.

Notice that the Namespace was created and the Deployment was not. `kubectl apply -f` sends each object separately, so a multi-document file can partly succeed.

Only the first error is reported. If you quote `8080` and apply again, you get the second one:

```
… json: cannot unmarshal bool into Go struct field EnvVar.spec.template.spec.containers.env.value of type string
```

`--dry-run=client` doesn't catch this at all:

```
namespace/practice-e11 unchanged (dry run)
deployment.apps/rate-engine created (dry run)
```

Client dry-run only checks that the YAML parses and has a `kind`. `--dry-run=server` runs the real decoding, validation and admission, then throws the result away, so it prints the same `BadRequest` as the real apply. If your CI validates manifests, use `--dry-run=server`.

If you want every type error at once, with clean paths, server-side apply reports them all:

```bash
kubectl apply --server-side --dry-run=server -f practice/easy/e11-unquoted-env-value/broken.yaml
```

```
Error from server: failed to create typed patch object (practice-e11/rate-engine; apps/v1, Kind=Deployment): errors:
  .spec.template.spec.containers[name="engine"].env[name="PORT"].value: expected string, got &value.valueUnstructured{Value:8080}
  .spec.template.spec.containers[name="engine"].env[name="ENABLE_TOU_RATES"].value: expected string, got &value.valueUnstructured{Value:true}
```
</details>

## Fix it

```bash
kubectl apply -f practice/easy/e11-unquoted-env-value/fixed.yaml --dry-run=server
kubectl apply -f practice/easy/e11-unquoted-env-value/fixed.yaml
kubectl rollout status deploy/rate-engine -n practice-e11
kubectl logs -n practice-e11 deploy/rate-engine
```

```
deployment "rate-engine" successfully rolled out
rate-engine on port 8080, time-of-use rates=true
```

### Stage 2: same mistake, uglier message

Now the Deployment exists. Somebody "tidies up" the quotes and applies again:

```bash
kubectl apply -f practice/easy/e11-unquoted-env-value/broken.yaml
kubectl get pods -n practice-e11
```

<details>
<summary>What you should find</summary>

```
namespace/practice-e11 unchanged
The request is invalid: patch: Invalid value: "map[metadata:map[annotations:map[kubectl.kubernetes.io/last-applied-configuration:{\"apiVersion\":\"apps/v1\",\"kind\":\"Deployment\", … \"env\":[{\"name\":\"PORT\",\"value\":8080},{\"name\":\"ENABLE_TOU_RATES\",\"value\":true}] … ]] spec:map[template:map[spec:map[]]]]": cannot convert int64 to string
```

When the object already exists, `apply` sends a **patch** instead of a create, and the error comes from the patch code. Skip the `map[…]` dump and read the last few words: `cannot convert int64 to string`. Then search the dump for an unquoted value (`"value":8080`).

The running pod is untouched. A rejected apply changes nothing, so the old version keeps running and production is fine even though the deploy failed.

Some other YAML values that don't come out as the string you typed (tested with `--dry-run=server` against the existing Deployment):

| You wrote | YAML read it as | What the app would have seen if it got through |
|---|---|---|
| `value: yes` / `value: on` | boolean `true` | `true`, not `yes` |
| `value: 1.10` | number `1.1` | `1.1`, because version strings lose their trailing zero |
| `value: 0755` | octal number `493` | `493` |

All of them are rejected here because `value` must be a string. The simple habit is to quote every env value.
</details>

## Seen in the wild

This usually shows up when a docker-compose file, a `.env` file, or a Helm `values.yaml` gets pasted into a manifest, because compose is fine with unquoted numbers. In Helm charts the same mistake hides behind `value: {{ .Values.port }}`, and the fix there is `{{ .Values.port | quote }}`. Teams often find it only at deploy time because their CI ran `--dry-run=client` or a YAML linter that only checks syntax.

## Takeaways

- `env[].value` is always a string. Quote numbers, booleans and anything that looks like one.
- In `Error from server (BadRequest) … cannot unmarshal X into Go struct field … of type Y`, X is what you wrote, Y is what the API wants, and the middle is the field path.
- You get an uglier message on an update (`patch: Invalid value: "map[…]": cannot convert int64 to string`). Read the end of it.
- `--dry-run=client` doesn't validate against the API, but `--dry-run=server` does. `kubectl explain <path>` shows the expected type.
- A rejected apply leaves the running version alone, though a multi-object file can still be half-applied.

## Clean up

```bash
kubectl delete namespace practice-e11
```
