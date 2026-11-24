# 元数据与标签公开 HTTP 隔离验收（2026-11-24）

标签树、单照片关联和部分失败语义已在真实服务通过。元数据即时 PUT/GET 与预期合同相符，但在指定缓存镜像完成异步派生后，复现 **显式时区被坐标推断时区替换、零坐标变 null、评分 -1 变 null**。本轮不是全部通过，也没有把这三项旧镜像结果直接归因于当前本地服务端源码。

实际客户端 HTTP：**189 次**，其中 188 次有完整结构化请求/原始响应账本，另 1 次早期 readiness GET 的 200/`pong` 来源为工具记录，原始 header/精确时间未捕获。主要请求在 20:38:11–20:45:19 Asia/Shanghai，20:48:54 完成回收。

总计 **423 条断言：396 通过、27 失败**。主账本 393 条中 368 通过、25 失败：24 条为上述三类合同偏离及零坐标丢失后的重复保持检查，另 1 条是已纠正的测试账号创建路由错误。额外两次准备期挂载检查各 15 条、各 1 失败，独立保留；不丢弃失败或将复现偏离算成修复通过。标签阶段 120 条全部通过。

## 对象与隔离

| 项目 | 本轮实际值 |
| --- | --- |
| Docker project | `remmich-meta-20261124-kqwnvd`，4 个新容器：server、独立 curl client、PostgreSQL、Valkey |
| 服务/工具镜像 | `sha256:7310097df26f44abf163771913abd5cbfd5d6b93018a8adb66d2238b723ca223` |
| 镜像 revision | `c15f4ca09a26ae1dc905e351dedc79579f63960a`，日志版本 v3.4.2；不是当前本地 `301d510` 等源码构建产物 |
| PostgreSQL | `sha256:178719aeb38df6f0ce8edc1d8320008379fcf04eb3444e76419cc98d9861e331` |
| Valkey | `sha256:726dea3590a895d94203fe918b97ae2af8f609f04675590be0070cf64797ba88` |
| 网络 | 唯一新建 `internal: true`、`10.245.24.80/28`；每个容器只加入此网；无宿主端口 |
| 调用 | 独立 client 容器执行 curl 到 `http://server:2283/api`；服务 `IMMICH_ENV=testing`、显式 `IMMICH_HOST=0.0.0.0`，不是在服务进程内调用方法 |
| 数据 | 两个新随机密码合成账号、两个 FFmpeg 生成的 64×48 JPEG；全新 PG/Valkey/媒体目录，不复用任何旧库或生产数据 |
| 外部能力 | 本轮配置关闭 ML/reverse geocoding，网络 Internal=true（未额外做出网探测）；未调用公共 Photon；坐标全部是测试输入 |

仅使用缓存镜像，没有 pull、镜像构建/发布、macOS CI、生产容器/网络/env/凭据/图库访问或变更。客户端对照提交为 `36a8500`，**Swift 未执行**。

准备期 Docker 默认地址池耗尽，因此改为 daemon 接受且无重叠的新独立 /28。镜像自带 `/data` VOLUME 让初版 client 获得匿名卷，挂载前置检查拒绝；第二次检查发生在 client 重建尚未完成时，仍拒绝旧挂载。最终全部绑定新任务目录后才进入业务。账号夹具曾向旧 `/users` 发 POST 得 404，核对后改 `/admin/users` 得 201；同一新项目的首个 admin/signup/login 真实成功记录保留，没有重置生产或真实会话。

## 元数据：即时保存与最终派生必须分开

每次变更都是一次 PUT，后续只 GET 观察，不自动重发。公开 `GET /assets/:id` 保留完整 EXIF、已有经纬度、date/timeZone/rating、localDateTime、fileCreatedAt、taskStatuses；`GET /jobs` 记录 sidecar/metadataExtraction 队列。20 个有派生影响的写阶段均先达到本资源新 generation 的 `metadata-extraction=completed`（generation 2→21、completedAt 不早于本次 PUT 开始），且相关队列 active/waiting/delayed/paused 均 0，再推进下一写。最后复现还在每次写前额外检查 active/waiting/delayed/failed 均 0，排除上一写仍在运行。

