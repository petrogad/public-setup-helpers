#!/usr/bin/env bash
set -euo pipefail

MC_DIR="/root"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

echo "=== Minecraft Server Automation Installer ==="
echo ""

# Check running as root
if [[ $EUID -ne 0 ]]; then
    echo "Error: This script must be run as root"
    exit 1
fi

# Install dependencies
echo "Installing dependencies..."
apt-get update -qq
apt-get install -y -qq jq curl git > /dev/null

# Install mcrcon from source if not already present
if ! command -v mcrcon &> /dev/null; then
    echo "Installing mcrcon from source..."
    apt-get install -y -qq gcc make > /dev/null
    git clone https://github.com/Tiiffi/mcrcon.git /tmp/mcrcon 2>/dev/null || true
    make -C /tmp/mcrcon
    cp /tmp/mcrcon/mcrcon /usr/local/bin/
    rm -rf /tmp/mcrcon
fi

# Create directory structure
echo "Creating directory structure..."
mkdir -p "${MC_DIR}/backups"
mkdir -p "${MC_DIR}/scripts"

# Copy scripts
echo "Installing scripts..."
cp "${SCRIPT_DIR}/scripts/mc-update.sh" "${MC_DIR}/scripts/mc-update.sh"
cp "${SCRIPT_DIR}/scripts/mc" "${MC_DIR}/scripts/mc"
chmod +x "${MC_DIR}/scripts/mc-update.sh"
chmod +x "${MC_DIR}/scripts/mc"

# Symlink mc CLI
ln -sf "${MC_DIR}/scripts/mc" /usr/local/bin/mc

# Copy systemd units
echo "Installing systemd units..."
cp "${SCRIPT_DIR}/systemd/minecraft.service" /etc/systemd/system/
cp "${SCRIPT_DIR}/systemd/minecraft-update.service" /etc/systemd/system/
cp "${SCRIPT_DIR}/systemd/minecraft-update.timer" /etc/systemd/system/
systemctl daemon-reload

# Setup .env
if [[ ! -f "${MC_DIR}/.env" ]]; then
    echo ""
    read -rp "Discord Webhook URL: " discord_url
    read -rp "RCON Password: " rcon_pass
    read -rp "Min RAM [1G]: " ram_min
    ram_min="${ram_min:-1G}"
    read -rp "Max RAM [2G]: " ram_max
    ram_max="${ram_max:-2G}"
    read -rp "Backup retention days [7]: " retention
    retention="${retention:-7}"

    cat > "${MC_DIR}/.env" <<EOF
DISCORD_WEBHOOK_URL=${discord_url}
RCON_PASSWORD=${rcon_pass}
MC_RAM_MIN=${ram_min}
MC_RAM_MAX=${ram_max}
BACKUP_RETENTION_DAYS=${retention}
EOF
    chmod 600 "${MC_DIR}/.env"
    echo ".env created"
else
    echo ".env already exists, skipping"
fi

# Enable RCON in server.properties if it exists
if [[ -f "${MC_DIR}/server.properties" ]]; then
    source "${MC_DIR}/.env"
    echo "Configuring RCON in server.properties..."
    sed -i 's/^enable-rcon=.*/enable-rcon=true/' "${MC_DIR}/server.properties"
    sed -i 's/^rcon\.port=.*/rcon.port=25575/' "${MC_DIR}/server.properties"
    sed -i "s/^rcon\.password=.*/rcon.password=${RCON_PASSWORD}/" "${MC_DIR}/server.properties"

    # Add RCON settings if they don't exist
    grep -q '^enable-rcon=' "${MC_DIR}/server.properties" || echo "enable-rcon=true" >> "${MC_DIR}/server.properties"
    grep -q '^rcon\.port=' "${MC_DIR}/server.properties" || echo "rcon.port=25575" >> "${MC_DIR}/server.properties"
    grep -q '^rcon\.password=' "${MC_DIR}/server.properties" || echo "rcon.password=${RCON_PASSWORD}" >> "${MC_DIR}/server.properties"
fi

# Detect current version
echo "Detecting current Minecraft version..."
manifest=$(curl -sf "https://launchermeta.mojang.com/mc/game/version_manifest.json" || true)
if [[ -n "$manifest" ]]; then
    latest=$(echo "$manifest" | jq -r '.latest.release')
    echo "$latest" > "${MC_DIR}/.current-version"
    echo "Current version set to: ${latest}"
else
    echo "Warning: Could not fetch version manifest. Run 'mc update' after install."
fi

# First-time setup: download server.jar and accept EULA
if [[ ! -f "${MC_DIR}/server.jar" ]]; then
    echo "First install detected — downloading server.jar..."
    if [[ -n "$manifest" ]]; then
        version_url=$(echo "$manifest" | jq -r --arg v "$latest" \
            '.versions[] | select(.id == $v) | .url')
        version_detail=$(curl -sf "$version_url") || { echo "Error: Failed to fetch version detail"; exit 1; }
        jar_url=$(echo "$version_detail" | jq -r '.downloads.server.url')
        jar_sha1=$(echo "$version_detail" | jq -r '.downloads.server.sha1')

        curl -sf -o "${MC_DIR}/server.jar" "$jar_url" || { echo "Error: Failed to download server.jar"; exit 1; }

        if [[ -n "$jar_sha1" && "$jar_sha1" != "null" ]]; then
            actual_sha1=$(sha1sum "${MC_DIR}/server.jar" | awk '{print $1}')
            if [[ "$actual_sha1" != "$jar_sha1" ]]; then
                rm -f "${MC_DIR}/server.jar"
                echo "Error: SHA1 mismatch"; exit 1
            fi
            echo "SHA1 verified"
        fi
        echo "Downloaded server.jar for ${latest}"
    else
        echo "Error: Cannot download server.jar without version manifest"
        exit 1
    fi
fi

# Accept EULA
if [[ ! -f "${MC_DIR}/eula.txt" ]] || ! grep -q 'eula=true' "${MC_DIR}/eula.txt"; then
    echo ""
    read -rp "Accept Minecraft EULA? (https://aka.ms/MinecraftEULA) [y/N]: " accept_eula
    if [[ "$accept_eula" =~ ^[Yy]$ ]]; then
        echo "eula=true" > "${MC_DIR}/eula.txt"
        echo "EULA accepted"
    else
        echo "EULA not accepted — server will not start until eula.txt contains eula=true"
    fi
fi

# Stop any existing screen sessions
if screen -list 2>/dev/null | grep -q minecraft; then
    echo ""
    echo "WARNING: Found a running screen session for Minecraft."
    read -rp "Stop the screen session and switch to systemd? [y/N]: " stop_screen
    if [[ "$stop_screen" =~ ^[Yy]$ ]]; then
        screen -S minecraft -X quit || true
        echo "Screen session stopped"
    fi
fi

# Enable and start services
echo "Enabling services..."
systemctl enable minecraft.service
systemctl enable minecraft-update.timer

echo ""
read -rp "Start Minecraft server now? [y/N]: " start_now
if [[ "$start_now" =~ ^[Yy]$ ]]; then
    systemctl start minecraft
    systemctl start minecraft-update.timer
    echo "Server started!"
fi

echo ""
echo "=== Installation Complete ==="
echo ""
echo "Verify with:"
echo "  mc status          - Check server status"
echo "  mc logs            - View live logs"
echo "  mc version         - Show current version"
echo "  systemctl list-timers - Check update timer"
echo ""
echo "Quick commands:"
echo "  mc start / stop / restart"
echo "  mc backup / update / console"
