# dev pair — wire Syncthing between this machine and the Mini, end to end.
#
# The chicken-and-egg problem with Syncthing setup is that each device needs the
# other's device ID, which is why the docs tell you to copy-paste it through a
# GUI. We already have ssh to the Mini, so we can just ask it.
#
# Idempotent: re-running reports what already exists and changes nothing.

DEV_FOLDER_ID="${DEV_FOLDER_ID:-claude-state}"
DEV_FOLDER_PATH="${DEV_FOLDER_PATH:-$HOME/.claude}"
# Staggered versioning: 30 days, in seconds. Transcripts are not reproducible.
DEV_VERSION_MAXAGE="${DEV_VERSION_MAXAGE:-2592000}"

_st()        { syncthing cli "$@" 2>/dev/null; }
_st_remote() { remote_bash "syncthing cli $(printf '%q ' "$@") 2>/dev/null"; }

_device_id()        { _st show system        | sed -n 's/.*"myID" *: *"\([^"]*\)".*/\1/p'; }
_device_id_remote() { _st_remote show system | sed -n 's/.*"myID" *: *"\([^"]*\)".*/\1/p'; }

# A folder definition must be given in full: `add-json` does NOT merge with
# defaults, it fills anything omitted with Go zero values. Leaving out
# maxConflicts would silently set it to 0, which discards one side's writes
# instead of leaving a conflict copy.
_folder_json() { # $1=peer device id  $2=our device id
    cat <<JSON
{"id":"$DEV_FOLDER_ID","label":"Claude State","filesystemType":"basic",
 "path":"$DEV_FOLDER_PATH","type":"sendreceive",
 "devices":[{"deviceID":"$2","introducedBy":"","encryptionPassword":""},
            {"deviceID":"$1","introducedBy":"","encryptionPassword":""}],
 "rescanIntervalS":3600,"fsWatcherEnabled":true,"fsWatcherDelayS":10,
 "ignorePerms":false,"autoNormalize":true,
 "minDiskFree":{"value":1,"unit":"%"},
 "versioning":{"type":"staggered","params":{"maxAge":"$DEV_VERSION_MAXAGE"},
               "cleanupIntervalS":3600,"fsPath":"","fsType":"basic"},
 "order":"random","ignoreDelete":false,"maxConflicts":10,
 "markerName":".stfolder","copyOwnershipFromParent":false,"paused":false}
JSON
}

_device_json() { # $1=device id  $2=name  [$3=introducer: true|false]
    printf '{"deviceID":"%s","name":"%s","addresses":["dynamic"],"compression":"metadata","introducer":%s,"paused":false,"autoAcceptFolders":false}' "$1" "$2" "${3:-false}"
}

# --- dev pair nas -----------------------------------------------------------
# ~/Documents/documents is mirrored across every Mac and the Synology, whose
# Syncthing (a container in github.com/danielyan/nas-stacks, stacks/syncthing)
# is the hub. The NAS is this Mac's *introducer*: once paired with it, a Mac
# learns the other Macs and the folder from it, so a new Mac only ever pairs
# with the NAS. Its device ID survives a NAS rebuild (config is in the backup).
# Which NAS, how to reach it: ~/.config/dev/nas.env (yadm-encrypted, since
# this repo is public). Environment variables override it.
DEV_NAS_CONFIG="${DEV_NAS_CONFIG:-$HOME/.config/dev/nas.env}"
_load_nas_config() {
    local k v
    [ -f "$DEV_NAS_CONFIG" ] || return 0
    while IFS='=' read -r k v; do
        case "$k" in DEV_NAS_ID|DEV_NAS_SSH|DEV_NAS_SSH_PORT|DEV_NAS_GUI)
            [ -n "${!k:-}" ] || printf -v "$k" '%s' "$v" ;; esac
    done < "$DEV_NAS_CONFIG"
}
_load_nas_config
DEV_DOCS_ID="${DEV_DOCS_ID:-documents}"
DEV_DOCS_PATH="${DEV_DOCS_PATH:-$HOME/Documents/documents}"

# Ignore files are per machine (Syncthing never syncs them), so each Mac
# writes its own. (?d) lets Syncthing delete these if they block a deletion.
_docs_stignore() {
    printf '%s\n' '// Written by dev pair nas — same on every device.' \
        '(?d).DS_Store' '(?d)._*' '(?d)Icon?' '(?d).Spotlight-V100' '(?d).Trashes' '@eaDir' '.stversions'
}

