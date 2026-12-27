#!/bin/bash
# Stellise の継続率と各段階の人数を見る。
#   scripts/stats.sh          # 直近30日
#   scripts/stats.sh 7        # 直近7日
# 合言葉は ~/.config/stellise/admin_token（サーバーの stellise-secrets.php の admin_token と同じ値）
set -euo pipefail
TOKEN_FILE="${STELLISE_ADMIN_TOKEN_FILE:-$HOME/.config/stellise/admin_token}"
DAYS="${1:-30}"
[ -r "$TOKEN_FILE" ] || { echo "合言葉のファイルがありません: $TOKEN_FILE" >&2; exit 1; }
# 合言葉は引数・環境変数・トレースに出さず、ヘッダー1行を標準入力から渡す。
STATS_JSON="$(
  set +x +a
  unset token
  token=$(<"$TOKEN_FILE") || exit 1
  [[ -n "$token" && "$token" != *$'\r'* && "$token" != *$'\n'* ]] || exit 1
  builtin printf 'X-Admin-Token: %s\n' "$token" |
    curl -q -sf -m 20 -H @- "https://stellise-app.com/api/v1/stats?days=${DAYS}"
)" \
  || { echo "取得できませんでした（合言葉がサーバーと一致しているか確認）" >&2; exit 1; }
STATS_JSON="$STATS_JSON" python3 -I - <<'PY'
import json, os
d = json.loads(os.environ["STATS_JSON"])
pct = lambda v: "  -  " if v is None else f"{v * 100:4.0f}%"
s = d["summary"]
period = d["period"]
print(f"期間 {period['from']} 〜 {period['to']}")
print(f"新規 {s['new_users']}人 / 1日後 {pct(s['d1_rate'])} / 3日後 {pct(s['d3_rate'])} / 7日後 {pct(s['d7_rate'])}")
print(f"課金中 {s['active_purchases']}人 / 3朝無料の体験中 {s['active_trials']}人")
labels = {
    "app_open": "開いた", "onboarding_done": "初期設定を終えた", "night_started": "夜の記録を始めた",
    "morning_viewed": "朝の画面を見た", "tasks_ai": "AIのタスクで朝を組めた", "tasks_fallback": "AIが使えなかった",
    "departed": "朝のタスクを全部終えた", "paywall_viewed": "Proの案内を見た",
    "trial_end_offer_shown": "体験終了の案内を見た", "purchased": "購入した",
}
print("\n各段階に届いた人数")
for key, value in d["users_reaching_each_step"].items():
    print(f"  {labels.get(key, key):<16} {value:>5}人")
print("\n日ごと         新規  1日後  3日後  7日後")
for c in d["cohorts"]:
    print(f"  {c['day']}  {c['new_users']:>4}  {pct(c['d1_rate'])}  {pct(c['d3_rate'])}  {pct(c['d7_rate'])}")
PY
