#!/usr/bin/env bash
set -euo pipefail

MC_DIR="/root"
BACKUP_DIR="${MC_DIR}/backups"
VERSION_FILE="${MC_DIR}/.current-version"
MANIFEST_URL="https://launchermeta.mojang.com/mc/game/version_manifest.json"

# Load env if not already set
if [[ -z "${DISCORD_WEBHOOK_URL:-}" ]]; then
    source "${MC_DIR}/.env"
fi

send_discord() {
    local message="$1"
    curl -s -H "Content-Type: application/json" \
        -d "{\"content\": \"$message\"}" \
        "$DISCORD_WEBHOOK_URL" > /dev/null 2>&1 || true
}

cleanup_on_error() {
    local err_msg="$1"
    send_discord "❌ Minecraft update failed: ${err_msg}"
    exit 1
}

trap 'cleanup_on_error "Unexpected error on line $LINENO"' ERR

# Fetch latest release version from Mojang
manifest=$(curl -sf "$MANIFEST_URL") || cleanup_on_error "Failed to fetch version manifest"
latest_version=$(echo "$manifest" | jq -r '.latest.release')

if [[ -z "$latest_version" || "$latest_version" == "null" ]]; then
    cleanup_on_error "Could not parse latest version from manifest"
fi

# Compare with current version
current_version=""
if [[ -f "$VERSION_FILE" ]]; then
    current_version=$(cat "$VERSION_FILE")
fi

if [[ "$latest_version" == "$current_version" ]]; then
    echo "Already on latest version: ${latest_version}"
    exit 0
fi

echo "Update available: ${current_version:-unknown} → ${latest_version}"
send_discord "🔄 New Minecraft version **${latest_version}** detected. Starting update..."

# Warn players if server is running
if systemctl is-active --quiet minecraft; then
    mcrcon -H 127.0.0.1 -P 25575 -p "$RCON_PASSWORD" \
        "say §e[Server] Updating to ${latest_version} in 5 minutes! Server will restart." \
        "say §e[Server] Please find a safe spot!" || true
    sleep 300
    systemctl stop minecraft
    # Give the server a moment to fully shut down
    sleep 5
else
    echo "Server not running, skipping player warning"
fi

# Backup
mkdir -p "$BACKUP_DIR"
backup_file="${BACKUP_DIR}/backup-$(date +%F-%H%M).tar.gz"
echo "Creating backup: ${backup_file}"

backup_targets=()
for item in world server.properties banned-players.json whitelist.json ops.json; do
    if [[ -e "${MC_DIR}/${item}" ]]; then
        backup_targets+=("$item")
    fi
done

if [[ ${#backup_targets[@]} -gt 0 ]]; then
    tar -czf "$backup_file" -C "$MC_DIR" "${backup_targets[@]}"
else
    cleanup_on_error "No files found to backup"
fi

# Delete old backups
find "$BACKUP_DIR" -name "backup-*.tar.gz" -mtime +${BACKUP_RETENTION_DAYS:-7} -delete

# Get server.jar download URL from version detail JSON
version_url=$(echo "$manifest" | jq -r --arg v "$latest_version" \
    '.versions[] | select(.id == $v) | .url')

if [[ -z "$version_url" || "$version_url" == "null" ]]; then
    cleanup_on_error "Could not find version detail URL for ${latest_version}"
fi

version_detail=$(curl -sf "$version_url") || cleanup_on_error "Failed to fetch version detail"
jar_url=$(echo "$version_detail" | jq -r '.downloads.server.url')
jar_sha1=$(echo "$version_detail" | jq -r '.downloads.server.sha1')

if [[ -z "$jar_url" || "$jar_url" == "null" ]]; then
    cleanup_on_error "Could not find server.jar download URL"
fi

# Download new server.jar
echo "Downloading server.jar for ${latest_version}..."
curl -sf -o "${MC_DIR}/server.jar.tmp" "$jar_url" || cleanup_on_error "Failed to download server.jar"

# Verify SHA1 if available
if [[ -n "$jar_sha1" && "$jar_sha1" != "null" ]]; then
    actual_sha1=$(sha1sum "${MC_DIR}/server.jar.tmp" | awk '{print $1}')
    if [[ "$actual_sha1" != "$jar_sha1" ]]; then
        rm -f "${MC_DIR}/server.jar.tmp"
        cleanup_on_error "SHA1 mismatch: expected ${jar_sha1}, got ${actual_sha1}"
    fi
    echo "SHA1 verified"
fi

mv "${MC_DIR}/server.jar.tmp" "${MC_DIR}/server.jar"

# Update version file
echo "$latest_version" > "$VERSION_FILE"

# Start server
systemctl start minecraft

echo "Update complete: ${latest_version}"
send_discord "✅ Minecraft server updated to **${latest_version}** and restarted successfully!"
