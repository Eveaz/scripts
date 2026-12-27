#!/usr/bin/env bash
# UFW + ipset 批量屏蔽 IP 段（Debian 12）
# 数据源格式：IP|备注
# bash <(curl -fsSL https://raw.githubusercontent.com/Eveaz/scripts/main/ufw_block.sh)
set -Eeuo pipefail
export LC_ALL=C

TXT_URL="https://raw.githubusercontent.com/Eveaz/scripts/main/ufw_block_ips.txt"
SET_FILE="/etc/ufw/ufw_block.ipset"
INIT_FILE="/etc/ufw/before.init"
MARK="# managed-by-ufw_block"

die() { echo "[错误] $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "请使用 root 执行"
command -v ufw >/dev/null || die "未安装 ufw"
ufw status | grep -q '^Status: active' || die "UFW 未启用"
command -v ipset >/dev/null || { apt-get update -qq && apt-get install -y -qq ipset; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# ---------- 下载并生成 ipset 文件 ----------
curl -fsSL --retry 3 "$TXT_URL" -o "$TMP/list.txt" || die "下载失败"

: > "$TMP/add"
count=0
while IFS= read -r line || [[ -n $line ]]; do
    line=${line//$'\r'/}
    [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
    ip=${line%%|*}
    ip=${ip//[[:space:]]/}
    if [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?$ ]]; then
        echo "add ufw_block4_tmp $ip" >> "$TMP/add"
    elif [[ $ip == *:* && $ip =~ ^[0-9a-fA-F:]+(/[0-9]{1,3})?$ ]]; then
        echo "add ufw_block6_tmp $ip" >> "$TMP/add"
    else
        die "无法识别的行：$line"
    fi
    count=$((count + 1))
done < "$TMP/list.txt"
(( count > 0 )) || die "列表为空，保持现有规则不变"

{
    for v in 4 6; do
        fam=inet; [[ $v == 6 ]] && fam=inet6
        echo "create ufw_block$v hash:net family $fam"
        echo "create ufw_block${v}_tmp hash:net family $fam"
        echo "flush ufw_block${v}_tmp"
    done
    cat "$TMP/add"
    for v in 4 6; do
        echo "swap ufw_block${v}_tmp ufw_block$v"
        echo "destroy ufw_block${v}_tmp"
    done
} > "$TMP/set"

# 一次性原子更新，出错时旧集合保持不变
ipset restore -exist < "$TMP/set" || die "ipset 导入失败"
install -m 600 "$TMP/set" "$SET_FILE"

# ---------- 开机/reload 时，在 UFW 加载规则前先恢复集合 ----------
if [[ -x $INIT_FILE ]] && ! grep -qF "$MARK" "$INIT_FILE"; then
    die "$INIT_FILE 已有自定义内容，请手动合并"
fi
cat > "$INIT_FILE" << INIT
#!/bin/sh
$MARK
if [ "\$1" = start ] && [ -f $SET_FILE ]; then
    ipset restore -exist < $SET_FILE
fi
INIT
chmod 755 "$INIT_FILE"

# ---------- 写入引用集合的规则（仅首次） ----------
add_rule() {
    local file=$1 chain=$2 set=$3
    local rule="-A $chain -m set --match-set $set src -j DROP"
    local anchor="-A $chain -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"
    grep -qF -- "$rule" "$file" && return 0
    grep -qF -- "$anchor" "$file" || die "$file 中找不到插入位置"
    [[ -e $file.bak_ufw_block ]] || cp "$file" "$file.bak_ufw_block"
    sed -i "/^$anchor/a $rule" "$file"
}
add_rule /etc/ufw/before.rules  ufw-before-input  ufw_block4
add_rule /etc/ufw/before6.rules ufw6-before-input ufw_block6

live() { iptables -C ufw-before-input -m set --match-set ufw_block4 src -j DROP 2>/dev/null; }
live || ufw reload
live || die "规则未生效，旧规则已保留，请检查 ufw reload 的输出"

# ---------- 清理旧脚本添加的逐条规则（仅首次，会稍慢） ----------
old=$(ufw status numbered | sed -n 's/^\[ *\([0-9]\+\)\].*# ufw_block.*/\1/p' | sort -rn)
for n in $old; do
    ufw --force delete "$n" >/dev/null
done

echo "[完成] 已屏蔽列表中的 $count 条 IP 段"
