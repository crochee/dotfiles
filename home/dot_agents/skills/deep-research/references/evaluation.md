**Load this reference when:** auditing a completed run, reading the lint output, or changing the
activation thresholds. This file carries the rubric.

# Evaluation

One question: did the run produce a report that holds up? The rubric below is the checklist for
answering it. The script's own rules are checked separately by `tests/run.py`.

## Run-quality rubric

### Coverage

- [ ] The question, scope, exclusions, freshness requirement, risk level, and deliverable are explicit.
- [ ] The effort tier matches the risk of the question.
- [ ] The aspect map covered definitions, primary evidence, implementation or empirical evidence,
      limitations, and counterevidence.
- [ ] The source classes were diverse enough for the task.
- [ ] The run did not overfit to one phrasing, one domain, or one vendor.
- [ ] Local files, if present, carry exact locators and are not treated as truth.

### Accuracy

- [ ] Every high-impact claim has an evidence id.
- [ ] Every locator is specific enough for someone else to re-check.
- [ ] Current or version-sensitive claims carry a date, a version, or a freshness status.
- [ ] Primary sources carry the factual claims.
- [ ] A secondary source never quietly overrides a primary one.
- [ ] Conflicting evidence is represented on both sides.

### Source quality

- [ ] Every evidence row has `source_type`, `quality_score`, `stance`, and `claim`.
- [ ] Every high-impact row has `claim_id`, `source_family`, `independence_status`, and
      `freshness_status`.
- [ ] At least one primary source supports the central claim.
- [ ] The independence of the central claim's sources was assessed, not assumed.
- [ ] The bias that mattered is named.
- [ ] Popularity metrics are not treated as proof.

### Verification

- [ ] At least one adversarial route was searched for a nontrivial topic.
- [ ] The false-premise check was run.
- [ ] The limitations, failures, deprecations, and security issues that bore on the question were
      checked.
- [ ] The weak, single-source, stale, contested, and unknown claims carry labels.

### Synthesis

- [ ] The report opens with the answer, not with the process.
- [ ] The structure matches the deliverable the user asked for.
- [ ] The tables compare things rather than repeat them.
- [ ] The method appendix is short and useful.
- [ ] The next steps, if any, are concrete.
- [ ] The evidence ids sit on the high-impact claims, not only in a table at the end.

## Reading the lint output

`lint` prints a JSON object with two lists. **Errors** mean the run is structurally broken and the
report cannot be trusted. **Warnings** mean a research risk is present; they are the things to fix
or to disclose.

| Warning | What it means | What to do |
|---|---|---|
| only N independent support source families | the supporting evidence may be one organisation restated | find a second family, or label the claim `single-source` |
| only N source classes recorded | the search was narrow for the effort tier | broaden the routes, or explain in the method appendix why a class is irrelevant |
| no primary or near-primary evidence recorded | every row is a container, not an artefact | open the paper, the source file, the release note, the standard |
| no contradictory/unclear evidence recorded | the adversarial route found nothing, or was not run | run the adversarial search; if the topic is not debatable, say so |
| claim C00N has no contradictory or unclear evidence row | that claim was never tested against a counterexample | test it, or label the row `not-applicable` with a reason |
| is high-impact but missing quote_or_locator | the claim cannot be re-checked | open the source and find the locator |
| is high-impact but missing source_family | the independence of the claim is unknown | record the family |
| is high-impact but missing date_or_version | the claim may have gone stale | record the date or the version |
| is high-impact but has unresolved freshness_status | the freshness was never assessed | set the status, or label it `unknown` and say so |
| is a supporting row with quality>=3 but missing source_family | the row counts towards a claim but names no family | record the family |
| hop count N exceeds target T | the run went past its plan | explain in the method appendix why the extra hops mattered |
| final_report.md does not cite evidence ids like [E0001] | the tables carry the ids but the prose does not | cite the high-impact claims inline |
| may contain a secret/token | a row was hand-edited to include something that looks like a credential | replace the value with `[REDACTED]` |

A run is finished when `lint` exits 0, or when every remaining warning is stated in the report's
limitations.
