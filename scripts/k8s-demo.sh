#!/usr/bin/env bash
#
# k8s-demo.sh - end-to-end Kubernetes demo on a local k3d cluster:
#   1. create the cluster (if needed)
#   2. build two image versions (1.0.0 and 1.1.0) and import them
#   3. deploy 1.0.0 with kustomize
#   4. rolling update to 1.1.0 while a load loop checks for failed requests
#   5. roll back with `kubectl rollout undo`
#
# Every command and its output is written to docs/evidence/k8s-rollout-demo.log
# so it can be pasted into the README.
#
# Usage: ./scripts/k8s-demo.sh [--skip-build] [--delete-cluster]

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly ROOT
readonly CLUSTER="devops-task"
readonly NS="devops-task"
readonly URL="http://localhost:8081/"
readonly LOG="${ROOT}/docs/evidence/k8s-rollout-demo.log"
readonly V1="1.0.0" V2="1.1.0"

SKIP_BUILD=false
DELETE_CLUSTER=false
for arg in "$@"; do
	case "${arg}" in
	--skip-build) SKIP_BUILD=true ;;
	--delete-cluster) DELETE_CLUSTER=true ;;
	-h | --help)
		sed -n '2,15p' "$0"
		exit 0
		;;
	*)
		echo "unknown option: ${arg}" >&2
		exit 2
		;;
	esac
done

for cmd in docker k3d kubectl curl; do
	command -v "${cmd}" >/dev/null 2>&1 || {
		echo "missing prerequisite: ${cmd}" >&2
		exit 1
	}
done

mkdir -p "$(dirname "${LOG}")"
: >"${LOG}"

# Print a command, run it, and record both in the evidence log.
run() {
	printf '\n$ %s\n' "$*" | tee -a "${LOG}"
	"$@" 2>&1 | tee -a "${LOG}"
}

note() { printf '\n# %s\n' "$*" | tee -a "${LOG}"; }

LOAD_PID=""
cleanup() {
	[[ -n "${LOAD_PID}" ]] && kill "${LOAD_PID}" 2>/dev/null || true
	if [[ "${DELETE_CLUSTER}" == true ]]; then
		k3d cluster delete "${CLUSTER}" || true
	fi
}
trap cleanup EXIT

# Sends a request every 100ms and records the HTTP status code of each one.
start_load() {
	local out="$1"
	: >"${out}"
	(
		while true; do
			curl -s -o /dev/null -m 2 -w '%{http_code}\n' "${URL}" >>"${out}" || echo "000" >>"${out}"
			sleep 0.1
		done
	) &
	LOAD_PID=$!
}

stop_load() {
	local out="$1" total failed
	kill "${LOAD_PID}" 2>/dev/null || true
	wait "${LOAD_PID}" 2>/dev/null || true
	LOAD_PID=""
	total=$(wc -l <"${out}" | tr -d ' ')
	failed=$(grep -vc '^200$' "${out}" || true)
	note "load test: ${total} requests sent during the rollout, ${failed} non-200 responses"
}

# ---------------------------------------------------------------- cluster
note "1. Create local k3d cluster (1 server, 2 agents, Traefik ingress on :8081)"
if k3d cluster list "${CLUSTER}" >/dev/null 2>&1; then
	echo "cluster ${CLUSTER} already exists" | tee -a "${LOG}"
else
	run k3d cluster create --config "${ROOT}/k8s/k3d-cluster.yaml" --wait
fi
run kubectl get nodes -o wide

# ---------------------------------------------------------------- images
if [[ "${SKIP_BUILD}" == false ]]; then
	note "2. Build two versions of the image and import them into the cluster"
	for v in "${V1}" "${V2}"; do
		run docker build --build-arg VERSION="${v}" -t "devops-task:${v}" "${ROOT}"
	done
fi
run k3d image import -c "${CLUSTER}" "devops-task:${V1}" "devops-task:${V2}"

# ---------------------------------------------------------------- deploy v1
note "3. Deploy ${V1} with kustomize"
if [[ ! -f "${ROOT}/k8s/secret.env" ]]; then
	cp "${ROOT}/k8s/secret.env.example" "${ROOT}/k8s/secret.env"
	echo "created k8s/secret.env from the example (git-ignored)" | tee -a "${LOG}"
fi
run kubectl apply -k "${ROOT}/k8s"
run kubectl -n "${NS}" rollout status deployment/devops-task --timeout=120s
run kubectl -n "${NS}" annotate deployment/devops-task kubernetes.io/change-cause="deploy ${V1}" --overwrite
run kubectl -n "${NS}" get deploy,rs,pods,svc,ingress,hpa -o wide

for _ in $(seq 1 30); do
	curl -fs "${URL}" >/dev/null 2>&1 && break
	sleep 2
done
run curl -s "${URL}"

# ---------------------------------------------------------------- rolling update
note "4. Zero-downtime rolling update ${V1} -> ${V2} (load loop running)"
start_load "${ROOT}/docs/evidence/rollout-status-codes.txt"
sleep 2
run kubectl -n "${NS}" set image deployment/devops-task app="devops-task:${V2}"
run kubectl -n "${NS}" annotate deployment/devops-task kubernetes.io/change-cause="update to ${V2}" --overwrite
run kubectl -n "${NS}" rollout status deployment/devops-task --timeout=180s
sleep 3
stop_load "${ROOT}/docs/evidence/rollout-status-codes.txt"
run curl -s "${URL}"
run kubectl -n "${NS}" rollout history deployment/devops-task

# ---------------------------------------------------------------- rollback
note "5. Roll back to the previous revision with kubectl rollout undo (load loop running)"
start_load "${ROOT}/docs/evidence/rollback-status-codes.txt"
sleep 2
run kubectl -n "${NS}" rollout undo deployment/devops-task
run kubectl -n "${NS}" rollout status deployment/devops-task --timeout=180s
sleep 3
stop_load "${ROOT}/docs/evidence/rollback-status-codes.txt"
run curl -s "${URL}"
run kubectl -n "${NS}" rollout history deployment/devops-task
run kubectl -n "${NS}" get pods -o wide

note "Done. Full transcript: ${LOG}"
