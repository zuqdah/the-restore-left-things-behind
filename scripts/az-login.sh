#!/usr/bin/env bash
# Signs the Azure CLI in again with a fresh GitHub OIDC token.
#
# The CLI does not renew the token azure/login exchanged at the start of the
# job, and the first build of a managed instance can take hours. Starting a
# stopped instance takes about twenty minutes. Every phase that talks to Azure
# or to SQL therefore signs in again first, so nothing -- least of all the
# step that stops the instance -- depends on a token from the start of the run.
set -euo pipefail

: "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:?not running in a job with id-token: write}"
: "${ACTIONS_ID_TOKEN_REQUEST_URL:?not running in a job with id-token: write}"
: "${ARM_CLIENT_ID:?ARM_CLIENT_ID is not set}"
: "${ARM_TENANT_ID:?ARM_TENANT_ID is not set}"
: "${ARM_SUBSCRIPTION_ID:?ARM_SUBSCRIPTION_ID is not set}"

token=$(curl -sS --fail \
  -H "Authorization: bearer ${ACTIONS_ID_TOKEN_REQUEST_TOKEN}" \
  "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=api://AzureADTokenExchange" \
  | jq -r '.value')

if [ -z "$token" ] || [ "$token" = "null" ]; then
  echo "GitHub returned no OIDC token, so the Azure CLI cannot be signed in." >&2
  exit 1
fi

az login --service-principal \
  --username "$ARM_CLIENT_ID" \
  --tenant "$ARM_TENANT_ID" \
  --federated-token "$token" \
  --output none
az account set --subscription "$ARM_SUBSCRIPTION_ID"

# Prove the login can mint what the next phase needs rather than assuming it:
# Azure Resource Manager, and the Azure SQL data plane the drill connects to.
for resource in https://management.azure.com/ https://database.windows.net/; do
  if [ -z "$(az account get-access-token --resource "$resource" --query accessToken -o tsv)" ]; then
    echo "Signed in, but no token was issued for $resource." >&2
    exit 1
  fi
done

echo "Azure CLI signed in; tokens for ARM and Azure SQL are available."
