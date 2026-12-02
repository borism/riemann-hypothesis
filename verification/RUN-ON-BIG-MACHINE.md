# Steps 3 and 4 on one rented large machine

Tracked in [issue #17](https://github.com/borism/riemann-hypothesis/issues/17). The script is
[`scripts/run-steps34-on-big-machine.sh`](../scripts/run-steps34-on-big-machine.sh). It calls the stages of
[`scripts/run-verification.sh`](../scripts/run-verification.sh) and adds the machine check, the restore of the
built tree and the results upload.

**Scope.** Everything here concerns only the old source commit `f1f6d654` (built as `f073285e`), Lean 4.33.1 for
build and export, Lean 4.36.0 for judging, Mathlib `0df444a3`. A result says nothing about the current upstream
source. Nothing is verified unless a complete run ends with a Comparator exit code of 0; read
[`NOTES.md#limits`](NOTES.md#limits) before quoting a pass. The script refuses a checkout whose source differs
from `f1f6d654` (git object ids of `src/`, `lakefile.toml`, `lake-manifest.json`, `lean-toolchain`,
`comparator.json`, `export-targets.txt` are pinned in it).

## The machine

One Linux machine (Debian or Ubuntu with `apt-get`), run as root or with passwordless `sudo`:

| Need | Value | Source |
|---|---|---|
| RAM | 165 GB or more (256 GB suggested) | step 3 peaks at 163 GB (`NOTES.md`); kernels 82.6 to 98.8 GiB (Sutherland) |
| Disk | 300 GB or more free, fast | tree 101 GB, export 61.6 GB, downloads, toolchains |
| Cores | 8 to 16 | the long stages are single-threaded |
| Kernel | user namespaces for `bwrap`; `vm.max_map_count` 1,048,576 | 65,530 crashed the build on the VM; the script raises it (root) |
| Network | `github.com`, `huggingface.co`, `cache.mathlib.org` over HTTPS | |

The tree must be at `/home/user/rh-verify/build` (oleans record absolute paths), so the work directory is fixed
at `/home/user/rh-verify`; put the big disk there (mount it, or symlink the directory) before starting. Prices and
the choice of provider are the owner's decision (see the issue); expect about 30 hours and the figures there.

## Run it

```bash
git clone https://github.com/borism/riemann-hypothesis.git /home/user/riemann-hypothesis
cd /home/user/riemann-hypothesis && git checkout rh/steps34-big-machine      # or the merged branch
scripts/run-steps34-on-big-machine.sh --dry-run          # machine check, plan, self-tests; changes nothing
export HF_TOKEN=...                                      # optional: write token for the results folder
nohup scripts/run-steps34-on-big-machine.sh > /home/user/steps34.out 2>&1 &     # or inside tmux
scripts/run-steps34-on-big-machine.sh status             # at any time
```

If it is interrupted (or the machine reboots), run the same command again: finished phases are skipped, the
restore continues after the last verified batch, step 3 starts again from the beginning (about 1 h 20 min), and
step 4 starts again (a Comparator run has no partial state). Without `HF_TOKEN` nothing leaves the machine:
copy `/home/user/rh-verify/steps34-results/<run id>/` away before releasing it. Optional
`RH_ON_FINISH_CMD="shutdown -h +5"` runs after the final upload, so a finished or failed run does not keep billing.

## Phases

| Phase | What it does |
|---|---|
| machine | refuses below the RAM and disk needs, no bubblewrap namespaces, or a different source; raises `vm.max_map_count`; installs missing packages. Re-checked on every start |
| tools | `run-verification.sh tools`: Lean 4.33.1 and 4.36.0 with the sha256 pins in `scripts/toolchain-sha256.txt`, lean4export `v4.33.0` |
| step1 | `run-verification.sh step1`: exports the challenge (about 3 minutes); stops if its sha256 differs from the README's |
| restore | clones this commit to `/home/user/rh-verify/build`, `lake exe mathlib/cache get` (official Mathlib cache only), then the built modules. First the 38 Hugging Face shards (index `INDEX.tsv` on branch `run/step2-2026-11-22`), then the pool batches wave by wave, oldest first (`pilot2`, `w1` to `w52`), taken from `pool/<wave>/` of the dataset when present and otherwise from the GitHub prerelease `pool-<wave>`. The trusted hashes are read from git (`INDEX.tsv`, `verdicts/<wave>.tsv` on branch `pool/verdicts`); a download whose sha256 differs is discarded and the next source tried. Each batch is unpacked to a staging directory, every file is checked against its manifest, and a file already in the tree must be byte-identical (a different one aborts the restore). Only `accepted` verdict rows are used |
| replay | `lake build --no-build Main` in a no-network sandbox: if Lake wants to rebuild, the run stops (a rebuild takes hours; `RH_ALLOW_REBUILD=1` overrides), then `run-verification.sh step2` records the driver's step 2 as done |
| step3 | `run-verification.sh step3`; the sha256 and size of `solution.export` are recorded and compared with the value reported by others (a difference is recorded, not a failure by itself) |
| step4 | `RH_MIMALLOC_GENERIC_COLLECT=1000000 run-verification.sh step4` (`lake comparator`). The driver clears the environment, so it now passes this variable through; the script samples whether the kernel processes actually carry it (`logs/mimalloc-probe.tsv`) |

## Results and how to read them

`/home/user/rh-verify/steps34-results/<run id>/`, and with `HF_TOKEN` also `steps34/<run id>/` in the dataset
`bmaryshev/riemann-hypothesis-build-checkpoints` (public), updated at each phase change and every
`RH_UPLOAD_EVERY_MIN` minutes (default 60); the first upload must work or the run does not start. Files:
`OUTCOME.txt` (first line `OUTCOME=...`), `STATUS.md`, `phases.tsv` (exit code and times per phase),
`comparator.exit`, `step3.exit`, `challenge.export.sha256`, `solution.export.sha256`, `export-sizes.txt`,
`restore-ledger.tsv` (per batch: source, files, new, identical, hashes), `trust-anchors.txt` (commits and
sha256 of the INDEX and verdict files used), `machine.txt`, `toolchains.txt`, `logs/*.tail` (tails, hostnames
removed). The 61.6 GB export itself is not uploaded.

| `OUTCOME=` | Meaning |
|---|---|
| `COMPARATOR_EXIT_0_COMPLETE_RUN` | `lake comparator` exited 0 after steps 1 to 4 all completed here. The only outcome the script calls a pass, and only for the scope above |
| `COMPARATOR_EXIT_NONZERO` | Comparator ran and did not accept (script exit 3). Not a pass |
| `NOT_DONE` | anything else: a refusal, a stopped or failed phase, an interruption. No verdict exists |

Script exit status: 0 only for the first outcome; 3, 70, 75 as above; 4 from `--dry-run` when the machine would be
refused.

## What was tested before this was merged, and what was not

Tested on the 4-core, 15 GB VM (see the pull request for the exact commands): `bash -n`; `--dry-run` (machine
check refuses on RAM as it should, source pin, metadata read from git, which waves are mirrored); self-tests of the
hash and restore logic on synthetic batches (corrupted first source falls back, tampered or wrong hash refused,
identical files skipped, a different existing file refused, manifest mismatch, `..` path and symlink refused),
of the upload request body (offline) and of the pass/fail decision on fake state; a real restore of one small
shard (0038) and three small pool batches from Hugging Face and from the GitHub prerelease fallback, including a
rerun and a refused conflicting file.

Not tested: the machine phase's installs and `sysctl`, `tools`, `step1`, the clone and Mathlib cache download,
the full restore (all 38 shards and 619 batches), the replay check on the full tree, steps 3 and 4, the
step 4 environment pass-through into Comparator's own sandbox, and any real upload to Hugging Face. The first full
run is therefore also the first test of those parts.
