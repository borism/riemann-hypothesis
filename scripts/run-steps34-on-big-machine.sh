#!/usr/bin/env bash
# Run steps 3 and 4 of the README's "Checking it" on ONE rented large Linux machine (issue #17).
#
#   scripts/run-steps34-on-big-machine.sh --dry-run     check the machine, print the plan, test the hash logic
#   scripts/run-steps34-on-big-machine.sh               the whole run (resumable: run it again after an interruption)
#   scripts/run-steps34-on-big-machine.sh status        phases, outcome and where the results are
#   scripts/run-steps34-on-big-machine.sh --help
#
# Read verification/RUN-ON-BIG-MACHINE.md first. What this script covers, and only this:
# source commit f1f6d654 (built as f073285e), Lean 4.33.1 for build and export, Lean 4.36.0 for judging,
# Mathlib 0df444a3. It says nothing about the current upstream source. Nothing is verified unless a
# complete run ends with a Comparator exit code of 0 (see verification/NOTES.md#limits).
#
# Phases, in order; each leaves a marker under $RH_WORK/state/steps34 and is skipped on a rerun:
#   machine  RAM, disk, bubblewrap, vm.max_map_count, tools, network; refuses below the needs
#   tools    scripts/run-verification.sh tools   (Lean 4.33.1 and 4.36.0 with pinned sha256, lean4export)
#   step1    scripts/run-verification.sh step1   (export the challenge, compare with the README's sha256)
#   restore  clone of this commit at /home/user/rh-verify/build, Mathlib from the official cache, then the
#            built modules: Hugging Face shards, then pool batches in wave order; every sha256 is checked
#   replay   `lake build --no-build Main` (must replay, not rebuild), then scripts/run-verification.sh step2
#   step3    scripts/run-verification.sh step3   (export the solution; about 163 GB RAM, 1 h 20 min)
#   step4    scripts/run-verification.sh step4   (lake comparator, MIMALLOC_GENERIC_COLLECT=1000000; 9 to 72 h)
#
# Results: logs, exit codes, export checksums and a status file are collected in
# $RH_WORK/steps34-results/<run id>/ and, only if HF_TOKEN is set in the environment, pushed to
# steps34/<run id>/ of the Hugging Face dataset over HTTPS (at each phase change and every
# RH_UPLOAD_EVERY_MIN minutes). The token is read from the environment only and is never written anywhere.
#
# Exit status: 0 only if a complete run ended with Comparator exit code 0; 3 Comparator ran and did not
# exit 0; 4 (--dry-run only) the machine would be refused; 75 refused or stopped by a resource limit;
# 70 a phase failed; 2 usage. Everything but 0 means: NOT done, no verdict.

set -euo pipefail

# ---------------------------------------------------------------- configuration
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DRIVER="$REPO/scripts/run-verification.sh"
STD_WORK=/home/user/rh-verify                      # oleans record absolute paths: the tree must live here
WORK="${RH_WORK:-$STD_WORK}"
LEAN_BUILD_VER="${RH_LEAN_BUILD_VER:-4.33.1}"
HF_REPO="${RH_HF_REPO:-bmaryshev/riemann-hypothesis-build-checkpoints}"
HF_BASE="https://huggingface.co/datasets/$HF_REPO/resolve/main"
GH_REPO_URL="${RH_POOL_REPO:-https://github.com/borism/riemann-hypothesis}"
INDEX_BRANCH="${RH_INDEX_BRANCH:-run/step2-2026-11-22}"   # holds verification/checkpoints/step2/INDEX.tsv
INDEX_PATH="verification/checkpoints/step2/INDEX.tsv"
VERDICT_BRANCH="${RH_VERDICT_BRANCH:-pool/verdicts}"      # holds verdicts/<wave>.tsv, the trust anchor of the pool
EXPECT_SHARDS="${RH_EXPECT_SHARDS:-38}"
EXPECT_WAVES="${RH_EXPECT_WAVES:-53}"
EXPECT_OLEANS=164463                               # .olean count of the tree when step 2 finished on the VM
MIMALLOC_VALUE="${RH_MIMALLOC_GENERIC_COLLECT:-1000000}"
REPORTED_SOLUTION_SHA="5ea74b912147c5c93cc2b6d70cc727cf908df2f62ac6a20480a3fa02f6be244e"  # NOTES.md, reported by others
UPLOAD_EVERY_MIN="${RH_UPLOAD_EVERY_MIN:-60}"
ON_FINISH_CMD="${RH_ON_FINISH_CMD:-}"              # optional, e.g. "shutdown -h +5": run after the final upload

# Needs, from issue #17 (measured on the VM for step 3 and the disk; Sutherland's runs for step 4).
NEED_RAM_GB=165     # step 3 peaks at 163 GB; the driver's step 3 gate is 165
NEED_DISK_GB=300    # tree 101 GB, exports, restore downloads, toolchains
WARN_CORES=8
MAP_COUNT=1048576   # vm.max_map_count: lean maps every .olean; 65530 killed the build on the VM

# Pinned identity of the source this script is allowed to check (git object ids at commit f1f6d654).
# A checkout whose source differs is refused: the restored tree would not replay and a result would
# be about a different source.
PIN_PATHS=(src lakefile.toml lake-manifest.json lean-toolchain comparator.json export-targets.txt)
PIN_IDS=(c41b34f3b5adfd4120d58bf77d87e13a785778ec 975bd703cae6b766d2aba2b89738a644be30efcc
         b4d1ec31575a26b2159ec3a262b482bc051f3f6f a8afa7d1b02d96f0671eba854a8dc4b416beb473
         e989bcf90ff0c487a7146319a026e661a5bad47c e2d4c02bac8a1411eae85af0376c1aad3b6b5294)

