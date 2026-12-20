#!/usr/bin/env python3
"""Read native Sub2API probe snapshots. Write only explicitly enabled, approved group rules."""

from __future__ import annotations

import argparse
from decimal import Decimal, ROUND_HALF_UP, localcontext
import json
from pathlib import Path
import re
import sys
import time

ROOT = Path(__file__).resolve().parent
D = Decimal
MAX_ID = 2**63 - 1
LABELS = {
    "rule_mismatch": "配置与已登记规则不同，需用管理角色确认",
    "policy_disabled": "本站规则已停用",
    "profit_control_off": "分组未启用利润控制",
    "invalid_group": "分组缺失、非活动、非标准计费或售价无效",
    "binding_mismatch": "需绑定唯一且与规则相符的上游账号",
    "invalid_account": "上游账号停用、暂停调度、平台不符或类型不支持",
    "sync_disabled": "上游探测和倍率同步需同时启用",
    "invalid_snapshot": "缺少有效的按 Token 计费快照",
    "inconsistent_cost": "探测数值超限或与已同步的成本倍率不一致",
    "invalid_time": "快照时间格式无效",
    "stale_snapshot": "快照过期、时间异常或有效期过长",
    "dependencies_missing": "数据库依赖、触发器或分组外键不符合预期",
    "waiting_for_new_source": "上游设置发生过变化，等待新的成本探测",
    "older_snapshot": "探测时间早于上次记录",
    "inconsistent_time": "同一探测时刻出现不同成本",
    "busy": "同一分组正在处理",
    "first_seen": "首次建立基线，保留现价",
    "manual_price": "管理员改价，按现价与当前成本重新建立基线",
    "group_changed": "分组策略变化，重新建立基线",
    "policy_changed": "自动调价规则切换，重新建立基线",
    "source_changed": "上游配置变化，重新建立基线",
    "binding_changed": "绑定关系变化，重新建立基线",
    "already_processed": "本次探测已处理",
    "same_cost": "成本未变",
    "decrease_held": "成本下降，保留售价和原始基线",
    "covered": "当前售价已覆盖目标",
    "ceiling_exceeded": "候选售价超过已批准上限，等待人工确认",
    "cost_increased": "按基线比例上调",
    "missing_install": "请先核验版本，由数据库管理角色执行 --install",
    "database_error": "事务未确认，请核对连接、授权、表结构和审计记录",
    "need_read_committed": "写入需使用默认的读已提交隔离级别",
}


class Invalid(ValueError):
    pass


def require(condition, message):
    if not condition:
        raise Invalid(message)


def unique(pairs):
    obj = {}
    for k, v in pairs:
        require(k not in obj, "配置文件中存在重复字段")
        obj[k] = v
    return obj


def config(path):
    obj = json.loads(path.read_text(encoding="utf-8-sig"), object_pairs_hook=unique)
    require(
        isinstance(obj, dict) and set(obj) == {"interval_seconds", "groups"},
        "配置需包含 interval_seconds 和 groups",
    )
    require(
        type(obj["interval_seconds"]) is int and 15 <= obj["interval_seconds"] <= 86400,
        "运行间隔须为 15 到 86400 秒",
    )
    require(
        isinstance(obj["groups"], list) and 1 <= len(obj["groups"]) <= 500,
        "每份配置需列出 1 到 500 个分组",
    )
    seen = set()
    for r in obj["groups"]:
        require(
            isinstance(r, dict) and set(r) == {"group_id", "account_id", "enabled", "max_rate"},
            "请核对分组字段",
        )
        for key in ("group_id", "account_id"):
            require(type(r[key]) is int and 0 < r[key] <= MAX_ID, "分组和账号须为正整数编号")
        require(r["group_id"] not in seen, "同一分组存在多条规则")
        seen.add(r["group_id"])
        require(type(r["enabled"]) is bool, "请明确指定 enabled 为布尔值")
        v = r["max_rate"]
        require(
            isinstance(v, str)
            and re.fullmatch(r"(?:[1-9][0-9]{0,5}|0)(?:\.[0-9]{1,4})?", v)
            and D(v) > 0,
            "max_rate 请填写正十进制字符串，整数最多 6 位，小数最多 4 位",
        )
    return obj


