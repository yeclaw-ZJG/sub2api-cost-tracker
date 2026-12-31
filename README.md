**源头中转 [yeclaw.cc](https://www.yeclaw.cc/?aff=NQ7VQ4Q8)**

# Sub2API 上游成本追踪与自动调价系统

**v0.2.34**　[下载独立 ZIP](https://github.com/yeclaw-ZJG/sub2api-cost-tracker/releases/download/v0.2.34/sub2api-cost-tracker-v0.2.34.zip) · [SHA-256](https://github.com/yeclaw-ZJG/sub2api-cost-tracker/releases/download/v0.2.34/sub2api-cost-tracker-v0.2.34.zip.sha256) · [发布记录](https://github.com/yeclaw-ZJG/sub2api-cost-tracker/releases/tag/v0.2.34)

下载 ZIP 和同名校验文件，在两份文件所在的目录执行以下命令。后面的示例均从解压后的项目目录运行。

```sh
set -eu
sha256sum -c sub2api-cost-tracker-v0.2.34.zip.sha256
unzip sub2api-cost-tracker-v0.2.34.zip
cd sub2api-cost-tracker-v0.2.34
sha256sum -c SHA256SUMS
```

保留自动调价规则、基线及审计记录。已在官方 309 条迁移的数据库验证调价只改变分组基础倍率，8K 图片单价和联网搜索单价保持不变。已有安装无需重跑安装 SQL。

跟踪上游基础成本倍率，用首次确认的售价与成本比例计算目标售价。上游涨价时按规则提高分组基础倍率，上游降价时保留售价。提供命令行预览、自动执行、成本历史和调价审计。

**默认只读预览。** 只有明确执行 `--apply` 才允许改价，必须同时满足数据库已登记、配置一致、分组利润控制已开启、账号唯一、探测有效和售价未超限等条件。

适配 Sub2API v0.2.34，使用原生上游计费探测和成本同步结果，不额外向上游发请求。无需替换 Sub2API 可执行文件或安装其他 yeclaw 扩展。正式安装会创建数据库对象，先在独立测试库验证。

## 从 v0.1.0、v0.2.32 或 v0.2.33 更新

保留现有数据库对象和私有配置。确认旧任务已经停下，在新目录安装依赖并使用原运行角色和配置执行 `--preview`。对照 `--history` 核实成本来源、限价和当前售价，再恢复唯一的执行进程。`--install` 只供首次安装。`lab.sql` 只能在空白测试库运行。

## 快速演示

从 [独立下载页](https://github.com/yeclaw-ZJG/sub2api-cost-tracker/releases) 取得 ZIP 及校验值，解压进入目录。离线演示只需 Python 3.10 或更高版本。

```sh
sha256sum -c SHA256SUMS
python3 -m unittest -v
python3 tracker.py config.example.json --demo
```

演示校验配置格式并运行下面这组固定的合成样例。它不连接数据库。首次成本为 0.50，售价为 1.25，已批准的最高售价为 2.50。

| 最新成本 | 目标售价 | 实际售价 | 规则 |
| --- | --- | --- | --- |
| 0.50 | 1.2500 | 1.2500 | 建立基线 |
| 0.60 | 1.5000 | 1.5000 | 成本上升，按比例上调 |
| 0.42 | 1.0500 | 1.5000 | 成本下降，保留售价 |
| 0.55 | 1.3750 | 1.5000 | 反弹后仍低于现价，不重复上调 |
| 0.75 | 1.8750 | 1.8750 | 继续按最初比例计算 |
| 1.20 | 3.0000 | 1.8750 | 超过限价，暂停并提示复核 |

**目标售价 = 基线售价 × 新成本 ÷ 基线成本**，结果按十进制四舍五入到 4 位。不会用每次舍入后的售价重新累乘。首次和重新建立基线均保留现价。管理员手工改价时，在下一次有效执行中按当前售价与当前成本建立新基线。

## 安装前的演练

如有 PostgreSQL 17 测试环境，可在**新建的空白测试库**执行 [lab.sql](lab.sql)。它会检查是否为空、创建最小示例表、载入同一份正式策略并运行 18 个断言，最后回滚。请指定明确的测试连接，不能使用正式 Sub2API 数据库。

```sh
psql -X -v ON_ERROR_STOP=1 -d empty_pricing_lab -f lab.sql
```

## 接入已有站点

### 1. 确认原生配置

- 先做好数据库备份，核对 [安装 SQL](install.sql) 和分组定价，暂停针对同组的其他自动调价程序。避免迁移、批量修改账号或导入数据时执行调价。
- 目标应为启用中的标准计费分组，开启原生利润控制。只绑定一个未删除的上游账号。账号须处于活动、允许调度、API Key 类型，平台与分组相同。本工具不会替你更改上述开关。
- 在 Sub2API 启用原生计费探测和上游倍率同步，等到可用的按 Token 计费快照。成本取 `resolved_rate_multiplier`，按 4 位小数核对同步值和账号当前成本。接受范围大于 0 且不超过 100。快照须有明确时区、未过期，最长有效期 48 小时。
- 不支持多上游加权、订阅组或根据图片、视频、峰值费率调整基础倍率。个人折扣、分组原有高峰参数、模型单价和历史账单都不改。公开版不自动发送调价公告，请按自己的运营流程告知受影响用户。

### 2. 设置允许自动调价的分组

```sh
python3 -m venv .venv
. .venv/bin/activate
python -m pip install -r requirements.txt
mkdir -p ../private
chmod 700 ../private
cp config.example.json ../private/pricing.json
```

将 `../private/pricing.json` 替换为自己的规则。示例编号只用于演示。每个分组只能有一条规则。

| 字段 | 含义 |
| --- | --- |
| `interval_seconds` | 循环间隔，15 至 86400 秒。轮询快于原生探测也只会处理一次同一快照 |
| `group_id` | 允许管理的分组数字编号 |
| `account_id` | 确认绑定的唯一上游账号编号。更换账号需重新登记 |
| `max_rate` | 允许上调到的最高基础倍率，必须用正十进制字符串，最多 4 位小数。超限保留现价，不会强制降价 |
| `enabled` | 明确填 `true` 或 `false`。停用请保留规则，设置为 `false` 并执行 `--configure` |

### 3. 由数据库管理员安装

通过 PostgreSQL 标准环境变量设置连接。用受保护的 pgpass 文件或服务管理器提供口令。跨机器连接按自己的证书设置 TLS。以下均为示例值。

```sh
export PGHOST=postgres.example.org PGPORT=5432 PGDATABASE=sub2api PGUSER=pricing_installer
export PGSSLMODE=verify-full
python tracker.py ../private/pricing.json --install
```

使用受信任、具备管理相关表、触发器及建立 schema 权限的数据库角色。建议由应用对象所有者执行，不给常驻任务分配管理员权限。确保 `public` schema 只允许受信任的管理员创建对象。脚本在同一事务创建 `yeclaw_cost`、规则表、基线表、审计表、函数及触发器。触发器用于在分组策略、人工售价、账号绑定或来源变化时标记基线失效。它们不会主动调价。遇到同名 schema 会停止。安装后执行预览确认状态。

只读预览和实际执行可交给不同角色。下列为可选的最小角色授权示例，两个角色应已由管理员创建且有目标库的连接权限。数据库会再次核对已登记的账号、限价和启用状态。具有执行权限的角色能触发**所有已登记且开启的规则**，请只授权给受信任的工作进程。审计表包含成本等经营信息。

```sql
GRANT USAGE ON SCHEMA yeclaw_cost TO pricing_viewer, pricing_worker;
GRANT EXECUTE ON FUNCTION yeclaw_cost.preview(bigint,bigint,numeric,boolean)
  TO pricing_viewer, pricing_worker;
GRANT SELECT ON yeclaw_cost.events TO pricing_viewer, pricing_worker;
GRANT EXECUTE ON FUNCTION yeclaw_cost.apply_rule(bigint,bigint,numeric,boolean)
  TO pricing_worker;
```

无需给运行角色直接读取账号、密钥表或修改分组的权限。安装及配置变更由管理角色单独执行，运行角色无需获得上述表的写权限。

### 4. 预览、启用与核对

```sh
# 使用只读角色检查，省略 --preview 仍是预览
PGUSER=pricing_viewer python tracker.py ../private/pricing.json --preview

# 逐项确认分组、成本、现价和上限后，单次执行
PGUSER=pricing_worker python tracker.py ../private/pricing.json --apply

# 查看最近 30 个基线、成本变化或调价事件
PGUSER=pricing_viewer python tracker.py ../private/pricing.json --history 30

# 需要自动运行时再启动。停止进程即可停止轮询
PGUSER=pricing_worker python tracker.py ../private/pricing.json --apply --loop
```

使用 `--loop` 而不加 `--apply` 会持续预览。只读预览不保存基线或历史。历史记录包含新建基线、成本变化和已执行调价，未变化的重复探测不产生冗余事件。保留命令的 JSON 输出以便审查暂停原因。输出可能包含成本和内部编号，不宜公开。

| action | 含义 |
| --- | --- |
| `baseline` | 首次或变更后重建基线，保留当前售价 |
| `observe` | 更新观测值，价格保持不变 |
| `raise` | 预览时表示建议上调，实际执行以 `mode=apply` 和 `price_changes` 为准 |
| `unchanged` | 相同快照已处理 |
| `disabled` | 登记规则或分组利润控制已关闭 |
| `paused` | 绑定、快照、限价等条件未通过。查看 `reason` 与中文 `message` |
| `error` | 事务结果需核对，请检查连接、权限、SQLSTATE 和历史 |

每个分组在自己的事务内执行。价格变化、原生认证缓存失效、调度通知、基线更新与审计共同提交或回滚。不同分组独立处理，部分分组可能已成功。单次退出码 0 表示本轮无待核对项，1 表示启动或连接失败，2 表示至少一个分组暂停或出错。数据库连接中断时，重试前先检查审计表。

### 5. 修改、停用和回退

- 修改规则后用安装角色执行 `python tracker.py ../private/pricing.json --configure`，再重启读取配置的进程。登记只更新列出的分组。直接删除本地条目不会停用数据库中的旧规则。先设置 `enabled=false` 并重新登记，再删除本地条目。
- 切换上游后核对路由和下一笔成功探测。切换授权、账号来源或绑定时会重建基线。更改同一代理背后的供应商等未被数据库感知的操作，请先停用并登记，待新成本同步后重新启用。
- 停用只影响未来执行，已生效的售价由站长按审计记录手动确认是否恢复。若需要卸下业务表触发器，停止全部任务并备份后，由安装角色核对并运行 `psql -X -v ON_ERROR_STOP=1 -f detach.sql`。此操作停用全部已登记规则，保留当前售价和私有审计。卸下后不要重新启用旧规则，恢复请使用安装前备份或经过审阅的重装流程。

## 验证范围

15 项离线单测，空库脚本 18 个 SQL 断言。在官方 309 份迁移构建的 PostgreSQL 17 临时数据库中完成 72 项检查，包括受限角色、开关切换、超限、过期、多账号、人工定价、审计失败回滚、8K 和搜索单价保留、停用和 24 个并发执行任务。一次成本变化只写入一条调价事件。测试使用合成数据和本地临时库。

[策略代码](install.sql) · [执行脚本](tracker.py) · [停用脚本](detach.sql) · [来源和许可](NOTICE.md)
