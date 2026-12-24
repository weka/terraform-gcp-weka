#!/bin/bash
set -ex

# This script will be called when a new content was merged to the main branch.
# It will create a new draft release.
git checkout main
git pull

# the tag must match VERSION, which is what deployments report to WEKA Home. A merge that skipped
# create_new_release_branch.sh, such as a hotfix, has to bump VERSION itself
new_tag="v$(cat VERSION)"
if [ -n "$1" ] && [ "$1" != "$new_tag" ]
then
      echo "VERSION is ${new_tag#v}: bump it to ${1#v} before tagging $1"
      exit 1
fi
if git ls-remote --exit-code --tags origin "refs/tags/$new_tag" >/dev/null
then
      echo "$new_tag already exists: bump VERSION before releasing"
      exit 1
fi

git tag "$new_tag"
git push origin "$new_tag"

message="Fill release notes here."

gh release create "$new_tag" --draft --title "$new_tag" --notes "- $message"
