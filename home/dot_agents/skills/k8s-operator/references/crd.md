**Load this reference when:** designing or reviewing a CRD — choosing versions, making the schema structural, adding defaulting, CEL validation, subresources, printer columns, conditions, or a conversion path.

# CRD Design

The API is the contract users keep after the controller is deleted. Everything here is enforced by the API server on write, which is the only validation that cannot be bypassed.

## Versioning

|Version |Promise |Use when |
|---|---|---|
|`v1alpha1` |nothing stable; fields may be renamed or removed |active design, no external consumer |
|`v1beta1` |schema stabilising; breaking changes need a migration note |one or two pilot consumers |
|`v1` |additive only forever |any consumer outside the team |

The cost of promotion is the conversion webhook plus the tests for it, so promote when a consumer appears, not for tidiness. Stay on `v1alpha1` while the state machine is still changing: renaming a field later requires conversion, and conversion requires an argument that it is lossless.

Rules that hold in every version:

- **Additive only inside a served version.** Adding an optional field is safe. Removing a field, changing its type, or moving it between `spec` and `status` breaks stored objects and needs a new version.
- **Never add a required field** to a version that already has stored objects — every existing object immediately fails validation. Use `+optional` with a default, or a new version.
- **Exactly one `storage: true`.** Everything else is served and converted.
- **A deprecated version carries `deprecated: true`** plus `deprecationWarning`, so `kubectl` prints the warning at the moment someone uses it.
- **`status.storedVersions` is a migration obligation, not a report.** Objects stay persisted at the version they were last written at. To migrate, first add the new version as served **and set `storage: true` on it** (the old stays served with conversion), then run `StorageVersionMigration` (GA and enabled by default since Kubernetes 1.37) or a rewrite job, confirm `storedVersions` lists only the intended version, and only then drop the old version. CRD validation **rejects** dropping a version while it remains in `storedVersions`.

### Conversion

`spec.conversion.strategy` is `None` (schemas must then be identical across served versions) or `Webhook`.

- **Hub and spoke.** One version is the hub and stores everything; each other version converts to it and back. The hub must be lossless: every field in the old version has a home in the hub, even if the newer version never reads it.
- **Conversion must return complete, defaulted target objects; no defaulting runs after conversion.** Kubernetes defaults the request object in its request version **before** conversion to the hub/storage type, and applies storage-version defaults when reading from etcd. A conversion webhook must include any defaults the target API version requires rather than relying on a later defaulting pass, and round-trip tests must cover defaulted fields.
- **Round-trip test.** old → hub → old must be deep-equal for every field the old version can express. This is the only test that catches a dropped annotation or an off-by-one in a renamed field.
- **The webhook is an availability dependency.** While it is down, reads of every non-hub version fail. That is the reason to retire old versions rather than serve them forever, and the reason `failurePolicy` is a decision you write down, not a default.

## Structural schema

A schema is structural when the API server can prune it: every node declares a type, and no node both validates and accepts arbitrary content. Consequences you meet immediately:

- Inside a subtree marked `x-kubernetes-preserve-unknown-fields: true`, unknown fields are kept and are opaque to pruning, validation, and CEL; **declared properties and `additionalProperties` below it are still pruned and validated**. Marking the root that way opts the root out of strict schema enforcement — don't. Use a narrow typed map instead.
- `additionalProperties` cannot coexist with `properties` (even `additionalProperties: true`), and `additionalProperties: false` is rejected. To accept a map of typed values, use `additionalProperties: {type: string}` with `maxProperties`; to accept a free object, preserve unknown fields deliberately and document why.
- `$ref` is not supported in CRD schemas. `anyOf`/`oneOf`/`allOf`/`not` are allowed only as logical junctors around a node whose type/shape is declared outside them (and they must not set `type`, `default`, `description`, `nullable`, or `additionalProperties`). Union-shaped data usually works better as a struct with an explicit discriminant field plus a CEL rule.
- `x-kubernetes-int-or-string: true` is how a field accepts both a number and a string, typically a quantity or a port name.
- Pruning removes unknown fields before persistence, but under current defaults it is not silent: API server `fieldValidation=Warn` warns, `Strict` returns 400, and `kubectl` defaults to strict validation. Use field validation for typo detection; reserve CEL/webhooks for cross-field or cross-object invariants.