DRY_RUN=0; UPLOAD=0; NO_UPLOAD=0; CMD=""
usage() { sed -n 2,31p "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

# ---------------------------------------------------------------------- helpers
ts()  { date -u +%Y-%m-%dT%H:%M:%SZ; }
log() {
  if [ "$DRY_RUN" = 1 ] || [ ! -d "$LOGS" ]; then printf '[%s] %s\n' "$(ts)" "$*" >&2
  else printf '[%s] %s\n' "$(ts)" "$*" | tee -a "$S34LOG" >&2; fi
}
REASON=""; CUR_PHASE=""; PHASE_OPEN=""; PHASE_T0=""
die() { REASON="$1"; log "ERROR: $1"; exit "${2:-70}"; }
sha() { sha256sum "$1" | cut -d' ' -f1; }
mem_total_gb() { awk '/MemTotal/ {printf "%d", $2/1048576}' /proc/meminfo; }
free_gb() { local d="$WORK"; while [ ! -d "$d" ]; do d="$(dirname "$d")"; done; df -BG --output=avail "$d" | tail -1 | tr -dc 0-9; }
SUDO=""; [ "$(id -u)" = 0 ] || SUDO="sudo"

derive_paths() {
  BUILD="$WORK/build"; DEST="$BUILD/.lake/build"
  STATE="$WORK/state"; LOGS="$WORK/logs"; RES="$WORK/results"
  S34="$STATE/steps34"; DL="$WORK/dl-s34"; STAGE="$WORK/stage-s34"
  TC_BUILD="$WORK/toolchains/v$LEAN_BUILD_VER"
  S34LOG="$LOGS/steps34.log"
}

# --------------------------------------------------------------- phase bookkeeping
phase_done() { [ -f "$S34/$1.done" ]; }
run_phase() {   # run_phase NAME CMD... : skipped when done; records start, end and exit code in phases.tsv
  local name="$1" rc=0; shift
  if phase_done "$name"; then log "phase $name: already done, skipping"; return 0; fi
  CUR_PHASE="$name"; PHASE_OPEN="$name"; PHASE_T0="$(ts)"
  log "phase $name: start"; publish "start of $name"
  "$@" || rc=$?
  printf '%s\t%s\t%s\t%s\n' "$name" "$rc" "$PHASE_T0" "$(ts)" >> "$S34/phases.tsv"; PHASE_OPEN=""
  if [ "$rc" = 0 ]; then ts > "$S34/$name.done"; log "phase $name: done"; publish "end of $name"
  else log "phase $name: NOT DONE (exit $rc)"; fi
  return "$rc"
}

# ---------------------------------------------------------------- machine checks
MACH_FAIL=0
mchk() {   # mchk ok|FAIL|warn LABEL DETAIL
  printf '  %-5s %-26s %s\n' "$1" "$2" "$3"; [ "$1" != FAIL ] || MACH_FAIL=$((MACH_FAIL+1))
}
check_machine() {   # prints a table; MACH_FAIL counts refusals. With APPLY=1 it may install packages and set sysctl.
  local apply="${1:-0}" ram free cores cur p missing=() url
  MACH_FAIL=0
  ram=$(mem_total_gb); free=$(free_gb); cores=$(nproc)
  echo "Machine check (needs from issue #17; work directory $WORK):"
  [ "$ram" -ge "$NEED_RAM_GB" ] && mchk ok "RAM" "${ram} GB (needs ${NEED_RAM_GB}: step 3 peaks at about 163 GB)" || mchk FAIL "RAM" "${ram} GB, needs ${NEED_RAM_GB} (step 3 peaks at about 163 GB)"
  [ "$free" -ge "$NEED_DISK_GB" ] && mchk ok "disk free" "${free} GB (needs ${NEED_DISK_GB})" || mchk FAIL "disk free" "${free} GB, needs ${NEED_DISK_GB}"
  [ "$cores" -ge "$WARN_CORES" ] && mchk ok "cores" "$cores" || mchk warn "cores" "$cores (8 to 16 suggested; the long stages are single-threaded, so this only slows the restore)"
  [ "$(uname -s)" = Linux ] && mchk ok "OS" "Linux $(uname -m)" || mchk FAIL "OS" "$(uname -s) (Linux needed)"
  cur="$(cat /proc/sys/vm/max_map_count 2>/dev/null || echo 0)"
  if [ "$cur" -ge "$MAP_COUNT" ]; then mchk ok "vm.max_map_count" "$cur"
  elif [ "$apply" = 1 ] && $SUDO sysctl -qw "vm.max_map_count=$MAP_COUNT" 2>/dev/null; then mchk ok "vm.max_map_count" "raised from $cur to $MAP_COUNT (runtime only)"
  elif [ "$apply" = 1 ]; then mchk FAIL "vm.max_map_count" "$cur and could not be raised; run: sysctl -w vm.max_map_count=$MAP_COUNT (65530 made the build fail on the VM)"
  else mchk warn "vm.max_map_count" "$cur; the run raises it to $MAP_COUNT (needs root)"; fi
  for p in git curl zstd tar python3 sha256sum bwrap; do command -v "$p" >/dev/null || missing+=("$p"); done
  if [ "${#missing[@]}" = 0 ]; then mchk ok "tools" "git curl zstd tar python3 sha256sum bwrap present"
  elif [ "$apply" = 1 ] && command -v apt-get >/dev/null && install_packages "${missing[@]}"; then mchk ok "tools" "installed: ${missing[*]}"
  else mchk "$([ "$apply" = 1 ] && echo FAIL || echo warn)" "tools" "missing: ${missing[*]} (the run installs them with apt-get as root)"; fi
  if command -v bwrap >/dev/null; then
    if bwrap --unshare-all --die-with-parent --ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/lib /lib --symlink usr/lib64 /lib64 --proc /proc --dev /dev true 2>/dev/null
    then mchk ok "bubblewrap sandbox" "can create the namespaces step 2, 3 and 4 need"
    else mchk FAIL "bubblewrap sandbox" "cannot create namespaces here (container without user namespaces, or AppArmor): steps 2 to 4 need it"; fi
  fi
  for url in https://github.com https://huggingface.co https://cache.mathlib.org; do
    if curl -sS -o /dev/null --head --max-time 20 "$url" 2>/dev/null; then mchk ok "reach $url" "";
    else mchk FAIL "reach $url" "no HTTPS answer"; fi
  done
  [ "$MACH_FAIL" = 0 ]
}
install_packages() {
  log "installing packages: $*"
  local pk=() p
  for p in "$@"; do case "$p" in bwrap) pk+=(bubblewrap) ;; sha256sum|tar) pk+=(coreutils tar) ;; *) pk+=("$p") ;; esac; done
  $SUDO apt-get update -qq && $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${pk[@]}" ca-certificates >/dev/null
}

check_source() {   # the checkout must hold exactly the pinned source; no uncommitted changes to tracked files
  local i got ok=1
  for i in "${!PIN_PATHS[@]}"; do
    got="$(git -C "$REPO" rev-parse "HEAD:${PIN_PATHS[$i]}" 2>/dev/null || echo none)"
    if [ "$got" = "${PIN_IDS[$i]}" ]; then mchk ok "source ${PIN_PATHS[$i]}" "${got:0:12} = f1f6d654"
    else mchk FAIL "source ${PIN_PATHS[$i]}" "${got:0:12}, pinned ${PIN_IDS[$i]:0:12} (a different source than f1f6d654)"; ok=0; fi
  done
  if [ -n "$(git -C "$REPO" status --porcelain --untracked-files=no)" ]; then mchk FAIL "checkout" "uncommitted changes to tracked files (the clone uses commit only, results must name a commit)"; ok=0
  else mchk ok "checkout" "clean, commit $(git -C "$REPO" rev-parse --short=12 HEAD)"; fi
  [ "$ok" = 1 ]
}

