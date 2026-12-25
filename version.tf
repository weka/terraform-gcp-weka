locals {
  # VERSION is stamped by release/create_new_release_branch.sh. Terraform keeps .git when it downloads a
  # module from git or the registry, so a branch or dev deployment also reports the exact commit.
  # Instances carry only the release: the commit would replace every instance template on each new commit
  module_release = trimspace(file("${path.module}/VERSION"))
  git_head       = try(trimspace(file("${path.module}/.git/HEAD")), "")
  git_commit     = try(regex("^[0-9a-f]{7}", file("${path.module}/.git/${trimprefix(local.git_head, "ref: ")}")), regex("^[0-9a-f]{7}", local.git_head), "")
  module_version = join("+", compact([local.module_release, local.git_commit]))
}
