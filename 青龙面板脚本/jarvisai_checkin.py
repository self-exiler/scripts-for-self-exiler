#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""JarvisAI 每日签到和战甲补给箱脚本（青龙面板）

首次运行前在青龙环境变量中设置：
  JARVISAI_TOKEN          浏览器 localStorage 中的 auth_token
  JARVISAI_REFRESH_TOKEN  浏览器 localStorage 中的 refresh_token

可选：
  JARVISAI_TOKEN_CACHE     令牌缓存 JSON 路径，默认与脚本同目录

脚本会刷新令牌，并在缓存文件中保存轮换后的令牌。重新登录后，删除令牌缓存
并更新上述两个环境变量。请勿将令牌写入日志或提交到版本库。
缓存不可写时会在刷新前停止；刷新后保存失败时继续本次操作，但以失败状态结束，
此时需要修复缓存路径并重新获取两个令牌。
"""

import json
import math
import os
import sys
import tempfile
import time
from pathlib import Path

try:
    import requests
except ImportError:
    print("[错误] 缺少 requests 库，请在青龙面板依赖管理中安装 requests")
    sys.exit(1)

BASE_URL = "https://jarvisai.to"
TIMEOUT = 20
TOKEN_CACHE = Path(
    os.environ.get("JARVISAI_TOKEN_CACHE", str(Path(__file__).with_name(".jarvisai_auth.json")))
)


class JarvisError(Exception):
    def __init__(self, message, status_code=None, code=None):
        super().__init__(message)
        self.status_code = status_code
        self.code = code


def log(level, message):
    print(f"[JarvisAI] [{level}] {message}")


def read_credentials():
    credentials = {
        "access_token": os.environ.get("JARVISAI_TOKEN", "").strip(),
        "refresh_token": os.environ.get("JARVISAI_REFRESH_TOKEN", "").strip(),
    }

    if TOKEN_CACHE.is_file():
        try:
            cached = json.loads(TOKEN_CACHE.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            raise JarvisError(f"令牌缓存无法读取：{exc}") from exc
        if not isinstance(cached, dict):
            raise JarvisError("令牌缓存格式错误，请删除缓存并重新配置两个令牌")
        for name in credentials:
            value = cached.get(name, "")
            if not isinstance(value, str):
                raise JarvisError("令牌缓存格式错误，请删除缓存并重新配置两个令牌")
            if value.strip():
                credentials[name] = value.strip()

    if not credentials["access_token"]:
        raise JarvisError("未设置 JARVISAI_TOKEN，也没有可用的令牌缓存")
    return credentials


def check_cache_writable():
    try:
        TOKEN_CACHE.parent.mkdir(parents=True, exist_ok=True)
        if TOKEN_CACHE.exists() and not TOKEN_CACHE.is_file():
            raise OSError("缓存路径不是文件")
        with tempfile.TemporaryFile(dir=TOKEN_CACHE.parent) as probe:
            probe.write(b"{}")
            probe.flush()
            os.fsync(probe.fileno())
    except OSError as exc:
        raise JarvisError(
            f"令牌缓存不可写，尚未刷新令牌。请检查 JARVISAI_TOKEN_CACHE 的目录和权限：{exc}"
        ) from exc


def save_credentials(credentials):
    TOKEN_CACHE.parent.mkdir(parents=True, exist_ok=True)
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w", encoding="utf-8", dir=TOKEN_CACHE.parent,
            prefix=f"{TOKEN_CACHE.name}.", suffix=".tmp", delete=False,
        ) as handle:
            temporary = Path(handle.name)
            json.dump(credentials, handle)
            handle.flush()
            os.fsync(handle.fileno())
        temporary.replace(TOKEN_CACHE)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def response_json(response):
    try:
        data = response.json()
    except ValueError as exc:
        raise JarvisError(
            f"服务器返回非 JSON 响应（HTTP {response.status_code}）", response.status_code
        ) from exc

    if not isinstance(data, dict):
        raise JarvisError("服务器返回了无法识别的数据格式", response.status_code)
    if (not response.ok or data.get("error") or data.get("success") is False
            or ("code" in data and data["code"] != 0)):
        message = data.get("error") or data.get("message")
        if isinstance(message, dict):
            message = message.get("message") or message.get("code")
        raise JarvisError(
            str(message or f"请求失败（HTTP {response.status_code}）"),
            response.status_code, data.get("code"),
        )
    return data


def refresh_credentials(session, credentials):
    refresh_token = credentials.get("refresh_token")
    if not refresh_token:
        log("提示", "未配置刷新令牌；访问令牌过期后需重新配置")
        return credentials, True

    check_cache_writable()
    response = session.post(
        f"{BASE_URL}/api/v1/auth/refresh",
        json={"refresh_token": refresh_token},
        timeout=TIMEOUT,
    )
    payload = response_json(response)
    payload = payload.get("data", payload)
    access_token = payload.get("access_token") if isinstance(payload, dict) else None
    if not isinstance(access_token, str) or not access_token.strip():
        raise JarvisError("刷新令牌接口未返回访问令牌，请检查青龙变量或重新登录")
    new_refresh_token = payload.get("refresh_token") or refresh_token
    if not isinstance(new_refresh_token, str) or not new_refresh_token.strip():
        raise JarvisError("刷新令牌接口返回的刷新令牌格式异常")

    credentials = {
        "access_token": access_token.strip(),
        "refresh_token": new_refresh_token.strip(),
    }
    try:
        save_credentials(credentials)
    except OSError as exc:
        log("警告", f"令牌已刷新，但轮换后的令牌未能保存：{exc}。本次使用内存中的令牌继续执行")
        log("警告", "请修复缓存路径，重新从浏览器获取两个令牌，并删除旧缓存；本次任务将以失败状态结束")
        return credentials, False
    log("成功", "登录令牌已刷新并保存")
    return credentials, True


def api(session, method, path):
    response = session.request(
        method,
        f"{BASE_URL}/perks/api/{path}",
        timeout=TIMEOUT,
    )
    return response_json(response)


def box_count(status, tier):
    boxes = status.get("boxes")
    count = boxes.get(str(tier)) if isinstance(boxes, dict) else None
    if type(count) is not int or count < 0:
        raise JarvisError(f"状态响应中的 Mark {tier} 补给箱库存缺失或格式异常")
    return count


def get_status(session):
    status = api(session, "GET", "status")
    user = status.get("user")
    checkin = status.get("checkin")
    if not isinstance(user, dict) or not isinstance(user.get("banned"), bool):
        raise JarvisError("状态响应中的账号信息缺失或格式异常")
    if user["banned"]:
        raise JarvisError("账号已停用，停止执行", 403)
    if not isinstance(checkin, dict) or not isinstance(checkin.get("done"), bool):
        raise JarvisError("状态响应中的签到信息缺失或格式异常")
    for tier in (1, 2, 3):
        box_count(status, tier)
    return status


def reward_amount(result):
    amount = result.get("amount")
    if type(amount) not in (int, float) or not math.isfinite(amount) or amount < 0:
        raise JarvisError("奖励响应中的金额缺失或格式异常，无法确认操作结果")
    return amount


def perform_checkin(session, status):
    if status["checkin"]["done"]:
        log("跳过", "今天已经签到")
        return status

    result = api(session, "POST", "checkin")
    amount = reward_amount(result)
    streak = result.get("streak")
    if type(streak) is not int or streak < 1:
        raise JarvisError("签到响应中的连续天数缺失或格式异常，无法确认签到结果")
    status = get_status(session)
    if not status["checkin"]["done"]:
        raise JarvisError("签到请求已返回，但重新查询后仍未签到，无法确认签到成功")
    if result.get("capped") and not amount:
        log("成功", f"签到完成，连续第 {streak} 天；签到额度已到上限")
    else:
        log("成功", f"签到完成，到账 ${amount}，连续第 {streak} 天")
    return status


def open_boxes(session, status):
    completed = True
    for tier in (1, 2, 3):
        total = box_count(status, tier)
        for index in range(total):
            if box_count(status, tier) <= 0:
                break
            try:
                result = api(session, "POST", f"open/{tier}")
                amount = reward_amount(result)
                rarity = result.get("rarity")
                remaining = result.get("left")
                if (rarity not in ("normal", "rare", "legend")
                        or type(remaining) is not int or remaining < 0
                        or result.get("tier", tier) != tier):
                    raise JarvisError("开箱响应格式异常，无法确认操作结果")
            except JarvisError as exc:
                if (exc.status_code in (401, 403, 429)
                        or exc.code in (401, 403, 429, "UNAUTHORIZED", "FORBIDDEN", "TOKEN_EXPIRED", "RATE_LIMITED")):
                    raise
                status = get_status(session)
                if exc.status_code in (400, 404, 409) and box_count(status, tier) == 0:
                    log("跳过", f"Mark {tier} 库存已耗尽，继续处理其他档次")
                else:
                    completed = False
                    log("失败", f"Mark {tier} 开箱未完成：{exc}。本次停止处理该档，继续处理其他档次")
                break
            except requests.RequestException as exc:
                log("警告", f"Mark {tier} 开箱请求异常，结果未确认：{exc}。查询库存后继续其他档次，不重复提交本次开箱")
                status = get_status(session)
                completed = False
                break
            log("成功", f"Mark {tier} 补给箱 {index + 1}/{total}：${amount}（{rarity}）")
            status = get_status(session)
            if index + 1 < total and box_count(status, tier) > 0:
                time.sleep(0.5)
    return completed


def run():
    try:
        credentials = read_credentials()
        with requests.Session() as session:
            session.headers.update({
                "Accept": "application/json",
                "User-Agent": "JarvisAI-Checkin/1.0",
            })
            credentials, cache_saved = refresh_credentials(session, credentials)
            session.headers["Authorization"] = f"Bearer {credentials['access_token']}"
            status = get_status(session)
            status = perform_checkin(session, status)
            boxes_completed = open_boxes(session, status)
            if not cache_saved:
                log("失败", "本次操作已处理，但轮换后的令牌未保存，请按前面的提示重新配置令牌")
                return 1
            if not boxes_completed:
                log("失败", "部分补给箱操作未完成或结果未确认，请查看前面的日志")
                return 1
            log("完成", "签到和可用补给箱处理完毕")
            return 0
    except requests.RequestException as exc:
        log("失败", f"网络请求异常：{exc}")
    except JarvisError as exc:
        log("失败", str(exc))
    except OSError as exc:
        log("失败", f"令牌缓存读写异常：{exc}")
    except (KeyError, TypeError, ValueError) as exc:
        log("失败", f"响应数据格式异常：{exc}")
    return 1


if __name__ == "__main__":
    sys.exit(run())