**Nullability.** `+optional` means the field may be absent. A pointer (Go) or `Option` (Rust) is what makes absence representable, and it is what produces `omitempty` in the generated schema. A value type without `omitempty` generates `required` — this is the single most common cause of "existing CRs rejected after a schema edit".

**Defaults.** Defaults belong to `spec` only — a defaulted status field means the controller's own writes get rewritten under it. Defaults apply at admission, and storage-version defaults are also applied when reading objects from etcd (not written back until an update). Changing a default therefore changes how previously stored objects with an absent field read; persisted objects keep their stored value until updated. With `nullable: true`, an explicit `null` is preserved and not defaulted, while an absent field gets the default; a non-nullable `null` is pruned and defaulted. The default must itself validate against the field's schema.

## Subresources

|Subresource |Enables |Effect |
|---|---|---|
|`status` |`/status` writes |separates spec and status writes, so a status update cannot clobber a spec edit; `metadata.generation` bumps only on spec changes |
|`scale` |`/scale` reads and writes |exposes `spec.replicas` / `status.replicas` / `status.selector` so `kubectl scale` and HPAs work |
|none |full-object writes |every status write races spec writes and bumps `generation`; reserved for CRs with no status |

With the `status` subresource enabled, a plain object update **silently drops status changes**. Enable it before the first release; retrofitting it changes which writes succeed and breaks every client that relied on a full-object update.

`generation` semantics follow from that: if status is not a subresource, `generation` increments on every status write, and any condition keyed on it becomes meaningless.

## Server-side field selectors

Kubernetes 1.32 promoted `CustomResourceFieldSelectors` to stable. A CRD version can declare up to 8 `selectableFields`; clients can then use `fieldSelector` on those JSONPaths against the API server:

```yaml
selectableFields:
- jsonPath: .spec.configRef
- jsonPath: .metadata.name   # metadata.name/namespace are always selectable
```

- **This is a server-side API feature**, used by `kubectl --field-selector`, `client.MatchingFields` on a direct/APIReader list, or a cache `ByObject.Field` watch selector.
- **It does not populate a controller-runtime cache index.** Cache-backed `r.List(..., client.MatchingFields{...})` still needs a registered `IndexField` for that key; the two mechanisms serve different sides (API server filtering vs in-memory store index). See [performance.md](performance.md).
- Only fields derivable directly from the object can be selectable, and every declared field adds to CRD/API server work; keep the list small.

## Printer columns

Printer columns are `additionalPrinterColumns` entries with `name`, `type` (`string`, `integer`, `number`, `boolean`, `date`), `JSONPath`, and optional `priority` (higher priority is hidden from the default view) and `description`.

- The JSONPath must select a scalar. Filter syntax is supported and is how a condition becomes a column: `.status.conditions[?(@.type=="Ready")].status`.
- Quote the type string with single quotes inside the JSONPath. A double quote inside a JSON string needs escaping and is the usual cause of a CRD that fails to apply with a parse error.
- The most useful set is small: the observed state, the age, and one thing the user would otherwise `kubectl get -o yaml` to see.
- A column over a field that is usually absent prints empty and teaches users to distrust the output. Pair it with a condition or leave it out.

## Lists, maps and merge semantics

The API server merges lists and maps by rules the schema declares; get them wrong and every write looks like a spec change.

| Schema marker | Behaviour | Use for |
|---|---|---|
| `x-kubernetes-list-type: map` + `x-kubernetes-list-map-keys` | merge by key, preserving order of keys | named entries (ports by `name`, env by `name`) |
| `x-kubernetes-list-type: set` | deduplicate by value | unordered unique values |
| `x-kubernetes-list-type: atomic` | replace the whole list | small lists where partial merge is meaningless |
| `x-kubernetes-map-type: granular` | merge map entries individually | `nodeSelector`, labels-like maps |

In Go these come from `+listType=map` and `+listMapKey=name` markers; without them a list defaults to atomic, so adding one item rewrites the whole list and conflicts with any other writer. With the status subresource, the same applies to status lists.

## CEL validation

`x-kubernetes-validations` is a list of `{rule, message, messageExpression, reason, fieldPath}` evaluated by the API server after defaulting and schema validation. It is generally available from 1.29 and is the right place for cross-field invariants that a structural schema cannot express.

Use CEL for:

- **Cross-field requirements** — `self.minReplicas <= self.replicas`, or "exactly one of `image` and `imageRef`".
- **Transition rules** — a field that may change only in a legal direction; `oldSelf` is available, and it is only available in transition rules.
- **Immutability** — a rule of `self == oldSelf` on the field you are freezing. This is stronger than a webhook because nothing can bypass it.

Do not use CEL for anything that needs another object, a network call, or the cluster state. Those are webhook or reconcile concerns, and a rule that pretends otherwise either cannot be written or lies.

**CEL is billed.** Each rule has an estimated cost the API server checks against a per-object budget; a rule over a large list costs per element, and a rule that iterates a list inside a list can push a legitimate CR over the limit. Keep rules to a bounded number of fields, cap list lengths in the schema (`maxItems`), and confirm with a CR at the maximum allowed size — a rule that only ever ran on the sample will reject the largest real object.

When the rule must hold for resources you did not write, prefer `ValidatingAdmissionPolicy` over shipping a webhook: it is enforced by the API server, needs no TLS certificate, and has no availability window.

Operational rules:

- **Rules that read `oldSelf` are transition rules and are skipped on create.** Without `optionalOldSelf`, `!has(oldSelf.field) || ...` remains valid for a field absent from the old object. With `optionalOldSelf: true` (Kubernetes 1.33+ / stable ratcheting), `oldSelf` becomes a CEL `Optional` and the rule runs on create too; use `oldSelf.hasValue() && oldSelf.value().field == ...` and do not mix the old form.
- **Cost.** The API server estimates a cost per rule before admission and rejects a CRD whose estimate exceeds the budget. The usual offender is a rule ranging over a map or array whose size the schema does not bound: add `maxItems` / `maxProperties` so the estimate is finite, and prefer a rule over a scalar over a rule over a collection.
- **Ratcheting.** Validation ratcheting (stable since Kubernetes 1.33) automatically grandfathers existing values when an unchanged validation rule is tightened; rules using `oldSelf` are never ratcheted. Use `optionalOldSelf` with `oldSelf.hasValue()`/`oldSelf.value()` for custom grandfathering; keep `!has(oldSelf.field)` only in non-optional transition rules.
- **`message` is user-facing.** It appears in `kubectl apply` output; name the field and the violated constraint, and put the values in via `messageExpression` when they help.

## Status conditions

Conditions are the API for "what is the controller thinking". Use the standard shape — `type`, `status`, `observedGeneration`, `lastTransitionTime`, `reason`, `message` — rather than inventing a `status.phase` string, because every tool (Argo, Flux, `kubectl wait`, the dashboard an operator team inherits) already reads it.

|Rule |Why |
|---|---|
|Positive polarity: `Ready=True` |a consumer checks one boolean; `NotReady=False` inverts the reading of every alert |
|`lastTransitionTime` changes only when `status` changes |a churning timestamp hides the moment something actually broke |
|`reason` is CamelCase and stable; `message` is prose |alerts and docs key off `reason`, humans read `message` |
|One condition per concern, `Ready` set last |`Ready` is the conjunction; computing it before the parts settle produces a lie for one reconcile |
|`observedGeneration` = the generation the controller acted on |a consumer can distinguish "not reconciled yet" from "reconciled and broken" |
|Do not remove a condition to mean "not applicable" |absent and `Unknown` say different things to a consumer |

Server-side helpers: Go's `meta.SetStatusCondition` maintains `lastTransitionTime` only on status transitions. kube-rs has no built-in status-condition helper (see [rust-kube-rs.md](rust-kube-rs.md)); store `Vec<Condition>` and maintain `last_transition_time` yourself.

**When to use `observedGeneration`:** always, on every condition. It costs one assignment and it is the difference between a user waiting for a rollout and a user filing a bug about a controller that already ran. It must come from the object the controller read, and it must only be recorded after the work for that generation is done — recording it optimistically makes the field worse than absent.

## Review questions

- Is every field in `spec` or `status`, and is anything in `spec` controlled by the controller? That is a fight with the user.
- Does adding this field break a stored object?
- Is this invariant expressible as CEL? If yes, it belongs there, not in a webhook.
- Does the CRD have `status` before the first release?
- Is the hub lossless, and is there a round-trip test?
- Does `kubectl get <kind>` answer the question the user actually has?
- Which fields do clients need to filter on? Declare the few `selectableFields`; do not expect cache `MatchingFields` to use them without an `IndexField`.