# Full definition, for the same reason as _folder_json: add-json fills gaps
# with zero values. Versioning lives on the NAS copy only.
_docs_folder_json() { # $1=our device id  $2=NAS device id
    cat <<JSON
{"id":"$DEV_DOCS_ID","label":"Documents","filesystemType":"basic",
 "path":"$DEV_DOCS_PATH","type":"sendreceive",
 "devices":[{"deviceID":"$1","introducedBy":"","encryptionPassword":""},
            {"deviceID":"$2","introducedBy":"","encryptionPassword":""}],
 "rescanIntervalS":3600,"fsWatcherEnabled":true,"fsWatcherDelayS":10,
 "ignorePerms":false,"autoNormalize":true,
 "minDiskFree":{"value":1,"unit":"%"},
 "versioning":{"type":"","params":{},"cleanupIntervalS":3600,"fsPath":"","fsType":"basic"},
 "order":"random","ignoreDelete":false,"maxConflicts":10,
 "markerName":".stfolder","copyOwnershipFromParent":false,"paused":false}
JSON
}

# Python run on the NAS: add this Mac as a device and share the folder with it,
# through the NAS Syncthing's API. The API key never leaves the NAS.
# $1=device id  $2=device name
_nas_register_script() {
    cat <<PY
import json, re, urllib.request
key = re.search(r"STGUIAPIKEY=(\S+)", open("/volume1/@secrets/syncthing.env").read()).group(1)
def api(path, method="GET", body=None):
    r = urllib.request.Request("http://127.0.0.1:8384/rest/" + path, method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"X-API-Key": key, "Content-Type": "application/json"})
    with urllib.request.urlopen(r, timeout=15) as resp:
        t = resp.read(); return json.loads(t) if t else None
dev_id, name, folder = "$1", "$2", "$DEV_DOCS_ID"
if dev_id not in [d["deviceID"] for d in api("config/devices")]:
    d = api("config/defaults/device"); d.update({"deviceID": dev_id, "name": name})
    api("config/devices/" + dev_id, "PUT", d); print("added device")
else:
    print("device known")
f = api("config/folders/" + folder)
if dev_id not in [d["deviceID"] for d in f["devices"]]:
    f["devices"].append({"deviceID": dev_id}); api("config/folders/" + folder, "PUT", f); print("shared folder")
else:
    print("folder shared")
PY
}

_nas_ssh() { ssh -o BatchMode=yes -o ConnectTimeout=5 -p "$DEV_NAS_SSH_PORT" "$DEV_NAS_SSH" "$@"; }

_pair_nas() {
    [ -n "${DEV_NAS_ID:-}" ] && [ -n "${DEV_NAS_SSH:-}" ] \
        || die "no NAS configured — $DEV_NAS_CONFIG is missing (yadm decrypt)"
    DEV_NAS_SSH_PORT="${DEV_NAS_SSH_PORT:-22}"; DEV_NAS_GUI="${DEV_NAS_GUI:-the Syncthing web UI on the NAS}"
    have syncthing || die "syncthing not installed — brew bundle --file=~/Brewfile"
    curl -sf -m 3 -o /dev/null "$SYNCTHING_API/rest/noauth/health" \
        || die "syncthing not running — brew services start syncthing"

    section "Identifying this device"
    local me name
    me=$(_device_id); [ -n "$me" ] || die "could not read this device's ID"
    name=$(scutil --get LocalHostName 2>/dev/null || hostname)
    ok "$name: $me"

    section "The NAS (introducer)"
    if _st config devices list | grep -q "$DEV_NAS_ID"; then
        ok "NAS already known here"
        [ "$(_st config devices "$DEV_NAS_ID" introducer get)" = true ] \
            || maybe "NAS is not marked as introducer" "syncthing cli config devices $DEV_NAS_ID introducer set true"
    else
        _st config devices add-json "$(_device_json "$DEV_NAS_ID" synology true)" \
            && ok "added the NAS as introducer" || no "failed to add the NAS"
    fi

    section "The documents folder"
    mkdir -p "$DEV_DOCS_PATH"
    if [ -f "$DEV_DOCS_PATH/.stignore" ]; then
        ok "ignore file present"
    else
        _docs_stignore > "$DEV_DOCS_PATH/.stignore" && ok "wrote the ignore file"
    fi
    if _st config folders list | grep -qx "$DEV_DOCS_ID"; then
        ok "folder '$DEV_DOCS_ID' already exists here"
    else
        _st config folders add-json "$(_docs_folder_json "$me" "$DEV_NAS_ID")" \
            && ok "created '$DEV_DOCS_ID' at $DEV_DOCS_PATH, shared with the NAS" \
            || no "failed to create folder '$DEV_DOCS_ID'"
    fi

    section "This Mac on the NAS"
    local out
    if out=$(_nas_register_script "$me" "$name" | _nas_ssh python3 - 2>&1); then
        ok "NAS: $(printf '%s' "$out" | tr '\n' ',' | sed 's/,$//; s/,/, /g')"
    else
        maybe "could not reach the NAS over ssh (this Mac may have no key there)" \
              "approve '$name' at $DEV_NAS_GUI, then share 'Documents' with it"
    fi

    section "Access to ~/Documents"
    # macOS privacy protection blocks the brew service from ~/Documents until
    # it has Full Disk Access; the permission is tied to the binary's path, so
    # a brew upgrade of syncthing can drop it again.
    local apikey err
    apikey=$(sed -n 's:.*<apikey>\(.*\)</apikey>.*:\1:p' \
        "$HOME/Library/Application Support/Syncthing/config.xml" 2>/dev/null | head -1)
    curl -sf -m 5 -X POST -H "X-API-Key: $apikey" "$SYNCTHING_API/rest/db/scan?folder=$DEV_DOCS_ID" >/dev/null 2>&1
    err=$(curl -sf -m 5 -H "X-API-Key: $apikey" "$SYNCTHING_API/rest/db/status?folder=$DEV_DOCS_ID" \
          | sed -n 's/.*"error" *: *"\([^"]*\)".*/\1/p')
    if printf '%s' "$err" | grep -q "not permitted"; then
        no "syncthing cannot read $DEV_DOCS_PATH" \
           "System Settings → Privacy & Security → Full Disk Access → + → $(readlink -f "$(type -P syncthing)"), then: brew services restart syncthing"
    elif [ -n "$err" ]; then
        no "folder error: $err"
    else
        ok "syncthing can read $DEV_DOCS_PATH"
    fi
    printf '\n  Watch it at %s (this Mac) and %s (NAS). Verify with: dev doctor\n' "$SYNCTHING_API" "$DEV_NAS_GUI"
}

