#!/usr/bin/env bash
# Asks Azure -- not Terraform's state -- whether the lab is back to its resting
# state: the instance stopped and still on the free offer, no comparison
# database, no NSG rule or firewall rule admitting anyone. An empty answer to
# any query fails the check: "nothing found" from a query that did not run is
# not the same as nothing there.
set -euo pipefail
: "${RG:?RG is not set}"

fail=0
q() { az "$@" -o tsv; }

mi=$(q sql mi list -g "$RG" --query "[0].name")
if [ -z "$mi" ]; then echo "::error::No managed instance found in $RG."; exit 1; fi
state=$(q sql mi show -g "$RG" -n "$mi" --query state)
model=$(q sql mi show -g "$RG" -n "$mi" --query pricingModel)
echo "instance: $state, pricing model $model"
[ "$state" = "Stopped" ] || { echo "::error::The instance is $state, not Stopped."; fail=1; }
[ "$model" = "Freemium" ] || { echo "::error::The instance is not on the free offer ($model)."; fail=1; }

server=$(q sql server list -g "$RG" --query "[0].name")
if [ -z "$server" ]; then echo "::error::No comparison server found in $RG."; exit 1; fi
dbs=$(q sql db list -g "$RG" -s "$server" --query "length([?name!='master'])")
rules=$(q sql server firewall-rule list -g "$RG" -s "$server" --query "length(@)")
echo "comparison server: $dbs user database(s), $rules firewall rule(s)"
[ "$dbs" = "0" ] || { echo "::error::The comparison database still exists."; fail=1; }
[ "$rules" = "0" ] || { echo "::error::A firewall rule still admits a client."; fail=1; }

nsg_rules=$(q network nsg rule list -g "$RG" --nsg-name nsg-sqlmi --query "length([?name=='allow-runner-public-endpoint'])")
echo "runner rule on the instance's NSG: $nsg_rules"
[ "$nsg_rules" = "0" ] || { echo "::error::The runner's NSG rule is still present."; fail=1; }

exit $fail
