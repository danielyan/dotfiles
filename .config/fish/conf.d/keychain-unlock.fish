# Over SSH, macOS starts the login keychain locked, so `gh` and git's GitHub credentials fail.
# In an interactive SSH shell on macOS, offer to unlock it. Silent when it's already unlocked.
status is-interactive; or exit
test (uname) = Darwin; or exit
set -q SSH_CONNECTION; or exit

set -l kc ~/Library/Keychains/login.keychain-db
if not security show-keychain-info $kc >/dev/null 2>&1
    echo "Login keychain is locked (SSH session). Unlock it for gh/git:"
    security unlock-keychain $kc
end
