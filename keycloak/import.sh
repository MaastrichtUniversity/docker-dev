#!/bin/bash
set -eo pipefail

kcadm=/opt/keycloak/bin/kcadm.sh

function retry {
  local retries=$1
  shift

  local count=0
  until "$@"; do
    exit=$?
    wait=$((2 ** $count))
    count=$(($count + 1))
    if [ $count -lt $retries ]; then
      echo "Retry $count/$retries exited $exit, retrying in $wait seconds..."
      sleep $wait
    else
      echo "Retry $count/$retries exited $exit, no more retries left."
      return $exit
    fi
  done
  return 0
}

echo "Starting import"
echo "starting" > /tmp/dh_import_state

echo $RIT_ENV

echo "Login"

retry 10 "$kcadm" config credentials --server http://localhost:8080/auth --realm master --user "$KC_BOOTSTRAP_ADMIN_USERNAME" --password "$KC_BOOTSTRAP_ADMIN_PASSWORD"

echo "Disable SSL"
# Disable SSL for DEV
"$kcadm" update realms/master -s sslRequired=NONE

echo "Set the correct DEV envonment"
# Set the correct DEV envonment
sed 's/RIT_ENV/'"$RIT_ENV"'/g' /tmp/realm-export.json > /tmp/realm-export_env.json

echo "Set the correct ldap admin password envonment"
# Set the correct ldap admin password envonment
sed 's/\*\*\*\*\*\*\*\*\*\*/'"$LDAP_ADMIN_PASSWORD"'/g'  /tmp/realm-export_env.json >  /tmp/realm-export_env_pw.json


# If django realm does not yet exist load it from config
if ! "$kcadm" get realms/django >/dev/null;
then
  echo "Import Django realm"
  "$kcadm" create realms -f /tmp/realm-export_env_pw.json
fi

echo "Full Sync LDAP"
"$kcadm" create 'user-storage/10d55377-d139-4865-bd3e-1375ea079925/sync?action=triggerFullSync' -r django

echo "Setting password for Users"
usersJSON=$(cat /tmp/users.json | jq -c '.')


echo $usersJSON | jq  -r -c '.[]'  | while read userJSON; do
  userID=$(echo $userJSON | jq -r -c '.userName' )
  if "$kcadm" get users -r django -q username="${userID}" -q exact=true --fields id | jq -e 'length == 1' >/dev/null;
  then
     echo "Setting password for ${userID}"
     "$kcadm" set-password -r django --username "${userID}" --new-password 'foobar'
  else
      echo "User not found, check make sure ldap and users.json match"
      exit 1
  fi
done

echo "Full Sync LDAP"
"$kcadm" create 'user-storage/10d55377-d139-4865-bd3e-1375ea079925/sync?action=triggerFullSync' -r django

echo "Done syncing LDAP"

# We use this as a quick way of doing (poor man's) orchestration
# See dh_is_ready.sh
echo "completed" > /tmp/dh_import_state
