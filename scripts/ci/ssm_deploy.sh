#!/usr/bin/env bash
#
# ssm_deploy.sh - used by .github/workflows/deploy.yml.
#
# 1. finds the running EC2 instance tagged Project=$PROJECT, Environment=$ENVIRONMENT
# 2. runs the SSM document "$PROJECT-deploy-$ENVIRONMENT" (deploy | rollback)
# 3. waits for the result and prints the on-host output
# 4. smoke-tests the public endpoint (/health and the version on /)
# 5. if that external check fails after a deploy, triggers a rollback and fails
#
# Required env: ENVIRONMENT, ACTION, IMAGE_TAG, PROJECT (+ AWS credentials)

set -euo pipefail

: "${ENVIRONMENT:?}" "${ACTION:?}" "${IMAGE_TAG:?}" "${PROJECT:?}"
readonly DOCUMENT="${PROJECT}-deploy-${ENVIRONMENT}"

log() { printf '::notice::%s\n' "$*"; }
err() { printf '::error::%s\n' "$*"; }

read -r INSTANCE_ID PUBLIC_DNS < <(
	aws ec2 describe-instances \
		--filters "Name=tag:Project,Values=${PROJECT}" \
		"Name=tag:Environment,Values=${ENVIRONMENT}" \
		"Name=instance-state-name,Values=running" \
		--query 'Reservations[0].Instances[0].[InstanceId,PublicDnsName]' \
		--output text
)
if [[ -z "${INSTANCE_ID}" || "${INSTANCE_ID}" == "None" ]]; then
	err "no running instance found for ${PROJECT}/${ENVIRONMENT}"
	exit 1
fi
APP_URL="http://${PUBLIC_DNS}/"
echo "app_url=${APP_URL}" >>"${GITHUB_OUTPUT:-/dev/null}"
log "target instance ${INSTANCE_ID} (${APP_URL})"

# Runs the deploy document and waits for it. Prints the on-host output.
# Returns 0 only if the command finished with status Success.
run_document() {
	local action="$1" tag="$2" command_id status i
	command_id=$(aws ssm send-command \
		--document-name "${DOCUMENT}" \
		--instance-ids "${INSTANCE_ID}" \
		--parameters "Action=${action},ImageTag=${tag}" \
		--comment "GitHub run ${GITHUB_RUN_ID:-local}: ${action} ${tag}" \
		--query 'Command.CommandId' --output text)
	log "SSM command ${command_id}: ${action} ${tag}"

	status="Pending"
	for i in $(seq 1 60); do
		sleep 5
		status=$(aws ssm get-command-invocation --command-id "${command_id}" \
			--instance-id "${INSTANCE_ID}" --query 'Status' --output text 2>/dev/null || echo "Pending")
		case "${status}" in
		Pending | InProgress | Delayed) continue ;;
		*) break ;;
		esac
	done
	echo "SSM status after ~$((i * 5))s: ${status}"

	echo "::group::on-host output (${action})"
	aws ssm get-command-invocation --command-id "${command_id}" --instance-id "${INSTANCE_ID}" \
		--query '[StandardOutputContent,StandardErrorContent]' --output text || true
	echo "::endgroup::"

	[[ "${status}" == "Success" ]]
}

# External smoke test: /health must return 200 and / must report the tag.
external_smoke_test() {
	local expected="$1" i body
	for i in $(seq 1 12); do
		if curl -fsS -m 5 "${APP_URL}health" >/dev/null; then
			body=$(curl -fsS -m 5 "${APP_URL}" || true)
			echo "GET / -> ${body}"
			if [[ "${expected}" == "any" || "${body}" == *"\"version\":\"${expected}\""* ]]; then
				return 0
			fi
		fi
		sleep 5
	done
	return 1
}

if [[ "${ACTION}" == "rollback" ]]; then
	run_document rollback none || {
		err "rollback failed on the instance"
		exit 1
	}
	external_smoke_test any || {
		err "service unhealthy after rollback"
		exit 1
	}
	log "rollback completed"
	exit 0
fi

if ! run_document deploy "${IMAGE_TAG}"; then
	err "deploy of ${IMAGE_TAG} failed on the instance; deploy.sh has restored the previous version"
	exit 1
fi

if external_smoke_test "${IMAGE_TAG}"; then
	log "deployed ${IMAGE_TAG} to ${ENVIRONMENT}: ${APP_URL}"
	{
		echo "### Deployed \`${IMAGE_TAG}\` to ${ENVIRONMENT}"
		echo "- instance: \`${INSTANCE_ID}\`"
		echo "- url: ${APP_URL}"
	} >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
	exit 0
fi

err "external smoke test failed for ${IMAGE_TAG} - rolling back"
run_document rollback none || err "automatic rollback FAILED - manual action required"
exit 1
