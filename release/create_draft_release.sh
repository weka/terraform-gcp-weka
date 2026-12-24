#!/bin/bash
set -ex

# This script will be called when a new content was merged to the main branch.
# It will create a new draft release.
git checkout main
git pull

# the release branch stamped VERSION, so the tag matches what the module reports
new_tag="v$(cat VERSION)"

git tag "$new_tag"
git push origin "$new_tag"

message="Fill release notes here."

gh release create "$new_tag" --draft --title "$new_tag" --notes "- $message"
