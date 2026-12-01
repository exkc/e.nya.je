#!/bin/sh
# shellcheck disable=SC3043
# root_persistence.sh
# Logging to /tmp/wtfbro-root.log

LOGFILE="/tmp/wtfbro-root.log"
: > "$LOGFILE"
APPID="com.webos.service.secondscreen.gateway"
SCRIPT_NAME="WTFBro"

TELNETD_URL="${TELNETD_URL:-https://github.com/webosbrew/webos-homebrew-channel/raw/refs/heads/main/services/bin/telnetd}"
TELNETD_TMP="/tmp/telnetd"
IPK_URL="${IPK_URL:-https://github.com/webosbrew/webos-homebrew-channel/releases/download/v0.8.0/org.webosbrew.hbchannel_0.8.0_all.ipk}"
IPK_TMP="/tmp/hbchannel.ipk"
LUNA_FIFO="/tmp/wtfbro-root.fifo"

HBC_SERVICE="/media/developer/apps/usr/palm/services/org.webosbrew.hbchannel.service/elevate-service"
STARTUP_SRC="/media/developer/apps/usr/palm/services/org.webosbrew.hbchannel.service/startup.sh"

error_reason=""
devmode_state="unknown"
hbc_state="unknown"
telnetdrun="false"
devmode_removed=0

trap 'rm -fr "$(dirname "$0")/debug"' EXIT

# ---------- logging / UI ----------

log() {
    echo "[$(date -Iseconds)] $*" >> "$LOGFILE"
}

send_toast() {
    log "Toast: ${1}"
    luna-send -w 2000 -a "${APPID}" -n 1 \
        'luna://com.webos.notification/createToast' \
        "$(printf '{"sourceId":"%s","message":"%s"}' "$APPID" "$1")" \
        >>"$LOGFILE" 2>&1 || true
}

get_webos_version() {
    luna-send -w 2000 -n 1 -q 'sdkVersion' -f \
        'luna://com.webos.service.tv.systemproperty/getSystemInfo' \
        '{"keys":["sdkVersion"]}' 2>>"$LOGFILE" \
        | sed -n -e 's/^\s*"sdkVersion":\s*"\([0-9.]\+\)"\s*,\?\s*$/\1/p'
}

# ---------- luna helpers ----------

# luna_subscribe_wait <uri> <payload> <grep_pattern>
# Subscribes to a luna service, blocks until a line matching grep_pattern
# appears in the stream, writes that line to stdout, returns 0.
# Returns 1 on timeout (luna-send -w controls the deadline).
luna_subscribe_wait() {
    local uri="$1" payload="$2" pattern="$3"
    local luna_pid result

    rm -f "$LUNA_FIFO" 2>>"$LOGFILE" || true
    mkfifo "$LUNA_FIFO" 2>>"$LOGFILE" || {
        log "Failed to create FIFO."
        return 1
    }

    luna-send -w 20000 -i "$uri" "$payload" >"$LUNA_FIFO" 2>>"$LOGFILE" &
    luna_pid="$!"

    if ! result="$(grep -m 1 -E "$pattern" -- "$LUNA_FIFO")"; then
        kill -TERM "$luna_pid" 2>/dev/null || true
        rm -f "$LUNA_FIFO" 2>>"$LOGFILE" || true
        return 1
    fi

    kill -TERM "$luna_pid" 2>/dev/null || true
    rm -f "$LUNA_FIFO" 2>>"$LOGFILE" || true
    echo "$result"
}

# ---------- dev mode ----------

enable_devmode() {
    local devdir="/var/luna/preferences/devmode_enabled"
    [ -d "$devdir" ] && { log "Dev mode already enabled."; return 0; }
    rm -f "$devdir" 2>>"$LOGFILE"  # remove if stale non-directory file
    mkdir -p "$devdir" 2>>"$LOGFILE" || {
        error_reason="Failed to enable Dev Mode"
        log "Failed to create devmode_enabled directory."
        return 1
    }
    log "Dev mode enabled."
}