| 输入/场景 | 实际 HTTP 与即时响应 | 派生后的真实结果 |
| --- | --- | --- |
| 日期 `2020-02-03T23:45:56.789+05:45`，已有合成坐标 30/120 | PUT200，EXIF 瞬间为 `18:00:56.789Z`、timeZone=`UTC+5:45`；localDateTime 仍是旧 `2026-01-15T12:00:00.000Z` | 任务成功后 timeZone=`Asia/Shanghai`，localDateTime=`2020-02-04T02:00:56.789Z`，与显式墙上时间不符；公开 timeline buckets 也改变，但不是客户端索引排序验收 |
| 独立再现日期 `23:46:01.123+05:45` | PUT200 的 EXIF 偏移/瞬间正确；XMP 仍明确相同 `+05:45` | 派生 timeZone=`Asia/Shanghai`、localDateTime=`2020-02-04T02:01:01.123Z`。换坐标还会再推断时区，省略日期字段不保证派生阶段不改变它 |
| 坐标 `0/0` | PUT200 即时 latitude/longitude 均为 0 | 成功派生后两字段为 null；独立 XMP 仍含 `GPSLatitude=0,0.0N` / `GPSLongitude=0,0.0E`，不能把此请求当清空或声称零值稳定保存 |
| 坐标边界 `-90/180` | PUT200，值可见 | 数值保留；时区变为推断的 `America/Santiago`，进一步证明位置会影响派生时间 |
| 评分 null | PUT200、GET null | 派生后仍 null |
| 评分 -1 | PUT200 即时 -1 | 派生后 null；独立 XMP 仍为 `xmp:Rating=-1`，已再次复现 |
| 评分 1、5 | 各 PUT200，GET 正确 | 派生后分别仍为 1、5 |
| 评分 0/-2/6、单边坐标、越界坐标、日期 null/双坐标 null | 各 400，随后真实 GET | 未发生这些非法请求的目标写入；已有“零坐标已丢失”仍如实为 null，不把重复读取当该拒绝请求造成的数据丢失 |
| 省略字段/空 PUT `{}` | 200；description、favorite、媒体 ID/类型/可见性保持 | 已存在的零值派生偏离继续可见。客户端的 keep/不编码，不能阻止服务器自身后台派生改写其他字段 |
| 未认证/其他 owner/缺失或畸形 ID | 未认证401，其余本轮400 | 没有用403假定权限语义，原始响应保留，后续源照片仍可读 |

精确时序在 `metadata-observations.json`、`reproduction-observations.json` 及每个 `*-observe-N.body` / `*-jobs-N.body`；完整 PUT body 在 `http-results.json`，即时响应在同 label `.body`。`derived-reproduction.json` 绑定请求、即时响应、终态及文件清单；`repro-*-files/` 为各阶段完整合成 XMP。它们证明缓存服务的公开行为，**不证明当前父 dev 已运行或修复**。后续应由服务端核对当前实现并用新镜像重验，不能在 Swift 中删功能、吞错误或将 PUT200当最终稳定。

## 标签真实闭环

35 次 `/tags...` 请求：当前个人树 GET200、单标签 GET200、POST201 创建根/子/孙三层，PUT200 改根及中间节点，后代完整路径和当前照片标签均跟随更新；DELETE 根204，已知三个节点与关联都消失，照片保留，另账号树不受影响。

单照片 PUT/DELETE `/tags/:id/assets` 200 body 为 `{ids:[assetID]}`，逐 ID 核实 success；重复添加是 `success=false,error=duplicate`，重复移除是 `not_found`。故意提交重复 ID 得到“一成功、一 duplicate”两行；混合自身/其他 owner 资源得到“一成功、一 no_permission”两行。200 不是原子全部成功。缺失资源返回逐项 no_permission；非法 UUID、外账号标签的读/改/删/关联、未知父级、斜线名称、重复创建均按实际400拒绝；无 token GET 为401。

新原生 UI 的单 ID、精确回执与 fresh 读后策略符合这轮标签协议；尚未运行 Swift，也未验证后台所有真实媒体类型或正在打开的所有筛选页刷新。

## 独立媒体核验与清理

7 次原片下载全部 200、逐字节和 SHA256 一致：初始两份、元数据后、标签删除后两份、最终复现后两份。原文件各 242 字节；JPEG header/ffprobe 均确认真实 64×48 MJPEG，未使用改扩展名假文件。

| 合成原片 | 所有源/下载 SHA256 |
| --- | --- |
| source.jpg | `23564dd91d9540c90fa7c7f86225a04dec32e8392d9cef529a74ba06fa5ae599` |
| other.jpg | `0d82498da280417bf55a43e4121035f1332ae680a7f21f7ab1080eeed81561f6` |

安全证据归档：`/tmp/remmich-metadata-tags-http-20261124-be37U5/`，原任务目录 `/volume2/codex-home/mental1104/tmp/remmich-metadata-http-20261124-KQwnvD/` 也只保留脱敏证据/夹具/脚本。`evidence/summary.json`、`assertions*.json`、`http-results.json`、各响应/headers、public task/queue 观察、source probes、源摘要、XMP snapshots、镜像/容器/网络 receipt、脱敏认证回执和 `service.log` 均保留。402 个证据文件扫描未发现5个临时密码/Bearer秘密值。

`cleanup.json` 确认 project 容器/网络、工具容器和最初 client 匿名卷均为0；新 PG、Valkey、媒体、client-data 目录已删除，db/server env、账号/登录原始响应、Bearer header 文件已删除。只回收本轮资源，不使用全局 prune。证据日志在回收前归档，未以空日志覆盖。

所有 runner 经 `node --check`；Compose config 检查通过。复现要全新目录/project/随机凭据/空库，不能复用已回收的本轮登录或旧库。临时脚本绑定本project并有路径守卫，归档副本不可直接对别的环境运行。

未验：当前本地服务端源码镜像、Swift HTTP/Actor/取消生命周期、PhotoKit/iCloud、官方客户端共存、iPhone/iPad UI、所有媒体格式以及客户端历史同桶 targeted refresh。用户新优先级的 `mobile-app` metadata/`sync/stream` 本轮未跑：收到追加请求时 project down 已完成，按要求不重建该项目，后续使用全新隔离测试。
