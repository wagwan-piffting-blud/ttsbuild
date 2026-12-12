#!/usr/bin/env bash
# Deletes REPO's Actions cache entries on main last used before SINCE, oldest
# first, at most MAX of them, over LANES parallel lanes pausing PAUSE seconds
# after each delete. Used by caches.yml; runs the same from a shell with gh
# logged in.
#
#     drop_caches.sh REPO SINCE [LANES] [MAX] [PAUSE]
#     drop_caches.sh wagwan-piffting-blud/ENDEC_Dave 2026-12-12T05:19:25Z 4 250 0.5
set -u

repo=$1
since=$2
lanes=${3:-4}
max=${4:-250}
pause=${5:-0.5}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

gh api --paginate "repos/$repo/actions/caches?per_page=100&ref=refs/heads/main&sort=last_accessed_at&direction=asc" \
    -q ".actions_caches[] | select(.last_accessed_at < \"$since\") | \"\(.id) \(.size_in_bytes)\"" > "$tmp/stale"
n=$(wc -l < "$tmp/stale")
head -n "$max" "$tmp/stale" > "$tmp/todo"

lane() {
    local id size out tries
    while read -r id size; do
        [ -e "$tmp/stop" ] && break
        tries=0
        while :; do
            if out=$(gh api -X DELETE "repos/$repo/actions/caches/$id" 2>&1); then
                echo "$size" >> "$tmp/done.$1"
                break
            fi
            case $out in
                *"HTTP 404"*) break ;;
                *"HTTP 429"*|*"rate limit"*)
                    echo "$id" >> "$tmp/limited.$1"
                    tries=$((tries + 1))
                    if [ "$tries" -ge 3 ]; then
                        touch "$tmp/stop"
                        break
                    fi
                    sleep 60 ;;
                *"HTTP 403"*)
                    echo "cache $id: $out"
                    touch "$tmp/stop"
                    break ;;
                *) echo "cache $id: $out"; break ;;
            esac
        done
        sleep "$pause"
    done < <(awk -v l="$lanes" -v i="$1" 'NR % l == i' "$tmp/todo")
}

t0=$(date +%s)
for ((i = 0; i < lanes; i++)); do
    lane "$i" &
done
wait
secs=$(($(date +%s) - t0))

dropped=$(cat "$tmp"/done.* 2>/dev/null | wc -l)
bytes=$(cat "$tmp"/done.* 2>/dev/null | awk '{s += $1} END {print s + 0}')
limited=$(cat "$tmp"/limited.* 2>/dev/null | wc -l)
msg="dropped $dropped of $n cache entries unused since $since, $((bytes / 1048576)) MB, in ${secs} s over $lanes lanes; $limited rate-limited replies"
[ -e "$tmp/stop" ] && msg="$msg; stopped early"
echo "$msg"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    echo "$msg" >> "$GITHUB_STEP_SUMMARY"
fi