get_devmode_state() {
    # Returns "true" if the LG Developer Mode app (com.palmdts.devmode) is
    # installed, "false" if not, "unknown" on error. Used only to decide
    # whether to attempt removal and whether to warn in the final alert.
    local out
    out="$(luna-send -w 2000 -n 1 -f \
        'luna://com.webos.applicationManager/getAppLoadStatus' \
        '{"appId":"com.palmdts.devmode"}' 2>>"$LOGFILE" || true)"
    printf '%s\n' "$out" | grep -q '"exist"[[:space:]]*:[[:space:]]*true' && { echo "true"; return; }
    printf '%s\n' "$out" | grep -q '"exist"[[:space:]]*:[[:space:]]*false' && { echo "false"; return; }
    echo "unknown"
}

remove_devmode_app() {
    log "Removing LG Dev Mode app."
    local result
    result="$(luna_subscribe_wait \
        'luna://com.webos.appInstallService/remove' \
        '{"id":"com.palmdts.devmode","subscribe":true}' \
        '"statusValue"[[:space:]]*:[[:space:]]*(31|25)([^0-9]|$)|Unknown method|"returnValue"[[:space:]]*:[[:space:]]*false'
    )" || { log "Dev Mode app removal timed out."; return 1; }

    printf '%s\n' "$result" | grep -q '"statusValue"[[:space:]]*:[[:space:]]*31\([^0-9]\|$\)' && {
        log "Dev Mode app removed successfully."
        return 0
    }

    log "Dev Mode app removal failed: ${result}"
    return 1
}

# ---------- homebrew channel ----------

check_hbc_installed() {
    if [ -x "$HBC_SERVICE" ] && [ -f "$STARTUP_SRC" ]; then
        log "Homebrew Channel service detected."
        return 0
    fi
    log "Homebrew Channel service not found (expected $HBC_SERVICE)."
    return 1
}

prepare_hbc_ipk() {
    if [ -e "$(dirname "$0")/hbc.ipk" ]
    then
    IPK_TMP="$(realpath "$(dirname "$0")")/hbc.ipk"
    log "Homebrew Channel IPK is found."
    return 0
    fi

    log "Downloading Homebrew Channel IPK from ${IPK_URL}."
    send_toast "Downloading Homebrew Channel..."
    rm -f "$IPK_TMP" 2>>"$LOGFILE"
    if curl -L -o "$IPK_TMP" -- "$IPK_URL" >>"$LOGFILE" 2>&1; then
        log "IPK downloaded successfully."
        return 0
    fi
    error_reason="Failed to download Homebrew Channel IPK"
    log "Failed to download IPK."
    return 1
}

restart_appinstalld() {
    log "Restarting appinstalld."
    restart appinstalld >>"$LOGFILE" 2>&1 || log "Failed to restart appinstalld; continuing."
}

install_ipk() {
    log "Installing Homebrew Channel from ${IPK_TMP}."
    local result
    result="$(luna_subscribe_wait \
        'luna://com.webos.appInstallService/dev/install' \
        "$(printf '{"id":"com.ares.defaultName","ipkUrl":"%s","subscribe":true}' "$IPK_TMP")" \
        'installed|failed|Unknown method'
    )" || {
        error_reason="Homebrew Channel installation timed out"
        log "Installation timed out."
        return 1
    }

    case "$result" in
        *installed*)
            log "Installation reported success."
            return 0
            ;;
        *"Unknown method"*)
            error_reason="devmode_enabled was not recognized during installation"
            log "/dev/install response: ${result}"
            return 1
            ;;
        *)
            error_reason="Homebrew Channel installation failed"
            log "/dev/install response: ${result}"
            return 1
            ;;
    esac
}

