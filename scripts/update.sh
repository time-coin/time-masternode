#!/bin/bash
# Usage:
#   sudo ./update.sh [mainnet|testnet|both]        — build + deploy update
#   sudo ./update.sh resync [mainnet|testnet|both] — recover node stuck on deep fork
# Default network: both

# Ensure cargo is in PATH (sudo doesn't inherit user's PATH).
# install-masternode.sh installs Rust to /root/.cargo/, so check there first.
for CARGO_HOME in /root "$HOME" ; do
    if [ -f "$CARGO_HOME/.cargo/env" ]; then
        source "$CARGO_HOME/.cargo/env"
        break
    fi
done
export PATH="/root/.cargo/bin:$HOME/.cargo/bin:$PATH"

# Derive service name from network
service_name() {
    [[ "$1" == "testnet" ]] && echo "timetd" || echo "timed"
}

# Recover a node stuck on a deep fork:
#   1. Reset BFT finality lock (clears the guard that blocks deep rollbacks)
#   2. Roll back to genesis and resync from whitelisted peers
# The daemon must be running — these are RPC calls.
do_resync() {
    local net="$1"
    local flag=""
    [[ "$net" == "testnet" ]] && flag="--testnet"
    local svc
    svc=$(service_name "$net")

    echo "==> Recovering $net from deep fork..."

    if ! systemctl is-active --quiet "$svc"; then
        echo "    $svc is not running — starting it..."
        systemctl start "$svc"
        sleep 5
    fi

    echo "    Resetting finality lock to 0..."
    time-cli $flag resetfinalitylock 0

    echo "    Rolling back to genesis and resyncing from whitelisted peers..."
    time-cli $flag resyncfromwhitelist 0

    echo "==> $net resync initiated. Node will rebuild from genesis via whitelisted peers."
    echo "    Monitor progress: journalctl -u $svc -f"
}

if [[ "$1" == "resync" ]]; then
    NETWORK="${2:-both}"
    for NET in mainnet testnet; do
        [[ "$NETWORK" != "both" && "$NETWORK" != "$NET" ]] && continue
        do_resync "$NET"
    done
    exit 0
fi

NETWORK="${1:-both}"

cd ~/time-masternode
# Discard any local modifications (e.g. CRLF line-ending differences that
# confuse git stash) and pull cleanly.
git checkout -- .
git pull origin main
# NOTE: git replaces this file on pull, but bash keeps reading the copy it
# already opened. Changes to this script take effect on the NEXT update.
PULL_RC=$?
if [ "$PULL_RC" -ne 0 ]; then
    echo "!! git pull failed (exit $PULL_RC) - aborting; running node(s) left untouched." >&2
    exit 1
fi
git log -1

# Build and verify BEFORE touching the running node(s). A commit that fails
# to build must never take a node down: abort and leave the old binary running.
#cargo clean
if ! cargo build --profile release-fast --bin timed --bin time-cli; then
    echo "!! cargo build failed - aborting; running node(s) left untouched." >&2
    exit 1
fi
NEW_TIMED=~/time-masternode/target/release-fast/timed
NEW_CLI=~/time-masternode/target/release-fast/time-cli
for BIN in "$NEW_TIMED" "$NEW_CLI"; do
    if [ ! -x "$BIN" ] || ! "$BIN" --help >/dev/null 2>&1; then
        echo "!! $BIN is missing or does not run - aborting; running node(s) left untouched." >&2
        exit 1
    fi
done
# Stage next to the destination so the final swap is an atomic rename.
if ! install -m 755 "$NEW_TIMED" /usr/local/bin/timed.new ||
   ! install -m 755 "$NEW_CLI" /usr/local/bin/time-cli.new; then
    rm -f /usr/local/bin/timed.new /usr/local/bin/time-cli.new
    echo "!! could not stage new binaries - aborting; running node(s) left untouched." >&2
    exit 1
fi

systemctl stop mn-watchdog 2>/dev/null || true

for NET in mainnet testnet; do
    [[ "$NETWORK" != "both" && "$NETWORK" != "$NET" ]] && continue

    SVC=$(service_name "$NET")

    echo "==> Updating $NET ($SVC)..."
    systemctl stop "$SVC"
done

systemctl daemon-reload
mv -f /usr/local/bin/timed.new /usr/local/bin/timed
mv -f /usr/local/bin/time-cli.new /usr/local/bin/time-cli
ls -lh /usr/local/bin/timed  # Should show today's timestamp

for NET in mainnet testnet; do
    [[ "$NETWORK" != "both" && "$NETWORK" != "$NET" ]] && continue

    SVC=$(service_name "$NET")

    # Touch the reindex sentinel file so the daemon automatically runs a full
    # UTXO + transaction reindex on startup — no manual `time-cli reindex` needed.
    DATA_DIR="/root/.timecoin"
    [[ "$NET" == "testnet" ]] && DATA_DIR="/root/.timecoin/testnet"
    mkdir -p "$DATA_DIR"
    touch "$DATA_DIR/reindex_requested"
    echo "    Reindex sentinel created — daemon will reindex on startup"

    echo "==> Starting $NET ($SVC)..."
    systemctl start "$SVC"
    # Only follow the journal when running interactively.
    # When called from auto-update.timer, stdout is not a TTY, so we skip
    # this — journalctl -f blocks forever and prevents the oneshot service
    # from ever completing (which stops all future timer runs).
    if [ -t 1 ]; then
        journalctl -u "$SVC" -f | ccze -A
    fi
done

if systemctl is-enabled --quiet mn-watchdog 2>/dev/null; then
    # Always refresh the installed watchdog binary so script fixes ship with
    # node updates (git pull alone does not update /usr/local/bin/mn-watchdog).
    if [ -f "$PWD/scripts/mn-watchdog.sh" ]; then
        echo "==> Installing updated mn-watchdog..."
        cp "$PWD/scripts/mn-watchdog.sh" /usr/local/bin/mn-watchdog
        chmod +x /usr/local/bin/mn-watchdog
    fi

    # Heal a stale unit file still using the old hard BindsTo=timed(t)d.service
    # dependency (fixed in 04a7d6d). BindsTo makes systemd kill mn-watchdog
    # every time timed restarts — including restarts the watchdog itself
    # triggers — leaving the node unprotected until someone notices and starts
    # it manually. Patch the line in place rather than overwriting the whole
    # file: install scripts bake network-specific ExecStart args (--testnet)
    # and After= targets into it that must survive.
    UNIT_FILE="/etc/systemd/system/mn-watchdog.service"
    if [ -f "$UNIT_FILE" ] && grep -q '^BindsTo=' "$UNIT_FILE"; then
        echo "==> Healing stale mn-watchdog.service (BindsTo -> Wants)..."
        sed -i 's/^BindsTo=/Wants=/' "$UNIT_FILE"
        systemctl daemon-reload
    fi

    echo "==> Restarting mn-watchdog..."
    systemctl restart mn-watchdog 2>/dev/null || systemctl start mn-watchdog
fi

echo "==> Cleaning build artifacts..."
cargo clean
