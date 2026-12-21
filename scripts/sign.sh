#!/bin/sh
set -eu
app=$1
identifier=$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist")
case "$identifier" in
    ""|*[!a-zA-Z0-9.-]*) echo "Invalid bundle identifier" >&2; exit 1 ;;
esac
name=$(/bin/sh "$(dirname "$0")/chip.sh")
chain="$HOME/Library/Keychains/login.keychain-db"
# Local self-signed identities need not be globally trusted. Reject ambiguous names.
fingerprint=$(/usr/bin/security find-identity -p codesigning "$chain" |
    awk -F'"' -v label="$name" '$2==label {split($1,words," ");print words[2]}' | sort -u)
if ! [ "${#fingerprint}" -eq 40 ]; then
    echo "登录钥匙串中未找到唯一签名身份 $name，停止构建。" >&2
    exit 1
fi
if /usr/bin/codesign --verify --strict -R="identifier \"$identifier\" and certificate leaf = H\"$fingerprint\"" "$app" 2>/dev/null; then
    exit 0
fi
echo "Signing with $name"
/usr/bin/codesign --force --sign "$fingerprint" --keychain "$chain" --timestamp=none "$app"
/usr/bin/codesign --verify --strict -R="identifier \"$identifier\" and certificate leaf = H\"$fingerprint\"" "$app"
