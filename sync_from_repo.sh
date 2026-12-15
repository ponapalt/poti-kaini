#!/usr/bin/env bash
#
# sync_from_repo.sh - リポジトリを取得(clone/pull)し、リポジトリの potiboard5 ディレクトリだけを、
#                     デプロイ先(oekaki)より新しいファイルに限って上書きコピーする(poti-kaini 版)
#
# 使い方:
#   oekaki ディレクトリの親(= 作業ディレクトリ)に cd してから実行する。
#     cd /path/to/parent && /path/to/sync_from_repo.sh
#   配置(カレントを (pwd) とする):
#     (pwd)/poti-kaini_repo/        リポジトリのチェックアウト先(取得専用)
#     (pwd)/poti-kaini_repo/potiboard5/  コピー元
#     (pwd)/oekaki/                 コピー先(デプロイ先)
#   ./sync_from_repo.sh -n     # 何も書き換えず、何がコピーされるかだけ表示(dry-run)
#
# 環境変数(省略可):
#   REPO_URL  取得元                 既定: https://github.com/ponapalt/poti-kaini.git
#   DEST      デプロイ先のルート     既定: $PWD/oekaki
#   REPO      チェックアウト先       既定: $PWD/poti-kaini_repo
#             (デプロイ先そのものと重ならない場所)
#   SRC_DIR   リポジトリ内の同期元ディレクトリ  既定: potiboard5
#             この直下のファイルが DEST 直下に対応する(リポジトリ内の他のパスは同期しない)
#   FORCE_RESET  0 にすると、早送りできないとき(upstream が rebase / force push された等)に
#                upstream へ合わせず、エラーで止める  既定: 1(REPO を upstream に reset --hard する)
#
# 「新しい」の判定:
#   チェックアウトしたファイルの mtime は取得した時刻になり比較に使えないため、
#   そのファイルを最後に変更したコミットの時刻(committer date)を使う。
#   - デプロイ先に無い                         → コピー
#   - 内容が同じ                               → 何もしない
#   - 内容が違い、コミット時刻 > デプロイ先の mtime → 上書きコピー(mtimeはコミット時刻に揃える)
#   - 内容が違い、デプロイ先の mtime >= コミット時刻 → サーバー側が新しいのでコピーしない(報告もしない)
#   リポジトリに無いファイル(img/ 、src/ 、サーバー側で作られたログ等)には触らない。削除もしない。
#
# 取得の方針: REPO は取得専用のミラー。git fetch のあと早送りで取り込み、早送りできない場合
#   (upstream の rebase / force push)は upstream に reset --hard で合わせる。REPO で手元の変更や
#   コミットはしないこと(作業ツリーに変更があるときは、reset せずエラーで止まる)。
#   rebase で committer date が変わっても、内容が同じファイルは何もしないので影響しない。

set -u -o pipefail

REPO_URL=${REPO_URL:-https://github.com/ponapalt/poti-kaini.git}
DEST=${DEST:-$PWD/oekaki}
SRC_DIR=${SRC_DIR:-potiboard5}
SRC_DIR=${SRC_DIR%/}
FORCE_RESET=${FORCE_RESET:-1}
DRY_RUN=0

while getopts "nh" opt; do
    case "$opt" in
        n) DRY_RUN=1 ;;
        h) sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "usage: $0 [-n]" >&2; exit 2 ;;
    esac
done

die() { echo "エラー: $*" >&2; exit 1; }

# --- BSD / GNU の差を吸収 ---------------------------------------------------
case "$(uname -s)" in
    FreeBSD|OpenBSD|NetBSD|DragonFly|Darwin) BSD=1 ;;
    *) BSD=0 ;;
esac

file_mtime() {
    if [ "$BSD" = 1 ]; then stat -f %m "$1"; else stat -c %Y "$1"; fi
}
file_mode() {
    if [ "$BSD" = 1 ]; then stat -f %Lp "$1"; else stat -c %a "$1"; fi
}
# epoch秒 → touch -t 用の YYYYMMDDhhmm.SS(ローカル時刻)
epoch_to_touch() {
    if [ "$BSD" = 1 ]; then date -r "$1" +%Y%m%d%H%M.%S; else date -d "@$1" +%Y%m%d%H%M.%S; fi
}

