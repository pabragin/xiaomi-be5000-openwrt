#!/bin/bash
# Rebuild the third-party packages of a BE5000 feed directory when their
# projects publish a new release, then sign the feed index again.
#   feed-update.sh <sdk-dir> <feed-dir> <private-key.pem> [name ...]
# <sdk-dir>   OpenWrt SDK built from the BE5000 tree (arm_cortex-a7, same kernel
#             as the feed directory)
# <feed-dir>  kmods/<kernel>-<hash> of the gh-pages branch; it holds
#             upstream-sources.txt (name, release tag, commit built)
# name ...    rebuild these sources even if their release did not change
# Sources: feed-sources.txt next to this script. Uses GITHUB_TOKEN when set.
# Writes a one-line summary to <feed-dir>/../../.feed-update-summary when the
# feed changed; exits 0 with no summary when there is nothing new.
set -euo pipefail

SDK=$(realpath "$1"); FEED=$(realpath "$2"); KEY=$(realpath "$3"); shift 3
FORCE=" $* "
HERE=$(cd "$(dirname "$0")" && pwd)
SOURCES=$HERE/feed-sources.txt
STATE=$FEED/upstream-sources.txt
SUMMARY=$(dirname "$(dirname "$FEED")")/.feed-update-summary
ARCH=arm_cortex-a7
APK=$SDK/staging_dir/host/bin/apk
JOBS=$(nproc)
rm -f "$SUMMARY"; touch "$STATE"

api() {
	local auth=()
	[ -n "${GITHUB_TOKEN:-}" ] && auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
	curl -fsSL --retry 3 "${auth[@]}" -H "Accept: application/vnd.github+json" "https://api.github.com/$1"
}
# one top-level field of a JSON object on stdin
field() { python3 -c 'import json, sys; print(json.load(sys.stdin).get(sys.argv[1]) or "")' "$1"; }
# download URLs of the assets of a release object on stdin
asset_urls() { python3 -c 'import json, sys; [print(a["browser_download_url"]) for a in json.load(sys.stdin)["assets"]]'; }
# every package built from the same Makefile as the given ones
subpkgs() {
	local p f
	for p in "$@"; do
		f=$(grep -lx "Package: $p" tmp/info/.packageinfo-* 2>/dev/null | head -1)
		[ -z "$f" ] || sed -n 's/^Package: //p' "$f"
	done | sort -u
}
state_get() { awk -v n="$1" -v f="$2" '$1 == n { print $f }' "$STATE"; }
log() { echo "feed-update: $*" >&2; }
# run a command with its output hidden, show the end of it if it fails
quiet() {
	local out; out=$(mktemp)
	"$@" > "$out" 2>&1 && return 0
	log "$* failed:"; grep -vE 'recursive dependency|^\s|^$' "$out" | tail -40 >&2; return 1
}

# package name of an apk file name: <name>-<version>.apk, the version starting
# at the last "-<digit>" that is not followed by another "-<digit>" part
pkg_name() { sed -E 's/\.apk$//; s/-[0-9][^-]*(-r[0-9]+)?$//' <<<"$1"; }

# 1. What changed upstream
declare -A TAG SHA TYPE REPO PKGS
CHANGED=()
while read -r name type repo ref trigger pkgs; do
	[ -z "$name" ] || [ "${name:0:1}" = "#" ] && continue
	[ "$trigger" = - ] && trigger=$repo
	TYPE[$name]=$type; REPO[$name]=$repo; PKGS[$name]=$pkgs
	tag=$(api "repos/$trigger/releases/latest" | field tag_name)
	[ -n "$tag" ] || { log "$name: no release in $trigger"; exit 1; }
	TAG[$name]=$tag; SHA[$name]=$(state_get "$name" 3)
	if [ "$tag" = "$(state_get "$name" 2)" ] && [ "${FORCE/ $name /}" = "$FORCE" ]; then
		continue
	fi
	if [ "$ref" = tag ]; then
		SHA[$name]=$(api "repos/$repo/commits/$tag" | field sha)
	else
		SHA[$name]=$(api "repos/$repo/commits/$ref" | field sha)
	fi
	log "$name: $(state_get "$name" 2) -> $tag (${SHA[$name]:0:7})"
	CHANGED+=("$name")
