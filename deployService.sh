#!/usr/bin/env bash
set -euo pipefail

key=
hostname=
service=

while getopts "k:h:s:" flag
do
    case "${flag}" in
        k) key=${OPTARG};;
        h) hostname=${OPTARG};;
        s) service=${OPTARG};;
    esac
done

if [[ -z "$key" || -z "$hostname" || -z "$service" ]]; then
    printf "\nMissing required parameter.\n"
    printf "  syntax: deployV2.sh -k <pem key file> -h <hostname> -s <service>\n\n"
    exit 1
fi

if [[ ! "$service" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    printf "\nInvalid service name: use only letters, numbers, dots, underscores, and hyphens.\n"
    exit 1
fi

if [[ ! -f "$key" ]]; then
    printf "\nSSH key file not found: %s\n\n" "$key"
    exit 1
fi

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ "$key" != /* ]]; then
    key="$(cd "$(dirname "$key")" && pwd)/$(basename "$key")"
fi

build_dir="$script_dir/build"
dist_dir="$script_dir/dist"
env_file="/home/ubuntu/.config/${service}/${service}.env"
cleanup() {
    rm -rf -- "$build_dir" "$dist_dir"
}
trap cleanup EXIT

printf "\n----> Deploying React bundle $service to $hostname with $key\n"

# Build the frontend and bundle the backend plus its PM2 configuration.
printf "\n----> Building the deployment package\n"
cd "$script_dir"
rm -rf -- "$build_dir" "$dist_dir"
npm ci
npm run build
mkdir -p "$build_dir/public"
cp -R "$dist_dir/." "$build_dir/public/"
cp service/index.js service/database.js service/*.json "$build_dir/"
cp ecosystem.config.cjs "$build_dir/"

# Fail before replacing the remote app if its secret or runtime setup is missing.
printf "\n----> Checking the EC2 runtime and MongoDB settings\n"
ssh -i "$key" "ubuntu@$hostname" bash -i -s -- "$service" <<'ENDSSH'
set -euo pipefail
service="$1"
env_file="/home/ubuntu/.config/${service}/${service}.env"

if [[ ! -r "$env_file" ]] || ! grep -qE '^[[:space:]]*MONGO_URL[[:space:]]*=[^[:space:]]+' "$env_file"; then
    printf "Missing readable MONGO_URL in %s\n" "$env_file" >&2
    exit 1
fi

if [[ "$(stat -c '%U' "$env_file")" != "ubuntu" \
    || "$(stat -c '%a' "$env_file")" != "600" \
    || "$(stat -c '%a' "$(dirname "$env_file")")" != "700" ]]; then
    printf "Set %s ownership to ubuntu and permissions to 600; its directory must be 700.\n" "$env_file" >&2
    exit 1
fi

if ! command -v node >/dev/null || ! command -v npm >/dev/null || ! command -v pm2 >/dev/null; then
    printf "Node.js, npm, and PM2 must be available to the ubuntu user.\n" >&2
    exit 1
fi

node -e 'const [major, minor] = process.versions.node.split(".").map(Number); if (major < 20 || (major === 20 && minor < 6)) { console.error("Node.js 20.6 or newer is required for --env-file."); process.exit(1); }'
ENDSSH

# Copy to a staging directory so a failed upload doesn't erase the current app.
printf "\n----> Uploading the deployment package\n"
ssh -i "$key" "ubuntu@$hostname" bash -i -s -- "$service" <<'ENDSSH'
set -euo pipefail
service="$1"
staging_dir="$HOME/services/${service}.staging"
rm -rf -- "$staging_dir"
mkdir -p -- "$staging_dir"
ENDSSH
scp -r -i "$key" "$build_dir/." "ubuntu@$hostname:services/${service}.staging/"

# Install packages in the staging copy so a dependency failure leaves the live app untouched.
printf "\n----> Installing backend dependencies in staging\n"
ssh -i "$key" "ubuntu@$hostname" bash -i -s -- "$service" <<'ENDSSH'
set -euo pipefail
service="$1"
cd "$HOME/services/${service}.staging"
npm ci --omit=dev
ENDSSH

# Activate the uploaded files, then create or update the PM2 process.
printf "\n----> Activating the service on EC2\n"
ssh -i "$key" "ubuntu@$hostname" bash -i -s -- "$service" <<'ENDSSH'
set -euo pipefail
service="$1"
app_dir="$HOME/services/${service}"
staging_dir="$HOME/services/${service}.staging"
backup_dir="$HOME/services/${service}.previous"

rm -rf -- "$backup_dir"
if [[ -d "$app_dir" ]]; then
    mv -- "$app_dir" "$backup_dir"
fi
mv -- "$staging_dir" "$app_dir"

cd "$app_dir"
DEPLOY_SERVICE="$service" pm2 startOrRestart ecosystem.config.cjs --update-env
pm2 save
rm -rf -- "$backup_dir"
ENDSSH