# ---------------------------------------------------------------- trusted metadata
# INDEX.tsv (HF shards) and verdicts/<wave>.tsv (pool batches) are read from git: git is the trust anchor,
# the Hugging Face dataset and the release assets are only storage.
git_fetch_file() {   # git_fetch_file BRANCH PATH OUT : fetch one file from a branch tip over HTTPS; sets FETCHED_COMMIT
  local br="$1" path="$2" out="$3" g="$META/git"
  [ -d "$g" ] || { git init -q --bare "$g" && git -C "$g" remote add origin "$GH_REPO_URL.git"; }
  git -C "$g" config remote.origin.promisor true; git -C "$g" config remote.origin.partialclonefilter blob:none
  git -C "$g" fetch -q --depth 1 --filter=blob:none origin "$br" || return 1
  FETCHED_COMMIT="$(git -C "$g" rev-parse FETCH_HEAD)"
  git -C "$g" show "FETCH_HEAD:$path" > "$out" || return 1
}
fetch_meta() {   # fills $META/INDEX.tsv and $META/verdicts/<wave>.tsv; records the commits they came from
  mkdir -p "$META/verdicts"
  git_fetch_file "$INDEX_BRANCH" "$INDEX_PATH" "$META/INDEX.tsv" || { log "cannot read $INDEX_PATH from branch $INDEX_BRANCH"; return 1; }
  INDEX_COMMIT="$FETCHED_COMMIT"
  local g="$META/git" f w
  git -C "$g" fetch -q --depth 1 --filter=blob:none origin "$VERDICT_BRANCH" || { log "cannot fetch branch $VERDICT_BRANCH"; return 1; }
  VERDICT_COMMIT="$(git -C "$g" rev-parse FETCH_HEAD)"
  git -C "$g" ls-tree --name-only FETCH_HEAD verdicts/ | sed 's|^verdicts/||; s|\.tsv$||' | sort -V > "$META/waves.txt"
  for w in $(cat "$META/waves.txt"); do git -C "$g" show "FETCH_HEAD:verdicts/$w.tsv" > "$META/verdicts/$w.tsv" || return 1; done
  {
    echo "index_branch $INDEX_BRANCH commit $INDEX_COMMIT"; echo "verdict_branch $VERDICT_BRANCH commit $VERDICT_COMMIT"
    ( cd "$META" && sha256sum INDEX.tsv verdicts/*.tsv )
  } > "$META/trust-anchors.txt"
  local ns nw; ns=$(tail -n +2 "$META/INDEX.tsv" | wc -l); nw=$(wc -l < "$META/waves.txt")
  log "trusted metadata: $ns shards (INDEX at ${INDEX_COMMIT:0:12}), $nw waves (verdicts at ${VERDICT_COMMIT:0:12})"
  [ "$ns" -ge "$EXPECT_SHARDS" ] || { log "INDEX lists $ns shards, expected at least $EXPECT_SHARDS (RH_EXPECT_SHARDS)"; return 1; }
  [ "$nw" -ge "$EXPECT_WAVES" ] || { log "$nw wave verdicts, expected at least $EXPECT_WAVES (RH_EXPECT_WAVES)"; return 1; }
}

# --------------------------------------------------------------------- restore
# fetch_verified DEST SHA256 URL... : the first URL whose download hashes to SHA256 wins; sets FETCHED_FROM.
fetch_verified() {
  local dest="$1" want="$2" u got ok code try; shift 2
  FETCHED_FROM=""
  if [ -f "$dest" ] && [ "$(sha "$dest")" = "$want" ]; then FETCHED_FROM="(already on disk)"; return 0; fi
  for u in "$@"; do
    rm -f "$dest.part"; ok=0
    for try in 1 2 3 4 5 6; do   # retry transient errors, but go to the next source at once on 401/403/404 (not mirrored yet)
      code="$(curl -fsSL --connect-timeout 30 --max-time 3600 -o "$dest.part" -w '%{http_code}' "$u" 2>/dev/null)" && { ok=1; break; }
      case "$code" in 401|403|404) break ;; esac
      sleep $((try*10))
    done
    if [ "$ok" = 1 ]; then
      got="$(sha "$dest.part")"
      if [ "$got" = "$want" ]; then mv -f "$dest.part" "$dest"; FETCHED_FROM="$u"; return 0; fi
      log "  $u: sha256 $got differs from the trusted $want; trying the next source"
    else log "  $u: download failed; trying the next source"; fi
    rm -f "$dest.part"
  done
  return 1
}

# restore_batch LABEL TAR MAN : TAR and MAN already match their trusted sha256 (fetch_verified). Unpacks into a
# staging directory, checks every file against MAN, requires that files already in the tree are identical
# (an existing file with different bytes aborts the batch), then links the new files into $DEST.
# Sets BATCH_FILES, BATCH_NEW, BATCH_SAME. Every failure returns 1 and leaves the tree as it was or a subset
# of the batch (a rerun skips identical files).
restore_batch() {
  local label="$1" tar="$2" man="$3" u="$STAGE/u" p h size n_old
  BATCH_FILES=0; BATCH_NEW=0; BATCH_SAME=0
  awk -F'\t' 'NF!=3 || $1 !~ /^\.\/(lib\/lean|ir)\/[^\t]+\.(olean|olean\.hash|ilean|ilean\.hash|trace|c|c\.hash)$/ || $1 ~ /(^|\/)\.\.(\/|$)/ || $1 ~ /\/\// || $1 ~ /[[:cntrl:]]/ || $3 !~ /^[0-9a-f]{64}$/ {print "bad line: " $0; bad=1} END {exit bad}' "$man" > "$STAGE.err" 2>&1 \
    || { log "$label: manifest has unexpected entries: $(head -c 300 "$STAGE.err")"; return 1; }
  BATCH_FILES="$(wc -l < "$man")"
  zstd -dc "$tar" 2>/dev/null | tar --quoting-style=literal -tvf - 2>/dev/null | awk '$1 !~ /^-/ {print "non-regular: " $0; bad=1} END {exit bad}' > "$STAGE.err" 2>&1 \
    || { log "$label: the tar holds entries that are not regular files, or is unreadable: $(head -c 300 "$STAGE.err")"; return 1; }
  [ "$(zstd -dc "$tar" | tar --quoting-style=literal -tf - | sed 's|^\./||; s|^|./|' | LC_ALL=C sort | cmp - <(cut -f1 "$man" | LC_ALL=C sort) >/dev/null 2>&1; echo $?)" = 0 ] \
    || { log "$label: the tar's file list differs from its manifest"; return 1; }
  rm -rf "$u"; mkdir -p "$u" "$DEST"
  zstd -dc "$tar" | tar -C "$u" --no-same-owner -xf - || { log "$label: unpacking failed"; rm -rf "$u"; return 1; }
  ( cd "$u" && awk -F'\t' '{print $3 "  " $1}' "$man" | sha256sum -c --quiet - >/dev/null 2>&1 ) \
    || { log "$label: unpacked files differ from the manifest"; rm -rf "$u"; return 1; }
  : > "$STAGE/new"; : > "$STAGE/old"
  while IFS=$'\t' read -r p size h; do
    if [ -e "$DEST/$p" ]; then printf '%s  %s\n' "$h" "$p" >> "$STAGE/old"; else printf '%s\n' "$p" >> "$STAGE/new"; fi
  done < "$man"
  if [ -s "$STAGE/old" ]; then
    ( cd "$DEST" && sha256sum -c --quiet "$STAGE/old" >/dev/null 2>&1 ) \
      || { log "$label: a file already in the tree has different bytes than this batch (earlier files must not be overwritten); refusing"; rm -rf "$u"; return 1; }
  fi
  BATCH_NEW="$(wc -l < "$STAGE/new")"; n_old="$(wc -l < "$STAGE/old")"; BATCH_SAME="$n_old"
  if [ -s "$STAGE/new" ]; then
    ( cd "$u" && xargs -d '\n' -a "$STAGE/new" cp -p -l --parents -t "$DEST" ) || { log "$label: linking into the tree failed"; rm -rf "$u"; return 1; }
  fi
  rm -rf "$u"
  return 0
}

restore_all() {   # shards in INDEX order, then pool batches wave by wave (oldest first)
  local id utc files raw ssha msha bpath dpath wave job tsha m spm sps verdict w n_ok=0 n_files=0 n_new=0 n_same=0 name src
  local led="$S34/restore-ledger.tsv" mk
  mkdir -p "$DL" "$STAGE" "$S34/restore" "$DEST"; [ -f "$led" ] || printf 'label\tsource\tfiles\tnew\talready_identical\ttar_sha256\tmanifest_sha256\n' > "$led"
  while IFS=$'\t' read -r id utc files raw ssha msha bpath dpath; do
    [ "$id" = seq ] && continue
    if [ -n "${RH_RESTORE_SHARDS:-}" ] && [[ " $RH_RESTORE_SHARDS " != *" $id "* ]]; then continue; fi
    [ "$bpath" = "$BUILD" ] || { if [ "${RH_ALLOW_OTHER_WORK:-0}" = 1 ]; then log "TEST ONLY: shard $id was built at $bpath, restoring to $BUILD"; else die "shard $id was built at $bpath, not $BUILD (oleans record the path)"; fi; }
    mk="$S34/restore/shard-$id.ok"
    if [ -f "$mk" ] && [ "$(cat "$mk")" = "$ssha $msha" ]; then log "shard $id: already restored"; continue; fi
    local t="$DL/step2-shard-$id.tar.zst" mf="$DL/step2-manifest-$id.tsv"
    fetch_verified "$mf" "$msha" "$HF_BASE/step2/step2-manifest-$id.tsv" || { log "shard $id: manifest could not be fetched with the sha256 in INDEX"; return 1; }
    fetch_verified "$t" "$ssha" "$HF_BASE/step2/step2-shard-$id.tar.zst" || { log "shard $id: shard could not be fetched with the sha256 in INDEX"; return 1; }
    src="$FETCHED_FROM"
    restore_batch "shard $id" "$t" "$mf" || return 1
    log "shard $id: $BATCH_FILES files ($BATCH_NEW new, $BATCH_SAME identical), sha256 of shard and manifest match INDEX"
    printf 'shard-%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$src" "$BATCH_FILES" "$BATCH_NEW" "$BATCH_SAME" "$ssha" "$msha" >> "$led"
    echo "$ssha $msha" > "$mk"; rm -f "$t" "$mf"; n_ok=$((n_ok+1)); n_files=$((n_files+BATCH_FILES)); n_new=$((n_new+BATCH_NEW)); n_same=$((n_same+BATCH_SAME))
  done < "$META/INDEX.tsv"
  for w in $(cat "$META/waves.txt"); do
    if [ -n "${RH_RESTORE_WAVES:-}" ] && [[ " $RH_RESTORE_WAVES " != *" $w "* ]]; then continue; fi
    while IFS=$'\t' read -r wave job files tsha msha spm sps verdict; do
      [ "$wave" = wave ] && continue
      [ "$verdict" = accepted ] || { log "$w job $job: verdict '$verdict', not restored"; continue; }
      if [ -n "${RH_RESTORE_JOBS:-}" ] && [[ " $RH_RESTORE_JOBS " != *" $job "* ]]; then continue; fi
      mk="$S34/restore/$w-job-$job.ok"
      if [ -f "$mk" ] && [ "$(cat "$mk")" = "$tsha $msha" ]; then continue; fi
      name="$w-job-$job"
      local t="$DL/$name.tar.zst" mf="$DL/$name-manifest.tsv"
      fetch_verified "$mf" "$msha" "$HF_BASE/pool/$w/$name-manifest.tsv" "$GH_REPO_URL/releases/download/pool-$w/$name-manifest.tsv" || { log "$name: manifest not available with the sha256 of the git verdict (Hugging Face mirror and GitHub release tried)"; return 1; }
      fetch_verified "$t" "$tsha" "$HF_BASE/pool/$w/$name.tar.zst" "$GH_REPO_URL/releases/download/pool-$w/$name.tar.zst" || { log "$name: tar not available with the sha256 of the git verdict (Hugging Face mirror and GitHub release tried)"; return 1; }
      src="$FETCHED_FROM"
      [ "$(wc -l < "$mf")" = "$files" ] || { log "$name: manifest has $(wc -l < "$mf") lines, verdict says $files"; return 1; }
      restore_batch "$name" "$t" "$mf" || return 1
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$src" "$BATCH_FILES" "$BATCH_NEW" "$BATCH_SAME" "$tsha" "$msha" >> "$led"
      echo "$tsha $msha" > "$mk"; rm -f "$t" "$mf"; n_ok=$((n_ok+1)); n_files=$((n_files+BATCH_FILES)); n_new=$((n_new+BATCH_NEW)); n_same=$((n_same+BATCH_SAME))
    done < "$META/verdicts/$w.tsv"
    log "wave $w restored (batches so far this run: $n_ok); $(free_gb) GB free"
  done
  log "restore: $n_ok batches this run, $n_files files, $n_new new, $n_same identical to files already in the tree"
}

# ----------------------------------------------------------------------- phases
drv() { "$DRIVER" --work "$WORK" "$@"; }

phase_machine() {
  check_machine 1 && check_source || { REASON="machine or source check failed (see the table above)"; return 75; }
  { echo "cores $(nproc)"; echo "ram_gb $(mem_total_gb)"; echo "disk_free_gb_at_start $(free_gb)"; echo "kernel $(uname -sr)"
    grep -m1 'model name' /proc/cpuinfo || true; } > "$S34/machine.txt"
}
phase_tools() { drv tools; }
phase_step1() {
  drv step1 || return $?
  grep -q 'readme-check: MATCHES' "$STATE/step1.done" || { REASON="challenge.export differs from the sha256 in the README ($(cat "$RES/challenge.export.sha256" 2>/dev/null))"; return 70; }
}
phase_restore() {
  if [ ! -f "$S34/clone.done" ]; then
    local commit; commit="$(git -C "$REPO" rev-parse HEAD)"
    rm -rf "$BUILD"; git clone -q --no-hardlinks "$REPO" "$BUILD" && git -C "$BUILD" checkout -q "$commit" || return 70
    echo "$commit" > "$STATE/step2.cloned"     # the driver's step2 then keeps this clone instead of making its own
    log "clone of $commit at $BUILD; Mathlib from the official cache (cache.mathlib.org)"
    ( cd "$BUILD" && PATH="$TC_BUILD/bin:$PATH" LEAN_ABORT_ON_PANIC=1 LAKE_ARTIFACT_CACHE=false MATHLIB_CACHE_GET_URL=https://cache.mathlib.org/mathlib4 lake exe mathlib/cache get ) > "$LOGS/restore-cache-get.log" 2>&1 \
      || { REASON="lake exe mathlib/cache get failed; see $LOGS/restore-cache-get.log"; return 70; }
    ts > "$S34/clone.done"
  fi
  META="$S34/meta"; fetch_meta || { REASON="could not read the trusted metadata (INDEX or verdicts) from git"; return 70; }
  cp "$META/trust-anchors.txt" "$S34/trust-anchors.txt"; cp "$META/INDEX.tsv" "$S34/INDEX.tsv"
  restore_all || { REASON="restore stopped (see the log); rerun to continue"; return 70; }
  local n; n="$(find "$DEST/lib/lean" -name '*.olean' 2>/dev/null | wc -l)"
  echo "oleans_in_tree $n (the VM tree had $EXPECT_OLEANS when step 2 finished)" > "$S34/restore-summary.txt"
  log "restore: $n .olean files in the tree (VM tree at the end of step 2: $EXPECT_OLEANS)"
}
sandbox_lake() {   # same shape as sandbox_cmd in run-verification.sh: no network, empty environment, build tree writable
  bwrap --unshare-all --die-with-parent --new-session --cap-drop ALL --clearenv \
    --ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/sbin /sbin --symlink usr/lib /lib --symlink usr/lib64 /lib64 \
    --ro-bind /etc /etc --proc /proc --dev /dev --tmpfs /tmp --ro-bind "$TC_BUILD" "$TC_BUILD" --bind "$BUILD" "$BUILD" \
    --setenv HOME /tmp/home --setenv PATH "$TC_BUILD/bin:/usr/bin:/bin" --setenv LEAN_ABORT_ON_PANIC 1 \
    --setenv LAKE_ARTIFACT_CACHE false --setenv LANG C.UTF-8 --chdir "$BUILD" bash -c 'mkdir -p "$HOME"; exec lake "$@"' _ "$@"
}
phase_replay() {
  local stamp="$S34/replay.stamp" rc=0 w
  touch "$stamp"; sleep 1
  log "replay check: lake build --no-build Main in the sandbox (no network); a rebuild would take hours, so the run stops here if Lake wants to build"
  sandbox_lake build --no-build Main > "$LOGS/replay-check.log" 2>&1 || rc=$?
  w="$(find "$DEST" -type f -newer "$stamp" 2>/dev/null | wc -l)"
  log "replay check: exit $rc; files written under .lake/build by the check: $w; last line: $(tail -n 1 "$LOGS/replay-check.log")"
  echo "lake build --no-build Main: exit $rc, files written $w" > "$S34/replay-check.txt"
  if [ "$rc" != 0 ]; then
    tail -n 15 "$LOGS/replay-check.log" | sed 's/^/    /' >&2
    if [ "${RH_ALLOW_REBUILD:-0}" != 1 ]; then REASON="the restored tree does not replay (Lake would rebuild); see $LOGS/replay-check.log. RH_ALLOW_REBUILD=1 continues into a real rebuild"; return 70; fi
    log "RH_ALLOW_REBUILD=1: continuing into step 2, which will rebuild what does not replay"
  fi
  drv step2
}
phase_step3() {
  local rc=0
  drv step3 || rc=$?
  echo "$rc" > "$RES/step3.exit"
  [ "$rc" = 0 ] || return "$rc"
  [ -s "$RES/solution.export.sha256" ] || { REASON="step 3 reported success but solution.export.sha256 is missing"; return 70; }
  if [ "$(cut -d' ' -f1 "$RES/solution.export.sha256")" = "$REPORTED_SOLUTION_SHA" ]; then log "solution.export sha256 equals the value reported by others (NOTES.md)"
  else log "NOTE: solution.export sha256 differs from the value reported by others ($REPORTED_SOLUTION_SHA); recorded, not a failure by itself"; fi
}
phase_step4() {
  local rc=0
  # an exit code from an earlier attempt must not be mistaken for this one
  [ ! -f "$RES/comparator.exit" ] || mv -f "$RES/comparator.exit" "$RES/comparator.exit.prev.$(date +%s)"
  probe_loop & PROBE_PID=$!
  RH_MIMALLOC_GENERIC_COLLECT="$MIMALLOC_VALUE" drv step4 || rc=$?
  pkill -P "$PROBE_PID" 2>/dev/null || true; kill "$PROBE_PID" 2>/dev/null || true; wait "$PROBE_PID" 2>/dev/null || true; PROBE_PID=""
  if [ "$rc" != 0 ]; then REASON="lake comparator exited $rc: the solution was NOT accepted, or the run failed (see $RES/comparator.log)"; return "$rc"; fi
  [ "$(cat "$RES/comparator.exit" 2>/dev/null)" = 0 ] || { REASON="comparator.exit is not 0"; return 70; }
}
probe_loop() {   # best effort: do the kernels see MIMALLOC_GENERIC_COLLECT? (the driver clears the environment with env -i)
  local f="$LOGS/mimalloc-probe.tsv" pid comm v
  [ -f "$f" ] || printf 'time\tpid\tprocess\tMIMALLOC_GENERIC_COLLECT\n' > "$f"
  while sleep 300; do
    while read -r pid comm; do
      case "$comm" in lean|leanchecker*|nanoda*) ;; *) continue ;; esac
      v="$(tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null | sed -n 's/^MIMALLOC_GENERIC_COLLECT=//p')"
      printf '%s\t%s\t%s\t%s\n' "$(ts)" "$pid" "$comm" "${v:-absent}" >> "$f"
    done < <(ps -eo pid=,comm= 2>/dev/null)
  done
}

# ------------------------------------------------------------- outcome and results
OUTCOME=NOT_DONE; OUTCOME_TEXT=""
assess() {   # the only place that decides whether the run counts as a pass
  local c="" missing="" p
  [ -f "$RES/comparator.exit" ] && c="$(cat "$RES/comparator.exit")"
  for p in machine tools step1 restore replay step3 step4; do phase_done "$p" || missing="$missing $p"; done
  for p in step1 step2 step3 step4; do [ -f "$STATE/$p.done" ] || missing="$missing driver:$p"; done
  if [ "$c" = 0 ] && [ -z "$missing" ] && [ "$STATE/step4.done" -nt "$STATE/step3.done" ] && [ -s "$RES/solution.export.sha256" ] && [ -s "$RES/challenge.export.sha256" ]; then
    OUTCOME=COMPARATOR_EXIT_0_COMPLETE_RUN
    OUTCOME_TEXT="lake comparator exited 0 after a complete run of steps 1 to 4 on this machine. Scope: source f1f6d654 (built as f073285e), Lean 4.33.1 build and export, Lean 4.36.0 judging, Mathlib 0df444a3 only; nothing about the current upstream source. Limits: verification/NOTES.md#limits."
  elif [ -n "$c" ] && [ "$c" != 0 ]; then
    OUTCOME=COMPARATOR_EXIT_NONZERO
    OUTCOME_TEXT="lake comparator exited $c: the solution was NOT accepted (or the run failed). This is not a pass."
  else
    OUTCOME=NOT_DONE
    OUTCOME_TEXT="NOT DONE. No verdict exists. Not completed:${missing:- (all phases marked done, but no Comparator exit code 0 is recorded)}${REASON:+. Last reason: $REASON}"
  fi
}
redact() { sed -E 's/host: [^,]*,/host: (omitted),/g'; }
snapshot() {   # collect the small result files into $OUT (the same files are what gets uploaded)
  local f l
  mkdir -p "$OUT/logs"
  { [ ! -d "$STATE" ] || "$DRIVER" --work "$WORK" report >/dev/null 2>&1; } || true   # results/SUMMARY.md of the driver
  assess
  { echo "OUTCOME=$OUTCOME"; echo "$OUTCOME_TEXT"; echo "written $(ts)"; echo "run id $RUN_ID"; } > "$OUT/OUTCOME.txt"
  {
    echo "# Steps 3 and 4 on a big machine: run $RUN_ID"
    echo; echo "Source: f1f6d654 (built as f073285e), Lean 4.33.1 build/export, Lean 4.36.0 judge, Mathlib 0df444a3. Checkout commit $(git -C "$REPO" rev-parse HEAD 2>/dev/null)."
    echo; echo "## Outcome"; echo; echo "**$OUTCOME**: $OUTCOME_TEXT"
    echo; echo "## Phases (a phase without a row, or with a non-zero exit, did not complete)"; echo
    echo '| phase | exit | start | end |'; echo '|---|---|---|---|'
    [ -f "$S34/phases.tsv" ] && awk -F'\t' '{printf "| %s | %s | %s | %s |\n", $1, $2, $3, $4}' "$S34/phases.tsv"
    [ -n "$PHASE_OPEN" ] && echo "| $PHASE_OPEN | running or interrupted | $PHASE_T0 | |"
    echo; echo "Driver step markers present: $(for f in tools step1 step2 step3 step4; do [ -f "$STATE/$f.done" ] && printf '%s ' "$f"; done)"
    echo "Comparator exit code file: $(cat "$RES/comparator.exit" 2>/dev/null || echo 'none (Comparator has not finished)')"
    echo; echo "## Last log lines"; echo '```'; tail -n 12 "$S34LOG" 2>/dev/null; echo '```'
  } > "$OUT/STATUS.md"
  cp -f "$S34/phases.tsv" "$S34/machine.txt" "$S34/trust-anchors.txt" "$S34/restore-ledger.tsv" "$S34/restore-summary.txt" "$S34/replay-check.txt" "$OUT/" 2>/dev/null || true
  for f in comparator.exit step3.exit challenge.export.sha256 solution.export.sha256 toolchains.txt; do cp -f "$RES/$f" "$OUT/" 2>/dev/null || true; done
  [ -f "$RES/solution.export" ] && echo "solution.export bytes $(stat -c %s "$RES/solution.export")" > "$OUT/export-sizes.txt"
  [ -f "$RES/challenge.export" ] && echo "challenge.export bytes $(stat -c %s "$RES/challenge.export")" >> "$OUT/export-sizes.txt"
  [ -f "$RES/SUMMARY.md" ] && redact < "$RES/SUMMARY.md" > "$OUT/driver-SUMMARY.md"
  for l in "$LOGS"/*.log; do [ -f "$l" ] && tail -c 400000 "$l" | redact > "$OUT/logs/$(basename "$l").tail"; done
  [ -f "$RES/comparator.log" ] && tail -c 900000 "$RES/comparator.log" > "$OUT/logs/comparator.log.tail"
  for l in "$LOGS"/monitor-*.tsv "$LOGS"/mimalloc-probe.tsv; do [ -f "$l" ] && { head -1 "$l"; tail -n 300 "$l" | grep -v '^time'; } > "$OUT/logs/$(basename "$l")"; done
  return 0
}

# Upload of $OUT to steps34/<run id>/ in the Hugging Face dataset: one commit through the HTTPS commit API (the
# files are small: logs are tails). HF_TOKEN comes from the environment of this process only.
hf_upload() {   # hf_upload SUMMARY
  [ "$UPLOAD" = 1 ] || return 0
  python3 -I - "$HF_REPO" "steps34/$RUN_ID" "$OUT" "$1" <<'PYEOF'
import base64, json, os, sys, urllib.request, urllib.error
repo, prefix, outdir, summary = sys.argv[1:5]
lines = [json.dumps({"key": "header", "value": {"summary": summary}})]
for dp, _, fs in os.walk(outdir):
    for f in sorted(fs):
        p = os.path.join(dp, f)
        data = open(p, "rb").read()[-1000000:]
        lines.append(json.dumps({"key": "file", "value": {"content": base64.b64encode(data).decode(),
                     "path": prefix + "/" + os.path.relpath(p, outdir), "encoding": "base64"}}))
body = ("\n".join(lines) + "\n").encode()
if os.environ.get("RH_UPLOAD_PAYLOAD_ONLY"):   # offline self-test: write the request body, send nothing
    open(os.environ["RH_UPLOAD_PAYLOAD_ONLY"], "wb").write(body); sys.exit(0)
req = urllib.request.Request("https://huggingface.co/api/datasets/%s/commit/main" % repo, data=body, method="POST",
      headers={"Authorization": "Bearer " + os.environ["HF_TOKEN"], "Content-Type": "application/x-ndjson"})
try:
    urllib.request.urlopen(req, timeout=300).read()
except urllib.error.HTTPError as e:
    sys.exit("upload refused: HTTP %d" % e.code)
except Exception as e:
    sys.exit("upload failed: %s" % type(e).__name__)
PYEOF
}
LAST_PUB=""
publish() {   # snapshot, and upload when the content changed; never fatal
  [ -n "${OUT:-}" ] && [ -d "$S34" ] || return 0
  snapshot 2>/dev/null || true
  [ "$UPLOAD" = 1 ] || return 0
  local h; h="$( (cd "$OUT" && find . -type f -print0 | sort -z | xargs -0 sha256sum) | sha256sum | cut -d' ' -f1)"
  [ "$h" != "$LAST_PUB" ] || return 0
  if hf_upload "steps34 $RUN_ID: $1" 2>"$S34/upload.err"; then LAST_PUB="$h"; else log "WARNING: upload to Hugging Face failed ($(head -c 200 "$S34/upload.err")); results stay in $OUT"; fi
}
periodic_loop() { while sleep $((UPLOAD_EVERY_MIN*60)); do publish "progress"; done; }
BG_PID=""; PROBE_PID=""
stop_background() {
  [ -z "$BG_PID" ] || { pkill -P "$BG_PID" 2>/dev/null || true; kill "$BG_PID" 2>/dev/null || true; wait "$BG_PID" 2>/dev/null || true; BG_PID=""; }
  [ -z "$PROBE_PID" ] || { pkill -P "$PROBE_PID" 2>/dev/null || true; kill "$PROBE_PID" 2>/dev/null || true; PROBE_PID=""; }
}

FINISHING=0
finish() {   # EXIT trap of `all`: record, upload, say plainly what the outcome is, set the exit status
  local rc=$?; [ "$FINISHING" = 0 ] || exit "$rc"; FINISHING=1
  set +e
  stop_background
  if [ -n "$PHASE_OPEN" ]; then printf '%s\t%s\t%s\t%s\n' "$PHASE_OPEN" "$rc" "$PHASE_T0" "$(ts)" >> "$S34/phases.tsv"; PHASE_OPEN=""; fi
  [ "$rc" = 0 ] || [ -n "$REASON" ] || REASON="stopped with exit status $rc in phase ${CUR_PHASE:-start}"
  assess
  publish "final: $OUTCOME"
  echo >&2
  case "$OUTCOME" in
    COMPARATOR_EXIT_0_COMPLETE_RUN) echo "COMPARATOR EXIT CODE 0 after a complete run. $OUTCOME_TEXT" >&2; rc=0 ;;
    COMPARATOR_EXIT_NONZERO) echo "$OUTCOME_TEXT" >&2; rc=3 ;;
    *) echo "$OUTCOME_TEXT" >&2; [ "$rc" != 0 ] || rc=70 ;;
  esac
  echo "Results: $OUT$([ "$UPLOAD" = 1 ] && echo " and steps34/$RUN_ID/ in the Hugging Face dataset $HF_REPO")" >&2
  [ "$UPLOAD" = 1 ] || echo "(HF_TOKEN is not set, so nothing was uploaded; copy $OUT somewhere safe before the machine is released.)" >&2
  [ -z "$ON_FINISH_CMD" ] || { echo "running RH_ON_FINISH_CMD" >&2; bash -c "$ON_FINISH_CMD"; }
  exit "$rc"
}

# --------------------------------------------------------------- self-tests (also run by --dry-run)
ST_FAIL=0
st_expect() {   # st_expect ok|fail LABEL CMD... : CMD must succeed (ok) or fail (fail)
  local want="$1" label="$2" rc=0; shift 2
  if [ -n "${RH_SELFTEST_VERBOSE:-}" ]; then "$@" >/dev/null || rc=$?; else "$@" >/dev/null 2>&1 || rc=$?; fi   # verbose: show why a refusal happened
  if { [ "$want" = ok ] && [ "$rc" = 0 ]; } || { [ "$want" = fail ] && [ "$rc" != 0 ]; }; then echo "  pass  $label"
  else echo "  FAIL  $label (exit $rc, wanted $want)"; ST_FAIL=$((ST_FAIL+1)); fi
}
selftest_hash_logic() {   # synthetic batches only; no network, a few KB of disk in a temporary directory
  echo "Hash and restore logic self-test (synthetic batches):"
  command -v zstd >/dev/null && command -v tar >/dev/null || { echo "  skipped: zstd or tar missing"; return 0; }
  local T s_DEST s_STAGE s_LOGS s_S34 p h
  T="$(mktemp -d "${TMPDIR:-/tmp}/s34-selftest.XXXXXX")"
  s_DEST="${DEST:-}"; s_STAGE="${STAGE:-}"
  DEST="$T/tree"; STAGE="$T/stage"; mkdir -p "$DEST" "$STAGE" "$T/src/lib/lean/Pkg" "$T/src/ir/Pkg" "$T/files"
  for m in A B; do
    for e in olean olean.hash ilean ilean.hash trace; do echo "content $m $e" > "$T/src/lib/lean/Pkg/$m.$e"; done
    for e in c c.hash; do echo "content $m $e" > "$T/src/ir/Pkg/$m.$e"; done
  done
  ( cd "$T/src" && find . -type f | LC_ALL=C sort > "$T/list" && while IFS= read -r p; do printf '%s\t%s\t%s\n' "$p" "$(stat -c %s "$p")" "$(sha "$p")"; done < "$T/list" > "$T/man.tsv" \
    && tar --null -T <(tr '\n' '\0' < "$T/list") -cf - | zstd -q -o "$T/batch.tar.zst" )
  local tsha msha; tsha="$(sha "$T/batch.tar.zst")"; msha="$(sha "$T/man.tsv")"
  # 1. download logic: a corrupted first source falls back to the second; only corrupted sources fail
  cp "$T/batch.tar.zst" "$T/bad.tar.zst"; echo tamper >> "$T/bad.tar.zst"
  st_expect ok   "fetch: corrupted first source, good second source -> accepted" fetch_verified "$T/files/x1" "$tsha" "file://$T/bad.tar.zst" "file://$T/batch.tar.zst"
  st_expect fail "fetch: only a corrupted source -> refused" fetch_verified "$T/files/x2" "$tsha" "file://$T/bad.tar.zst"
  st_expect fail "fetch: wrong trusted hash -> refused" fetch_verified "$T/files/x3" "$msha" "file://$T/batch.tar.zst"
  # 2. restore: new files, then idempotent rerun
  st_expect ok   "restore: clean batch into an empty tree" restore_batch selftest "$T/batch.tar.zst" "$T/man.tsv"
  [ "$BATCH_NEW" = 14 ] && echo "  pass  14 new files linked" || { echo "  FAIL  expected 14 new files, got $BATCH_NEW"; ST_FAIL=$((ST_FAIL+1)); }
  st_expect ok   "restore: the same batch again (identical files are skipped)" restore_batch selftest "$T/batch.tar.zst" "$T/man.tsv"
  [ "$BATCH_NEW" = 0 ] && [ "$BATCH_SAME" = 14 ] && echo "  pass  0 new, 14 identical" || { echo "  FAIL  expected 0 new / 14 identical, got $BATCH_NEW / $BATCH_SAME"; ST_FAIL=$((ST_FAIL+1)); }
  # 3. a later batch must not overwrite a different earlier file
  echo changed > "$DEST/lib/lean/Pkg/A.olean"
  st_expect fail "restore: existing file with different bytes -> refused" restore_batch selftest "$T/batch.tar.zst" "$T/man.tsv"
  echo "content A olean" > "$DEST/lib/lean/Pkg/A.olean"
  # 4. content that does not match its manifest, a path escape, a symlink member
  mkdir -p "$T/evil/lib/lean/Pkg"; echo "other bytes" > "$T/evil/lib/lean/Pkg/Z.olean"
  ( cd "$T/evil" && tar -cf - ./lib/lean/Pkg/Z.olean | zstd -q -o "$T/evil.tar.zst" )
  printf './lib/lean/Pkg/Z.olean\t12\t%s\n' "$(printf 'not these bytes' | sha256sum | cut -d' ' -f1)" > "$T/evil-man.tsv"
  st_expect fail "restore: file bytes differ from the manifest -> refused" restore_batch selftest "$T/evil.tar.zst" "$T/evil-man.tsv"
  printf './lib/lean/../../etc/x.olean\t1\t%s\n' "$(printf 'x' | sha256sum | cut -d' ' -f1)" > "$T/esc-man.tsv"
  st_expect fail "restore: manifest path with .. -> refused" restore_batch selftest "$T/evil.tar.zst" "$T/esc-man.tsv"
  ln -s /etc/passwd "$T/evil/lib/lean/Pkg/L.olean"
  ( cd "$T/evil" && tar -cf - ./lib/lean/Pkg/L.olean | zstd -q -o "$T/link.tar.zst" )
  printf './lib/lean/Pkg/L.olean\t1\t%s\n' "$(printf 'x' | sha256sum | cut -d' ' -f1)" > "$T/link-man.tsv"
  st_expect fail "restore: symlink in the tar -> refused" restore_batch selftest "$T/link.tar.zst" "$T/link-man.tsv"
  DEST="$s_DEST"; STAGE="$s_STAGE"; rm -rf "$T"
  [ "$ST_FAIL" = 0 ]
}
selftest_upload() {   # offline: builds the request body the uploader would send, checks its shape; sends nothing
  echo "Upload payload self-test (offline, nothing is sent):"
  command -v python3 >/dev/null || { echo "  skipped: python3 missing"; return 0; }
  local T; T="$(mktemp -d "${TMPDIR:-/tmp}/s34-upl.XXXXXX")"; mkdir -p "$T/o/logs"
  echo "OUTCOME=NOT_DONE" > "$T/o/OUTCOME.txt"; echo "log line" > "$T/o/logs/x.log.tail"
  local save_up="$UPLOAD" save_out="${OUT:-}" save_id="${RUN_ID:-}"
  OUT="$T/o" UPLOAD=1 HF_TOKEN=unused RH_UPLOAD_PAYLOAD_ONLY="$T/body.ndjson" RUN_ID=selftest hf_upload "selftest" || true
  UPLOAD="$save_up"; OUT="$save_out"; RUN_ID="$save_id"
  st_expect ok "payload: header line + one file line per result file, paths under steps34/selftest/" \
    python3 -I -c '
import json,sys,base64
L=[json.loads(l) for l in open(sys.argv[1])]
assert L[0]["key"]=="header" and L[0]["value"]["summary"]=="selftest"
P={x["value"]["path"]:base64.b64decode(x["value"]["content"]) for x in L[1:] if x["key"]=="file"}
assert set(P)=={"steps34/selftest/OUTCOME.txt","steps34/selftest/logs/x.log.tail"}, set(P)
assert P["steps34/selftest/OUTCOME.txt"]==b"OUTCOME=NOT_DONE\n"
' "$T/body.ndjson"
  st_expect ok "the uploader never puts the token in the payload" bash -c '! grep -q unused "$1"' _ "$T/body.ndjson"
  rm -rf "$T"
  [ "$ST_FAIL" = 0 ]
}
selftest_outcome() {   # the pass/fail decision, on fake state in a temporary work directory
  echo "Outcome logic self-test (fake state files):"
  local T sw="$WORK"; T="$(mktemp -d "${TMPDIR:-/tmp}/s34-out.XXXXXX")"
  WORK="$T"; derive_paths; mkdir -p "$S34" "$RES"
  assess; [ "$OUTCOME" = NOT_DONE ] && echo "  pass  empty state -> NOT_DONE" || { echo "  FAIL  empty state gave $OUTCOME"; ST_FAIL=$((ST_FAIL+1)); }
  for p in machine tools step1 restore replay step3 step4; do date > "$S34/$p.done"; done
  for p in step1 step2 step3; do date > "$STATE/$p.done"; done; sleep 0.05; date > "$STATE/step4.done"
  echo "a  solution.export" > "$RES/solution.export.sha256"; echo "b  challenge.export" > "$RES/challenge.export.sha256"
  assess; [ "$OUTCOME" = NOT_DONE ] && echo "  pass  all phases done but no comparator.exit -> NOT_DONE" || { echo "  FAIL  no exit file gave $OUTCOME"; ST_FAIL=$((ST_FAIL+1)); }
  echo 1 > "$RES/comparator.exit"; assess
  [ "$OUTCOME" = COMPARATOR_EXIT_NONZERO ] && echo "  pass  comparator exit 1 -> not a pass" || { echo "  FAIL  exit 1 gave $OUTCOME"; ST_FAIL=$((ST_FAIL+1)); }
  echo 0 > "$RES/comparator.exit"; rm -f "$S34/step3.done"; assess
  [ "$OUTCOME" = NOT_DONE ] && echo "  pass  comparator exit 0 but step3 phase not done -> NOT_DONE" || { echo "  FAIL  incomplete run with exit 0 gave $OUTCOME"; ST_FAIL=$((ST_FAIL+1)); }
  date > "$S34/step3.done"; assess
  [ "$OUTCOME" = COMPARATOR_EXIT_0_COMPLETE_RUN ] && echo "  pass  complete run and exit 0 -> the only pass" || { echo "  FAIL  complete run gave $OUTCOME"; ST_FAIL=$((ST_FAIL+1)); }
  WORK="$sw"; derive_paths; rm -rf "$T"; OUTCOME=NOT_DONE
  [ "$ST_FAIL" = 0 ]
}

# ------------------------------------------------------------------------ dry run
cmd_dry_run() {
  local rc_machine=0 rc=0 w n
  echo "DRY RUN: nothing is installed, restored, started or uploaded. Metadata is read from git, and the Hugging Face dataset is asked (HEAD) which waves are mirrored."
  echo
  check_machine 0 || rc_machine=4
  echo; echo "Source pin:"; check_source || rc_machine=4
  echo; echo "Plan (see the header of this script and verification/RUN-ON-BIG-MACHINE.md):"
  cat <<EOF
  1 machine  refuse below ${NEED_RAM_GB} GB RAM / ${NEED_DISK_GB} GB disk; raise vm.max_map_count; apt-get what is missing
  2 tools    scripts/run-verification.sh tools      Lean 4.33.1 + 4.36.0 (sha256 from scripts/toolchain-sha256.txt), lean4export v4.33.0
  3 step1    scripts/run-verification.sh step1      challenge.export (about 3 min); its sha256 must equal the README's
  4 restore  clone of this commit at $BUILD, Mathlib from cache.mathlib.org, then the shards and pool batches below
  5 replay   lake build --no-build Main (sandbox, no network; must replay), then scripts/run-verification.sh step2
  6 step3    scripts/run-verification.sh step3      export the solution; about 163 GB RAM, 1 h 20 min, 61.6 GB (sha256 recorded)
  7 step4    RH_MIMALLOC_GENERIC_COLLECT=$MIMALLOC_VALUE scripts/run-verification.sh step4   lake comparator; 9 to 72 h, one thread
  Results go to $WORK/steps34-results/<run id>/; with HF_TOKEN set also to steps34/<run id>/ of $HF_REPO.
  HF_TOKEN is $([ -n "${HF_TOKEN:-}" ] && [ "$NO_UPLOAD" = 0 ] && echo "set: progress would be uploaded" || echo "not set (or --no-upload): results would stay local")
EOF
  echo
  META="$(mktemp -d "${TMPDIR:-/tmp}/s34-meta.XXXXXX")"
  echo "Trusted metadata (read from git):"
  if fetch_meta 2>"$META/err"; then
    n="$(tail -n +2 "$META/INDEX.tsv" | awk -F'\t' '{f+=$3; b+=$4} END {printf "%d shards, %d files, %.1f GB uncompressed (the INDEX bytes column is NOT the download size)", NR, f, b/1e9}')"
    echo "  Hugging Face shards: $n; index at branch $INDEX_BRANCH commit ${INDEX_COMMIT:0:12}"
    echo "  download size of step2/ on Hugging Face (shards + manifests, from the API): $(curl -sSf --max-time 30 "https://huggingface.co/api/datasets/$HF_REPO/tree/main/step2?limit=1000" 2>/dev/null | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print("%.2f GB in %d files" % (sum(x.get("size",0) for x in d if x["type"]=="file")/1e9, len(d)))' 2>/dev/null || echo "not available")"
    awk -F'\t' 'NR>1 && $8=="accepted" {b++; f+=$3} NR>1 && $8!="accepted" {r++} END {printf "  pool batches: %d accepted (%d files), %d not accepted and skipped\n", b, f, r}' "$META"/verdicts/*.tsv
    echo "  waves (restore order): $(tr '\n' ' ' < "$META/waves.txt")"
    local mirrored=0 total=0
    for w in $(cat "$META/waves.txt"); do total=$((total+1)); curl -sSfL -o /dev/null --head --max-time 20 "$HF_BASE/pool/$w/verdict.tsv" 2>/dev/null && mirrored=$((mirrored+1)); done
    echo "  Hugging Face mirror pool/<wave>/: $mirrored of $total waves present now (the rest, and any file that fails its hash, come from the GitHub prerelease pool-<wave>)"
  else echo "  could not read the metadata: $(head -c 300 "$META/err")"; rc=1; fi
  rm -rf "$META"
  echo
  ST_FAIL=0; selftest_hash_logic || rc=1; echo; selftest_upload || rc=1; echo; selftest_outcome || rc=1
  echo
  echo "Not tested by a dry run: tools, step1, the restore of the full tree, the replay check, steps 3 and 4, and a real upload."
  [ "$rc" = 0 ] || { echo "DRY RUN: a self-test or metadata read FAILED."; return 1; }
  if [ "$rc_machine" != 0 ]; then echo "DRY RUN: logic ok, but this machine or checkout would be REFUSED by a real run (see FAIL lines above)."; return 4; fi
  echo "DRY RUN: this machine and checkout would be accepted; self-tests passed."
}

# ----------------------------------------------------------------- restore only
cmd_restore_test() {   # test aid: restore a chosen subset into a scratch work directory; no clone, no toolchain
  if [ "$WORK" = "$STD_WORK" ]; then die "restore-test does not run in $STD_WORK" 2; fi
  [ "${RH_ALLOW_OTHER_WORK:-0}" = 1 ] || die "restore-test needs RH_ALLOW_OTHER_WORK=1 (the restored tree is for testing hashes only; it cannot replay at another path)" 2
  mkdir -p "$LOGS" "$S34" "$DEST"
  META="$S34/meta"; fetch_meta || die "could not read the trusted metadata from git"
  restore_all || die "restore failed"
  echo "restored subset: shards [${RH_RESTORE_SHARDS:-all}] waves [${RH_RESTORE_WAVES:-all}] jobs [${RH_RESTORE_JOBS:-all}]; files in tree: $(find "$DEST" -type f | wc -l)"
  cat "$S34/restore-ledger.tsv"
}

cmd_status() {
  [ -d "$S34" ] || { echo "no run has started in $WORK"; return 0; }
  RUN_ID="$(cat "$S34/run-id" 2>/dev/null || echo unknown)"; OUT="$WORK/steps34-results/$RUN_ID"
  assess
  echo "run id: $RUN_ID"; echo "outcome: $OUTCOME"; echo "$OUTCOME_TEXT"
  echo "phases:"; [ -f "$S34/phases.tsv" ] && column -t -s "$(printf '\t')" "$S34/phases.tsv" | sed 's/^/  /'
  echo "results: $OUT"; tail -n 5 "$S34LOG" 2>/dev/null || true
}

# -------------------------------------------------------------------------- main
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --dry-run) DRY_RUN=1 ;;
    --work) WORK="$2"; shift ;;
    --no-upload) NO_UPLOAD=1 ;;
    -*) echo "unknown option $1" >&2; usage >&2; exit 2 ;;
    *) [ -z "$CMD" ] && CMD="$1" || { echo "unexpected argument $1" >&2; exit 2; } ;;
  esac; shift
done
derive_paths
if [ "$DRY_RUN" = 1 ]; then CMD="${CMD:-all}"; [ "$CMD" = all ] || { echo "--dry-run applies to the whole run only" >&2; exit 2; }; fi
CMD="${CMD:-all}"

case "$CMD" in
  all)
    if [ "$DRY_RUN" = 1 ]; then LOGS=/nonexistent; cmd_dry_run; exit $?; fi
    [ "$WORK" = "$STD_WORK" ] || [ "${RH_ALLOW_OTHER_WORK:-0}" = 1 ] || die "the build tree must live at $STD_WORK/build (oleans record absolute paths); got RH_WORK=$WORK" 75
    [ -z "${RH_RESTORE_SHARDS:-}${RH_RESTORE_WAVES:-}${RH_RESTORE_JOBS:-}" ] || die "RH_RESTORE_SHARDS/WAVES/JOBS select a test subset and must not be set for a real run" 2
    [ -x "$DRIVER" ] || die "missing $DRIVER (run this script from a checkout of the branch that holds the stage scripts)" 70
    if [ ! -d "$WORK" ]; then mkdir -p "$WORK" 2>/dev/null || { $SUDO mkdir -p "$WORK" && $SUDO chown "$(id -u):$(id -g)" "$WORK"; }; fi
    [ -w "$WORK" ] || die "cannot write to $WORK" 75
    mkdir -p "$STATE" "$LOGS" "$RES" "$S34"
    [ -f "$S34/run-id" ] || date -u +%Y%m%dT%H%M%SZ > "$S34/run-id"
    RUN_ID="$(cat "$S34/run-id")"; OUT="$WORK/steps34-results/$RUN_ID"; mkdir -p "$OUT"
    [ -n "${HF_TOKEN:-}" ] && [ "$NO_UPLOAD" = 0 ] && UPLOAD=1
    ulimit -n 1048576 2>/dev/null || true
    trap finish EXIT
    trap 'REASON="interrupted by a signal; run the script again to resume"; pkill -TERM -P $$ 2>/dev/null; exit 130' INT TERM
    log "steps 3 and 4 on a big machine: run $RUN_ID, commit $(git -C "$REPO" rev-parse --short=12 HEAD); scope: source f1f6d654 (built as f073285e) only"
    if [ "$UPLOAD" = 1 ]; then
      log "results upload: ENABLED to steps34/$RUN_ID/ in $HF_REPO (token taken from the environment, never written to disk; the dataset is public)"
      publish "start" ; [ -n "$LAST_PUB" ] || die "HF_TOKEN is set but the first upload failed (see $S34/upload.err); fix the token or unset HF_TOKEN to keep results local" 70
    else
      log "results upload: DISABLED (HF_TOKEN not set or --no-upload). Results stay in $OUT"
    fi
    periodic_loop & BG_PID=$!
    rm -f "$S34/machine.done"   # always re-checked: vm.max_map_count and the packages do not survive a reboot
    run_phase machine phase_machine || exit $?
    export LAKE_ARTIFACT_CACHE=false
    run_phase tools   phase_tools   || exit $?
    run_phase step1   phase_step1   || exit $?
    run_phase restore phase_restore || exit $?
    run_phase replay  phase_replay  || exit $?
    run_phase step3   phase_step3   || exit $?
    run_phase step4   phase_step4   || { rc=$?; [ -f "$RES/comparator.exit" ] && [ "$(cat "$RES/comparator.exit")" != 0 ] && exit 3; exit "$rc"; }
    exit 0 ;;
  restore-test) cmd_restore_test ;;
  status) cmd_status ;;
  selftest) ST_FAIL=0; selftest_hash_logic; selftest_upload; selftest_outcome ;;
  *) echo "unknown command $CMD" >&2; usage >&2; exit 2 ;;
esac
