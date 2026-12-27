#!/bin/bash
# bash tests/scripts/stats.sh。合言葉はパイプ、curl はシェル関数で代用する。
set -euo pipefail
cd "$(dirname "$0")/../.."
fixture='fixture-%s-"test"-value'

curl() {
  local arg line
  if [[ ${reject_call:-} == yes ]]; then echo 'UNEXPECTED_CURL' >&2; return 1; fi
  for arg; do
    [[ "$arg" != *"$fixture"* ]] || { echo 'FAIL 認証値が引数に入っている' >&2; return 1; }
  done
  [[ " $* " == *' -H @- '* && " $* " == *"/stats?days=$expected "* ]] || return 1
  IFS= read -r line || return 1
  [[ "$line" == "X-Admin-Token: $fixture" ]] || return 1
  if IFS= read -r line; then return 1; fi
  printf '%s\n' '{"period":{"from":"a","to":"b"},"summary":{"new_users":2,"d1_rate":null,"d3_rate":null,"d7_rate":null,"active_purchases":1,"active_trials":0},"users_reaching_each_step":{},"cohorts":[]}'
}

run_stats() (
  HOME=/dev/null
  STELLISE_ADMIN_TOKEN_FILE=/dev/stdin
  expected=${1:-30}
  set -x
  source scripts/stats.sh "$@"
)

for days in '' 7; do
  output=$(printf '%s\n' "$fixture" | run_stats ${days:+"$days"} 2>&1) || { echo 'FAIL 受け渡しまたは表示'; exit 1; }
  [[ "$output" != *"$fixture"* && "$output" == *'新規 2人'* ]] || { echo 'FAIL 表示またはログ'; exit 1; }
  echo "ok   ${days:-30}日分：認証値は引数・ログでなく標準入力だけ"
done
for bad in '' $'first\nsecond' $'first\rsecond'; do
  if output=$(printf '%s' "$bad" | reject_call=yes run_stats 7 2>&1); then
    echo 'FAIL 空や複数行の認証値を受け付けた'; exit 1
  fi
  [[ "$output" != *UNEXPECTED_CURL* ]] || { echo 'FAIL 不正な認証値でcurlを起動した'; exit 1; }
done
echo 'ok   空や複数行の認証値を拒否'
