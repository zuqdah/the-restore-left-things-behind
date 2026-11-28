#!/usr/bin/env bash
# Builds the lab's managed instance on Microsoft's free offer, once, and leaves
# it stopped with no schedule. Re-running it against an instance that already
# exists only re-checks it and stops it.
#
# The free offer is one General Purpose instance per subscription: 720 vCore
# hours a month for twelve months, 64 GB, licence and backups included. When
# the hours run out the instance stops; it does not bill. An instance created
# WITHOUT the free offer bills about $0.61 an hour for compute alone, so this
# script refuses to leave one standing: it checks the pricing model the moment
# the instance exists, and deletes it if it is anything but Freemium.
set -euo pipefail

: "${RG:?RG is not set}"
: "${SUBNET_ID:?SUBNET_ID is not set}"
: "${LOCATION:?LOCATION is not set}"
: "${DEPLOYER_NAME:?DEPLOYER_NAME is not set}"
: "${ARM_CLIENT_ID:?ARM_CLIENT_ID is not set}"

here="$(cd "$(dirname "$0")" && pwd)"
out="${OUT_DIR:-out}"
mkdir -p "$out"

refresh_every=2400   # seconds; well inside the CLI token's lifetime
last_login=$(date +%s)
relogin_if_due() {
  if [ $(( $(date +%s) - last_login )) -ge "$refresh_every" ]; then
    "$here/az-login.sh" >/dev/null
    last_login=$(date +%s)
  fi
}

mi_field() { az sql mi show -g "$RG" -n "$name" --query "$1" -o tsv 2>/dev/null || true; }

# The guard. Anything other than Freemium is deleted before it can bill.
assert_free() {
  local model
  model=$(mi_field pricingModel)
  if [ "$model" != "Freemium" ]; then
    echo "::error::$name reports pricing model '${model:-<none>}', not Freemium. Deleting it now so it cannot bill."
    az sql mi delete -g "$RG" -n "$name" --yes --no-wait || true
    exit 1
  fi
}

wait_for_state() {
  local want="$1" limit="$2" started state
  started=$(date +%s)
  while :; do
    relogin_if_due
    state=$(mi_field state)
    echo "  $(date -u +%H:%M:%S) $name: ${state:-<not visible yet>}"
    if [ "$state" = "$want" ]; then return 0; fi
    if [ "$state" = "Failed" ]; then echo "::error::$name entered state Failed."; return 1; fi
    if [ $(( $(date +%s) - started )) -ge "$limit" ]; then
      echo "::error::$name did not reach $want within $limit seconds (last: ${state:-unknown})."
      return 1
    fi
    sleep 60
  done
}

mapfile -t existing < <(az sql mi list -g "$RG" --query "[].name" -o tsv)
if [ "${#existing[@]}" -gt 1 ]; then
  echo "::error::More than one managed instance in $RG. The free offer allows one; investigate by hand."
  exit 1
fi

if [ "${#existing[@]}" -eq 1 ]; then
  name="${existing[0]}"
  echo "Instance $name already exists; checking it rather than creating another."
else
  name="sqlmi-restore-$(openssl rand -hex 3)"
  echo "Creating $name on the free offer. The first instance in a subnet can take from half an hour to several hours."

  # The SQL administrator password is generated here, masked, and never
  # stored, printed or reused. Administration is through Entra; SQL
  # authentication stays on only so the drill can create a SQL login for its
  # linked server -- one of the objects a restore leaves behind.
  pw="$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 40)aA1!"
  echo "::add-mask::$pw"

  az sql mi create \
    --resource-group "$RG" \
    --name "$name" \
    --location "$LOCATION" \
    --subnet "$SUBNET_ID" \
    --pricing-model Freemium \
    --edition GeneralPurpose \
    --gpv2 true \
    --family Gen5 \
    --capacity 4 \
    --storage 64GB \
    --license-type LicenseIncluded \
    --backup-storage-redundancy Local \
    --public-data-endpoint-enabled true \
    --minimal-tls-version 1.2 \
    --timezone-id UTC \
    --admin-user labadmin \
    --admin-password "$pw" \
    --external-admin-principal-type Application \
    --external-admin-name "$DEPLOYER_NAME" \
    --external-admin-sid "$ARM_CLIENT_ID" \
    --no-wait \
    --output none
  unset pw

  # Check the pricing model as soon as the resource is visible -- long before
  # it is Ready and could bill.
  for _ in $(seq 1 30); do
    if [ -n "$(mi_field name)" ]; then break; fi
    sleep 20
  done
  assert_free
  echo "$name is on the free offer. Waiting for it to finish building."
fi

state=$(mi_field state)
case "$state" in
  Ready|Stopped) ;;
  *) wait_for_state Ready $(( 5 * 3600 )) ;;
esac
assert_free

# The free offer turns on a 9-to-5 weekday schedule. This lab keeps the
# instance stopped and starts it only for a drill, so the schedule goes.
if az sql mi start-stop-schedule show --mi "$name" -g "$RG" --output none 2>/dev/null; then
  az sql mi start-stop-schedule delete --mi "$name" -g "$RG" --yes --output none
  echo "Removed the default start/stop schedule."
fi
if az sql mi start-stop-schedule show --mi "$name" -g "$RG" --output none 2>/dev/null; then
  echo "::error::The start/stop schedule is still present after deleting it."
  exit 1
fi

state=$(mi_field state)
if [ "$state" != "Stopped" ]; then
  az sql mi stop --mi "$name" -g "$RG" --no-wait --output none
  wait_for_state Stopped 3600
fi

# Evidence, without identifiers: what was built and what it costs.
az sql mi show -g "$RG" -n "$name" --query "{name:name, pricingModel:pricingModel, state:state, edition:sku.tier, family:sku.family, vCores:vCores, storageSizeInGb:storageSizeInGb, isGeneralPurposeV2:isGeneralPurposeV2, licenseType:licenseType, publicDataEndpointEnabled:publicDataEndpointEnabled, backupStorageRedundancy:currentBackupStorageRedundancy}" -o json | tee "$out/instance.json"

echo "instance=$name" >> "${GITHUB_OUTPUT:-/dev/null}"
echo "$name is built, on the free offer, unscheduled and stopped."