def rule_args(rule):
    return (rule["group_id"], rule["account_id"], D(rule["max_rate"]), rule["enabled"])


def demo():
    price = D("1.25")
    cost = D("0.50")
    base_price, base_cost = price, cost
    rows = []
    with localcontext() as ctx:
        ctx.prec = 48
        for i, v in enumerate(["0.50", "0.60", "0.42", "0.55", "0.75", "1.20"]):
            new = D(v)
            before = price
            candidate = (base_price * new / base_cost).quantize(D("0.0001"), rounding=ROUND_HALF_UP)
            if i == 0:
                op, note = "baseline", "first_seen"
            elif new <= cost:
                op, note = "observe", "decrease_held" if new < cost else "same_cost"
            elif candidate <= price:
                op, note = "observe", "covered"
            elif candidate > D("2.5000"):
                op, note = "paused", "ceiling_exceeded"
            else:
                price = candidate
                op, note = "raise", "cost_increased"
            rows.append(
                {
                    "action": op,
                    "cost": str(new),
                    "price": str(before),
                    "candidate": str(candidate),
                    "new_price": str(price),
                    "reason": note,
                    "message": LABELS[note],
                }
            )
            if op != "paused":
                cost = new
    return {"demo": True, "applied": False, "events": rows, "max_rate": "2.5000"}


UPSERT = """
INSERT INTO yeclaw_cost.policy AS p(group_id,account_id,max_rate,enabled)
VALUES (%s,%s,%s,%s)
ON CONFLICT (group_id) DO UPDATE SET account_id=EXCLUDED.account_id,
    max_rate=EXCLUDED.max_rate,enabled=EXCLUDED.enabled,updated_at=clock_timestamp()
WHERE (p.account_id,p.max_rate,p.enabled) IS DISTINCT FROM
      (EXCLUDED.account_id,EXCLUDED.max_rate,EXCLUDED.enabled)
"""


def connect(driver, readonly):
    db = driver.connect(
        autocommit=True,
        connect_timeout=6,
        application_name="yeclaw_cost",
        options="-c search_path=pg_catalog,pg_temp -c lock_timeout=1800 -c statement_timeout=12000 -c timezone=UTC",
    )
    if readonly:
        db.execute("SET default_transaction_read_only=on")
    return db


def set_rules(db, c, install):
    with db.transaction():
        if install:
            if db.execute("SELECT to_regnamespace('yeclaw_cost') IS NOT NULL").fetchone()[0]:
                raise Invalid("已有同名 schema，安装已停止。核对版本后可使用 --configure 修改规则")
            # SECURITY DEFINER resolves native trigger functions with a trusted public schema.
            unsafe = db.execute("""SELECT EXISTS (
              SELECT 1 FROM pg_namespace n,
              aclexplode(COALESCE(n.nspacl,acldefault('n',n.nspowner))) a
              WHERE n.nspname='public' AND a.grantee=0 AND a.privilege_type='CREATE')""").fetchone()[
                0
            ]
            require(
                not unsafe,
                "请先由管理员核对 public schema 的创建权限，不能允许 PUBLIC 任意创建对象",
            )
            for relation in (
                "accounts",
                "groups",
                "account_groups",
                "scheduler_outbox",
                "auth_cache_invalidation_outbox",
            ):
                require(
                    db.execute(
                        "SELECT to_regclass(%s) IS NOT NULL", ("public." + relation,)
                    ).fetchone()[0],
                    "缺少 Sub2API 依赖表",
                )
            db.execute((ROOT / "install.sql").read_text(encoding="utf-8"), prepare=False)
        changed = 0
        for r in sorted(c["groups"], key=lambda r: r["group_id"]):
            changed += db.execute(UPSERT, rule_args(r)).rowcount
    return {
        "mode": "install" if install else "configure",
        "rules_changed": changed,
        "price_changes": 0,
    }


