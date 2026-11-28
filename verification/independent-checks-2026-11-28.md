# Other people's checks of the claimed proof, and upstream status (read 2026-11-28)

This is a record of what other parties publish about the claimed Lean proof of the Riemann
Hypothesis (RH) and of GRH for Dirichlet L-functions, and of the state of upstream, read on
2026-11-28 between about 17:00Z and 19:30Z. **Nothing here is a result of this fork's own run.**
This fork's run (step 2 still building, steps 3 and 4 not run) covers only the old source commit
`f1f6d654` (see the [README](../README.md#this-fork-running-the-checks-on-a-small-cloud-machine))
and says nothing about the current upstream source.

Each statement carries one label:

- **read**: taken from the named page or repository when it was fetched on 2026-11-28. I did not
  re-run the check or read the linked logs.
- **measured**: computed here on 2026-11-28 from a shallow clone of the upstream repository.
- **not checked**: listed so that the gap is visible.

The pages below are self-published by the people who ran the checks. Sutherland's and Rubinstein's
pages say their checks were run with Claude Code.

## 1. What was claimed and by whom

- **read**: On 2026-11-20 Levent Alpöge published [a note](https://alpo.ge/remark.pdf) saying he
  believes he has, working with Claude, discovered a proof of RH, extending to GRH. The Lean
  formalization (about 17 million lines) was published in 14 archive parts on his site. The note
  says the informal argument is "incredibly long", is not written up, and that he chose to present
  only the Lean. The note contains no verification claim of its own and quotes no outside checker.
  It lists a dated timeline of the argument from 2026-10-06 to 2026-11-16.
- **read**: On 2026-11-25 Luke Sernau, with colleagues at Anthropic and Claude, released shorter Lean
  proofs of the same five theorems ([`lsernau/grh-lean`](https://github.com/lsernau/grh-lean),
  commit `72fead10`): a "readable" edition (803 files, 299,902 lines of code) and a "compact"
  edition (794 files, 76,149 lines of code). Their theorem statements are identical to the
  original's (per Sutherland and Rubinstein).

## 2. The Lean FRO and Mathlib Initiative statement

**read**: [Lean verification of the Riemann Hypothesis](https://leanprover-community.github.io/blog/posts/riemann-hypothesis/),
"Joint statement by the Lean FRO and the Mathlib Initiative", Lean community blog, dated
2026-11-21 (one day after the release). It says:

- "We have full confidence that Alpöge's proof of the Riemann Hypothesis is correct." It certifies
  "both the statement and the proof".
- Statement: it is Mathlib's `RiemannHypothesis`. A file that imports only Mathlib was compared
  against the theorem proved by the library with two tools, `comparator` and `con-leche --compare`.
  Both confirm that the theorem is exactly Mathlib's statement.
- Compilation: "dozens of people" reported a correct compilation and reproduced the same raw proof
  export file.
- Validity: the exported proof was checked by Lean's official kernel, `con-leche`, `con-ron` and
  several independent checkers. `con-leche` and `con-ron` come with a formal proof, relative to set
  theory, that they cannot accept a false proof. The checks ran on an inert export, out of reach of
  malicious code in the proof sources.
- It refers to Sutherland's page for an extensive overview.

**not checked**: who the "dozens of people" are, and the logs behind each of those reports.

## 3. Andrew Sutherland's checks (MIT)

**read**: [RH Lean proof: verification files](https://math.mit.edu/~drew/grh/) (original proof) and
[Shorter Lean proof: verification files](https://math.mit.edu/~drew/shortgrh/), both "last updated
2026-11-27 17:27 UTC, all checks have finished".

### 3.1 Original 17-million-line proof

| Check | Reported result | Finished (UTC) | Duration |
|---|---|---|---|
| Full compile, Lean 4.33.1 / Mathlib | all 175,187 modules, no errors | 2026-11-20 16:43 | |
| `#print axioms` on the five theorems | `propext`, `Classical.choice`, `Quot.sound` only | | |
| `leanchecker` replay of every module | 175,187 of 175,187 accepted | about 2026-11-20 18:17 | |
| `nanoda` on the full export | accepts, exit 0 | 2026-11-20 19:05 | 27 min 42 s on 80 threads |
| `con-leche` on the full export | 1,468,418 declarations accepted | 2026-11-20 21:19 | 3 min 15 s on 64 threads |
| `con-leche --compare` (statement matching) | all five theorems accepted | 2026-11-20 21:19 | |
| `lean4lean`, module by module | 175,187 of 175,187 (5 needed a raised step limit) | about 2026-11-20 21:55 | |
| `con-ron --compare` | all five theorems accepted | 2026-11-21 23:02 | 7 min 6 s on 64 threads |
| Independent sandboxed `lake build Main`, separate machine | exit 0, no errors | 2026-11-21 18:07 | |
| Export made in that sandbox vs the published export | identical, 61,570,595,788 bytes | 2026-11-21 19:32 | |
| Compiled files of that sandboxed build vs his manifest | 175,186 of 175,187 identical; one module compiles non-deterministically | | |
| Lean default kernel on the full export (Lean 4.36.0, one thread) | accepts | 2026-11-22 18:44 | 48 h 3 min, peak 82.6 GiB |
| Same, with `MIMALLOC_GENERIC_COLLECT=1000000` | accepts | 2026-11-23 03:37 | 9 h 8 min, peak 82.6 GiB |
| Lean paranoid kernel, same allocator setting | accepts | 2026-11-23 04:29 | 10 h 0 min, peak 98.8 GiB |
| Lean paranoid kernel, default settings | accepts | 2026-11-23 19:01 | 72 h 20 min, peak 98.8 GiB |
| `comparator` v4.33.0, unmodified, end to end | "Your solution is okay!", exit 0 | 2026-11-23 09:10 | 64 h 8 min |
| `lake comparator` (Lean 4.36.0) from exports, canonical challenge export | "Your solution is okay!", exit 0 | 2026-11-25 21:49 | 122 h 45 min (started 2026-11-20 19:03) |

Notes the page itself gives, repeated here because they change what a row means:

- The v4.33.0 comparator run was made on the files from the original build; its `lake build` step
  was satisfied by a stub, and the Challenge module it compared against was his own compile of the
  repository's `Challenge.lean`.
- `con-leche` and `con-ron` as bundled with Lean 4.36.0 declined with exit 2 (not a rejection):
  they do not support one reflexive inductive type in the proof. Builds from their `master` do.
- The bundled `lean4lean` of 4.36.0 cannot read a 4.33 core library, so it was built with 4.33.1.

### 3.2 Shortened proof (both editions, Lean 4.35.0)

**read**: sandboxed `lake build` of each edition passes (about 32 to 34 minutes on one machine);
the five theorems depend only on the three standard axioms; `lake comparator --paranoid` reports
"Your solution is okay!" for both editions, which runs the build in the judge's sandbox, compares
statements, checks axioms and then runs `nanoda`, Lean's paranoid kernel, `lean4lean`, `con-leche`,
`con-ron` and Lean's default kernel. The compact edition passed on two machines. The readable
edition passed on the larger machine only: `lean4lean` needs 332 GB of memory there, more than the
smaller machine has, so that run was stopped without a verdict.

## 4. Michael Rubinstein's page (Waterloo)

**read**: [Alpöge/Claude proof of the Generalized Riemann Hypothesis](https://www.math.uwaterloo.ca/~mrubinst/alpoge_claude_grh/)
links to two expository papers (an outline of the shortened proof, 45 pages, and a 265-page guide
to the original for the zeta function, both described as works in progress that do not prove the
key inequality in classical terms) and to two check pages. Result for the original, dated
2026-11-21: all 175,187 modules compile, the five theorems depend only on the three standard
axioms, a replay of every module through Lean's kernel accepted all 175,187, and `nanoda` checked
1,484,729 declarations with no errors. Result for the compact edition, dated 2026-11-26: all 794
modules compile and `lake comparator --paranoid` was accepted by all six kernels. His cluster does
not allow Comparator's sandbox, so that run was made without it; he states that Sutherland's
sandboxed runs reached the same verdict.

The page also lists
[Elliot Arledge's verification receipts](https://github.com/Infatoshi/rh-verification-receipts) and
[Bartosz Naskręcki's status dashboard](https://github.com/nasqret/riemann-rev). **not checked**:
both of those.

## 5. Timing: what existed within 24 hours of the announcement

The joint statement is dated one day after the release, while the full `lake comparator` runs took
64 to 123 hours. Both are true; they are not the same check. **read**, from the table above:

- Within the first day, finished: the compile, the axiom audit, the kernel replay, `nanoda`,
  `con-leche` and `con-leche --compare`, `lean4lean`, and (23:02Z on 2026-11-21) `con-ron --compare`.
- Not finished until later: the end-to-end Comparator run (2026-11-23, 64 h) and the `lake
  comparator` run on 4.36.0 (2026-11-25, 122 h 45 min; most of the time is single-threaded kernel
  checking).
- The statement says the statement-matching used "comparator and con-leche --compare". I could not
  tell from the page who ran the Comparator statement comparison on 2026-11-21. Comparator's
  statement comparison and axiom check are fast; the long stages are the kernels.

So the 2026-11-21 certification rests on the fast checks of the same export that Comparator later
checked end to end. A news report that reads like a finished end-to-end Comparator run on
2026-11-21 would be a misreading.

## 6. Upstream repository (measured, shallow clone, 2026-11-28)

[`leanprover-community/riemann-hypothesis`](https://github.com/leanprover-community/riemann-hypothesis)
at `f98860c0`:

- Its README describes "a community-led effort to clean up and maintain a Lean formalization".
  On 2026-11-25 it moved to a condensed version, the readable edition of `lsernau/grh-lean`
  (commit `72fead10`), on Lean 4.37.0-rc1. The earlier community cleanup is kept on an `alpoge`
  branch and the first public release (retrieved 2026-11-20) on an `original` branch.
- Commits per day on `main` (measured in the clone): 235 on 2026-11-25, 3,197 on 2026-11-26,
  196 on 2026-11-27 and 136 on 2026-11-28 up to 19:00Z. Most are batched merges of community pull
  requests ("RH batcher"); the merges of batches are by Kim Morrison and Jack McCarthy.
- Its README states that Comparator checks that `Main.lean` proves exactly the five statements,
  uses only the three standard axioms, and that Lean's kernel and `nanoda` accept the proof. It also
  says the maintainers are **not** looking for "claims about your own machine's builds / comparator
  run".

## 7. What this does and does not change for this fork

- **Not new evidence about the proof.** The original source has been checked end to end by others,
  as reported above. A pass in this fork would be our own reproducible check of the old source,
  not independent news about upstream. Results from this fork should not be offered to upstream.
- **Sizing for step 4.** The notes' "about 150 GB of memory and roughly 4 hours each" for the
  kernels is their own estimate ("scaled from the smoke test and uncertain by a factor of 2 to 3",
  `NOTES.md`). The only full-size figures read are Sutherland's: kernel peak memory 82.6 GiB
  (default) and 98.8 GiB (paranoid), 9 to 72 hours on one thread depending on settings, and 122 h
  45 min for the whole `lake comparator` run. These are for the kernel checks only; they do not
  include the build or the export step. `lean4lean` for the readable edition needs 332 GB, but this
  fork does not run that edition.
- **Step 3 sizing stands.** `NOTES.md` measures the export at 163 GB peak memory and 1 h 20 min on
  one thread, with a 61.6 GB export. Sutherland's export is 61,570,595,788 bytes; the checksum on his
  page is shown only as `5ea74b91…244e`, which matches the first and last digits of the checksum
  recorded in `NOTES.md`.
- **Same parameters.** Sutherland's original-proof runs use Lean 4.33.1 for the build and 4.36.0
  for judging, which is also this fork's plan. His Mathlib and export checksums can be compared
  with ours if steps 2 and 3 ever finish.

## 8. Not checked

- The logs and scripts that Sutherland, Rubinstein and Arledge link.
- The Lean community Zulip discussion, Hacker News, and any commentary by named mathematicians.
- Whether the informal mathematics is correct. As of the pages above, no human-readable proof is
  published; Rubinstein's guides reduce the key inequality to unproved hypotheses and rest on the
  formal proof.
- Several search results claimed further certifications, a second-kernel replay by a registry
  called "Palomar", and numbers for a different result (a bound on the share of zeta zeros on the
  critical line). I found no primary source for them and left them out.
