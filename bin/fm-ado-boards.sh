#!/usr/bin/env bash
# fm-ado-boards.sh - Azure DevOps Boards & Repos integration for Firstmate.
#
# Reads config/ado.json for the configured organization, project, and team boards.
#
# Usage:
#   fm-ado-boards.sh config
#   fm-ado-boards.sh list [--team <name>] [--mine] [--state <state>] [--top <n>] [--json]
#   fm-ado-boards.sh show <work-item-id> [--json]
#   fm-ado-boards.sh intake <work-item-id> [--project <repo-name>] [--id <task-id>]
#   fm-ado-boards.sh repos [--filter <substr>]
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-win-env.sh
. "$SCRIPT_DIR/fm-win-env.sh"

FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
ADO_CFG="$CONFIG/ado.json"
ADO_RESOURCE="499b84ac-1321-427f-aa17-267ca6975798"

die() {
  printf 'fm-ado-boards.sh: %s\n' "$*" >&2
  exit 1
}

usage() {
  sed -n '2,12{s/^# \{0,1\}//;p;}' "$0"
}

[ -f "$ADO_CFG" ] || die "missing $ADO_CFG"
command -v jq >/dev/null 2>&1 || die "jq is required on PATH"
command -v az >/dev/null 2>&1 || die "az CLI is required on PATH"
command -v curl >/dev/null 2>&1 || die "curl is required on PATH"

