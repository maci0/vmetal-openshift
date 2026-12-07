#!/usr/bin/env bash
# Validate the memory-optimization stack on this host (KSM + zram). Runs an
# identical openssl-speed workload on the cluster under each setting and compares
# memory use AND performance.
#   baseline        no KSM, no squeeze, swap drained -> RAM only (must fit)
#   ksm             KSM only
#   zram-<algo>     cgroup squeeze (memory.high) -> cold pages into zram (algo)
#   ksm+zram-<algo> both
#
# zram is the host's compressed-RAM swap (/dev/zram0). The algo sweep resets the
# device per algorithm, so the cluster must fit in RAM at baseline (shrink it).
#
#   scripts/bench/bench-memory.sh [cluster]
# Env: BENCH_PODS (=node count), BENCH_SECS (60),
#      KSM_SETTLE (90), SQUEEZE_PCT (55), BENCH_ALGOS ("zstd lz4 lzo"), STRESS_IMG.
#      BENCH_REPS (1): full sweeps over all states, order rotated per rep;
#      BENCH_ALLOW_UNCONVERGED (0): 1 = measure an unsettled state anyway (warns).
#
# This is an inventory run, not a gate: one pass per state on a shared host
# has no noise floor, so perf differences inside run-to-run spread mean
# nothing. It refuses (non-zero, no complete CSV) rather than record a state
# it did not actually measure: incomplete openssl output, an unsettled
# KSM/zram state, or a zram algorithm it could not switch to.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"
# shellcheck source=scripts/lib.sh
source "$ROOT/scripts/lib.sh"
CLUSTER="${1:-${CLUSTER:-cluster0}}"
SECS="${BENCH_SECS:-60}"; KSM_SETTLE="${KSM_SETTLE:-90}"
REPS="${BENCH_REPS:-1}"; ALLOW_UNCONVERGED="${BENCH_ALLOW_UNCONVERGED:-0}"
[[ "$REPS" =~ ^[0-9]+$ && "$REPS" -ge 1 ]] || die "BENCH_REPS must be a positive integer"
SQUEEZE_PCT="${SQUEEZE_PCT:-55}"
# Seconds-valued knobs go into $(( )), sleep, and openssl -seconds: validate
# here (a non-numeric value silently becomes 0 in $(( )) or fails in sleep).
for _v in "$SECS" "$KSM_SETTLE" "$SQUEEZE_PCT"; do
  [[ "$_v" =~ ^[0-9]+$ ]] || { printf '!! bench-memory: BENCH_SECS/KSM_SETTLE/SQUEEZE_PCT must be non-negative integers\n' >&2; exit 1; }
done
# Pinned version+digest (was floating `latest`); bump deliberately.
STRESS_IMG="${STRESS_IMG:-registry.access.redhat.com/ubi9/ubi:9.7@sha256:e9a31af6530caffa3551f266c51a0d43b602e8f76a0dc12826dbeebceb487c92}"
NS=vmetal-bench
ZDEV=/dev/zram0; ZSYS=/sys/block/zram0

w()   { echo "$2" | sudo tee "$1" >/dev/null; }

command -v oc >/dev/null || die "oc not found"
[[ -b "$ZDEV" ]] || die "no $ZDEV (host has no zram swap)"
kubeconfig="$ROOT/clusters/$CLUSTER/auth/kubeconfig"
[[ -f "$kubeconfig" ]] || die "no kubeconfig for '$CLUSTER'"
export KUBECONFIG="$kubeconfig"
PODS="${BENCH_PODS:-0}"
for _ in $(seq 1 30); do
  [[ "$PODS" -gt 0 ]] && break
  PODS=$(oc get nodes --no-headers 2>/dev/null | awk '$2 ~ /^Ready/' | wc -l)
  [[ "$PODS" -gt 0 ]] || sleep 10
done
[[ "$PODS" -gt 0 ]] || die "no Ready nodes after waiting"
ZSIZE="$(cat "$ZSYS/disksize")"

