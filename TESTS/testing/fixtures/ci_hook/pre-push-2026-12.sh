#!/bin/sh
# testing ci pre-push hook (git push --no-verify skips it)
root="$(git rev-parse --show-toplevel)" || exit 1
driver=""
for dir in "${TESTING_NVIM_DIR:-}" "$root" "$root/.deps/testing.nvim" "$root/../testing.nvim" "@DRIVER_DIR@"; do
  if [ -n "$dir" ] && [ -f "$dir/scripts/testing.lua" ] && [ -d "$dir/lua/testing" ]; then driver="$dir/scripts/testing.lua"; break; fi
done
if [ -z "$driver" ]; then
  echo 'pre-push: testing.nvim was not found ($TESTING_NVIM_DIR, the repository, .deps/testing.nvim, ../testing.nvim): not checking' >&2
  exit 1
fi
cd "$root" || exit 1
# git hands a hook the variables of the operation in progress; a spec that runs git must not inherit them
unset GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE GIT_PREFIX GIT_COMMON_DIR GIT_OBJECT_DIRECTORY
unset GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE
unset GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE
# a push waits for the hook: its runs keep the normal CPU priority
testing_ci() { TESTING_PRIORITY=normal nvim -n -i NONE --headless -u NONE -l "$driver" ci "$@" >&2; }
refs="$(cat)"
pushed_commits() { echo "$refs" | while read -r local_ref local_sha remote_ref remote_sha; do case "$remote_ref" in refs/heads/*) case "$local_sha" in *[!0]*) echo "$local_sha" ;; esac ;; esac; done; }
echo "$refs" | testing_ci hook guard || exit 1
case "$(printf %s "${NVIM_MACHINE_ROLE:-}" | tr -d "[:space:]" | tr "[:upper:]" "[:lower:]")" in
  workstation) echo "pre-push: on the workstation only the land guard runs; the hosted CI checks the push" >&2; exit 0 ;;
esac
blocked() {
 case "$1" in
  1) w="is red (the failing step and its reason are above, on stderr)" ;;
  2) w="could not run (exit 2: a usage, configuration or trust problem, named above)" ;;
  *) w="ended without a verdict (exit $1: infrastructure, a timeout or a kill, named above)" ;;
 esac
 echo "pre-push: testing ci $w, push blocked (git push --no-verify skips it)" >&2; exit 1;
}
head="$(git rev-parse HEAD)"
seen=""
for sha in $(pushed_commits); do
  case " $seen " in *" $sha "*) continue ;; esac
  seen="$seen $sha"
  if [ "$sha" = "$head" ] && testing_ci verify; then continue; fi
  echo "pre-push: not proven, running testing ci --profile=fast --snapshot --rev=$sha"
  testing_ci --profile=fast --snapshot --rev="$sha" || { blocked $?; }
done
