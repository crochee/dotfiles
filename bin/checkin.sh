#!/bin/bash
# GLaDOS 签到。cookie 直接内嵌在下面的 COOKIE 里 — cron 环境没有交互 shell
# 的任何配置, 脚本自身就是唯一数据源, 不读环境变量、不读 ~/.system/env.sh。
# 换 cookie: 浏览器登录后复制 (2026-09 起域名 glados.rocks, 旧 koa:sess 作废),
# 形如 gld:accts=xxx; gld:accts.sig=yyy; gld:sess=xxx; gld:sess.sig=yyy。
#
# nonce / proof 每次运行动态生成（不再硬编码）:
#   1. GET /api/user/checkin/challenge  -> {nonce, ttl, turnstile}
#   2. proof = SHA-256(nonce + ".glados-observe-v1")
#   3. tsState = "off"（无 turnstile）或 "ok"（有 turnstile，此时需带 turnstile token）
# 算法取自站点前端 bundle: static/js/main~4ce9bdcd.*.chunk.js 模块 636。
#
# cron 示例：0 9 * * * "$HOME/.dotfiles/bin/checkin.sh" >> "$HOME/.cache/glados.log" 2>&1
set -u

# shellcheck disable=SC2034  # COOKIE 在下方 curl -b 使用
COOKIE='gld:accts=gld_0ff6a8fefdf1890ff43883300b8b38ad5bf13788d0c65cf7; gld:accts.sig=Je2TqC3dreiyXcyVSUDZrhYWzGA; gld:sess=gld_0ff6a8fefdf1890ff43883300b8b38ad5bf13788d0c65cf7; gld:sess.sig=ZGw7h24-oNPKsJr_twq9pw9N79U'
case "$COOKIE" in
    'gld:accts=xxx; gld:accts.sig=yyy; gld:sess=xxx; gld:sess.sig=yyy'|'')
        echo '先把 bin/checkin.sh 顶部的 COOKIE 换成真实 cookie'; exit 1 ;;
esac

BASE='https://glados.rocks'
TOKEN='glados.rocks'      # 前端取 window.location.hostname
PROOF_SALT='glados-observe-v1'
UA='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/158.0.0.0 Safari/537.36'

max_retries=3
retry_delay=5

# SHA-256，优先用 coreutils，其次 openssl。
sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        printf '%s' "$1" | sha256sum | cut -d' ' -f1
    elif command -v openssl >/dev/null 2>&1; then
        printf '%s' "$1" | openssl dgst -sha256 | awk '{print $NF}'
    else
        echo '缺少 sha256sum 或 openssl，无法生成 proof' >&2
        return 1
    fi
}

# 从 JSON 顶层字段取值: jget <json> <key>。
# jq > python3 > sed 依次降级；sed 分支要同时处理 "key":"v" 与 "key":v。
jget() {
    local json="$1" key="$2"
    if command -v jq >/dev/null 2>&1; then
        printf '%s' "$json" | jq -r --arg k "$key" '.[$k] // empty' 2>/dev/null
    elif command -v python3 >/dev/null 2>&1; then
        printf '%s' "$json" | python3 -c \
            'import json,sys
d=json.load(sys.stdin)
v=d.get(sys.argv[1])
if v is None: print("")
elif v is True: print("true")
elif v is False: print("false")
else: print(v)' "$key" 2>/dev/null
    else
        printf '%s' "$json" | sed -n "s/.*\"$key\"[[:space:]]*:[[:space:]]*//p" |
            head -n 1 | sed -e 's/^"\([^"]*\)".*$/\1/' -e 's/^\([^",}]*\).*$/\1/'
    fi
}

echo "开始执行签到请求，最多重试 $max_retries 次..."