def history(db, c, n):
    gids = [r["group_id"] for r in c["groups"]]
    result = db.execute(
        """SELECT id,changed_at,group_id,account_id,action,reason,observed_at,previous_cost,
        cost,before_rate,after_rate,base_price,base_cost FROM yeclaw_cost.events
        WHERE group_id=ANY(%s::bigint[]) ORDER BY id DESC LIMIT %s""",
        (gids, n),
    )
    keys = [col.name for col in result.description]
    return {"mode": "history", "events": [dict(zip(keys, row)) for row in result]}


def process(db, rule, apply):
    with db.transaction():
        if apply:
            db.execute("SET TRANSACTION ISOLATION LEVEL READ COMMITTED")
            stmt = "SELECT yeclaw_cost.apply_rule(%s,%s,%s,%s)"
        else:
            db.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
            stmt = "SELECT yeclaw_cost.preview(%s,%s,%s,%s)"
        result = db.execute(stmt, rule_args(rule)).fetchone()[0]
    return result


def cycle(driver, c, apply):
    results = []
    with connect(driver, not apply) as db:
        for r in c["groups"]:
            try:
                item = process(db, r, apply)
            except driver.Error as exc:
                item = {
                    "group_id": r["group_id"],
                    "action": "error",
                    "reason": "missing_install"
                    if exc.sqlstate in ("3F000", "42883")
                    else "database_error",
                    "sqlstate": exc.sqlstate,
                }
            item["message"] = LABELS.get(item["reason"], item["reason"])
            results.append(item)
    return {
        "mode": "apply" if apply else "preview",
        "apply_requested": apply,
        "price_changes": sum(1 for r in results if apply and r["action"] == "raise"),
        "needs_review": sum(1 for r in results if r["action"] in ("paused", "error")),
        "groups": results,
    }


def show(obj):
    print(json.dumps(obj, ensure_ascii=False, default=str, allow_nan=False), flush=True)


def main():
    cli = argparse.ArgumentParser(description="跟踪 Sub2API 已同步的上游成本，默认只读预览")
    cli.add_argument("config", type=Path)
    opts = cli.add_mutually_exclusive_group()
    opts.add_argument("--demo", action="store_true", help="合成数据演示，不连接数据库")
    opts.add_argument("--install", action="store_true", help="安装数据库对象和规则，不改价格")
    opts.add_argument("--configure", action="store_true", help="只登记或修改列出的规则，不改价格")
    opts.add_argument("--preview", action="store_true", help="预览已登记规则")
    opts.add_argument("--apply", action="store_true", help="执行规则，可能上调分组倍率")
    opts.add_argument("--history", type=int, metavar="N", help="只看最近 N 条成本及调价记录")
    cli.add_argument("--loop", action="store_true", help="按配置周期重复预览或执行")
    args = cli.parse_args()
    require(
        not (
            args.loop and (args.demo or args.install or args.configure or args.history is not None)
        ),
        "循环只支持预览或 --apply",
    )
    c = config(args.config)
    if args.demo:
        show(demo())
        return 0
    if args.history is not None:
        require(1 <= args.history <= 1000, "历史条数范围为 1 到 1000")
    try:
        import psycopg
    except ImportError:
        raise Invalid("请先安装 requirements.txt") from None
    if args.install or args.configure or args.history is not None:
        try:
            with connect(psycopg, args.history is not None) as db:
                if args.history is not None:
                    show(history(db, c, args.history))
                else:
                    show(set_rules(db, c, args.install))
            return 0
        except psycopg.Error as exc:
            raise Invalid(
                "操作未确认，请核对数据库连接、对象和授权。SQLSTATE " + (exc.sqlstate or "未知")
            ) from None
    while True:
        try:
            result = cycle(psycopg, c, args.apply)
            show(result)
            status = 2 if result["needs_review"] else 0
        except psycopg.Error as exc:
            show(
                {
                    "mode": "apply" if args.apply else "preview",
                    "error": "database_unavailable",
                    "sqlstate": exc.sqlstate,
                }
            )
            status = 1
        if not args.loop:
            return status
        time.sleep(c["interval_seconds"])


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Invalid as exc:
        sys.exit(str(exc))
    except (ValueError, TypeError, OSError, KeyError, OverflowError):
        sys.exit("请核对配置内容、文件权限及数据库版本")
    except KeyboardInterrupt:
        sys.exit(130)
