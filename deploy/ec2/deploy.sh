#!/usr/bin/env bash
#
# deploy.sh - deploy or roll back the app container on the EC2 host.
# Installed to /opt/devops-task/deploy.sh by user data and invoked through
# the SSM document "devops-task-deploy-<env>" by GitHub Actions.
#
#   deploy.sh deploy <image-tag>   pull + start <image-tag>, smoke test /health,
#                                  automatic rollback to the previous tag on failure
#   deploy.sh rollback [ignored]   switch back to the previously deployed tag
#
# Exit codes: 0 success, 1 deploy failed (rolled back), 2 usage/config error,
#             3 deploy AND rollback failed (manual action needed)

set -euo pipefail

readonly CONF=/etc/devops-task/deploy.conf
readonly APP_ENV_FILE=/etc/devops-task/app.env
readonly STATE_DIR=/var/lib/devops-task
readonly CONTAINER=devops-task

log() { printf '%s [deploy] %s\n' "$(date -u +%FT%TZ)" "$*"; }
die() {
	log "ERROR: $*"
	exit 2
}

[[ -r "${CONF}" ]] || die "missing ${CONF}"
# shellcheck source=/dev/null
source "${CONF}"
: "${IMAGE_REPOSITORY:?}" "${AWS_REGION:?}" "${LOG_GROUP:?}" "${HOST_PORT:?}"

current_tag() { cat "${STATE_DIR}/current_tag" 2>/dev/null || true; }
previous_tag() { cat "${STATE_DIR}/previous_tag" 2>/dev/null || true; }

start_container() {
	local tag="$1"
	docker rm -f "${CONTAINER}" >/dev/null 2>&1 || true
	docker run -d \
		--name "${CONTAINER}" \
		--restart unless-stopped \
		--publish "${HOST_PORT}:8080" \
		--env-file "${APP_ENV_FILE}" \
		--read-only \
		--cap-drop ALL \
		--security-opt no-new-privileges:true \
		--memory 256m \
		--cpus 1 \
		--stop-timeout 30 \
		--log-driver awslogs \
		--log-opt awslogs-region="${AWS_REGION}" \
		--log-opt awslogs-group="${LOG_GROUP}" \
		--log-opt awslogs-stream="${CONTAINER}-${tag}-$(date +%s)" \
		--log-opt mode=non-blocking \
		--log-opt max-buffer-size=4m \
		"${IMAGE_REPOSITORY}:${tag}" >/dev/null
}

# Waits up to 60s for /health to return 200 and for / to report the expected version.
smoke_test() {
	local tag="$1" i body
	for i in $(seq 1 30); do
		if curl -fsS -m 2 "http://127.0.0.1:${HOST_PORT}/health" >/dev/null 2>&1; then
			body=$(curl -fsS -m 2 "http://127.0.0.1:${HOST_PORT}/" || true)
			if [[ "${body}" == *"\"version\":\"${tag}\""* ]]; then
				log "smoke test passed after ${i} attempt(s): ${body}"
				return 0
			fi
		fi
		sleep 2
	done
	log "smoke test FAILED for ${tag}; last container logs:"
	docker logs --tail 50 "${CONTAINER}" 2>&1 || true
	return 1
}

switch_to() {
	local tag="$1"
	log "pulling ${IMAGE_REPOSITORY}:${tag}"
	docker pull --quiet "${IMAGE_REPOSITORY}:${tag}" >/dev/null || return 1
	log "starting ${tag}"
	start_container "${tag}" || return 1
	smoke_test "${tag}"
}

record() {
	local new="$1" old="$2"
	[[ -n "${old}" && "${old}" != "${new}" ]] && printf '%s\n' "${old}" >"${STATE_DIR}/previous_tag"
	printf '%s\n' "${new}" >"${STATE_DIR}/current_tag"
}

deploy() {
	local tag="$1" old
	[[ "${tag}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]] || die "invalid tag '${tag}'"
	old=$(current_tag)
	log "deploying ${tag} (current: ${old:-none})"

	if switch_to "${tag}"; then
		record "${tag}" "${old}"
		docker image prune -af --filter "until=168h" >/dev/null 2>&1 || true
		log "deploy of ${tag} succeeded"
		return 0
	fi

	if [[ -z "${old}" ]]; then
		log "deploy of ${tag} failed and there is no previous version to roll back to"
		exit 3
	fi
	log "deploy of ${tag} failed - rolling back to ${old}"
	if switch_to "${old}"; then
		log "rollback to ${old} succeeded"
		exit 1
	fi
	log "rollback to ${old} FAILED - manual intervention required"
	exit 3
}

rollback() {
	local cur prev
	cur=$(current_tag)
	prev=$(previous_tag)
	[[ -n "${prev}" ]] || die "no previous tag recorded"
	log "rolling back ${cur:-none} -> ${prev}"
	if switch_to "${prev}"; then
		record "${prev}" "${cur}"
		log "rollback to ${prev} succeeded"
		return 0
	fi
	log "rollback to ${prev} FAILED"
	exit 3
}

case "${1:-}" in
deploy) deploy "${2:?usage: deploy.sh deploy <tag>}" ;;
rollback) rollback ;;
*)
	echo "usage: $0 deploy <tag> | rollback" >&2
	exit 2
	;;
esac