ORG=$(jq -r '.organization' "$ADO_CFG")
PROJECT=$(jq -r '.project' "$ADO_CFG")
ENC_PROJECT=${PROJECT// /%20}

ado_bearer_token() {
  local cache="$STATE/.ado-token.json" tok tmp
  mkdir -p "$STATE"
  if [ -f "$cache" ] && [ -n "$(find "$cache" -mmin -45 -print 2>/dev/null)" ]; then
    tok=$(jq -r '.accessToken // empty' "$cache" 2>/dev/null || true)
    if [ -n "$tok" ]; then
      printf '%s' "$tok"
      return 0
    fi
  fi
  tmp="$cache.tmp.$$"
  (umask 077 && MSYS2_ARG_CONV_EXCL='*' az account get-access-token --resource "$ADO_RESOURCE" -o json > "$tmp") || {
    rm -f "$tmp"
    die "failed to obtain Azure DevOps access token from az login"
  }
  mv -f "$tmp" "$cache"
  jq -r '.accessToken' "$cache"
}

ado_wiql_items_json() { # <wiql> <top> <fields_json_array>
  local wiql=$1 top=$2 fields_json=$3 token payload wiql_res ids batch_body
  token=$(ado_bearer_token)
  payload=$(jq -cn --arg q "$wiql" '{query: $q}')
  wiql_res=$(curl -4 -fsSL -X POST \
    -H "Authorization: Bearer $token" \
    -H "Content-Type: application/json" \
    --data "$payload" \
    "$ORG/$ENC_PROJECT/_apis/wit/wiql?\$top=$top&api-version=7.1")
  ids=$(printf '%s' "$wiql_res" | jq -c '[.workItems[]?.id] | .[:200]')
  if [ "$ids" = "[]" ] || [ -z "$ids" ]; then
    printf '[]\n'
    return 0
  fi
  batch_body=$(jq -cn --argjson ids "$ids" --argjson fields "$fields_json" '{ids: $ids, fields: $fields}')
  curl -4 -fsSL -X POST \
    -H "Authorization: Bearer $token" \
    -H "Content-Type: application/json" \
    --data "$batch_body" \
    "$ORG/$ENC_PROJECT/_apis/wit/workitemsbatch?api-version=7.1" | jq '.value // []'
}

SUB=${1:-}
[ -n "$SUB" ] || { usage; exit 1; }
shift

wiql_escape() {
  printf '%s' "$1" | sed "s/'/''/g"
}

team_area_paths() {
  local team=$1 cached
  cached=$(jq -r --arg t "$team" '.boards[]? | select(.team == $t) | (.area_path // empty)' "$ADO_CFG" 2>/dev/null || true)
  if [ -n "$cached" ]; then
    printf '%s\ttrue\n' "$cached"
    return 0
  fi
  MSYS2_ARG_CONV_EXCL='*' az boards area team list --organization "$ORG" --project "$PROJECT" --team "$team" -o json 2>/dev/null \
    | jq -r '.values[]? | "\(.value)\t\(.includeChildren)"'
}

case "$SUB" in
  -h|--help|help)
    usage
    ;;
  config)
    jq . "$ADO_CFG"
    ;;
  repos)
    FILTER=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --filter) FILTER=$2; shift 2 ;;
        --filter=*) FILTER=${1#--filter=}; shift ;;
        *) die "unknown option: $1" ;;
      esac
    done
    az repos list --organization "$ORG" --project "$PROJECT" -o json \
      | jq -r --arg f "$FILTER" '.[] | select($f == "" or (.name | ascii_downcase | contains($f | ascii_downcase))) | "\(.name)\t\(.webUrl)"'
    ;;
  list)
    TEAM=""
    MINE=0
    STATE_FILTER=""
    TOP=30
    JSON_OUT=0
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --team) TEAM=$2; shift 2 ;;
        --team=*) TEAM=${1#--team=}; shift ;;
        --mine) MINE=1; shift ;;
        --state) STATE_FILTER=$2; shift 2 ;;
        --state=*) STATE_FILTER=${1#--state=}; shift ;;
        --top) TOP=$2; shift 2 ;;
        --top=*) TOP=${1#--top=}; shift ;;
        --json) JSON_OUT=1; shift ;;
        *) die "unknown option for list: $1" ;;
      esac
    done

    AREA_CLAUSE=""
    if [ -n "$TEAM" ] && [ "$TEAM" != "all" ]; then
      AREAS=$(team_area_paths "$TEAM" || true)
      if [ -n "$AREAS" ]; then
        CLAUSES=""
        while IFS=$'\t' read -r area inc; do
          [ -n "$area" ] || continue
          esc=$(wiql_escape "$area")
          if [ "$inc" = "true" ]; then
            part="[System.AreaPath] UNDER '$esc'"
          else
            part="[System.AreaPath] = '$esc'"
          fi
          CLAUSES="${CLAUSES:+$CLAUSES OR }$part"
        done <<< "$AREAS"
        [ -z "$CLAUSES" ] || AREA_CLAUSE=" AND ($CLAUSES)"
      fi
    else
      # Union of all configured boards' team area paths
      CLAUSES=""
      while IFS= read -r t; do
        [ -n "$t" ] || continue
        AREAS=$(team_area_paths "$t" || true)
        while IFS=$'\t' read -r area inc; do
          [ -n "$area" ] || continue
          esc=$(wiql_escape "$area")
          if [ "$inc" = "true" ]; then
            part="[System.AreaPath] UNDER '$esc'"
          else
            part="[System.AreaPath] = '$esc'"
          fi
          CLAUSES="${CLAUSES:+$CLAUSES OR }$part"
        done <<< "$AREAS"
      done < <(jq -r '.boards[]?.team' "$ADO_CFG")
      [ -z "$CLAUSES" ] || AREA_CLAUSE=" AND ($CLAUSES)"
    fi

    MINE_CLAUSE=""
    [ "$MINE" -eq 0 ] || MINE_CLAUSE=" AND [System.AssignedTo] = @Me"

    STATE_CLAUSE=" AND [System.State] NOT IN ('Closed', 'Done', 'Removed')"
    if [ -n "$STATE_FILTER" ]; then
      STATE_CLAUSE=" AND [System.State] = '$(wiql_escape "$STATE_FILTER")'"
    fi

    WIQL="SELECT [System.Id] FROM WorkItems WHERE [System.TeamProject] = '$(wiql_escape "$PROJECT")'${AREA_CLAUSE}${MINE_CLAUSE}${STATE_CLAUSE} ORDER BY [System.ChangedDate] DESC"
    RAW=$(ado_wiql_items_json "$WIQL" "$TOP" '["System.Id","System.WorkItemType","System.Title","System.State","System.AssignedTo","System.AreaPath"]')
    if [ "$JSON_OUT" -eq 1 ]; then
      printf '%s\n' "$RAW" | jq --argjson top "$TOP" '.[:$top]'
    else
      printf '%s\n' "$RAW" | jq -r --argjson top "$TOP" '
        .[:$top][] |
        [
          ("AB#" + (.id | tostring)),
          (.fields["System.WorkItemType"] // "-"),
          (.fields["System.State"] // "-"),
          (.fields["System.AssignedTo"].displayName // "Unassigned"),
          (.fields["System.AreaPath"] // "-"),
          (.fields["System.Title"] // "")
        ] | @tsv
      '
    fi
    ;;

  show)
    [ "$#" -ge 1 ] || die "usage: fm-ado-boards.sh show <work-item-id>... [--json]"
    JSON_OUT=0
    IDS_JSON="[]"
    for arg in "$@"; do
      case "$arg" in
        --json) JSON_OUT=1 ;;
        *)
          wid=${arg#AB#}
          wid=${wid#\#}
          case "$wid" in ''|*[!0-9]*) die "invalid work item id: $arg" ;; esac
          IDS_JSON=$(jq -cn --argjson arr "$IDS_JSON" --argjson id "$wid" '$arr + [$id]')
          ;;
      esac
    done
    [ "$IDS_JSON" != "[]" ] || die "usage: fm-ado-boards.sh show <work-item-id>... [--json]"
    TOKEN=$(ado_bearer_token)
    BATCH_BODY=$(jq -cn --argjson ids "$IDS_JSON" '{ids: $ids, fields: ["System.Id","System.WorkItemType","System.State","System.AssignedTo","System.AreaPath","System.IterationPath","System.Title","System.Description","Microsoft.VSTS.Common.AcceptanceCriteria","Microsoft.VSTS.Common.Priority"]}')
    RAW=$(curl -4 -fsSL -X POST \
      -H "Authorization: Bearer $TOKEN" \
      -H "Content-Type: application/json" \
      --data "$BATCH_BODY" \
      "$ORG/$ENC_PROJECT/_apis/wit/workitemsbatch?api-version=7.1" | jq '.value // []')
    if [ "$JSON_OUT" -eq 1 ]; then
      printf '%s\n' "$RAW"
    else
      printf '%s\n' "$RAW" | jq -r --arg org "$ORG" --arg proj "$PROJECT" '
        .[] |
        "ID:          AB#\(.id)",
        "Type:        \(.fields["System.WorkItemType"] // "-")",
        "State:       \(.fields["System.State"] // "-")",
        "Priority:    \(.fields["Microsoft.VSTS.Common.Priority"] // "-")",
        "Assigned To: \(.fields["System.AssignedTo"].displayName // "Unassigned")",
        "Area Path:   \(.fields["System.AreaPath"] // "-")",
        "Iteration:   \(.fields["System.IterationPath"] // "-")",
        "Title:       \(.fields["System.Title"] // "")",
        "URL:         \($org)/\($proj | gsub(" "; "%20"))/_workitems/edit/\(.id)",
        "Description: \(((.fields["System.Description"] // "(none)") | gsub("<[^>]+>"; " ") | gsub("[[:space:]]+"; " ")))",
        "---"
      '
    fi
    ;;

  intake)
    WID=${1:?usage: fm-ado-boards.sh intake <work-item-id> [--project <repo-name>] [--id <task-id>]}
    WID=${WID#AB#}
    WID=${WID#\#}
    shift
    REPO_NAME=""
    TASK_ID=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --project) REPO_NAME=$2; shift 2 ;;
        --project=*) REPO_NAME=${1#--project=}; shift ;;
        --id) TASK_ID=$2; shift 2 ;;
        --id=*) TASK_ID=${1#--id=}; shift ;;
        *) die "unknown option for intake: $1" ;;
      esac
    done
    TOKEN=$(ado_bearer_token)
    RAW=$(curl -4 -fsSL -H "Authorization: Bearer $TOKEN" "$ORG/$ENC_PROJECT/_apis/wit/workitems/$WID?api-version=7.1")
    TITLE=$(printf '%s' "$RAW" | jq -r '.fields["System.Title"] // ""')
    WTYPE=$(printf '%s' "$RAW" | jq -r '.fields["System.WorkItemType"] // "Item"')
    AREA=$(printf '%s' "$RAW" | jq -r '.fields["System.AreaPath"] // ""')
    if [ -z "$REPO_NAME" ]; then
      REPO_NAME=$(jq -r --arg area "$AREA" '
        first(
          .boards[]?
          | select((.area_path // "") != "" and ($area == .area_path or ($area | startswith(.area_path + "\\"))))
          | .default_repo // empty
        ) // ""
      ' "$ADO_CFG")
    fi
    [ -n "$TASK_ID" ] || TASK_ID="ab-${WID}"
    ENC_PROJ=${PROJECT// /%20}
    WI_URL="$ORG/$ENC_PROJ/_workitems/edit/$WID"
    SUMMARY="[${REPO_NAME:-ADO}] AB#$WID ($WTYPE): $TITLE"
    BODY="ADO Work Item: AB#$WID ($WI_URL)
Area Path: $AREA
Link PRs and commits with AB#$WID."
    REPO_FLAG=()
    [ -z "$REPO_NAME" ] || REPO_FLAG=(--repo "$REPO_NAME")
    FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-tasks-axi.sh" add "$TASK_ID" "$SUMMARY" "${REPO_FLAG[@]+"${REPO_FLAG[@]}"}" --body "$BODY"
    ;;

  *)
    die "unknown command: $SUB"
    ;;
esac