for ((i = 1; i <= max_retries; i++)); do
    echo "第 $i 次尝试..."

    # 1) 取 challenge 拿 nonce（每次重试都重新取，nonce 有 ttl 且一次性）。
    challenge="$(curl -sS "$BASE/api/user/checkin/challenge" \
        -H 'accept: application/json, text/plain, */*' \
        -H 'referer: '"$BASE"'/' \
        -H "user-agent: $UA" \
        -b "$COOKIE")"
    ch_rc=$?
    if [ "$ch_rc" -ne 0 ]; then
        echo "获取 challenge 失败 (curl 退出码 $ch_rc)"
    else
        nonce="$(jget "$challenge" nonce)"
        turnstile="$(jget "$challenge" turnstile)"
        if [ -z "$nonce" ]; then
            echo "获取 challenge 失败: $(printf '%s' "$challenge" | head -c 200)"
        else
            echo "nonce: $nonce"

            # 2) proof = SHA-256(nonce + "." + salt)
            proof="$(sha256 "$nonce.$PROOF_SALT")" || proof=''

            # 3) tsState: 无 turnstile -> "off"。服务端一旦要求 turnstile，
            #    需要浏览器里解验证码拿 token，shell 脚本解不了，直接失败，
            #    不伪造 token 提交。
            ts_state='off'
            if [ -n "$turnstile" ] && [ "$turnstile" != 'null' ]; then
                echo "服务端要求 turnstile 人机验证，脚本无法自动完成，请用浏览器手动签到。"
                exit 1
            fi

            # 前端在 challenge 下发后至少等待 2500ms 才提交签到。
            sleep 3

            body="{\"token\":\"$TOKEN\",\"nonce\":\"$nonce\",\"proof\":\"$proof\",\"tsState\":\"$ts_state\"}"

            # The API answers HTTP 200 even for failures (expired cookie -> {"code":-2,
            # "message":"没有权限"}), so curl's exit status alone is not a success
            # signal — the body's "code" field is.
            resp="$(curl -sS "$BASE/api/user/checkin" \
                -H 'accept: application/json, text/plain, */*' \
                -H 'accept-language: zh-CN,zh;q=0.9' \
                -H 'content-type: application/json;charset=UTF-8' \
                -H 'origin: '"$BASE" \
                -H 'priority: u=1, i' \
                -H 'sec-ch-ua: "Chromium";v="158", "Not.A/Brand";v="24", "Google Chrome";v="158"' \
                -H 'sec-ch-ua-mobile: ?0' \
                -H 'sec-ch-ua-platform: "Windows"' \
                -H 'sec-fetch-dest: empty' \
                -H 'sec-fetch-mode: cors' \
                -H 'sec-fetch-site: same-origin' \
                -H "user-agent: $UA" \
                -b "$COOKIE" \
                --data-raw "$body")"
            # $? here is the exit status of the command substitution, which IS curl's
            # exit status (the assignment itself succeeds regardless).
            curl_rc=$?

            if [ "$curl_rc" -ne 0 ]; then
                echo "请求失败 (curl 退出码 $curl_rc)"
            else
                echo "$resp"
                # 语义: code == 0 -> 本次签到成功, 拿到积分;
                #       code == 1 且 repeated == true -> 今天已经签过, 属于成功状态, 不该重试;
                #       code == -2 -> cookie 过期/无权限。
                code="$(jget "$resp" code)"
                repeated="$(jget "$resp" repeated)"
                points="$(jget "$resp" points)"
                message="$(jget "$resp" message)"

                if [ "$code" = "0" ]; then
                    echo "签到成功！本次获得 ${points:-0} 积分。${message:+ $message}"
                    exit 0
                fi
                if [ "$code" = "1" ] && [ "$repeated" = "true" ]; then
                    echo "今天已经签到过了（repeated=true），无需重复签到。${message:+ $message}"
                    exit 0
                fi
                echo "签到失败 (code=${code:-?}) — 通常是 cookie 过期, 换 bin/checkin.sh 顶部的 COOKIE"
            fi
        fi
    fi

    if [ "$i" -lt "$max_retries" ]; then
        echo "$retry_delay 秒后重试..."
        sleep "$retry_delay"
    fi
done

echo "所有重试均失败，签到请求未成功。"
exit 1