scopes() { ls -d /sys/fs/cgroup/machine.slice/*qemu*node*.scope 2>/dev/null; }

set_ksm() {  # on|off (off = unmerge and wait, since run=0 leaves pages merged)
  if [[ "$1" == on ]]; then
    # scan aggressively so dedup converges in seconds, not minutes
    w /sys/kernel/mm/ksm/pages_to_scan 20000
    w /sys/kernel/mm/ksm/sleep_millisecs 5
    w /sys/kernel/mm/ksm/run 1
  else
    w /sys/kernel/mm/ksm/run 2
    for _ in $(seq 1 120); do [[ "$(cat /sys/kernel/mm/ksm/pages_sharing)" -lt 2000 ]] && break; sleep 2; done
    w /sys/kernel/mm/ksm/run 0
  fi
}

ksm_converge() {  # wait until pages_sharing stops growing (dedup converged), max ~12min
  local prev=-1 cur stable=0 converged=0
  for _ in $(seq 1 144); do
    cur=$(cat /sys/kernel/mm/ksm/pages_sharing)
    if [[ "$prev" -ge 0 ]] && [[ $(( cur>prev ? cur-prev : prev-cur )) -lt 2000 ]]; then
      stable=$((stable + 1)); [[ "$stable" -ge 3 ]] && { converged=1; break; }
    else stable=0; fi
    prev=$cur; sleep 5
  done
  if [[ "$converged" -ne 1 ]]; then
    [[ "$ALLOW_UNCONVERGED" == 1 ]] \
      || die "KSM did not converge in ~12min (pages_sharing=$cur); refusing to measure an unsettled state (BENCH_ALLOW_UNCONVERGED=1 to override)"
    log "WARN: KSM not converged; measuring anyway (BENCH_ALLOW_UNCONVERGED=1)"
  fi
  # Dial back to a gentle scan rate so KSM is not burning CPU/membw during the
  # perf measurement (it stays on, merged pages persist, just scans lightly).
  w /sys/kernel/mm/ksm/pages_to_scan 100
  w /sys/kernel/mm/ksm/sleep_millisecs 20
  log "KSM converged: $(( $(cat /sys/kernel/mm/ksm/pages_sharing) * 4 / 1024 ))MiB merged (scan dialed down)"
}

# Swap used in MiB from /proc/meminfo (portable; busybox/procps `free` output differs).
swap_used_mib() { awk '/^SwapTotal:/{t=$2} /^SwapFree:/{f=$2} END{printf "%d", (t-f)/1024}' /proc/meminfo; }

zram_converge() {  # wait until the squeeze finishes evicting cold pages to zram
  local prev=-1 cur stable=0 converged=0
  for _ in $(seq 1 72); do   # up to ~6min
    cur=$(swap_used_mib)
    if [[ "$prev" -ge 0 ]] && [[ $(( cur>prev ? cur-prev : prev-cur )) -lt 100 ]]; then
      stable=$((stable + 1)); [[ "$stable" -ge 3 ]] && { converged=1; break; }
    else stable=0; fi
    prev=$cur; sleep 5
  done
  if [[ "$converged" -ne 1 ]]; then
    [[ "$ALLOW_UNCONVERGED" == 1 ]] \
      || die "zram squeeze did not settle in ~6min; refusing to measure an unsettled state (BENCH_ALLOW_UNCONVERGED=1 to override)"
    log "WARN: zram not settled; measuring anyway (BENCH_ALLOW_UNCONVERGED=1)"
  fi
  log "zram settled: $(swap_used_mib)MiB compressed in"
}

set_zram_algo() {  # reset zram0 with compression algorithm $1 (drains swap first)
  sudo swapoff "$ZDEV" 2>/dev/null || true
  if grep -q zram0 /proc/swaps; then
    # A state labelled zram-<algo> on the previous algorithm is a wrong
    # verdict, not a warning: refuse unless the caller is just restoring the
    # host default on exit (RESTORE_ZRAM_OK=1), where the previous algo is fine.
    [[ "${RESTORE_ZRAM_OK:-0}" == 1 ]] && return 0
    [[ "$ALLOW_UNCONVERGED" == 1 ]] \
      || die "could not drain zram to switch algorithm to $1 (host full); states would be mislabelled. Free RAM or set BENCH_ALLOW_UNCONVERGED=1."
    log "WARN: keeping current zram algo for [$1] (BENCH_ALLOW_UNCONVERGED=1); row will be mislabelled"
    return 0
  fi
  w "$ZSYS/reset" 1
  w "$ZSYS/comp_algorithm" "$1"
  w "$ZSYS/disksize" "$ZSIZE"
  sudo mkswap "$ZDEV" >/dev/null 2>&1
  sudo swapon "$ZDEV" -p 100
  # Verify the device really carries $1 (a failed write above would otherwise
  # leave the row labelled with an algorithm it never ran).
  local actual; actual="$(cat "$ZSYS/comp_algorithm")"
  [[ " $actual " == *" [$1] "* ]] \
    || die "zram comp_algorithm is '$actual', expected [$1]; refusing mislabelled state"
}

# Global swappiness is forced to 0 for the run so nothing swaps "for the sake of
# it" (this host defaults to 150 = very eager). Pages only reach zram when the
# cgroup squeeze (memory.high) deliberately evicts them, so baseline/ksm stay in
# RAM (no swap) and only the zram states exercise compression.
ORIG_SWAPPINESS="$(cat /proc/sys/vm/swappiness)"
restore_host() {
  w /proc/sys/vm/swappiness "$ORIG_SWAPPINESS" 2>/dev/null || true
  w /sys/kernel/mm/ksm/pages_to_scan 100 2>/dev/null || true
  w /sys/kernel/mm/ksm/sleep_millisecs 20 2>/dev/null || true
  # The run leaves zram swapped off between states; re-enable it on exit so an
  # early death (die/Ctrl-C) does not leave the host with no swap.
  RESTORE_ZRAM_OK=1 grep -q zram0 /proc/swaps || RESTORE_ZRAM_OK=1 set_zram_algo zstd >/dev/null 2>&1 || true
}
trap restore_host EXIT
w /proc/sys/vm/swappiness 0

set_squeeze() {  # on|off : memory.high on each VM scope
  for s in $(scopes); do
    [[ -f "$s/memory.high" ]] || continue
    if [[ "$1" == on ]]; then
      local mx; mx=$(cat "$s/memory.max" 2>/dev/null)
      [[ "$mx" == max || -z "$mx" ]] && mx=$(( 16*1024*1024*1024 ))
      w "$s/memory.high" "$(( mx * SQUEEZE_PCT / 100 ))"
    else w "$s/memory.high" max; fi
  done
}

vm_rss_mib() {  # sum of resident memory across the VM cgroup scopes, in MiB
  # This is the qemu VMs' actual RAM, read straight from cgroup v2 accounting.
  # We deliberately do NOT use `free` "used": that is a whole-host figure that
  # moves with host page cache and tmpfs (/tmp and /dev/shm are tmpfs here), so
  # it does not isolate the cluster's footprint. memory.current does.
  local total=0 cur s
  for s in $(scopes); do
    [[ -f "$s/memory.current" ]] || continue
    cur=$(cat "$s/memory.current"); total=$(( total + cur ))
  done
  [[ "$total" -gt 0 ]] || die "no VM cgroup scopes found (are the nodes running?)"
  echo $(( total / 1024 / 1024 ))
}

mem_row() {  # vm_rss_MiB ksm_saved_MiB zram_data_MiB zram_compr_MiB ratio swap_used_MiB
  local used ksm orig compr rest zdata zcompr swu ratio
  used=$(vm_rss_mib)
  ksm=$(( $(cat /sys/kernel/mm/ksm/pages_sharing 2>/dev/null||echo 0) * 4 / 1024 ))
  read -r orig compr rest < "$ZSYS/mm_stat"
  zdata=$(( orig / 1024 / 1024 )); zcompr=$(( compr / 1024 / 1024 ))
  swu=$(swap_used_mib)
  ratio="n/a"; [[ "$zcompr" -gt 0 ]] && ratio=$(awk "BEGIN{printf \"%.1fx\", $zdata/$zcompr}")
  echo "$used $ksm $zdata $zcompr $ratio $swu"
}

run_bench() {  # echo summed openssl sha256 throughput (1000 bytes/s) across pods
  oc create ns "$NS" >/dev/null 2>&1 || true
  oc -n "$NS" delete job stress >/dev/null 2>&1 || true
  cat <<YAML | oc -n "$NS" apply -f - >/dev/null
apiVersion: batch/v1
kind: Job
metadata: { name: stress }
spec:
  parallelism: $PODS
  completions: $PODS
  completionMode: Indexed
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      containers:
      - name: s
        image: $STRESS_IMG
        command: ["bash","-lc"]
        args: ["openssl speed -multi 4 -seconds ${SECS} -bytes 1024 sha256 2>&1"]
        resources: { requests: { cpu: "500m", memory: "256Mi" } }
YAML
  # A timed-out wait means the workload did not do the work: refuse, do not
  # sum whatever partial logs exist into a "throughput".
  oc -n "$NS" wait --for=condition=complete job/stress --timeout="$(( SECS + 240 ))s" >/dev/null 2>&1 \
    || { oc -n "$NS" delete job stress >/dev/null 2>&1 || true; die "stress job did not complete within $(( SECS + 240 ))s; refusing partial result"; }
  # openssl summary row: "sha256  <throughput>k" (1000 bytes/s); sum across pods.
  # Require exactly one summary per pod: fewer means a pod never reached the
  # work, more means a stale job's logs leaked in. Either is not a verdict.
  local logs parsed count total
  logs="$(oc -n "$NS" logs -l job-name=stress --tail=-1 2>/dev/null)"
  parsed="$(printf '%s\n' "$logs" | awk '/^sha256[ \t]/{print $2}' | tr -d 'k')"
  count="$(printf '%s\n' "$parsed" | grep -c . || true)"
  [[ "$count" -eq "$PODS" ]] \
    || { oc -n "$NS" delete job stress >/dev/null 2>&1 || true; die "expected $PODS openssl summary lines (one per pod), got $count; refusing partial result"; }
  [[ "$parsed" =~ ^[0-9]+([[:space:]][0-9]+)*$ ]] \
    || { oc -n "$NS" delete job stress >/dev/null 2>&1 || true; die "non-numeric openssl throughput in logs; refusing result"; }
  total="$(printf '%s\n' "$parsed" | awk '{s+=$1} END{printf "%.0f", s+0}')"
  [[ "$total" -gt 0 ]] \
    || { oc -n "$NS" delete job stress >/dev/null 2>&1 || true; die "openssl throughput summed to 0; refusing result"; }
  oc -n "$NS" delete job stress >/dev/null 2>&1 || true
  echo "$total"
}

ALGOS="${BENCH_ALGOS:-zstd lz4 lzo}"
ORDER=(baseline ksm); declare -A SPEC RES
SPEC[baseline]="off:-:off"; SPEC[ksm]="on:-:off"
for a in $ALGOS; do
  ORDER+=("zram-$a" "ksm+zram-$a")
  SPEC["zram-$a"]="off:$a:on"; SPEC["ksm+zram-$a"]="on:$a:on"
done

OUT="$ROOT/build/bench-results.csv"; mkdir -p "$ROOT/build"
# Provisional rows go to a scratch file; the publishable CSV is written only
# once every state in every rep has been measured. A crashed or refused run
# must not leave a partial CSV that plot-bench.py (or a reader) takes for a
# complete sweep: fewer rows than cases is not a verdict.
PARTIAL="$OUT.partial"
HOST="$(hostname 2>/dev/null || echo unknown)"
write_csv() {  # $1 = destination; writes RES rows recorded so far
  {
    echo "state,rep,vm_rss_mib,ksm_saved_mib,zram_data_mib,zram_compr_mib,swap_used_mib,perf_ops_s,cluster,pods,secs,host"
    for l in "${ORDER[@]}"; do
      for rep in $(seq 1 "$REPS"); do
        [[ -n "${RES[$l:$rep]:-}" ]] || continue
        IFS='|' read -r u k zd zc r sw p <<<"${RES[$l:$rep]}"
        echo "$l,$rep,$u,$k,$zd,$zc,$sw,$p,$CLUSTER,$PODS,$SECS,$HOST"
      done
    done
  } > "$1"
}

for rep in $(seq 1 "$REPS"); do
  # Rotate the fixed order per rep so a state is not always measured under the
  # same host conditions (thermal, neighbours). This is not interleaving
  # within a rep; it only stops order and state being perfectly confounded
  # across reps. BENCH_REPS>1 is needed to see any spread at all.
  ROTATED=("${ORDER[@]:rep%${#ORDER[@]}}" "${ORDER[@]:0:rep%${#ORDER[@]}}")
  for label in "${ROTATED[@]}"; do
    IFS=: read -r k a sq <<<"${SPEC[$label]}"
    set_squeeze off                       # lift any prior squeeze first
    set_ksm "$k"
    sudo swapoff "$ZDEV" 2>/dev/null || true   # drain + leave OFF: definitive no-swap
    # zram states re-enable the device with the chosen algorithm (a clean reset);
    # baseline/ksm leave swap OFF, so no swap is possible regardless of swappiness.
    [[ "$a" != "-" ]] && set_zram_algo "$a"
    set_squeeze "$sq"
    # Let each active optimization reach steady state BEFORE the perf run, so perf
    # reflects the settled state (not active dedup/compression churn).
    if [[ "$k" == off && "$sq" == off ]]; then
      log "[$label rep $rep] settling (${KSM_SETTLE}s)"; sleep "$KSM_SETTLE"
    fi
    [[ "$k" == on ]]  && { log "[$label rep $rep] KSM scanning to convergence"; ksm_converge; }
    [[ "$sq" == on ]] && { log "[$label rep $rep] zram compressing to convergence"; zram_converge; }
    log "[$label rep $rep] running openssl speed on $PODS pod(s)"
    perf=$(run_bench)
    read -r used ksm zd zc ratio swu < <(mem_row)
    RES[$label:$rep]="$used|$ksm|$zd|$zc|$ratio|$swu|$perf"
    log "[$label rep $rep] used=${used}MiB ksm=${ksm}MiB zram=${zd}->${zc}MiB($ratio) swap=${swu}MiB perf=${perf}"
    write_csv "$PARTIAL"   # provisional only; not the publishable CSV
  done
done

# Refuse to publish unless every state in every rep was measured.
for l in "${ORDER[@]}"; do
  for rep in $(seq 1 "$REPS"); do
    [[ -n "${RES[$l:$rep]:-}" ]] || die "incomplete run: no result for state '$l' rep $rep; not writing $OUT"
  done
done
write_csv "$OUT"
rm -f "$PARTIAL"

RESTORE_ZRAM_OK=1; set_squeeze off; set_zram_algo zstd >/dev/null 2>&1 || true   # restore host default
oc delete ns "$NS" >/dev/null 2>&1 || true

echo
printf "%-16s %4s %10s %10s %10s %10s %7s %9s %12s\n" state rep vm_rss_MiB ksm_MiB zram_data zram_compr ratio swap_MiB perf_ops_s
for label in "${ORDER[@]}"; do
  for rep in $(seq 1 "$REPS"); do
    IFS='|' read -r u k zd zc r sw p <<<"${RES[$label:$rep]}"
    printf "%-16s %4s %10s %10s %10s %10s %7s %9s %12s\n" "$label" "$rep" "$u" "$k" "$zd" "$zc" "$r" "$sw" "$p"
  done
done

log "wrote $OUT  (plot: $ROOT/.venv/bin/python tools/plot-bench.py)"
log "single-host wall-clock openssl throughput: treat differences inside rep-to-rep spread as no verdict (no A/A noise floor unless BENCH_REPS>1 shows one)"