command -v git >/dev/null 2>&1 || die "git が見つかりません (pkg install git)"
[ -d "$DEST" ] || die "デプロイ先 $DEST がありません"
DEST=$(cd "$DEST" && pwd -P) || die "デプロイ先 $DEST に移動できません"

# チェックアウト先の既定値: カレントディレクトリの poti-kaini_repo
# (デプロイ先の中に置くと、リポジトリの全ファイルがデプロイ先に二重に見えてしまう)
REPO=${REPO:-$PWD/poti-kaini_repo}

# チェックアウト先とデプロイ先が重なっていないことを確認する
case "$REPO/" in
    "$DEST"/*) die "チェックアウト先 $REPO がデプロイ先 $DEST の中(または同じ場所)です。REPO を別の場所にしてください" ;;
esac
case "$DEST/" in
    "$REPO"/*) die "デプロイ先 $DEST がチェックアウト先 $REPO の中(または同じ場所)です。REPO を別の場所にしてください" ;;
esac

# --- 1. clone / pull -------------------------------------------------------
old_head=""
if [ -d "$REPO/.git" ]; then
    echo "== pull: $REPO"
    old_head=$(git -C "$REPO" rev-parse HEAD 2>/dev/null || true)
    git -C "$REPO" fetch || die "git fetch に失敗しました"
    if git -C "$REPO" merge --ff-only '@{u}' >/dev/null 2>&1; then
        :   # 通常の早送り(取り込み済みなら何も起きない)
    elif [ "$FORCE_RESET" = 0 ]; then
        die "早送りできません(upstream が rebase / force push された可能性)。FORCE_RESET=1 にするか、$REPO を確認してください"
    elif [ -n "$(git -C "$REPO" status --porcelain)" ]; then
        die "早送りできず、$REPO の作業ツリーに手元の変更があるため upstream に合わせられません。内容を確認してください"
    else
        # upstream が rebase / force push された場合。REPO は取得専用のミラーなので、upstream にそのまま合わせる
        echo "早送りできないため、upstream に合わせます: git reset --hard $(git -C "$REPO" rev-parse --short '@{u}')"
        git -C "$REPO" reset --hard '@{u}' || die "git reset --hard に失敗しました"
    fi
elif [ -e "$REPO" ]; then
    die "$REPO は存在しますが git のチェックアウトではありません"
else
    echo "== clone: $REPO_URL -> $REPO"
    # コミット時刻で新旧を判定するので、履歴が要る(--depth は使わない)
    git clone "$REPO_URL" "$REPO" || die "git clone に失敗しました"
fi

[ -d "$REPO/$SRC_DIR" ] || die "リポジトリに $SRC_DIR ディレクトリがありません ($REPO)"

# --- 2. 比較してコピー -----------------------------------------------------
copy_file() { # src dst commit_epoch
    local src=$1 dst=$2 ct=$3 dir tmp mode
    # デプロイ先がシンボリックリンクなら、リンクを壊さず実体に書く
    if [ -L "$dst" ]; then
        dst=$(realpath "$dst") || return 1
    fi
    dir=$(dirname "$dst")
    mkdir -p "$dir" || return 1
    tmp=$(mktemp "$dir/.sync.XXXXXX") || return 1
    if [ -e "$dst" ]; then mode=$(file_mode "$dst"); else mode=644; fi
    if cp "$src" "$tmp" && chmod "$mode" "$tmp" && mv -f "$tmp" "$dst"; then
        touch -t "$(epoch_to_touch "$ct")" "$dst"
    else
        rm -f "$tmp"
        return 1
    fi
}

list=$(mktemp "${TMPDIR:-/tmp}/sync_from_repo.XXXXXX") || die "一時ファイルを作れません"
trap 'rm -f "$list"' EXIT

# 新しい順のログの先頭に出てきた時刻 = そのファイルを最後に変更したコミットの時刻
# (SRC_DIR 以下に限定。出力されるパスはリポジトリのルートからの相対パス)
git -C "$REPO" -c core.quotepath=off log --no-renames --name-only --format='%x01%ct' -- "$SRC_DIR" \
    | awk '
        substr($0, 1, 1) == "\001" { t = substr($0, 2); next }
        $0 != "" && !($0 in seen)  { seen[$0] = 1; printf "%s\t%s\n", t, $0 }
    ' > "$list" || die "git log の解析に失敗しました"

n_new=0; n_upd=0; n_same=0; n_fail=0
new_paths=""
upd_paths=""
fail_paths=""

while IFS=$'\t' read -r ct path; do
    src=$REPO/$path
    [ -f "$src" ] || continue          # 削除済みのファイル
    rel=${path#"$SRC_DIR"/}            # SRC_DIR からの相対パス = デプロイ先でのパス
    dst=$DEST/$rel

    if [ ! -e "$dst" ]; then
        action=新規
    elif cmp -s "$src" "$dst"; then
        n_same=$((n_same + 1))
        continue
    else
        dm=$(file_mtime "$dst")
        if [ "$ct" -gt "$dm" ]; then
            action=更新
        else
            continue                   # サーバー側のほうが新しい: コピーせず、報告もしない
        fi
    fi

    if [ "$DRY_RUN" = 1 ]; then
        echo "[dry-run] $action: $rel"
    elif copy_file "$src" "$dst" "$ct"; then
        echo "$action: $rel"
    else
        echo "失敗: $rel" >&2
        n_fail=$((n_fail + 1))
        fail_paths="$fail_paths$rel
"
        continue
    fi
    if [ "$action" = 新規 ]; then
        n_new=$((n_new + 1)); new_paths="$new_paths$rel
"
    else
        n_upd=$((n_upd + 1)); upd_paths="$upd_paths$rel
"
    fi
done < "$list"

# --- 3. 報告 ---------------------------------------------------------------
echo
echo "== 結果: 新規 $n_new / 更新 $n_upd / 同一(変更なし) $n_same / 失敗 $n_fail$( [ "$DRY_RUN" = 1 ] && echo ' (dry-run: 実際には書き換えていません)' )"

echo
echo "================ 更新レポート$( [ "$DRY_RUN" = 1 ] && echo ' (dry-run: 以下は実行した場合の予定)' ) ================"
echo "実行日時: $(date '+%Y-%m-%d %H:%M:%S')"
echo "同期元: $REPO/$SRC_DIR"
echo "デプロイ先: $DEST"
new_head=$(git -C "$REPO" rev-parse HEAD)
if [ -z "$old_head" ]; then
    echo "リポジトリ: 新規clone (HEAD $(git -C "$REPO" rev-parse --short HEAD))。直近のコミット:"
    git -C "$REPO" log -n 5 --format='  %h %ad %s' --date=format:'%Y-%m-%d %H:%M'
elif [ "$old_head" = "$new_head" ]; then
    echo "リポジトリ: 新しいコミットなし (HEAD $(git -C "$REPO" rev-parse --short HEAD))"
else
    echo "リポジトリ: $(git -C "$REPO" rev-parse --short "$old_head") -> $(git -C "$REPO" rev-parse --short HEAD) で取り込んだコミット:"
    git -C "$REPO" log --format='  %h %ad %s' --date=format:'%Y-%m-%d %H:%M' "$old_head..$new_head"
fi
print_group() { # 見出し 件数 パス一覧
    [ "$2" -gt 0 ] || return 0
    echo "$1 ($2件):"
    printf '%s' "$3" | sed 's/^/  /'
}
if [ $((n_new + n_upd + n_fail)) -eq 0 ]; then
    echo "デプロイ先に反映したファイル: なし"
else
    print_group "新規コピー" "$n_new" "$new_paths"
    print_group "更新(上書き)" "$n_upd" "$upd_paths"
    print_group "コピー失敗" "$n_fail" "$fail_paths"
fi
echo "======================================================================"

[ "$n_fail" -eq 0 ] || exit 1