ensure_hbc_installed() {
    if check_hbc_installed; then
        hbc_state="already_present"
        return 0
    fi

    log "Homebrew Channel missing; attempting installation."
    prepare_hbc_ipk || return 1

    # Give appinstalld more sec
    # for making sure it would reload properly
    for attempt in 1 2 3 4 5 6 7 8 9 10 ; do
        restart_appinstalld
	send_toast "Please wait,Installing Homebrew Channel (${attempt}/10) ...<br>It may take some time to install Homebrew Channel."
        if install_ipk; then
            hbc_state="installed"
            return 0
        fi
        [ "$attempt" -eq 10 ] && { log "Retries exhausted."; return 1; }
        log "Install attempt ${attempt} failed; retrying in $((attempt * 5))s."
        sleep $((attempt * 5))
    done
}

run_elevation() {
    log "Executing elevate-service."
    "$HBC_SERVICE" >>"$LOGFILE" 2>&1 || {
        error_reason="Elevation failed"
        log "elevate-service failed."
        return 1
    }
    log "elevate-service completed."
}

start_telnet() {
	local wheretelnet failure
	local reason="$1"
	local prefix=""
	log "Trying to start telnetd."
	if [ "$reason" = "debug" ]
	then
	prefix="Debug Mode - "
	fi
        if [ -e "$(dirname "$0")/telnetd" ]
	then
	wheretelnet="$(dirname "$0")/telnetd"
	chmod +x "$(dirname "$0")/telnetd"
	else
    	wheretelnet="$(which telnetd)"
	fi
	if [ -n "$wheretelnet" ]
	then
		log "Found telnetd in $wheretelnet"
		send_toast "${prefix}Starting up telnetd..."
		"$wheretelnet" -p 2323 -l /bin/sh &
		telnetdrun="true"
	else
		log "Telnetd not found"
		if download_telnetd
		then
			send_toast "${prefix}Starting up telnetd..."
			/tmp/telnetd -p 2323 -l /bin/sh &
			telnetdrun="true"
		else
		failure="Failed to download telnet"
		fi
	fi
	if [ $telnetdrun = "true" ]
	then
	send_toast "Temporal root shell is seted up on telnet which is on port 2323..."
	else
		if [ -n "$failure" ]
		then
			send_toast "Telnetd failed to start,Reason: ${reason}"
		else
			send_toast "Telnetd failed to start."
		fi
	fi
	return 0
}

download_telnetd() {
    log "Downloading telnetd from ${TELNETD_URL}."
    send_toast "Downloading telnetd..."
    rm -f "$TELNETD_TMP" 2>>"$LOGFILE"
    if curl -L -o "$TELNETD_TMP" -- "$TELNETD_URL" >>"$LOGFILE" 2>&1; then
	chmod +x "$TELNETD_TMP"
        log "telnetd downloaded successfully."
        return 0
    fi
    error_reason="Failed to download telnetd"
    log "Failed to download telnetd."
    return 1
}

show_final_alert() {
	local outcome="$1"  # "success" or "failure"
	local base_msg base_instruction extra_msg ultraextra_msg message buttons

    if [ "$outcome" = "success" ]; then
        base_msg="${SCRIPT_NAME} Root setup complete. TV status :"
        base_instruction="To keep root active you need to reboot the TV (QuickStart+ disabled). You can confirm root status in the HBC settings page."
	case "$hbc_state" in
            installed)       base_msg="${base_msg}<br>• Homebrew Channel: installed. OK" ;;
            already_present) base_msg="${base_msg}<br>• Homebrew Channel: already present. OK" ;;
        esac
        if [ "$devmode_removed" = "1" ]; then
            base_msg="${base_msg}<br>• Dev Mode app: removed. OK"
        elif [ "$devmode_state" = "false" ]; then
            base_msg="${base_msg}<br>• Dev Mode app: not found. OK"
        elif [ "$devmode_state" = "true" ]; then
            base_msg="${base_msg}<br>• Dev Mode app: still installed."
        fi
    else
            base_msg="${SCRIPT_NAME} Root setup failed."
        [ -n "$error_reason" ] && base_msg="${base_msg}<br>Error: ${error_reason}."
	base_msg="${base_msg}<br>Check /tmp/wtfbro-root.log for details."
	if [ "$telnetdrun" != "true" ]
	then
	start_telnet "failure"
	fi
    fi
	if [ "$telnetdrun" = "true" ]
	then

	if [ "$outcome" = "success" ]
	then
	ultraextra_msg="Debug mode : Temporal root shell is seted up on telnet which is on port 2323"
	else
	ultraextra_msg="Temporal root shell is seted up on telnet which is on port 2323"
	ultraextra_msg="${ultraextra_msg}<br>You may able to fix the root setup manully."
	fi

	else
	ultraextra_msg=""
	fi

    case "$devmode_state" in
        true)
            extra_msg="Warning : The LG Developer Mode app is still installed. Remove it manually before rebooting or root access may be lost."
            ;;
        unknown)
            extra_msg="Warning : Could not determine whether the LG Developer Mode app is still installed. Check it before rebooting or root access may be lost."
            ;;
        *)
            extra_msg=""
            ;;
    esac

