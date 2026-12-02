#!/usr/bin/env bash
# Copyright (c) Innofactor Plc & AUTHORS
# SPDX-License-Identifier: BSD-3-Clause
#
set -e
mkdir -p "${LOG_PATH}"
SCRIPT_ACTION="${1}"
# Keep these functions in this script: existing copied Azure DevOps pipelines
# download az-deploy.sh with a fixed script list and must not need a new helper.
validation_options() {
  SKIPPED_VALIDATION="${SKIPPED_VALIDATION:-warn}"
  case "${SKIPPED_VALIDATION}" in warn|fail|ignore) ;; *)
    echo 'skipped_validation must be warn, fail or ignore.' >&2; return 1;; esac
  # Accept input spelling independent of CLI casing, but pass the documented enum.
  case "$(printf '%s' "${VALIDATION_LEVEL-}" | tr '[:upper:]' '[:lower:]')" in
    '') validation_level='default';;
    provider) validation_level='Provider';;
    providernorbac) validation_level='ProviderNoRbac';;
    template) validation_level='Template';;
    *) echo 'validation_level must be Provider, ProviderNoRbac or Template.' >&2; return 1;;
  esac
  diagnostics_file="${LOG_PATH}/validation-diagnostics.json"
  printf '%s\n' '{"count":0,"codes":[],"items":[],"skippedCount":0,"deployments":[],"unresolvedSkippedCount":0,"incomplete":false}' > "${diagnostics_file}"
  validation_blocked=false
  validation_reason=''
}
# JSON on stdin; diagnostics may be at the root or under properties. Keep every
# code, not just coverage limitations; do not treat benign diagnostics as skips.
read_diagnostics() {
  local raw="${LOG_PATH}/${1}-diagnostics-input.json"
  cat > "${raw}"
  # Reject corrupt shapes explicitly rather than losing evidence in a jq pipe.
  if ! jq -e '
    type == "object" and
    ([.diagnostics, .properties.diagnostics] | all(.[];
      . == null or (type == "array" and all(.[]; type == "object" and
        (.code | type == "string") and
        (.target | . == null or type == "string") and
        (.message | . == null or type == "string")))))' "${raw}" >/dev/null 2>&1; then
    return 1
  fi
  if ! jq --arg source "${1}" '
    def skipped: . == "NestedDeploymentShortCircuited" or
      . == "NestedDeploymentSkippedFromInternalExpansion" or . == "ShortCircuitedResourceId";
    [(.diagnostics[]?, .properties.diagnostics[]?) | {
      source: $source, code: (.code // "Unknown"), target: (.target // null),
      deploymentName: (
        if (.target // "" | test("/deployments/"; "i")) then
          (.target | capture("/deployments/(?<name>[^/]+)"; "i").name)
        elif (.code != "ShortCircuitedResourceId") and (.target // "" | test("^[^/]+$")) then .target
        else ((.message // "" | capture("(?:template deployment|nested deployment|deployment|template) [\u0027\u0022](?<name>[^\u0027\u0022]+)[\u0027\u0022]"; "i").name) // null) end),
      skippedValidation: (.code | skipped)
    }]' "${raw}" > "${LOG_PATH}/${1}-diagnostics.json.tmp"; then
    rm -f "${LOG_PATH}/${1}-diagnostics.json.tmp"
    return 1
  fi
  mv "${LOG_PATH}/${1}-diagnostics.json.tmp" "${LOG_PATH}/${1}-diagnostics.json"
}
collect_diagnostics() {
  local files=() file
  for file in "${LOG_PATH}/validate-diagnostics.json" "${LOG_PATH}/what-if-diagnostics.json"; do
    if test -f "${file}"; then files+=("${file}"); fi
  done
  if [ "${#files[@]}" -eq 0 ]; then return 0; fi
  if ! jq -s '
    add as $items |
    [$items[] | select(.skippedValidation)] as $skips |
    {count: ($items | length), codes: ([$items[].code] | unique), items: $items,
     skippedCount: ($skips | length),
     deployments: ([$skips[].deploymentName | select(. != null)] | unique),
     unresolvedSkippedCount: ([$skips[] | select(.deploymentName == null)] | length),
     incomplete: ($skips | length > 0)}' "${files[@]}" > "${diagnostics_file}.tmp"; then
    rm -f "${diagnostics_file}.tmp"
    return 1
  fi
  mv "${diagnostics_file}.tmp" "${diagnostics_file}"
  validation_blocked=false
  validation_reason=''
  if [ "${SKIPPED_VALIDATION}" = fail ] && [ "$(jq -r '.incomplete' "${diagnostics_file}")" = true ]; then
    validation_blocked=true
    validation_reason='Validation coverage was skipped.'
  fi
}
# Keep this short section sorted before long diffs so comment truncation cannot
# hide the incomplete-plan banner. The artifact always retains the full list.
report_diagnostics() {
  local md="${LOG_PATH}/step_00_validation.md" n banner incomplete
  collect_diagnostics || return 1
  # With no diagnostics and no new inputs, keep the old comment unchanged.
  if [ "$(jq -r '.count' "${diagnostics_file}")" -eq 0 ] && \
     [ "${validation_level}" = default ] && [ "${SKIPPED_VALIDATION}" = warn ]; then
    rm -f "${md}"
    return 0
  fi
  n=$(jq '.deployments | length' "${diagnostics_file}")
  incomplete=$(jq -r '.incomplete' "${diagnostics_file}")
  {
    printf '## Validation coverage\n\nValidation level: `%s`; skipped validation policy: `%s`.\n\n' "${validation_level}" "${SKIPPED_VALIDATION}"
    if [ "${incomplete}" = true ]; then
      banner='plan incomplete: validation coverage was skipped'
      printf '**%s**\n\n' "${banner}"
      if [ "${n}" -gt 0 ]; then
        printf '%s nested deployments were not validated.\n\n' "${n}"
      fi
      printf 'Counts may be partial; absence of a change is not proof of validation.\n\n'
    fi
    jq -r '
      def safe: .[:256] | gsub("[\\r\\n\\t]"; " ") | @html |
        gsub("`"; "&#96;") | gsub("\\["; "&#91;") | gsub("\\]"; "&#93;") |
        gsub("\\("; "&#40;") | gsub("\\)"; "&#41;") | .[:200];
      "Diagnostics: \(.count); skipped-validation diagnostics: \(.skippedCount); resource-level or unresolved skip diagnostics: \(.unresolvedSkippedCount).", "",
      (.items[:100][] | "- `\(.source | safe)` / `\(.code | safe)` — `\((.deploymentName // .target // "unknown target") | safe)`"),
      (if .count > 100 then "First 100 diagnostics shown; see the JSON artifact for the complete list." else empty end)' "${diagnostics_file}"
  } > "${md}"
  if test -n "${GITHUB_STEP_SUMMARY-}"; then
    cat "${md}" >> "${GITHUB_STEP_SUMMARY}"
  elif test -n "${TF_BUILD-}"; then
    echo "##vso[task.uploadsummary]${md}"
  fi
  if [ "${incomplete}" = true ] && [ "${SKIPPED_VALIDATION}" != ignore ]; then
    if test -n "${TF_BUILD-}"; then
      echo "##[warning]${banner}"
    else
      echo "::warning::${banner}"
    fi
  fi
}
# An explicit level must never silently become an ineffective setting.
validation_level_args() {
  validation_args=()
  if [ "${validation_level}" != default ]; then
    if ! "$@" --help 2>&1 | grep -q -- '--validation-level'; then
      echo "This Azure CLI command does not support --validation-level: $*" >&2
      return 1
    fi
    validation_args=(--validation-level "${validation_level}")
  fi
}
validation_options
if [ "${SCRIPT_ACTION}" = validate ]; then
  rm -f "${LOG_PATH}/validate-diagnostics.json" "${LOG_PATH}/what-if-diagnostics.json" \
    "${LOG_PATH}/whatif-summary.json" "${LOG_PATH}/step_00_validation.md"
fi
log="${LOG_PATH}/step_${LOG_ORDER}_${LOG_NAME}.log"
trap 'error $? $LINENO "$BASH_COMMAND" $log' ERR
trap cleanup EXIT
# Azure DevOps colours everything after a run of three or more asterisks in
# a diff block as a comment, so a masked value ("*******") garbles the rest
# of the what-if. Replace each "*" in such a run with the lookalike U+2217.
diff_safe() {
  perl -CSD -pe 's/(\*{3,})/"\x{2217}" x length($1)/ge'
}
cleanup() {
  if test -z "${TF_BUILD-}"; then
    echo '::endgroup::'
  fi
}
error() {
  local msg
  msg="Error on or near line $(("${2}" + 1)) (exit code ${1})"
  msg+=" in ${LOG_NAME/_/ } at $(date '+%Y-%m-%d %H:%M:%S')"
  if test -n "${TF_BUILD-}"; then
    echo "##[error]${msg}"
  else
    echo "::error::${msg}"
  fi
  log_output "${4}" "${msg}" "${3}"
  exit "${1}"
}
log_output() {
  local data=''
  local errors=''
  local json_object=''
  local output=''
  local summary=''
  local warnings=''
  if test -f "${1}"; then
    if [ "${SCRIPT_ACTION}" = 'what-if' ]; then
      data=$(
        sed -r 's/^([[:space:]]+)([-+~x])[[:space:]]/\2\1/g' "${1}" | \
        sed -e 's/^~/!/g' | diff_safe
      )
    else
      data=$(sed '/^{$/,$d' "${1}")
      data="${data//${SOURCE_PATH}/}"
      json_object=$(sed -n '/^{$/,$p' "${1}")
      warnings=$(echo "${data}" | sed -n -e '/) : Warning /p')
      warnings="${warnings//WARNING: /}"
      errors=$(echo "${data}" | sed -n '/^ERROR: /,$p')
      errors="${errors//ERROR: /}"
    fi
  fi
  if test -n "${errors}" || test -n "${2}"; then
    if [ "${SCRIPT_ACTION}" = 'validate' ]; then
      summary="The ${LOG_NAME/_/ } failed. ${2}❗"
    else
      summary="${2}"
    fi
    if test -n "${3}"; then
      summary+='\n\nCommand that failed:\n\n```text\n'
      summary+="$(eval echo "${3}")"
      summary+='\n```'
    fi
  elif [ "${SCRIPT_ACTION}" = 'validate' ] && \
       test -z "${json_object}" && \
       test -z "${warnings}"
  then
    summary="The ${LOG_NAME/_/ } failed. No output found❗"
  elif [ "${SCRIPT_ACTION}" != 'validate' ] && \
       test -z "${data}" && \
       test -z "${json_object}" && \
       test -z "${warnings}"
  then
    summary="No output found❗"
  fi
  if test -n "${summary}"; then
    summary="\n\n${summary}"
  fi
  case "${SCRIPT_ACTION}" in
    validate) output="## Deployment validate${summary}";;
    *)        output="${summary}";;
  esac
  if [ "${SCRIPT_ACTION}" = 'what-if' ] && test -n "${data}"; then
    if [ ${#data} -gt 5000 ]; then
      output+='\n\n<details><summary>Click for details</summary>'
    fi
    output+='\n\n```diff\n'
    output+="${data}\n"
    output+='```'
    if [ ${#data} -gt 5000 ]; then
      output+='\n\n</details>'
    fi
  fi
  if test -n "${warnings}"; then
    output+='\n\n:warning: **WARNINGS**:\n\n```text\n'
    output+="${warnings}\n"
    output+='```'
  fi
  if test -n "${errors}"; then
    output+='\n\n:x: **ERRORS**:\n\n```text\n'
    output+="${errors}\n"
    output+='```'
  fi
  if test -n "${json_object}"; then
    output+='\n\n<details><summary>Click for details</summary>\n'
    output+='\n```json\n'
    output+="${json_object}\n"
    output+='```\n\n</details>'
  fi
  echo -e "${output}" > "${1/.log/.md}"
  if [ "${SCRIPT_ACTION}" = 'validate' ]; then
    local from_code=''
    if [[ "${json_object}" == '{'* ]]; then
      from_code=$(
        echo "${json_object}" | \
          jq -r '(.properties.providers // []) | map(.namespace) | join(",")'
      )
      echo "Resource providers discovered by ${LOG_NAME}:"
      echo "${from_code}"
    fi
    local list=''
    if [ "$(echo "${IN_PROVIDERS}" | tr '[:upper:]' '[:lower:]')" = 'disable' ]; then
      list=''
    elif test -n "${IN_PROVIDERS}" && test -n "${from_code}"; then
      list="${IN_PROVIDERS},${from_code}"
    elif test -n "${IN_PROVIDERS}"; then
      list=$IN_PROVIDERS
    elif test -n "${from_code}"; then
      list=$from_code
    fi
    echo "Set output providers='${list}'"
    if test -n "${TF_BUILD-}"; then
      echo "##vso[task.setvariable variable=providers;isOutput=true]${list}"
    else
      echo "providers=${list}" >> "$GITHUB_OUTPUT"
    fi
  fi
}
# The plan's what-if summary as a machine-readable file (whatif-summary.json in
# the logs folder), so automation such as an approval gate can read what the
# plan will do without parsing az CLI text. The same shape in stack and
# classic mode. A successful request can still have incomplete coverage;
# diagnostics and validationComplete report that separately from request status.
# An unreadable result gives error and no counts, never zero counts.
summary_file="${LOG_PATH}/whatif-summary.json"
summary_note=''
# Records the summary file as the whatif_summary output.
summary_output() {
  if test -n "${TF_BUILD-}"; then
    echo "##vso[task.setvariable variable=whatif_summary;isOutput=true]${summary_file}"
  else
    echo "whatif_summary=${summary_file}" >> "${GITHUB_OUTPUT:-/dev/null}"
  fi
}
summary_error() {
  if ! jq -n --arg mode "${1}" --arg scope "${IN_SCOPE}" --arg error "${2}" \
    --slurpfile diagnosticData "${diagnostics_file}" --arg level "${validation_level}" \
    --arg policy "${SKIPPED_VALIDATION}" \
    '{schemaVersion: 1, mode: $mode, scope: $scope, error: $error,
      diagnostics: $diagnosticData[0], validationLevel: $level, skippedValidation: $policy,
      validationComplete: null}' > "${summary_file}.tmp"; then
    rm -f "${summary_file}.tmp"
    return 1
  fi
  mv "${summary_file}.tmp" "${summary_file}"
  summary_output
}
# Reads a normalised change list on stdin ([{t: changeType, id, p: potential}])
# and writes the summary. The remaining arguments are jq --arg/--argjson pairs
# for: mode, stack, settings, deterministic, blocked, reason.
write_summary() {
  jq --arg scope "${IN_SCOPE}" --arg bicep "${BICEP_SELECTED-}" \
     --arg note "${summary_note}" --slurpfile diagnosticData "${diagnostics_file}" \
     --arg level "${validation_level}" --arg policy "${SKIPPED_VALIDATION}" \
     --argjson validationBlocked "${validation_blocked}" --arg validationReason "${validation_reason}" "$@" '
    $diagnosticData[0] as $diagnostics |
    def n(t): [.[] | select(.t == t)] | length;
    def ids(t): [.[] | select(.t == t) | .id];
    def known: ["create", "modify", "delete", "detach", "deploy", "unsupported", "nochange", "ignore", "noeffect"];
    {
      schemaVersion: 1,
      mode: $mode,
      scope: $scope,
      counts: {
        create: n("create"),
        modify: n("modify"),
        delete: n("delete"),
        deletePotential: ([.[] | select(.t == "delete" and .p)] | length),
        detach: n("detach"),
        detachPotential: ([.[] | select(.t == "detach" and .p)] | length),
        deploy: n("deploy"),
        unsupported: n("unsupported"),
        unchanged: n("nochange"),
        ignore: n("ignore"),
        noEffect: n("noeffect"),
        other: ([.[] | select(.t as $t | known | index($t) | not)] | length)
      },
      deletes: ids("delete"),
      detaches: ids("detach"),
      unsupported: ids("unsupported"),
      deterministic: $deterministic,
      blocked: ($blocked or $validationBlocked),
      blockedReason: (if $reason != "" then $reason elif $validationBlocked then $validationReason else null end),
      diagnostics: $diagnostics,
      validationLevel: $level,
      skippedValidation: $policy,
      validationComplete: ($diagnostics.incomplete | not),
      stack: $stack,
      stackSettings: $settings,
      bicepVersion: (if $bicep == "" then null else $bicep end),
      note: (if $note == "" then null else $note end)
    }' > "${summary_file}.tmp" || true
  # jq on empty input (a failed step before it) writes nothing and succeeds,
  # so check the result itself before publishing it.
  if ! jq -e '.schemaVersion == 1 and (.counts | type) == "object"' "${summary_file}.tmp" >/dev/null 2>&1; then
    rm -f "${summary_file}.tmp"
    return 1
  fi
  mv "${summary_file}.tmp" "${summary_file}"
  summary_output
}
if [ "${SCRIPT_ACTION}" = 'what-if' ]; then
  rm -f "${summary_file}"
fi
if test -z "${TF_BUILD-}"; then
  echo "::group::Output"
fi
if [[ "${IN_TEMPLATE}" == 'http'* ]]; then
  file="${IN_TEMPLATE##*/}"
  if ! test -f "${file}"; then
    echo "Download ${IN_TEMPLATE}"
    HTTP_CODE=$(curl -sSL --retry 4 --output "${file}" \
      --write-out "%{response_code}" "${IN_TEMPLATE}"
    )
    if [ "${HTTP_CODE}" -lt 200 ] || [ "${HTTP_CODE}" -gt 299 ]; then
      if test -n "${TF_BUILD-}"; then
        echo "##[error]Unable to get ${file}! Response code: ${HTTP_CODE}"
      else
        echo "::error::Unable to get ${file}! Response code: ${HTTP_CODE}"
      fi
      exit 1
    fi
  fi
  IN_TEMPLATE="${file}"
fi
if [[ "${IN_TEMPLATE_PARAMS}" == 'http'* ]]; then
  uri="${IN_TEMPLATE_PARAMS%% *}"
  file="${file##*/}"
  if ! test -f "${file}"; then
    echo "Download ${IN_TEMPLATE_PARAMS}"
    HTTP_CODE=$(curl -sSL --retry 4 --output "${file}" \
      --write-out "%{response_code}" "${uri}"
    )
    if [ "${HTTP_CODE}" -lt 200 ] || [ "${HTTP_CODE}" -gt 299 ]; then
      if test -n "${TF_BUILD-}"; then
        echo "##[error]Unable to get ${file}! Response code: ${HTTP_CODE}"
      else
        echo "::error::Unable to get ${file}! Response code: ${HTTP_CODE}"
      fi
      exit 1
    fi
  fi
  IN_TEMPLATE_PARAMS="${file}"
fi
# Bicep CLI version: see bicep-version.sh. A plan uses the latest release; a
# deployment uses the version its plan used, or stops and asks for a new plan.
if [[ "${IN_TEMPLATE}" == *'.bicep' ]] || [[ "${IN_TEMPLATE_PARAMS%% *}" == *'.bicepparam' ]]; then
  # shellcheck source=bicep-version.sh
  source "$(dirname "${BASH_SOURCE[0]}")/bicep-version.sh"
  if ! select_bicep; then
    if test -n "${TF_BUILD-}"; then
      echo "##[error]${BICEP_ERROR}"
    else
      echo "::error::${BICEP_ERROR}"
    fi
    printf '%s\n' "## Bicep CLI" "" "${BICEP_ERROR}❗" > "${log/.log/.md}"
    exit 1
  fi
  echo "Bicep CLI ${BICEP_SELECTED}" >> "${log}"
fi
# Select the subscription before anything uses it (see azure-subscription.sh).
# With a service connection scoped to a management group, AzureCLI@2 signs in
# at tenant level and this is where the subscription is selected.
if test -n "${SUBSCRIPTION_ID-}"; then
  # shellcheck source=azure-subscription.sh
  source "$(dirname "${BASH_SOURCE[0]}")/azure-subscription.sh"
  if ! select_subscription "${SUBSCRIPTION_ID}"; then
    if test -n "${TF_BUILD-}"; then
      echo "##[error]${SUBSCRIPTION_ERROR}"
    else
      echo "::error::${SUBSCRIPTION_ERROR}"
    fi
    printf '%s\n' "## Azure subscription" "" "${SUBSCRIPTION_ERROR}❗" > "${log/.log/.md}"
    exit 1
  fi
fi
# Deployment stacks (opt-in: DEPLOYMENT_MODE=stack). The what-if and the
# deployment run as a stack; validate (and provider discovery) is unchanged.
# Unmanaged resources are detached by default (STACK_ACTION_ON_UNMANAGE),
# and a plan fails when the stack would delete a resource that is not listed
# in STACK_APPROVED_DELETES, or when deletes are possible but not determinable.
if [ "${DEPLOYMENT_MODE:-deployment}" = 'stack' ] && \
   { [ "${SCRIPT_ACTION}" = 'what-if' ] || [ "${SCRIPT_ACTION}" = 'create' ]; }; then
  nl=$'\n'
  md="${log/.log/.md}"
  stack_fail() {
    if test -n "${TF_BUILD-}"; then
      echo "##[error]${1}"
    else
      echo "::error::${1}"
    fi
    printf '%s\n' "## Deployment stack${nl}${nl}${1}❗${2:+${nl}${nl}${2}}" > "${md}"
    exit 1
  }
  # The plan records its stack settings (stack_settings output); a deployment
  # must use exactly those, like the Bicep version, or it was never planned.
  check_plan_settings() {
    local current="${1}"
    if [ "${SCRIPT_ACTION}" = 'what-if' ]; then
      if test -n "${TF_BUILD-}"; then
        echo "##vso[task.setvariable variable=stack_settings;isOutput=true]${current}"
      else
        echo "stack_settings=${current}" >> "${GITHUB_OUTPUT:-/dev/null}"
      fi
      return 0
    fi
    local planned="${PLAN_STACK_SETTINGS-}"
    if [[ "${planned}" == *'$('* ]]; then
      planned=''
    fi
    if test -n "${planned}" && [ "${planned}" != "${current}" ]; then
      stack_fail "The deployment settings (${current}) differ from the settings the plan used (${planned}). Run the plan again with the settings you deploy with."
    elif test -z "${planned}" && [ "${current}" != 'deployment' ]; then
      stack_fail "A stack deployment needs the settings the plan used (the plan's stack_settings output), so that only a planned stack is deployed. Pass it to the deployment (plan_stack_settings)."
    fi
  }
  stack_fallback=''
  if [ "${IN_SCOPE}" = 'tenant' ]; then
    stack_fallback='Deployment stacks are not available at tenant scope.'
  elif [[ "${IN_TEMPLATE}" == *'.bicep' ]] && \
       az bicep build --file "${IN_TEMPLATE}" --stdout 2>/dev/null | \
         jq -e 'has("extensions") or has("imports")' >/dev/null 2>&1; then
    stack_fallback='The template uses Bicep extensions, which deployment stacks do not support.'
  fi
  if test -n "${stack_fallback}"; then
    msg="${stack_fallback} Using a standard deployment instead."
    if test -n "${TF_BUILD-}"; then
      echo "##[warning]${msg}"
    else
      echo "::warning::${msg}"
    fi
    echo "${msg}" >> "${log}"
    summary_note="${msg}"
    check_plan_settings 'deployment'
  else
    if ! az stack-whatif --help >/dev/null 2>&1; then
      stack_fail 'This Azure CLI has no stack-whatif command. Deployment stacks need a newer Azure CLI.'
    fi
    repo="${BUILD_REPOSITORY_NAME:-${GITHUB_REPOSITORY##*/}}"
    stack_name="${STACK_NAME:-${repo}}"
    stack_name=$(printf '%s' "${stack_name}" | tr -c 'A-Za-z0-9._()-' '-' | cut -c1-90)
    unmanage="${STACK_ACTION_ON_UNMANAGE:-detachAll}"
    deny="${STACK_DENY_SETTINGS_MODE:-none}"
    sub_id="${SUBSCRIPTION_ID:-$(az account show --query id -o tsv)}"
    stack_args=()
    case "${IN_SCOPE}" in
      group)
        stack_scope='group'
        stack_id="/subscriptions/${sub_id}/resourceGroups/${IN_RESOURCE_GROUP}"
        stack_args+=(--resource-group "${IN_RESOURCE_GROUP}");;
      mg)
        stack_scope='mg'
        stack_id="/providers/Microsoft.Management/managementGroups/${IN_MANAGEMENT_GROUP}"
        stack_args+=(--management-group-id "${IN_MANAGEMENT_GROUP}" --location "${IN_LOCATION}");;
      *)
        stack_scope='sub'
        stack_id="/subscriptions/${sub_id}"
        stack_args+=(--location "${IN_LOCATION}");;
    esac
    stack_id+="/providers/Microsoft.Resources/deploymentStacks/${stack_name}"
    template_args=()
    if [[ "${IN_TEMPLATE}" == 'http'* ]]; then
      template_args+=(--template-uri "${IN_TEMPLATE}")
    elif [[ "${IN_TEMPLATE}" == '/subscriptions/'* ]]; then
      template_args+=(--template-spec "${IN_TEMPLATE}")
    else
      template_args+=(--template-file "${IN_TEMPLATE}")
    fi
    if test -n "${IN_TEMPLATE_PARAMS}"; then
      read -ra param_args <<< "${IN_TEMPLATE_PARAMS}"
      template_args+=(--parameters "${param_args[@]}")
    fi
    common=(--action-on-unmanage "${unmanage}" --deny-settings-mode "${deny}")
    echo "Stack ${stack_id} (action on unmanage: ${unmanage}, deny settings: ${deny})" | tee -a "${log}"
    check_plan_settings "stack;id=${stack_id};unmanage=${unmanage};deny=${deny}"

    # One what-if result, read twice: as text for the comment, and as JSON
    # (a plain read, not a second evaluation) for the delete gate.
  stack_whatif_gate() {
    result_name=$(printf '%s' "${stack_name}-whatif-${RUN_ID}" | cut -c1-90)
    scope_args=("${stack_args[@]}")
    if [ "${stack_scope}" = 'sub' ]; then
      scope_args=()
    elif [ "${stack_scope}" = 'mg' ]; then
      scope_args=(--management-group-id "${IN_MANAGEMENT_GROUP}")
    fi
    validation_level_args az stack-whatif "${stack_scope}" create || return 1
    stack_cmd=(az stack-whatif "${stack_scope}" create "${validation_args[@]}" --name "${result_name}" --stack-id "${stack_id}" "${template_args[@]}" "${common[@]}" "${stack_args[@]}" --retention-interval PT1H --no-color)
    echo "Run: ${stack_cmd[*]}"
    # set -e does not apply inside the caller's if, so check the command here.
    if ! "${stack_cmd[@]}" 1> >(tee -a "${log}") 2> >(tee -a "${log}" >&2); then
      az stack-whatif "${stack_scope}" delete --name "${result_name}" "${scope_args[@]}" --yes >/dev/null 2>&1 || true
      printf '%s\n' "## Deployment stack${nl}${nl}The stack what-if failed, so the deletes cannot be checked❗${nl}${nl}\`\`\`text${nl}$(sed -n '/ERROR/,$p' "${log}")${nl}\`\`\`" > "${md}"
      if [ "${SCRIPT_ACTION}" = 'what-if' ]; then
        summary_error stack 'The stack what-if failed.'
      fi
      if test -n "${TF_BUILD-}"; then
        echo "##[error]The stack what-if failed."
      else
        echo "::error::The stack what-if failed."
      fi
      return 1
    fi
    text=$(sed -n '/^Resource and property changes/,$p' "${log}")
    json=$(az stack-whatif "${stack_scope}" show --name "${result_name}" "${scope_args[@]}" --no-pretty-print -o json)
    az stack-whatif "${stack_scope}" delete --name "${result_name}" "${scope_args[@]}" --yes >/dev/null 2>&1 || true
    # Never pass the gate on a result that is missing or incomplete.
    wi_state=$(jq -r '.properties.provisioningState // empty' <<< "${json}" 2>/dev/null || true)
    if [ "$(printf '%s' "${wi_state}" | tr '[:upper:]' '[:lower:]')" != 'succeeded' ] || \
       ! jq -e '(.properties.changes.resourceChanges | type) == "array" and (.properties.error == null)' <<< "${json}" >/dev/null 2>&1; then
      printf '%s\n' "## Deployment stack${nl}${nl}The stack what-if result is missing or incomplete (state: ${wi_state:-none}), so the deletes cannot be checked❗" > "${md}"
      if [ "${SCRIPT_ACTION}" = 'what-if' ]; then
        summary_error stack "The stack what-if result is missing or incomplete (state: ${wi_state:-none})."
      fi
      if test -n "${TF_BUILD-}"; then
        echo "##[error]Stack what-if result missing or incomplete (state: ${wi_state:-none})."
      else
        echo "::error::Stack what-if result missing or incomplete (state: ${wi_state:-none})."
      fi
      return 1
    fi

    printf '%s\n' "${json}" > "${LOG_PATH}/what-if-result.json"
    if ! read_diagnostics what-if <<< "${json}" || ! report_diagnostics; then
      summary_error stack 'The what-if diagnostics could not be read.'
      return 1
    fi
    if [ "${validation_blocked}" = true ]; then
      gate_validation="${validation_reason}"
    else
      gate_validation=''
    fi
    count() { jq -r --arg t "${1}" '[.properties.changes.resourceChanges[]? | select(.changeType == $t)] | length' <<< "${json}"; }
    n_create=$(count create); n_modify=$(count modify); n_delete=$(count delete)
    n_detach=$(count detach); n_unsupported=$(count unsupported); n_nochange=$(count noChange)
    n_adopt=$(jq -r '[.properties.changes.resourceChanges[]? | select(.changeType != "create" and .managementStatusChange.before == "notManaged" and .managementStatusChange.after == "managed")] | length' <<< "${json}")
    nondeterministic=$(jq -r '[.properties.diagnostics[]? | select(.code == "ShortCircuitedResourceId")] | length' <<< "${json}")
    deletes=$(jq -r '.properties.changes.resourceChanges[]? | select(.changeType == "delete") | .id' <<< "${json}")
    detaches=$(jq -r '.properties.changes.resourceChanges[]? | select(.changeType == "detach") | .id' <<< "${json}")

    unapproved=''
    if test -n "${deletes}"; then
      approved=''
      if test -n "${STACK_APPROVED_DELETES-}" && test -f "${STACK_APPROVED_DELETES}"; then
        approved=$(jq -r '.[]' "${STACK_APPROVED_DELETES}" | tr '[:upper:]' '[:lower:]')
      fi
      while read -r id; do
        if ! grep -qxF "$(printf '%s' "${id}" | tr '[:upper:]' '[:lower:]')" <<< "${approved}"; then
          unapproved+="- \`${id}\`${nl}"
        fi
      done <<< "${deletes}"
    fi

    head="**Stack \`${stack_name}\`**: ${n_create} to create, ${n_modify} to modify, **${n_delete} to delete**, ${n_detach} to detach, ${n_unsupported} unsupported, ${n_nochange} unchanged. Action on unmanage: \`${unmanage}\`, deny settings: \`${deny}\`."
    notes=''
    if test -n "${deletes}"; then
      notes+="${nl}${nl}:x: **Resources the stack would delete:**${nl}${nl}$(sed 's/^/- `/; s/$/`/' <<< "${deletes}")"
    fi
    if test -n "${detaches}"; then
      notes+="${nl}${nl}:warning: **Resources the stack would stop managing (detach, not deleted):**${nl}${nl}$(sed 's/^/- `/; s/$/`/' <<< "${detaches}")"
    fi
    if [ "${nondeterministic}" -gt 0 ] && { test -n "${deletes}" || test -n "${detaches}"; }; then
      notes+="${nl}${nl}:information_source: These lists can include resources whose names are only known at deploy time (${n_unsupported} unsupported in this plan). The what-if cannot match them to the template, so it reports them as leaving the stack even when the deployment keeps managing them."
    fi
    if [ "${n_adopt}" -gt 0 ]; then
      notes+="${nl}${nl}:information_source: ${n_adopt} existing resources will be adopted into the stack. Until the stack has been deployed once, the property changes below can include values that Azure set itself, such as provider defaults or tags added by policy."
    fi
    gate="${gate_validation}"
    if test -n "${unapproved}"; then
      gate="The stack would delete resources that are not approved in \`${STACK_APPROVED_DELETES:-STACK_APPROVED_DELETES (not set)}\`:${nl}${nl}${unapproved}"
    elif [ "${nondeterministic}" -gt 0 ] && [ "${unmanage}" != 'detachAll' ]; then
      gate="The what-if result is not deterministic (${n_unsupported} unsupported resources), so it cannot show every resource the stack might delete with \`${unmanage}\`. Use \`detachAll\`, or make those resource names known at plan time."
    fi
    if [ "${nondeterministic}" -gt 0 ] && [ "${unmanage}" = 'detachAll' ]; then
      notes+="${nl}${nl}:information_source: Azure reports this result as not deterministic (${n_unsupported} unsupported resources). With \`detachAll\` nothing can be deleted, so this is shown for information."
    fi
    if [ "${SCRIPT_ACTION}" = 'what-if' ]; then
      jq '[.properties.changes.resourceChanges[]? | {
            t: ((.changeType // "") | ascii_downcase),
            id: (.id // .symbolicName // ""),
            p: (((.changeCertainty // "") | ascii_downcase) == "potential")
          }]' <<< "${json}" | write_summary \
        --arg mode stack \
        --argjson stack "$(jq -n --arg name "${stack_name}" --arg id "${stack_id}" '{name: $name, id: $id}')" \
        --argjson settings "$(jq -n --arg u "${unmanage}" --arg d "${deny}" '{actionOnUnmanage: $u, denySettingsMode: $d}')" \
        --argjson deterministic "$([ "${nondeterministic}" -eq 0 ] && echo true || echo false)" \
        --argjson blocked "$(test -n "${gate}" && echo true || echo false)" \
        --arg reason "${gate}" || \
        summary_error stack 'The what-if summary could not be written.'
    fi
    diff=$(sed -r 's/^([[:space:]]+)([-+~xv!=])[[:space:]]/\2\1/g' <<< "${text}" | sed -e 's/^~/!/g' | diff_safe)
    body="${head}${notes}"
    if test -n "${gate}"; then
      body=":no_entry: ${gate}${nl}${nl}${body}"
    fi
    details="${nl}${nl}\`\`\`diff${nl}${diff}${nl}\`\`\`"
    if [ ${#diff} -gt 5000 ]; then
      details="${nl}${nl}<details><summary>Click for details</summary>${details}${nl}${nl}</details>"
    fi
    printf '%s\n' "${body}${details}" > "${md}"
    if test -n "${gate}"; then
      # Annotations use only fixed text, not untrusted gate/resource strings.
      msg='Deployment stack blocked: unapproved or undeterminable deletes.'
      if [ "${validation_blocked}" = true ]; then
        msg='Deployment stack blocked: validation coverage was skipped.'
      fi
      if test -n "${TF_BUILD-}"; then
        echo "##[error]${msg}"
      else
        echo "::error::${msg}"
      fi
      return 1
    fi
    return 0
  }

    if [ "${SCRIPT_ACTION}" = 'what-if' ]; then
      if stack_whatif_gate; then
        exit 0
      fi
      exit 1
    fi

    # create. With a delete mode the gate runs again on the current state just
    # before the deployment: the plan can be old, and resources change.
    if [ "${unmanage}" != 'detachAll' ]; then
      echo "Action on unmanage is ${unmanage}: checking deletes again before deploying"
      if ! stack_whatif_gate; then
        exit 1
      fi
    fi
    if [ "${SCRIPT_ACTION}" = 'create' ]; then
      stack_cmd=(az stack "${stack_scope}" create --name "${stack_name}" "${template_args[@]}" "${common[@]}" "${stack_args[@]}" --yes)
      echo "Run: ${stack_cmd[*]}"
      "${stack_cmd[@]}" 1> >(tee -a "${log}") 2> >(tee -a "${log}" >&2)
      printf '%s\n' "## Deployment stack${nl}${nl}Stack \`${stack_name}\` deployed (action on unmanage: \`${unmanage}\`, deny settings: \`${deny}\`) ✅" >> "${md}"
      exit 0
    fi
  fi
fi
if [ "${DEPLOYMENT_MODE:-deployment}" != 'stack' ]; then
  if [ "${SCRIPT_ACTION}" = 'what-if' ]; then
    if test -n "${TF_BUILD-}"; then
      echo "##vso[task.setvariable variable=stack_settings;isOutput=true]deployment"
    else
      echo "stack_settings=deployment" >> "${GITHUB_OUTPUT:-/dev/null}"
    fi
  elif [ "${SCRIPT_ACTION}" = 'create' ] && test -n "${PLAN_STACK_SETTINGS-}" && \
       [[ "${PLAN_STACK_SETTINGS}" != *'$('* ]] && [ "${PLAN_STACK_SETTINGS}" != 'deployment' ]; then
    msg="The plan was made as a deployment stack (${PLAN_STACK_SETTINGS}), but this deployment is a standard deployment. Run the plan again with the settings you deploy with."
    if test -n "${TF_BUILD-}"; then
      echo "##[error]${msg}"
    else
      echo "::error::${msg}"
    fi
    printf '%s\n' "## Deployment" "" "${msg}❗" > "${log/.log/.md}"
    exit 1
  fi
fi
validation_args=()
if [ "${SCRIPT_ACTION}" = what-if ] || [ "${SCRIPT_ACTION}" = validate ]; then
  validation_level_args az deployment "${IN_SCOPE}" "${SCRIPT_ACTION}"
fi
cmd="az deployment ${IN_SCOPE} ${SCRIPT_ACTION}"
if [ "${#validation_args[@]}" -gt 0 ]; then cmd+=" ${validation_args[*]}"; fi
cmd+=" --name ${LOG_NAME}_${RUN_ID}"
if [[ "${IN_TEMPLATE}" == 'http'* ]]; then
  cmd+=" --template-uri ${IN_TEMPLATE}"
elif [[ "${IN_TEMPLATE}" == '/subscriptions/'* ]]; then
  cmd+=" --template-spec ${IN_TEMPLATE}"
else
  cmd+=" --template-file ${IN_TEMPLATE}"
fi
if test -n "${IN_TEMPLATE_PARAMS}"; then
  cmd+=" --parameters ${IN_TEMPLATE_PARAMS}"
fi
if ! [ "${IN_SCOPE}" = 'group' ]; then
  cmd+=" --location ${IN_LOCATION}"
fi
if [ "${IN_SCOPE}" = 'mg' ]; then
  cmd+=" --management-group-id ${IN_MANAGEMENT_GROUP}"
fi
if [ "${IN_SCOPE}" = 'group' ]; then
  cmd+=" --resource-group ${IN_RESOURCE_GROUP}"
fi
base_cmd="${cmd}"
case "${IN_SEVERITY}" in
  ERROR)   cmd+=' --only-show-errors';;
  VERBOSE) cmd+=' --verbose';;
  DEBUG)   cmd+=' --debug';;
esac
case "${SCRIPT_ACTION}" in
  create)   cmd+=' --no-prompt true';;
  validate) cmd+=' --no-prompt true -o json';;
  what-if)  cmd+=' --exclude-change-types Ignore NoChange --no-prompt true';;
esac
echo "Run: ${cmd}"
# Keep Azure's original text review and ResourceIdOnly summary observations.
# FullResourcePayloads changes Deploy into Modify/NoChange and would silently
# change version-1 counts and existing callers' approval-gate outcomes.
result_file="${LOG_PATH}/${SCRIPT_ACTION}-result.json"
if [ "${SCRIPT_ACTION}" = validate ]; then
  eval "${cmd}" > "${result_file}" 2> >(tee -a "${log}" >&2)
  cat "${result_file}" | tee -a "${log}"
  if ! read_diagnostics validate < "${result_file}" || ! report_diagnostics; then
    summary_error classic 'The validate diagnostics could not be read.'
    if [ "${SKIPPED_VALIDATION}" = fail ]; then exit 1; fi
  fi
else
  eval "${cmd}" 1> >(tee -a "${log}") 2> >(tee -a "${log}" >&2)
fi
log_output "${log}" '' ''
if [ "${SCRIPT_ACTION}" = validate ] && [ "${validation_blocked}" = true ]; then
  jq -n --slurpfile diagnosticData "${diagnostics_file}" --arg level "${validation_level}" \
    --arg policy "${SKIPPED_VALIDATION}" \
    '{schemaVersion: 1, error: "Validation skipped; what-if not run.", blocked: true,
      blockedReason: "Validation coverage was skipped.", validationComplete: false,
      diagnostics: $diagnosticData[0], validationLevel: $level, skippedValidation: $policy}' > "${summary_file}.tmp"
  mv "${summary_file}.tmp" "${summary_file}"
  summary_output
  exit 1
fi
if [ "${SCRIPT_ACTION}" = 'what-if' ]; then
  json_cmd="${base_cmd} --no-prompt true --no-pretty-print --result-format ResourceIdOnly --only-show-errors -o json"
  echo "Run: ${json_cmd}"
  json=''
  if ! eval "${json_cmd}" > "${result_file}"; then
    : > "${result_file}"
  fi
  json=$(cat "${result_file}")
  wi_state=$(jq -r '.status // empty' <<< "${json}" 2>/dev/null || true)
  if [ "$(printf '%s' "${wi_state}" | tr '[:upper:]' '[:lower:]')" = 'succeeded' ] && \
     jq -e 'def changes: type == "array" and all(.[];
       type == "object" and (.changeType | . == null or type == "string") and
       (.resourceId | . == null or type == "string"));
       (.changes | changes) and (.potentialChanges == null or (.potentialChanges | changes)) and (.error == null)' \
       "${result_file}" >/dev/null 2>&1 && \
     read_diagnostics what-if < "${result_file}" && report_diagnostics; then
    # Newer API versions list changes that depend on deploy-time conditions
    # separately, as potentialChanges.
    jq '[(.changes[] | {c: ., p: false}), (.potentialChanges[]? | {c: ., p: true})] | map({
          t: ((.c.changeType // "") | ascii_downcase),
          id: (.c.resourceId // ""),
          p: .p
        })' <<< "${json}" | write_summary \
      --arg mode classic --argjson stack null --argjson settings null \
      --argjson deterministic "$(jq '[.diagnostics[]? | select(.code == "ShortCircuitedResourceId")] | length == 0' "${result_file}")" \
      --argjson blocked false --arg reason '' || \
      summary_error classic 'The what-if summary could not be written.'
  else
    msg="The what-if summary file could not be made (what-if JSON state: ${wi_state:-none})."
    if test -n "${TF_BUILD-}"; then
      echo "##[warning]${msg}"
    else
      echo "::warning::${msg}"
    fi
    summary_error classic "${msg}"
    # An unreadable result cannot establish validation coverage in strict mode.
    if [ "${SKIPPED_VALIDATION}" = fail ]; then exit 1; fi
  fi
  if [ "${validation_blocked}" = true ]; then exit 1; fi
fi
