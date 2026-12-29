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

git fetch --tags origin
previous_tag=$(git describe --tags --abbrev=0 HEAD)
# "chore: release v" is the commit create_new_release_branch.sh makes: keep the two in step
notes=$(git log --no-merges --format='- %s' "$previous_tag..HEAD" \
      | sed -e '/^- terraform-docs: automated action$/d' -e '/^- chore: release v/d')
if [ -z "$notes" ]
then
      echo "No commits since $previous_tag: nothing to release"
      exit 1
fi

git tag "$new_tag"
git push origin "$new_tag"

gh release create "$new_tag" --draft --title "$new_tag" --notes "$notes"
