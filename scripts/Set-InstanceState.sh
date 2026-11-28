#!/usr/bin/env bash
# Starts or stops the lab's managed instance and waits until it gets there.
#
#   Set-InstanceState.sh start   -- for a drill
#   Set-InstanceState.sh stop    -- after a drill, and nightly
#
# Either way it first checks the instance is still on the free offer. It never
# deletes anything here: a kept instance that is somehow not Freemium is a
# finding for a human, so the script stops it (stopped, it bills no compute)
# and fails.
set -euo pipefail

action="${1:?usage: Set-InstanceState.sh start|stop}"
: "${RG:?RG is not set}"

here="$(cd "$(dirname "$0")" && pwd)"
out="${OUT_DIR:-out}"
mkdir -p "$out"

mapfile -t names < <(az sql mi list -g "$RG" --query "[].name" -o tsv)
if [ "${#names[@]}" -ne 1 ]; then
  echo "::error::Expected exactly one managed instance in $RG, found ${#names[@]}. Run Build first."
  exit 1
fi
name="${names[0]}"

field() { az sql mi show -g "$RG" -n "$name" --query "$1" -o tsv; }

model=$(field pricingModel)
if [ "$model" != "Freemium" ]; then
  echo "::error::$name reports pricing model '$model', not Freemium. Stopping it and failing."
  az sql mi stop --mi "$name" -g "$RG" --no-wait --output none || true
  exit 1
fi

case "$action" in
  start) want=Ready; verb=start ;;
  stop)  want=Stopped; verb=stop ;;
  *) echo "usage: Set-InstanceState.sh start|stop" >&2; exit 2 ;;
esac

state=$(field state)
echo "$name is $state; wanted $want."
if [ "$state" != "$want" ]; then
  # A stop or start that is already in progress cannot be issued twice.
  case "$state" in
    Starting|Stopping) ;;
    *) az sql mi "$verb" --mi "$name" -g "$RG" --no-wait --output none ;;
  esac

  started=$(date +%s)
  last_login=$started
  limit=$(( 90 * 60 ))
  while :; do
    if [ $(( $(date +%s) - last_login )) -ge 2400 ]; then
      "$here/az-login.sh" >/dev/null
      last_login=$(date +%s)
    fi
    state=$(field state)
    echo "  $(date -u +%H:%M:%S) $state"
    if [ "$state" = "$want" ]; then break; fi
    # A stop requested while a start is still finishing is rejected; ask again.
    if [ "$want" = "Stopped" ] && [ "$state" = "Ready" ]; then
      az sql mi stop --mi "$name" -g "$RG" --no-wait --output none || true
    fi
    if [ $(( $(date +%s) - started )) -ge "$limit" ]; then
      echo "::error::$name did not reach $want within $(( limit / 60 )) minutes (last: $state)."
      exit 1
    fi
    sleep 30
  done
  echo "$name reached $want after $(( $(date +%s) - started )) s."
  echo "{\"action\":\"$action\",\"seconds\":$(( $(date +%s) - started ))}" > "$out/instance-$action.json"
fi

{
  echo "name=$name"
  echo "fqdn=$(field fullyQualifiedDomainName)"
} >> "${GITHUB_OUTPUT:-/dev/null}"