done < "$SOURCES"
[ ${#CHANGED[@]} -gt 0 ] || { log "nothing new"; exit 0; }

# 2. Feeds: the SDK's own feeds plus every third-party feed at the commit
#    built last time (or the new one), so that cross-feed dependencies resolve
cd "$SDK"
# the SDK's base feed names the BE5000 branch, which is not public: take the
# OpenWrt commit it is based on (only for dependencies, nothing from it ships)
BASE=$(cat "$HERE/feed-base-commit")
grep -vE '^src-git (--root=package base|awg|nikki|openclash|passwall_packages|passwall|passwall2|podkop|youtubeUnblock|zapret) ' \
	feeds.conf.default > feeds.conf
sed -i "1i src-git --root=package base https://github.com/openwrt/openwrt.git^$BASE" feeds.conf
for name in "${!TYPE[@]}"; do
	[ "${TYPE[$name]}" = feed ] || continue
	sha=${SHA[$name]}
	[ -n "$sha" ] || { log "$name: no commit in $STATE"; exit 1; }
	echo "src-git $name https://github.com/${REPO[$name]}.git^$sha" >> feeds.conf
done
quiet ./scripts/feeds update -a
quiet ./scripts/feeds install -a

# the SDK selects every package and kernel module by default; build only the
# listed packages and what they need
[ -f .config ] || quiet make defconfig
sed -i -E '/^(# )?CONFIG_ALL(_KMODS|_NONSHARED)?[= ]/d' .config
printf '# CONFIG_ALL is not set\n# CONFIG_ALL_KMODS is not set\n# CONFIG_ALL_NONSHARED is not set\n' >> .config

# 3. Build every changed source, one at a time, and keep what it produced
NEW=$(mktemp -d); FAILED=(); DONE=()
for name in "${CHANGED[@]}"; do
	tag=${TAG[$name]}; ver=${tag#v}
	case ${TYPE[$name]} in
	apk)
		url=$(api "repos/${REPO[$name]}/releases/tags/$tag" | asset_urls |
			grep -E "/${PKGS[$name]}-[0-9][^/]*_$ARCH\.apk$" | head -1)
		if [ -n "$url" ] && curl -fsSL --retry 3 -o "$NEW/${PKGS[$name]}-$ver.apk" "$url"; then
			DONE+=("$name")
		else
			log "$name: no $ARCH apk in release $tag"; FAILED+=("$name")
		fi
		continue ;;
	pkg)
		# make finds a package by its directory: name it after the package
		dir=package/${PKGS[$name]%% *}
		rm -rf "$dir"
		git clone -q "https://github.com/${REPO[$name]}.git" "$dir"
		git -C "$dir" checkout -q "${SHA[$name]}" ;;
	esac
	for p in ${PKGS[$name]}; do echo "CONFIG_PACKAGE_$p=m"; done >> .config
	quiet make defconfig
	touch "$NEW/.mark"; sleep 1
	ok=1
	for p in ${PKGS[$name]}; do
		# podkop takes its version from the environment, a date otherwise
		if ! PODKOP_VERSION=$ver make "package/$p/compile" -j"$JOBS" > "$NEW/$name-$p.log" 2>&1; then
			# once more on one job, so that the error is the last thing printed
			PODKOP_VERSION=$ver make "package/$p/compile" -j1 V=s > "$NEW/$name-$p.log" 2>&1 ||
				{ log "$name: $p failed:"; grep -vE 'recursive dependency|^\s|^$' "$NEW/$name-$p.log" | tail -60 >&2; ok=0; }
		fi
	done
	[ $ok = 1 ] || { FAILED+=("$name"); continue; }
	# keep the packages built from the same Makefiles as the listed ones and,
	# for a feed, its other packages that came along; not the dependencies
	# from the SDK's own feeds
	own=" $(subpkgs ${PKGS[$name]} | tr '\n' ' ') "
	mkdir -p "$NEW/$name"
	for f in $(find bin -name '*.apk' -newer "$NEW/.mark"); do
		if [ "${TYPE[$name]}" = feed ] && [ "${f#bin/packages/$ARCH/$name/}" != "$f" ]; then
			cp "$f" "$NEW/$name/"
		elif [ "${own/ $(pkg_name "$(basename "$f")") /}" != "$own" ]; then
			cp "$f" "$NEW/$name/"
		fi
	done
	if [ -z "$(ls "$NEW/$name")" ]; then log "$name: built nothing"; FAILED+=("$name"); continue; fi
	DONE+=("$name")
done
[ ${#DONE[@]} -gt 0 ] || { log "every build failed: ${FAILED[*]}"; exit 1; }

# 4. Replace the older versions in the feed
cd "$FEED"
for f in $(find "$NEW" -name '*.apk'); do
	# the same file name is the same version: keep the published one
	[ -e "$(basename "$f")" ] && continue
	n=$(pkg_name "$(basename "$f")")
	for old in "$n"-[0-9]*.apk; do
		[ -e "$old" ] && [ "$(pkg_name "$old")" = "$n" ] && rm -f "$old"
	done
	cp "$f" .
	log "added $(basename "$f")"
done

# 5. Sign the index again, rebuild index.json and the file list page
rm -f packages.adb index.json
"$APK" mkndx --root "$SDK" --keys-dir "$SDK" --allow-untrusted --sign "$KEY" --output packages.adb ./*.apk >/dev/null
"$APK" adbdump --format json packages.adb | "$SDK/scripts/make-index-json.py" -f apk -a "$ARCH" - > index.json
{
	sed '/^<table>$/q' index.html
	for f in *; do
		case $f in index.html|upstream-sources.txt) continue ;; esac
		echo "<tr><td><a href=\"$f\">$f</a></td><td>$(( ($(stat -c %s "$f") + 1023) / 1024 )) KB</td></tr>"
	done
	printf '</table>\n</body>\n</html>\n'
} > index.html.new
mv index.html.new index.html

# 6. Remember what was built
for name in "${DONE[@]}"; do
	awk -v n="$name" '$1 != n' "$STATE" > "$STATE.new"
	echo "$name ${TAG[$name]} ${SHA[$name]:--}" >> "$STATE.new"
	sort "$STATE.new" > "$STATE"; rm "$STATE.new"
done
msg=""
for name in "${DONE[@]}"; do msg="$msg${msg:+, }$name ${TAG[$name]}"; done
echo "$msg" > "$SUMMARY"
log "updated: $msg"
if [ ${#FAILED[@]} -gt 0 ]; then log "failed: ${FAILED[*]}"; exit 2; fi