dev_pair() {
    [ "${1:-}" = nas ] && { _pair_nas; return; }
    [ $# -eq 0 ] || die "dev pair takes nothing, or 'nas' (dev help)"
    have syncthing || die "syncthing not installed — brew bundle --file=~/Brewfile"
    is_server && die "run this from the Air; it drives both ends over ssh"
    curl -sf -m 3 -o /dev/null "$SYNCTHING_API/rest/noauth/health" \
        || die "syncthing not running — brew services start syncthing"
    require_reachable

    section "Identifying both devices"
    local me peer
    me=$(_device_id);        [ -n "$me" ]   || die "could not read this device's ID"
    ok "this machine: $me"

    _st_remote show system >/dev/null 2>&1 \
        || die "syncthing not running on $DEV_HOST — dev run brew services start syncthing"
    peer=$(_device_id_remote); [ -n "$peer" ] || die "could not read $DEV_HOST's device ID"
    ok "$DEV_HOST: $peer"

    # The ignore file is NOT synced by Syncthing — each machine needs its own.
    # Without it on the far end, first sync pulls plugins/ and cache/.
    section "Checking the ignore file on both ends"
    [ -f "$HOME/.claude/.stignore" ] || die "~/.claude/.stignore missing locally — yadm checkout .claude/.stignore"
    ok "local .stignore present"
    remote_ok 'test -f ~/.claude/.stignore' \
        || die "$DEV_HOST has no ~/.claude/.stignore — run 'yadm clone' there FIRST, or first sync will pull plugins/ and cache/"
    ok "$DEV_HOST .stignore present"

    section "Introducing the devices"
    local local_name remote_name
    local_name=$(scutil --get LocalHostName 2>/dev/null || hostname)
    remote_name=$(ssh -o BatchMode=yes "$DEV_HOST" 'scutil --get LocalHostName 2>/dev/null || hostname')

    if _st config devices list | grep -q "$peer"; then
        ok "$DEV_HOST already known here"
    else
        _st config devices add-json "$(_device_json "$peer" "$remote_name")" \
            && ok "added $DEV_HOST here" || no "failed to add $DEV_HOST here"
    fi

    if _st_remote config devices list | grep -q "$me"; then
        ok "this machine already known on $DEV_HOST"
    else
        _st_remote config devices add-json "$(_device_json "$me" "$local_name")" \
            && ok "added this machine on $DEV_HOST" || no "failed to add this machine on $DEV_HOST"
    fi

    section "Creating the shared folder"
    if _st config folders list | grep -qx "$DEV_FOLDER_ID"; then
        ok "folder '$DEV_FOLDER_ID' already exists here"
    else
        _st config folders add-json "$(_folder_json "$peer" "$me")" \
            && ok "created '$DEV_FOLDER_ID' here (staggered versioning, 30d)" \
            || no "failed to create folder here"
    fi

    if _st_remote config folders list | grep -qx "$DEV_FOLDER_ID"; then
        ok "folder '$DEV_FOLDER_ID' already exists on $DEV_HOST"
    else
        _st_remote config folders add-json "$(_folder_json "$me" "$peer")" \
            && ok "created '$DEV_FOLDER_ID' on $DEV_HOST" \
            || no "failed to create folder on $DEV_HOST"
    fi

    section "Done"
    printf '  Watch the first sync: %s\n' "$SYNCTHING_API"
    printf '  If plugins/ or cache/ appear on the far end, stop — the ignore file is not being read.\n'
    printf '  Verify with: dev doctor\n'
}