if [ -n "$ultraextra_msg" ] && [ -n "$extra_msg" ]
then
extra_msg="${extra_msg}<br>${ultraextra_msg}"
elif [ -n "$ultraextra_msg" ] 
then
extra_msg="${ultraextra_msg}"
fi

    # Reboot shortcut only when root is confirmed set up and devmode app is absent
    if [ "$outcome" = "success" ] && [ "$devmode_state" = "false" ]; then
        buttons='[{"label":"Reboot now","onclick":"luna://com.webos.service.sleep/shutdown/machineReboot","params":{"reason":"remoteKey"}},{"label":"Don'\''t reboot"}]'
    else
        buttons='[{"label":"OK"}]'
    fi
    # webos 5 createAlert dialog dont have much vertical space
    # so it dont support too many  lines of text
    # thus extra_msg and ultraextra_msg would get cut off in webos 5
    # if the mesage hass too many lines of text.
    # webos 26 diglog has more more vertical space then webos 5 humm
        message="${base_msg}<br>${base_instruction}" 
    if [ -n "$extra_msg" ] 
    then
  	message="${message}<br>${extra_msg}" 
    fi

    log "Creating final alert dialog."
    luna-send -w 2000 -a "$APPID" -n 1 \
        'luna://com.webos.notification/createAlert' \
        "$(printf '{"sourceId":"%s","message":"%s","buttons":%s}' "$APPID" "$message" "$buttons")" \
        >>"$LOGFILE" 2>&1 || true
}

# ---------- main ----------

log "===== wtfbro-root start ====="
send_toast "Starting root setup."

if [ "$(id -u)" -ne 0 ]; then
    log "Root privileges required. Exiting."
    exit 1
fi
log "Root privileges confirmed."

webos_version="$(get_webos_version)"
if [ -n "$webos_version" ]; then
    log "webOS version: ${webos_version}"
else
    log "webOS version: unavailable"
fi

if [ -e "$(dirname "$0")/debug" ]
then
start_telnet "debug"
fi
enable_devmode          || { show_final_alert "failure"; exit 1; }
ensure_hbc_installed    || { show_final_alert "failure"; exit 1; }
devmode_state="$(get_devmode_state)"
log "Dev Mode app state: ${devmode_state}"
run_elevation           || { show_final_alert "failure"; exit 1; }

#Starting hbc service so that it would regisier the activty
#getConfiguration sometime failed
#it is better to do autostart
#also since 0.8.0 hbc wont auto regisiter via previewMetadata 
#so we need to do that here

log "Starting HBC service (for auto starting)"
luna-send -n 1 -f 'luna://org.webosbrew.hbchannel.service/autostart' '{}' >>"$LOGFILE" 2>&1

if [ "$devmode_state" = "true" ]; then
    if remove_devmode_app; then
        devmode_state="false"
        devmode_removed=1
    else
        log "Dev Mode app removal failed; user must uninstall manually."
    fi
fi

show_final_alert "success"
log "===== wtfbro-root finished successfully ====="
exit 0
